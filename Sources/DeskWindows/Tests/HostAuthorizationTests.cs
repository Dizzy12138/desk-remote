using Xunit;

namespace DeskWindows.Tests;

public sealed class HostAuthorizationTests
{
    private static readonly (string Lease, string Address) First = (Guid.NewGuid().ToString("D"), "100.80.1.1");
    private static readonly TimeSpan Limit = TimeSpan.FromSeconds(4);
    private static long In(int ms) => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() + ms;
    private static readonly (string Id, string Origin, string Key) Host = ("host", "https://desk.example", "fixture-a");

    [Fact]
    public void DelayedReleaseTargetsOnlyItsOwnLease()
    {
        var gate = new HostAuthorization();
        gate.Bind(Host);
        int stopped = 0;
        void Stop() => stopped++;
        Assert.True(gate.Observe(First, In(45000), Stop));
        Assert.True(gate.Hint(gate.Epoch, true, Stop, "older"));
        Assert.False(gate.Suspended);
        Assert.Equal(0, stopped);
        Assert.True(gate.Hint(gate.Epoch, false, Stop, First.Lease));
        Assert.True(gate.Suspended);
        Assert.Equal(1, stopped);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void LateSseCannotRestoreGrantsAfterDenialOrEmptyHint(bool denied)
    {
        var gate = new HostAuthorization();
        gate.Bind(Host);
        int stopped = 0;
        void Stop() => stopped++;
        object source = gate.Epoch;
        Assert.True(gate.Observe(First, In(45000), Stop));
        long before = gate.Revision;
        if (denied) gate.Revoke(Stop);
        else Assert.True(gate.Hint(source, true, Stop));
        long after = gate.Revision;
        Assert.True(gate.Hint(source, false, Stop));
        Assert.Equal(after, gate.Revision);
        Assert.True(gate.Suspended);
        Assert.False(gate.Observe(First, In(45000), Stop, before));
        Assert.Equal(1, stopped);
        Assert.True(gate.Observe(null, null, Stop, after));
        Assert.False(gate.Suspended);
        long idle = gate.Revision;
        Assert.True(gate.Hint(source, true, Stop));
        Assert.False(gate.Observe(First, In(45000), Stop, idle));
        Assert.Equal(1, stopped);
    }

    [Theory]
    [InlineData("host", "https://desk.example", "fixture-b")]
    [InlineData("host", "https://other.example", "fixture-a")]
    [InlineData("other", "https://desk.example", "fixture-a")]
    public void IdentityChangeFencesOldPollingAndEventStreamEvenAfterChangingBack(string id, string origin, string key)
    {
        var gate = new HostAuthorization();
        gate.Bind(Host);
        int stopped = 0;
        void Stop() => stopped++;
        gate.IdentityLost += Stop;
        var source = gate.Epoch;
        Assert.True(gate.Observe(First, In(45000), Stop));
        long revision = gate.Revision;
        gate.Bind(Host);
        Assert.Same(source, gate.Epoch);
        Assert.Equal(revision, gate.Revision);
        Assert.Equal(0, stopped);
        gate.Bind((id, origin, key));
        Assert.True(gate.Suspended);
        Assert.Equal(1, stopped);
        Assert.False(gate.Observe(First, In(45000), Stop, revision));
        Assert.False(gate.Hint(source, false, Stop));
        gate.Bind(Host);
        Assert.NotSame(source, gate.Epoch);
        Assert.False(gate.Hint(source, true, Stop));
        Assert.False(gate.Observe(First, In(45000), Stop, revision));
    }

    [Fact]
    public async Task SseBurstQueuesOneFreshReadAndRetiredCredentialDenialCannotStopReplacement()
    {
        var gate = new HostAuthorization();
        gate.Bind(Host);
        using var done = new CancellationTokenSource(Limit);
        var pending = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var verified = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        int reads = 0, denied = 0;
        void Stop() => denied++;
        var task = HostAuthorization.Reconcile(async token =>
        {
            if (Interlocked.Increment(ref reads) == 1)
            {
                await pending.Task.WaitAsync(token);
                throw new DeskApiException("old credential", 401);
            }
            gate.Observe(First, In(45000), Stop, gate.Revision);
            verified.TrySetResult();
        }, Stop, _ => { }, done.Token, TimeSpan.FromMinutes(1), signals: gate);
        gate.Bind((Host.Id, Host.Origin, "fixture-b"));
        for (int n = 0; n < 50; ++n) Assert.True(gate.Hint(gate.Epoch, false, Stop));
        Assert.Equal(1, Volatile.Read(ref reads));
        pending.SetResult();
        await verified.Task.WaitAsync(Limit);
        await Task.Delay(60);
        done.Cancel();
        await task;
        Assert.Equal(2, reads);
        Assert.Equal(0, denied);
        Assert.False(gate.Suspended);
    }

    [Fact]
    public void EmptySnapshotStopsAnExistingStreamAndWithdrawsTheFileSessionExactlyOnce()
    {
        var gate = new HostAuthorization();
        using var files = new PeerFileServer(() => throw new IOException("fixture has no staging files"),
            (_, _) => throw new InvalidOperationException(), _ => { }, _ => Task.CompletedTask);
        int stopped = 0;
        void Stop()
        {
            stopped++;
            files.UpdateSession(null, null);
            files.Stop();
        }
        Assert.True(gate.Observe(First, In(45000), Stop));
        files.UpdateSession(First.Lease, new SessionTransfer("fake", 1), First.Address);
        Assert.Equal(First.Lease, files.ActiveLease);
        long stale = gate.Revision;
        Assert.True(gate.Observe(null, null, Stop));
        Assert.Null(files.ActiveLease);
        Assert.Equal(1, stopped);
        Assert.False(gate.Observe(First, In(45000), Stop, stale));
        Assert.True(gate.Observe(null, null, Stop));
        Assert.Equal(1, stopped);
        Assert.False(gate.Suspended); // The next authenticated idle health check may warm a fresh host.
    }

    [Fact]
    public void ChangingControllerOrLeaseStopsOldSessionBeforeAcceptingReplacement()
    {
        var gate = new HostAuthorization();
        int stopped = 0;
        void Stop() => stopped++;
        Assert.True(gate.Observe(First, In(45000), Stop));
        Assert.True(gate.Observe(First, In(46000), Stop));
        Assert.Equal(0, stopped);
        Assert.True(gate.Observe((First.Lease, "100.80.1.2"), In(45000), Stop));
        Assert.Equal(1, stopped);
        Assert.True(gate.Observe(("new", "100.80.1.2"), In(45000), Stop));
        Assert.Equal(2, stopped);
        Assert.False(gate.Observe(("new", ""), In(45000), Stop));
        Assert.True(gate.Suspended);
        Assert.Equal(3, stopped);
        Assert.False(gate.Observe(First, In(-1), Stop));
        Assert.True(gate.Suspended);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task ExplicitExpiryOrLocalFreshnessDeadlineStopsWithoutAnyMoreEvents(bool serverDeadline)
    {
        var stopped = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var gate = new HostAuthorization { MaximumAge = serverDeadline ? TimeSpan.FromMinutes(1) : TimeSpan.FromMilliseconds(120) };
        Assert.True(gate.Observe(First, serverDeadline ? In(150) : null, () => stopped.TrySetResult()));
        await stopped.Task.WaitAsync(Limit);
        Assert.True(gate.Suspended);
    }

    [Fact]
    public async Task FreshAuthenticatedRenewalSupersedesOldTimer()
    {
        var gate = new HostAuthorization();
        int stopped = 0;
        void Stop() => Interlocked.Increment(ref stopped);
        Assert.True(gate.Observe(First, In(150), Stop));
        Assert.True(gate.Observe(First, In(45000), Stop));
        await Task.Delay(260);
        Assert.Equal(0, Volatile.Read(ref stopped));
        gate.Revoke(Stop);
        Assert.True(gate.Suspended);
        Assert.Equal(1, stopped);
    }

    [Theory]
    [InlineData(401)]
    [InlineData(403)]
    public async Task PeriodicRecheckToleratesTransientErrorsAndStopsOnRevocation(int status)
    {
        using var done = new CancellationTokenSource(Limit);
        int reads = 0, failures = 0, stops = 0;
        await HostAuthorization.Reconcile(_ => ++reads switch
        {
            1 => Task.FromException(new DeskApiException("temporary", 503)),
            2 => Task.FromException(new HttpRequestException("offline")),
            3 => Task.CompletedTask,
            _ => Task.FromException(new DeskApiException("denied", status))
        }, () => { stops++; done.Cancel(); }, _ => failures++, done.Token, TimeSpan.FromMilliseconds(10));
        Assert.Equal(4, reads);
        Assert.Equal(2, failures);
        Assert.Equal(1, stops);
    }
}
