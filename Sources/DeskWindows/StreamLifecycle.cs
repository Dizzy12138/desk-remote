using System.Diagnostics;
using System.Globalization;
using System.Text;

namespace DeskWindows;

/// <summary>All three gates must pass before starting Moonlight. A pairing can outlive the first path check.</summary>
internal static class StreamLifecycle
{
    // Avoid two rounds of optional codec probes on a known single Full HD desktop.
    // A DWORD override lets bandwidth-constrained hosts retain HEVC negotiation.
    internal static string[] EncoderOptions(object? policy, int count, int width, int height) =>
        policy is 1 || (policy is null && count == 1 && width == 1920 && height == 1080)
            ? ["hevc_mode = 1", "av1_mode = 1"] : [];

    // Sunshine's controller option probes virtual gamepads, independently of keyboard and mouse.
    internal static string GamepadOption(object? policy) =>
        policy is 1 ? "controller = enabled" : "controller = disabled";

    // Limit the full-screen presentation experiment to the tested resolution.
    // Never change a user's saved Moonlight settings or affect fallback tiers.
    internal static string DisplayMode(StreamProfile profile, object? policy) =>
        policy is 1 && (profile.Width, profile.Height, profile.Fps) == (1920, 1080, 60)
            ? "fullscreen" : "windowed";

    // Scope the alternate video path to this player process. Leave discovery,
    // pairing, other resolutions and the user's global GPU settings untouched.
    internal static ProcessStartInfo ConfigureRenderer(ProcessStartInfo player, StreamProfile profile, object? policy)
    {
        if (policy is 1 && (profile.Width, profile.Height, profile.Fps) == (1920, 1080, 60))
        {
            player.Environment["D3D11VA_ENABLED"] = "0";
            player.Environment["DXVA2_ENABLED"] = "1";
        }
        return player;
    }

    // Default to low latency. The synchronized frame queue added two frames on the test PC.
    internal static string[] PresentationOptions(StreamProfile profile, object? policy) =>
        (profile.Width, profile.Height, profile.Fps) != (1920, 1080, 60) ? [] : policy switch
        {
            1 => ["--vsync", "--frame-pacing"],
            2 => ["--vsync", "--no-frame-pacing"],
            null or 0 => ["--no-vsync", "--no-frame-pacing"],
            _ => []
        };

    // Same 60-second budget as DeskCore. Check more frequently around host readiness.
    private static readonly int[] RecoverySeconds = [1,1,1,1,1,2,2,3,3,1,1,3,5,5,5,5,5,5,5,5];

    // Joining is cancellable. Once the POST has been submitted we must keep its
    // response, even after a click on Cancel, so the owner can release a late lease.
    internal static async Task<T> Acquire<T>(Func<CancellationToken, Task> join, Func<Task<T>> submit,
        Action<T> remember, CancellationToken token,
        Action<int>? waiting = null, Func<TimeSpan, CancellationToken, Task>? delay = null)
    {
        token.ThrowIfCancellationRequested();
        await join(token);
        token.ThrowIfCancellationRequested();
        long started = Stopwatch.GetTimestamp();
        for (int attempt = 0; ; attempt++)
        {
            T grant;
            try { grant = await submit(); }
            catch (DeskApiException error) when (error.StreamRestarting && attempt < RecoverySeconds.Length)
            {
                // Only an explicit rejection proves the POST created no lease.
                var interval = TimeSpan.FromSeconds(RecoverySeconds[attempt]);
                var elapsed = Stopwatch.GetElapsedTime(started);
                if (elapsed + interval > TimeSpan.FromSeconds(61)) throw;
                waiting?.Invoke((int)elapsed.TotalSeconds);
                await (delay ?? Task.Delay)(interval, token);
                token.ThrowIfCancellationRequested();
                if (Stopwatch.GetElapsedTime(started) > TimeSpan.FromSeconds(61)) throw;
                continue;
            }
            remember(grant);
            token.ThrowIfCancellationRequested();
            return grant;
        }
    }

    internal static async Task<NetworkPath> Prepare(string? state, string? pin,
        Func<bool, Task<NetworkPath>> probe, Func<Task<bool>> list, Func<string, CancellationToken, Task> pair,
        Func<Task> complete, CancellationToken token, Func<PlaybackIdentity>? identity = null,
        ConnectTimeline? timeline = null)
    {
        if (state != "active") throw new InvalidDataException("会话未获授权或已结束。");
        if (pin is not null && (pin.Length != 4 || !pin.All(char.IsAsciiDigit)))
            throw new InvalidDataException("配对信息无效，请重新连接。");

        token.ThrowIfCancellationRequested();
        var probing = probe(true);
        // A freshly seeded INI contains no Moonlight credentials. In every other case,
        // including an unreadable or unfamiliar profile, first try the existing identity.
        // The read-only list overlaps the first direct check: it cannot pair or stream, the managed tunnel drops
        // relayed traffic, and its answer is only used once the path is confirmed direct. A PIN is never sent
        // before that confirmation.
        Task<bool>? listing = pin is null || identity?.Invoke() != PlaybackIdentity.Fresh ? list() : null;
        NetworkPath path;
        try
        {
            path = await probing;
            token.ThrowIfCancellationRequested();
            path.RequireDirect();
        }
        catch
        {
            listing?.ContinueWith(static t => _ = t.Exception, TaskScheduler.Default);
            throw;
        }
        timeline?.Mark("direct");
        bool paired = listing is not null && await listing;
        token.ThrowIfCancellationRequested();
        if (!paired)
        {
            if (pin is null) throw new InvalidOperationException("当前设备尚未配对，未收到配对授权。请重新连接。");
            if (!await AwaitDesktop(ct => pair(pin, ct), list, identity, token))
                throw new InvalidOperationException("自动配对失败，请检查远端串流服务后重试。");
        }
        timeline?.Note("pairing", paired ? "skipped" : "pin");
        timeline?.Mark("paired");
        token.ThrowIfCancellationRequested();
        if (pin is not null) await complete();
        token.ThrowIfCancellationRequested();
        path = await probe(false);
        token.ThrowIfCancellationRequested();
        path.RequireDirect();
        return path;
    }

    private static readonly TimeSpan PairingCheck = TimeSpan.FromMilliseconds(250);

    // The pair GUI can wait indefinitely for someone to dismiss its success dialog.
    // Only a fresh, authenticated list from the same profile can prove the host is ready.
    private static async Task<bool> AwaitDesktop(Func<CancellationToken, Task> pair, Func<Task<bool>> list,
        Func<PlaybackIdentity>? identity, CancellationToken token)
    {
        using var stopPair = CancellationTokenSource.CreateLinkedTokenSource(token);
        Task dialog = pair(stopPair.Token);
        try
        {
            // Reading the identity is a local file check, so wait for it in short steps. Each list is a whole
            // player process, so space those at a fixed second rather than a growing back-off.
            var interval = PairingCheck;
            while (!dialog.IsCompleted)
            {
                var delay = Task.Delay(interval, stopPair.Token);
                if (await Task.WhenAny(dialog, delay) == dialog) break;
                token.ThrowIfCancellationRequested();
                // A concurrent list would create a second identity if pair hasn't saved its keys yet.
                if (identity is not null && identity() != PlaybackIdentity.Saved) { interval = PairingCheck; continue; }
                if (await list()) return true;
                token.ThrowIfCancellationRequested();
                interval = TimeSpan.FromSeconds(1);
            }
        }
        finally
        {
            stopPair.Cancel();
            try { await dialog; }
            catch (OperationCanceledException) when (!token.IsCancellationRequested && stopPair.IsCancellationRequested) { }
        }
        token.ThrowIfCancellationRequested();
        // A close, nonzero exit or timeout is inconclusive. Do one final serial check.
        return await list();
    }

    // Start this as soon as consent is granted, including while the controller is pairing.
    // Waiting on a renewal must never postpone disconnect or a direct-path failure.
    internal static async Task KeepAlive(Func<CancellationToken, Task> renew, Func<Exception, bool> transient,
        Action<Exception> ended, CancellationToken token, TimeSpan? interval = null, TimeSpan? limit = null)
    {
        var cadence = interval ?? TimeSpan.FromSeconds(12);
        var safetyWindow = limit ?? TimeSpan.FromSeconds(40);
        long lastRenewal = Stopwatch.GetTimestamp();
        var delay = cadence;
        while (!token.IsCancellationRequested)
        {
            using var deadline = CancellationTokenSource.CreateLinkedTokenSource(token);
            var remaining = safetyWindow - Stopwatch.GetElapsedTime(lastRenewal);
            if (remaining <= TimeSpan.Zero)
            {
                ended(new TimeoutException("无法及时续期，请检查网络后重试。"));
                return;
            }
            deadline.CancelAfter(remaining);
            try
            {
                await Task.Delay(delay, deadline.Token);
                long sent = Stopwatch.GetTimestamp();
                await renew(deadline.Token).WaitAsync(deadline.Token);
                deadline.Token.ThrowIfCancellationRequested();
                lastRenewal = sent;
                delay = cadence;
            }
            catch (OperationCanceledException) when (token.IsCancellationRequested) { return; }
            catch (Exception error)
            {
                if (token.IsCancellationRequested) return;
                if (deadline.IsCancellationRequested)
                {
                    ended(new TimeoutException("无法及时续期，请检查网络后重试。"));
                    return;
                }
                if (!transient(error)) { ended(error); return; }
                delay = TimeSpan.FromMilliseconds(Math.Min(cadence.TotalMilliseconds, 3000));
            }
        }
    }

    // DELETE is idempotent. Keep the old lease owner until release finishes, but do not
    // leave the application waiting on the normal 20 s HTTP timeout after a network fault.
    internal static async Task<bool> Release(Func<CancellationToken, Task> send, Func<Exception, bool> transient,
        TimeSpan? attemptTimeout = null)
    {
        for (int attempt = 0; attempt < 2; attempt++)
        {
            using var budget = new CancellationTokenSource(attemptTimeout ?? TimeSpan.FromSeconds(3));
            try
            {
                await send(budget.Token).WaitAsync(budget.Token);
                return true;
            }
            catch (Exception error)
            {
                if (attempt != 0 || (!budget.IsCancellationRequested && !transient(error))) return false;
                await Task.Delay(200);
            }
        }
        return false;
    }
}

/// <summary>
/// The coordinator refuses new sessions while the host reports "starting". Sunshine usually finishes its encoder
/// probe within a few seconds, so poll its local log and API in short steps and report readiness at once, rather
/// than leaving the device unavailable until the next 2 s (service) or 2 s timer (tray) health cycle.
/// </summary>
internal static class HostReadiness
{
    internal static readonly TimeSpan Interval = TimeSpan.FromMilliseconds(250);
    internal static readonly TimeSpan Limit = TimeSpan.FromSeconds(15);

    /// <summary>Returns the first issue other than "starting", or "starting" when the limit passed.</summary>
    internal static async Task<string?> AwaitStart(string? current, Func<Task<string?>> issue, CancellationToken token,
        TimeSpan? interval = null, TimeSpan? limit = null, Func<TimeSpan, CancellationToken, Task>? delay = null)
    {
        long started = Stopwatch.GetTimestamp();
        var budget = limit ?? Limit;
        while (current == "starting" && Stopwatch.GetElapsedTime(started) < budget)
        {
            await (delay ?? Task.Delay)(interval ?? Interval, token);
            token.ThrowIfCancellationRequested();
            current = await issue();
        }
        return current;
    }
}

internal enum VideoEvidence { Unknown, Packet, Rendering, CaptureFailed, NoFrames, NoTraffic }
internal enum PlaybackIdentity { Fresh, Saved, Unknown }

/// <summary>Windows ships portable.dat. The default working directory is read-only for an MSI install.
/// All four commands need the same writable certificate store, independent of the app's build directory.</summary>
internal static class MoonlightProfile
{
    private const string Organization = "Moonlight Game Streaming Project";
    private const string Seed = "[General]\r\nmdns=false\r\nconfwarnings=false\r\n";

    internal static ProcessStartInfo Configure(ProcessStartInfo info, string userData, string server)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(server);
        var scope = Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(Encoding.UTF8.GetBytes(server)));
        string root = Directory.CreateDirectory(Path.Combine(userData, "Player", scope)).FullName;
        string settings = Directory.CreateDirectory(Path.Combine(root, Organization)).FullName;
        // Disable LAN discovery on first use. Never truncate an existing identity on upgrade or reconnect.
        CreateIfMissing(Path.Combine(root, "portable.dat"), "");
        CreateIfMissing(Path.Combine(settings, "Moonlight.ini"), Seed);
        info.WorkingDirectory = root;
        info.UseShellExecute = false;
        info.RedirectStandardOutput = info.RedirectStandardError = true;
        return info;
    }

    internal static PlaybackIdentity Identity(string root)
    {
        // Moonlight 6.2 IdentityManager stores these three keys in QSettings. Only
        // recognize our exact seed as fresh. Qt may also use an organization fallback.
        try
        {
            string path = Path.Combine(root, Organization, "Moonlight.ini");
            using var reader = new StreamReader(path);
            if (reader.BaseStream.Length == Seed.Length)
                return reader.ReadToEnd() == Seed && !File.Exists(Path.Combine(root, Organization + ".ini"))
                    ? PlaybackIdentity.Fresh : PlaybackIdentity.Unknown;
            bool general = false, certificate = false, key = false, id = false;
            while (reader.ReadLine() is { } line)
            {
                if (line.StartsWith('[')) general = line == "[General]";
                if (!general || line.EndsWith('=')) continue;
                certificate |= line.StartsWith("certificate=", StringComparison.Ordinal);
                key |= line.StartsWith("key=", StringComparison.Ordinal);
                id |= line.StartsWith("uniqueid=", StringComparison.Ordinal);
                if (certificate && key && id) return PlaybackIdentity.Saved;
            }
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
        return PlaybackIdentity.Unknown;
    }

    internal static async Task RunPair(ProcessStartInfo command, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(token);
        deadline.CancelAfter(TimeSpan.FromSeconds(24));
        using var dialog = Process.Start(command) ?? throw new InvalidOperationException("无法启动配对窗口。");
        // Discard both pipes without retaining PINs. Never kill another Moonlight instance.
        var drain = Task.WhenAll(dialog.StandardOutput.BaseStream.CopyToAsync(Stream.Null),
            dialog.StandardError.BaseStream.CopyToAsync(Stream.Null));
        try { await dialog.WaitForExitAsync(deadline.Token); }
        catch (OperationCanceledException) when (deadline.IsCancellationRequested)
        {
            try { if (!dialog.HasExited) dialog.Kill(); }
            catch (InvalidOperationException) when (dialog.HasExited) { }
            await dialog.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(3));
        }
        await drain.WaitAsync(TimeSpan.FromSeconds(3));
        token.ThrowIfCancellationRequested();
    }

    private static void CreateIfMissing(string path, string initial)
    {
        if (File.Exists(path)) return;
        using var file = new FileStream(path, FileMode.CreateNew, FileAccess.Write, FileShare.Read);
        file.Write(Encoding.ASCII.GetBytes(initial));
    }

    internal static bool Paired(int code, string output)
    {
        if (code != 0) return false;
        if (output.Split('\n', StringSplitOptions.TrimEntries).Contains("Desktop", StringComparer.OrdinalIgnoreCase))
            return true;
        throw new InvalidOperationException("已配对，但远端未提供 Desktop 桌面。请检查远端串流配置。");
    }
}

/// <summary>
/// Evidence belongs to one process only. Never inspect the user's general Moonlight log directory.
/// Starting the GUI, receiving a packet and rendering a frame are different milestones.
/// </summary>
internal sealed class StreamPlayer : IDisposable
{
    private readonly Process process;
    private readonly DirectoryInfo logs;
    private readonly Task drain;
    private readonly object gate = new();
    private readonly PlayerFeedback feedback = new();
    private readonly long started = Stopwatch.GetTimestamp();
    private readonly ConnectTimeline? timeline;
    private readonly PlayerMilestones milestones = new();
    private readonly PlayerStatsLog? stats = PlayerStatsLog.Open();
    private VideoEvidence evidence;

    private StreamPlayer(Process process, DirectoryInfo logs, ConnectTimeline? timeline)
    {
        this.process = process;
        this.logs = logs;
        this.timeline = timeline;
        timeline?.Mark("player");
        drain = Task.WhenAll(Drain(process.StandardOutput), Drain(process.StandardError));
    }

    /// <summary>Starts the player. A timeline, when given, receives the player and connection milestones.</summary>
    internal static StreamPlayer Start(ProcessStartInfo info, CancellationToken token, ConnectTimeline? timeline = null)
    {
        token.ThrowIfCancellationRequested();
        var logs = Directory.CreateTempSubdirectory("desk-player-");
        try
        {
            info.Environment["TMP"] = info.Environment["TEMP"] = logs.FullName;
            // The bundled build writes portable logs in CWD, ignoring TMP. With redirected
            // handles Moonlight logs to the child pipes instead, isolated from all other runs.
            info.RedirectStandardOutput = info.RedirectStandardError = true;
            token.ThrowIfCancellationRequested();
            return new(Process.Start(info) ?? throw new InvalidOperationException("无法启动串流播放器。"), logs, timeline);
        }
        catch
        {
            Clean(logs);
            throw;
        }
    }

    internal bool HasExited => process.HasExited;
    internal int ExitCode => process.ExitCode;
    internal Task WaitForExitAsync(CancellationToken token) => process.WaitForExitAsync(token);
    internal void Kill() => process.Kill();

    private async Task Drain(StreamReader reader)
    {
        // Count each transition once, even when the OS splits a line across reads.
        // Keep at most one bounded line from each of the two redirected pipes.
        var buffer = new char[4096];
        var line = new StringBuilder();
        bool oversized = false;
        try
        {
            int read;
            while ((read = await reader.ReadAsync(buffer.AsMemory()).ConfigureAwait(false)) > 0)
            {
                for (int i = 0; i < read; ++i)
                {
                    if (buffer[i] == '\n')
                    {
                        if (!oversized && line.Length > 0) ReadLine(line.ToString().TrimEnd('\r'));
                        line.Clear();
                        oversized = false;
                    }
                    else if (line.Length < 8192) line.Append(buffer[i]);
                    else oversized = true;
                }
            }
            if (!oversized && line.Length > 0) ReadLine(line.ToString());
        }
        catch (Exception e) when (e is IOException or ObjectDisposedException) { }
    }

    private void ReadLine(string line)
    {
        // The pipes are read as Moonlight writes, so these are the times the player reached each stage.
        stats?.Write(line);
        string? phase;
        lock (gate) phase = milestones.Read(line);
        if (phase is not null && timeline?.Mark(phase) == true && phase == "frame") timeline.Finish("frame");
        lock (gate)
        {
            feedback.Read(line, Stopwatch.GetElapsedTime(started));
            // Moonlight may probe several decoder backends before one succeeds.
            if (!line.Contains("Decoder failed to initialize after successful test", StringComparison.Ordinal) &&
                !line.Contains("Failed to find ANY working H.264 or HEVC decoder!", StringComparison.Ordinal))
                Record(Parse(line));
        }
    }

    internal DownshiftCause Downshift()
    {
        lock (gate)
        {
            if (evidence is VideoEvidence.CaptureFailed or VideoEvidence.NoTraffic) return DownshiftCause.None;
            return feedback.Reason(Stopwatch.GetElapsedTime(started), HasExited ? ExitCode : null);
        }
    }

    private VideoEvidence Record(VideoEvidence signal)
    {
        lock (gate)
        {
            if (Failure(evidence) is null && signal > evidence) evidence = signal;
            return evidence;
        }
    }

    internal static VideoEvidence Parse(string text)
    {
        var evidence = VideoEvidence.Unknown;
        using var lines = new StringReader(text);
        while (lines.ReadLine() is { } line)
        {
            if (line.Contains("Failed to initialize video capture/encoding", StringComparison.OrdinalIgnoreCase))
                return VideoEvidence.CaptureFailed;
            if (line.Contains("No video traffic was ever received from the host!", StringComparison.Ordinal) ||
                line.Contains("Terminating connection due to lack of video traffic", StringComparison.Ordinal))
                return VideoEvidence.NoTraffic;
            if (line.Contains("Terminating connection due to lack of a successful video frame", StringComparison.Ordinal) ||
                line.Contains("Failed to recreate decoder after reset", StringComparison.Ordinal) ||
                line.Contains("Failed to find ANY working H.264 or HEVC decoder!", StringComparison.Ordinal) ||
                line.Contains("Decoder failed to initialize after successful test", StringComparison.Ordinal))
                return VideoEvidence.NoFrames;
            if (evidence == VideoEvidence.Unknown && line.Contains("Received first video packet after ", StringComparison.Ordinal))
                evidence = VideoEvidence.Packet;
            const string prefix = "Rendering frame rate: ";
            int start = line.IndexOf(prefix, StringComparison.Ordinal);
            if (start < 0) continue;
            var rate = line.AsSpan(start + prefix.Length);
            int end = rate.IndexOf(" FPS", StringComparison.Ordinal);
            if (end > 0 && double.TryParse(rate[..end], NumberStyles.AllowDecimalPoint,
                CultureInfo.InvariantCulture, out double fps) && double.IsFinite(fps) && fps > 0)
                evidence = VideoEvidence.Rendering;
        }
        return evidence;
    }

    // Missing, buffered or disabled logs must not interrupt a working session. A specific capture/decoder
    // failure can be surfaced while Moonlight is still showing its modal error dialog.
    internal async Task<VideoEvidence> Observe(Action<VideoEvidence> report, CancellationToken token,
        TimeSpan? sampleInterval = null, Func<bool>? switchProfile = null)
    {
        var exit = WaitForExitAsync(token);
        var latest = VideoEvidence.Unknown;
        int samples = 0;
        while (!exit.IsCompleted)
        {
            if (await Task.WhenAny(exit, Task.Delay(sampleInterval ?? TimeSpan.FromMilliseconds(500), token)) == exit)
                break;
            token.ThrowIfCancellationRequested();
            // The pipes remain live for the whole session. Bound disk polling for older builds.
            var signal = Record(samples++ < 50 ? Inspect() : VideoEvidence.Unknown);
            // Moonlight may only print render statistics when the stream ends. Do not hold the summary for it.
            if (timeline?["packet"] is { } packet && timeline.ElapsedMs - packet >= FrameWait.TotalMilliseconds)
                timeline.Finish("packet");
            if (Failure(signal) is not null)
            {
                timeline?.Finish("failed");
                return signal;
            }
            if (switchProfile?.Invoke() == true)
            {
                timeline?.Finish("downshift");
                return signal;
            }
            if (signal == VideoEvidence.Unknown || signal == latest) continue;
            latest = signal;
            report(signal);
        }
        await exit;
        token.ThrowIfCancellationRequested();
        try { await drain.WaitAsync(TimeSpan.FromSeconds(1), token); }
        catch (TimeoutException) { } // A process that inherited a pipe must not hold the lease.
        if (Downshift() == DownshiftCause.Decoder) Record(VideoEvidence.NoFrames);
        var final = Record(Inspect());
        timeline?.Finish(Failure(final) is not null ? "failed" : "exited");
        return final;
    }

    internal static readonly TimeSpan FrameWait = TimeSpan.FromSeconds(10);

    private VideoEvidence Inspect()
    {
        try
        {
            foreach (FileInfo file in logs.EnumerateFiles("Moonlight-*.log", SearchOption.TopDirectoryOnly))
            {
                if ((file.Attributes & FileAttributes.ReparsePoint) != 0) continue;
                using var stream = file.Open(FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
                long length = stream.Length;
                stream.Position = Math.Max(0, length - 65_536);
                byte[] tail = new byte[(int)(length - stream.Position)];
                int count = stream.ReadAtLeast(tail, tail.Length, throwOnEndOfStream: false);
                var evidence = Parse(Encoding.UTF8.GetString(tail, 0, count));
                if (evidence != VideoEvidence.Unknown) return evidence;
            }
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
        return VideoEvidence.Unknown;
    }

    internal static string? Failure(VideoEvidence signal) => signal switch
    {
        VideoEvidence.CaptureFailed => "远端无法采集或编码画面。请检查显示器和屏幕录制权限。",
        VideoEvidence.NoFrames => "未能解码视频画面。请检查远端串流状态，或降低画质后重试。",
        VideoEvidence.NoTraffic => "未收到远端视频流。请检查远端串流服务及两端网络后重试。",
        _ => null
    };

    internal static string ExitMessage(VideoEvidence signal, int code) => Failure(signal) ?? signal switch
    {
        VideoEvidence.Packet => "播放器已退出。已收到视频包，但未确认渲染画面。请检查解码能力或降低画质后重试。",
        VideoEvidence.Unknown => "播放器已退出，未确认视频画面。请检查远端串流状态。",
        _ when code != 0 => "播放器异常退出，请检查远端串流状态。",
        _ => "远程会话已结束。"
    };

    public void Dispose()
    {
        process.Dispose();
        stats?.Dispose();
        Clean(logs);
    }

    private static void Clean(DirectoryInfo logs)
    {
        try { logs.Delete(recursive: true); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
    }
}

/// <summary>Opt-in only for scripts/interop/fps-soak.ps1: the player logs to our pipes, so no other process can read
/// its statistics. When DESK_SOAK_STATS names an existing absolute directory, copy the whitelisted statistics
/// lines of this player process (numbers and fixed words; no hosts or addresses) to a new file there.</summary>
internal sealed class PlayerStatsLog : IDisposable
{
    private static readonly string[] Keep =
    [
        "Starting video stream", "Video stream is ", "Received first video packet after ", "Stopping video stream",
        "Global video stats", "Video stream: ", "frame rate", "Frames dropped", "Average ", "Host processing latency",
        "Connection status update: ", "Renderer '", "V-sync", "Frame pacing", "Video bitrate: ",
        "Failed to initialize video capture/encoding", "Terminating connection due to"
    ];
    private const long Limit = 4 << 20;
    private readonly StreamWriter writer;
    private long written;
    private bool closed;

    private PlayerStatsLog(StreamWriter writer) => this.writer = writer;

    internal static PlayerStatsLog? Open() => Open(Environment.GetEnvironmentVariable("DESK_SOAK_STATS"));

    internal static PlayerStatsLog? Open(string? folder)
    {
        if (string.IsNullOrEmpty(folder) || !Path.IsPathFullyQualified(folder) || !Directory.Exists(folder)) return null;
        try
        {
            string name = $"player-{DateTime.Now:yyyyMMdd-HHmmss}-{Guid.NewGuid():N}.log";
            return new(new StreamWriter(new FileStream(Path.Combine(folder, name), FileMode.CreateNew, FileAccess.Write,
                FileShare.Read), new UTF8Encoding(false)));
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return null; }
    }

    internal void Write(string line)
    {
        if (!Keep.Any(k => line.Contains(k, StringComparison.Ordinal))) return;
        lock (writer)
        {
            // Prefix the arrival time: Moonlight's own stamps may be absent on redirected output.
            if (closed || written > Limit) return;
            string text = $"{DateTime.Now:HH:mm:ss.fff} - {line}";
            written += text.Length + 2;
            try { writer.WriteLine(text); writer.Flush(); }
            catch (Exception e) when (e is IOException or ObjectDisposedException) { }
        }
    }

    public void Dispose()
    {
        lock (writer)
        {
            closed = true;
            writer.Dispose();
        }
    }
}
