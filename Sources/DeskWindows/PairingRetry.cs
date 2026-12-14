namespace DeskWindows;

internal sealed record Pairing(string Lease, string Source, string Pin);

/// <summary>
/// The coordinator can publish a PIN before the controller has started Moonlight. Keep one bounded retry
/// worker per active lease/source, without holding the host event stream or the Sunshine launch lock.
/// </summary>
internal sealed class PairingRetry
{
    private readonly object gate = new();
    private (string Lease, string Source)? active;
    private Pairing? current;
    private CancellationTokenSource? cancellation;
    private Task worker = Task.CompletedTask;

    internal TimeSpan RetryInterval { get; init; } = TimeSpan.FromMilliseconds(800);
    internal TimeSpan Window { get; init; } = TimeSpan.FromSeconds(60);

    internal void Observe(string? lease, string? source)
    {
        (string Lease, string Source)? next = lease is not null && source is not null ? (lease, source) : null;
        lock (gate)
        {
            if (active == next) return;
            active = next;
            CancelLocked();
        }
    }

    private void CancelLocked()
    {
        cancellation?.Cancel();
        cancellation = null;
        current = null;
        worker = Task.CompletedTask;
    }

    internal Task Schedule(Pairing? job, Func<CancellationToken, Task<Pairing?>> pending,
        Func<Pairing, CancellationToken, Task<bool>> attempt, Action<string> report)
    {
        lock (gate)
        {
            if (job is null)
            {
                CancelLocked();
                return Task.CompletedTask;
            }
            if (active != (job.Lease, job.Source) || job.Pin is not { Length: 4 } || !job.Pin.All(char.IsAsciiDigit))
                return Task.CompletedTask;
            if (job == current) return worker;
            CancelLocked();
            var lifetime = new CancellationTokenSource(Window);
            cancellation = lifetime;
            current = job;
            worker = Task.Run(async () =>
            {
                var token = lifetime.Token;
                bool accepted = false;
                try
                {
                    while (!token.IsCancellationRequested)
                    {
                        try
                        {
                            // This endpoint only returns active and unexpired jobs. Never pair a superseded PIN.
                            if (await pending(token) != job) return;
                            token.ThrowIfCancellationRequested();
                            if (await attempt(job, token))
                            {
                                accepted = true;
                                return;
                            }
                        }
                        catch (Exception error) when (!token.IsCancellationRequested &&
                            (error is IOException or OperationCanceledException || HostAuthorization.Transient(error)))
                        {
                            // Sunshine may still be starting. Do not print its responses or any PIN.
                        }
                        await Task.Delay(RetryInterval, token);
                    }
                }
                catch (OperationCanceledException) when (token.IsCancellationRequested) { }
                catch (Exception error) { report($"自动配对失败（{error.GetType().Name}）。"); }
                finally
                {
                    lock (gate)
                    {
                        if (cancellation == lifetime)
                        {
                            cancellation = null;
                            if (!accepted) current = null;
                        }
                    }
                    lifetime.Dispose();
                }
            });
            return worker;
        }
    }
}
