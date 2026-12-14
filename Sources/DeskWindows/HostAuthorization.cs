namespace DeskWindows;

internal sealed class DeskApiException(string message, int statusCode, string? code = null, string? reason = null) : InvalidOperationException(message)
{
    internal int StatusCode { get; } = statusCode;
    internal string? Code { get; } = code;
    internal bool StreamRestarting => StatusCode == 409 && Code == "DEVICE_UNAVAILABLE" && reason is "starting" or "stream";
}

/// <summary>
/// An SSE keepalive says nothing about an individual lease. Only an authenticated snapshot
/// can extend the local deadline. All transitions, including timer callbacks, use the same
/// lock as the host process so an old timer cannot tear down a newer session.
/// </summary>
internal sealed class HostAuthorization
{
    internal object Gate { get; } = new();
    private readonly SemaphoreSlim wake = new(0, 1);
    private (string Id, string Origin, string Key)? identity;
    private object epoch = new();
    internal object Epoch { get { lock (Gate) return epoch; } }
    internal event Action? IdentityLost;

    // The opaque handle survives harmless credential reloads, never a change of host
    // (including A -> B -> A). It contains no printable credential material.
    internal void Bind((string Id, string Origin, string Key)? next)
    {
        lock (Gate)
        {
            if (identity == next) return;
            bool previous = identity.HasValue;
            identity = next;
            epoch = new();
            if (previous) Revoke(() => IdentityLost?.Invoke());
            else ++revision;
            if (next.HasValue && (previous || Suspended)) Wake();
        }
    }

    private void Wake()
    {
        // Coalesce a burst into a single additional read after any in-flight check.
        if (wake.CurrentCount == 0) wake.Release();
    }

    // SSE has no comparable server sequence. It may withdraw access immediately,
    // but only a new authenticated GET can grant it or refresh the watchdog.
    internal bool Hint(object source, bool empty, Action stop, string? endedLease = null)
    {
        lock (Gate)
        {
            if (source != epoch || identity is null) return false;
            if (empty || endedLease is not null)
            {
                if (active is null) ++revision; // fence any earlier GET without killing an idle host
                else if (endedLease is null || active.Value.Lease == endedLease) Revoke(stop);
                // A delayed end for lease A must not kill replacement B.
            }
            Wake();
            return true;
        }
    }

    private CancellationTokenSource? deadline;
    private long revision;
    private (string Lease, string Address)? active;
    internal TimeSpan MaximumAge { get; init; } = TimeSpan.FromSeconds(30);
    internal bool Suspended { get; private set; }
    internal long Revision { get { lock (Gate) return revision; } }

    internal bool Observe((string Lease, string Address)? next, long? expires, Action stop,
        long? expectedRevision = null)
    {
        lock (Gate)
        {
            if (expectedRevision.HasValue && expectedRevision != revision) return false;
            if (next is not null && (string.IsNullOrEmpty(next.Value.Lease) || string.IsNullOrEmpty(next.Value.Address)
                || expires <= DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()))
            {
                Revoke(stop);
                return false;
            }
            ++revision;
            CancelDeadline();
            if (active is not null && active != next) stop();
            active = next;
            Suspended = false;
            if (next is not null)
            {
                deadline = new CancellationTokenSource();
                _ = Expire(revision, expires, stop, deadline.Token);
            }
            return !Suspended;
        }
    }

    internal void Revoke(Action stop)
    {
        lock (Gate)
        {
            ++revision;
            CancelDeadline();
            active = null;
            Suspended = true;
            stop();
        }
    }

    private void CancelDeadline()
    {
        deadline?.Cancel();
        deadline?.Dispose();
        deadline = null;
    }

    private async Task Expire(long version, long? expires, Action stop, CancellationToken token)
    {
        long started = System.Diagnostics.Stopwatch.GetTimestamp();
        try
        {
            // Check wall time after resume from sleep as well as elapsed monotonic time.
            while (true)
            {
                double remaining = (MaximumAge - System.Diagnostics.Stopwatch.GetElapsedTime(started)).TotalMilliseconds;
                if (expires.HasValue)
                    remaining = Math.Min(remaining, (double)expires.Value - DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
                if (remaining <= 0) break;
                await Task.Delay(TimeSpan.FromMilliseconds(Math.Clamp(remaining, 1, 1000)), token).ConfigureAwait(false);
            }
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { return; }
        lock (Gate)
        {
            if (!token.IsCancellationRequested && revision == version) Revoke(stop);
        }
    }

    internal static bool Denied(Exception error) => error is DeskApiException { StatusCode: 401 or 403 };
    internal static bool Transient(Exception error) =>
        error is HttpRequestException or TaskCanceledException or DeskApiException { StatusCode: >= 500 or 408 or 429 };

    // Independent of SSE, display enumeration, and the controller's own login or heartbeat.
    internal static async Task Reconcile(Func<CancellationToken, Task> snapshot, Action revoked, Action<string> report,
        CancellationToken token, TimeSpan? interval = null, HostAuthorization? signals = null)
    {
        var period = interval ?? TimeSpan.FromSeconds(10);
        var trigger = signals?.wake ?? new SemaphoreSlim(0, 1);
        try
        {
            while (!token.IsCancellationRequested)
            {
                long start = System.Diagnostics.Stopwatch.GetTimestamp();
                var source = signals?.Epoch;
                using var budget = CancellationTokenSource.CreateLinkedTokenSource(token);
                budget.CancelAfter(TimeSpan.FromSeconds(8));
                try { await snapshot(budget.Token); }
                catch (Exception e) when (Denied(e))
                {
                    if (signals is null) revoked();
                    else lock (signals.Gate) { if (source == signals.epoch) revoked(); }
                }
                catch (OperationCanceledException) when (token.IsCancellationRequested) { return; }
                catch (Exception e) { report($"复核被控会话失败（{e.GetType().Name}），不会延长授权。"); }
                var remaining = period - System.Diagnostics.Stopwatch.GetElapsedTime(start);
                await trigger.WaitAsync(remaining > TimeSpan.Zero ? remaining : TimeSpan.Zero, token);
            }
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
    }
}
