namespace DeskWindows;

internal record StreamProfile(string Tier, int Width, int Height, int Fps, string Codec, int BitrateKbps);
internal record StreamLadder(StreamProfile[]? Direct);
internal record StreamNegotiation(string Quality, string Codec, StreamProfile Direct, StreamProfile Relay,
    bool? DirectOnly = null, StreamLadder? Ladder = null);

internal enum DownshiftCause { None, NetworkLoss, Decoder }

/// <summary>One instance per Moonlight child, fed with complete, ordered log lines only.
/// Moonlight 6.2 reports connection status on changes, not on every sample. Its
/// global frame-rate summaries are written on decoder teardown, not live.</summary>
internal sealed class PlayerFeedback
{
    private TimeSpan? poorSince;
    private bool packet;
    private bool decoderUnavailable;
    private bool decoderFailed;
    private bool terminalFailure;

    internal void Read(string line, TimeSpan age)
    {
        // SDL prefixes the message with "HH:mm:ss - SDL Info (0): ".
        line = line.Trim();
        int prefix = line.IndexOf("): ", StringComparison.Ordinal);
        if (prefix >= 0 && line.AsSpan(0, prefix).Contains("SDL ", StringComparison.Ordinal))
            line = line[(prefix + 3)..];
        switch (line)
        {
            case "Connection status update: 1": poorSince ??= age; break;
            case "Connection status update: 0": poorSince = null; break;
            case "Failed to recreate decoder after reset": decoderFailed = true; break;
            // A probe may fail before a different decoder succeeds. Require an
            // unsuccessful process exit without any subsequent video success.
            case "Failed to find ANY working H.264 or HEVC decoder!":
            case "Decoder failed to initialize after successful test":
                decoderUnavailable = true;
                break;
            default:
                switch (StreamPlayer.Parse(line))
                {
                    case VideoEvidence.Packet: packet = true; decoderUnavailable = false; break;
                    case VideoEvidence.Rendering: decoderUnavailable = false; break;
                    case VideoEvidence.CaptureFailed:
                    case VideoEvidence.NoTraffic:
                    case VideoEvidence.NoFrames: terminalFailure = true; break;
                }
                break;
        }
    }

    internal DownshiftCause Reason(TimeSpan age, int? exitCode)
    {
        if (terminalFailure) return DownshiftCause.None;
        if (decoderFailed || (decoderUnavailable && exitCode is not null and not 0)) return DownshiftCause.Decoder;
        if (exitCode is null && packet && poorSince is { } start && age - start >= TimeSpan.FromSeconds(10))
            return DownshiftCause.NetworkLoss;
        return DownshiftCause.None;
    }
}

/// <summary>The server supplies sizes, rates and codec. Never synthesize an
/// unsupported profile, switch manual choices, or climb back on the next report.</summary>
internal sealed class StreamAdaptation(string quality, StreamNegotiation? negotiated)
{
    private int switches;

    internal StreamProfile? Next(StreamProfile current, DownshiftCause cause)
    {
        if (quality != "auto" || switches >= 2 || cause == DownshiftCause.None ||
            negotiated is not { DirectOnly: true, Ladder.Direct: { } direct }) return null;
        int index = Array.IndexOf(direct, current);
        if (index < 0 || index + 1 >= direct.Length) return null;
        var next = direct[index + 1];
        if (next is not { Width: > 0, Height: > 0, Fps: > 0, BitrateKbps: > 0 } ||
            next.Width > current.Width || next.Height > current.Height || next.Fps > current.Fps ||
            next.BitrateKbps > current.BitrateKbps || next.Codec != current.Codec ||
            (current.Width, current.Height, current.Fps, current.BitrateKbps) ==
            (next.Width, next.Height, next.Fps, next.BitrateKbps)) return null;
        return next;
    }

    // The monitor alone owns the handoff. Revalidate before disturbing the old
    // player, then again after host cleanup (which can take several seconds).
    internal async Task<T?> Switch<T>(StreamProfile current, DownshiftCause cause,
        Func<Task<PlaybackLease>> inspect, Func<Task<NetworkPath>> probe,
        Func<bool> stillNeeded, Func<Task> stopAndQuit, Func<StreamProfile, NetworkPath, T> launch,
        CancellationToken token) where T : class
    {
        if (Next(current, cause) is not { } next) return null;
        async Task<NetworkPath> Recheck()
        {
            token.ThrowIfCancellationRequested();
            var lease = await inspect();
            token.ThrowIfCancellationRequested();
            lease.Require(next);
            var path = await probe();
            token.ThrowIfCancellationRequested();
            path.RequireDirect();
            lease.Require(next); // the lease may have expired during the direct-path check
            return path;
        }
        await Recheck();
        if (!stillNeeded()) return null;
        token.ThrowIfCancellationRequested();
        switches++;
        await stopAndQuit();
        var direct = await Recheck();
        token.ThrowIfCancellationRequested();
        return launch(next, direct);
    }
}

internal sealed record PlaybackLease(bool Matches, long? Expires, StreamNegotiation? Stream)
{
    internal static bool MatchesSession(string expectedLease, string expectedAddress, string lease, string? state,
        string? address, string? path, bool? directOnly, bool? relayAllowed) =>
        expectedLease == lease && expectedAddress == address && state == "active" &&
        path is null or "direct" && directOnly == true && relayAllowed == false;

    internal void Require(StreamProfile requested)
    {
        if (!Matches || Expires is not { } expiry || expiry <= DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() ||
            Stream is not { DirectOnly: true, Ladder.Direct: { } ladder } || !ladder.Contains(requested))
            throw new InvalidOperationException("会话已失效，或该直连画质已不可用。");
    }
}
