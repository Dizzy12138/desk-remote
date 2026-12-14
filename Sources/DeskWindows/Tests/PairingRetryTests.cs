using Xunit;

namespace DeskWindows.Tests;

public sealed class PairingRetryTests
{
    private static readonly Pairing Job = new(Guid.NewGuid().ToString("D"), "100.64.0.7", "0421");
    private static readonly TimeSpan Limit = TimeSpan.FromSeconds(3);

    private static PairingRetry Active()
    {
        var retry = new PairingRetry { RetryInterval = TimeSpan.FromMilliseconds(5), Window = Limit };
        retry.Observe(Job.Lease, Job.Source);
        return retry;
    }

    [Fact]
    public async Task ATransientPinLookupFailureDoesNotLoseTheOnlySseEvent()
    {
        var retry = Active();
        int reads = 0, paired = 0;
        await retry.Schedule(Job, _ => ++reads == 1
                ? Task.FromException<Pairing?>(new DeskApiException("temporarily unavailable", 503))
                : Task.FromResult<Pairing?>(Job),
            (_, _) => { paired++; return Task.FromResult(true); }, Assert.Fail).WaitAsync(Limit);
        Assert.Equal(2, reads);
        Assert.Equal(1, paired);
    }

    [Fact]
    public async Task EarlyEventWaitsForSunshineWithoutAnotherEventAndDeduplicatesPin()
    {
        var retry = Active();
        int reads = 0, attempts = 0;
        var started = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var unblock = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        async Task<bool> Attempt(Pairing job, CancellationToken token)
        {
            started.TrySetResult();
            await unblock.Task.WaitAsync(token);
            return ++attempts == 3;
        }
        Task<Pairing?> Read(CancellationToken token)
        {
            reads++;
            return Task.FromResult<Pairing?>(Job);
        }
        Task Schedule() => retry.Schedule(Job, Read, Attempt, Assert.Fail);
        var work = Schedule();
        await started.Task.WaitAsync(Limit);
        Assert.False(work.IsCompleted);
        Assert.Same(work, Schedule());
        unblock.SetResult();
        await work.WaitAsync(Limit);
        await Schedule();
        Assert.Equal(3, attempts);
        Assert.Equal(3, reads);
    }

    [Theory]
    [InlineData("source")]
    [InlineData("lease")]
    [InlineData("pin")]
    [InlineData("expired")]
    public async Task StopsOnRevocationOrChangedJob(string update)
    {
        var retry = Active();
        int attempts = 0;
        Pairing? changed = update switch
        {
            "source" => Job with { Source = "100.64.0.8" },
            "lease" => Job with { Lease = Guid.NewGuid().ToString("D") },
            "pin" => Job with { Pin = "9999" },
            _ => null
        };
        await retry.Schedule(Job, _ => Task.FromResult(attempts == 0 ? Job : changed),
            (_, _) => { attempts++; return Task.FromResult(false); }, Assert.Fail).WaitAsync(Limit);
        Assert.Equal(1, attempts);
    }

    [Fact]
    public async Task IgnoresJobsForUnrelatedActiveSessionsAndMalformedPins()
    {
        var retry = Active();
        foreach (var invalid in new[] { Job with { Source = "100.64.0.8" }, Job with { Lease = "other" },
            Job with { Pin = "abcd" }, Job with { Pin = "123" } })
            await retry.Schedule(invalid, _ => throw new InvalidOperationException(),
                (_, _) => throw new InvalidOperationException(), Assert.Fail);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task SessionEndOrPinReplacementCancelsInFlightRequest(bool rotate)
    {
        var retry = Active();
        var started = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        CancellationToken old = default;
        var work = retry.Schedule(Job, _ => Task.FromResult<Pairing?>(Job), async (_, token) =>
        {
            old = token;
            started.SetResult();
            await Task.Delay(Timeout.InfiniteTimeSpan, token);
            return false;
        }, Assert.Fail);
        await started.Task.WaitAsync(Limit);
        if (rotate)
        {
            var replacement = Job with { Pin = "0001" };
            int attempts = 0;
            await retry.Schedule(replacement, _ => Task.FromResult<Pairing?>(replacement),
                (_, _) => { attempts++; return Task.FromResult(true); }, Assert.Fail).WaitAsync(Limit);
            Assert.Equal(1, attempts);
        }
        else retry.Observe(null, null);
        await work.WaitAsync(Limit);
        Assert.True(old.IsCancellationRequested);
    }

    [Fact]
    public async Task BoundedWaitStopsEvenIfNoNewEventArrives()
    {
        var retry = new PairingRetry { Window = TimeSpan.FromMilliseconds(100) };
        retry.Observe(Job.Lease, Job.Source);
        await retry.Schedule(Job, _ => Task.FromResult<Pairing?>(Job), async (_, token) =>
        {
            await Task.Delay(Timeout.InfiniteTimeSpan, token);
            return false;
        }, Assert.Fail).WaitAsync(Limit);
    }
}
