using System.Diagnostics;
using System.Globalization;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace DeskWindows;

/// <summary>
/// Phase names shared with the Mac controller (DeskCore/ConnectTiming.swift) and scripts/interop/connect-timing.py.
/// Controller phases are measured from the connect click, host phases from the session-start event.
/// </summary>
internal static class ConnectPhases
{
    internal const string Prefix = "DESK-TIMING ";

    // network: this device's managed network is ready (before the lease request).
    // lease: authorization granted (active lease, after consent if any). direct: first direct-path check passed.
    // paired: pairing confirmed or skipped (see note "pairing"). player: player process launched. rtsp: the player
    // started its RTSP handshake. packet: first video packet. frame: the player reported rendered frames while the
    // stream was live. input: the player started its input stream (the last connection stage).
    internal static readonly string[] Controller = ["network", "lease", "direct", "paired", "player", "rtsp", "packet", "frame", "input"];

    // event: session-start event received (always 0). sunshine: Sunshine had a working encoder and was running.
    // pin: the pairing PIN was accepted. reprobe: Sunshine re-probed encoders for /launch. launch: Sunshine handled
    // /launch. rtsp: RTSP session created. connected: control stream connected. encoder: video encoder created for
    // the session (Sunshine does not log the first encoded frame at its default level).
    internal static readonly string[] Host = ["event", "sunshine", "pin", "reprobe", "launch", "rtsp", "connected", "encoder"];

    /// <summary>Correlates both sides without writing the lease id: first 8 hex digits of its SHA-256.</summary>
    internal static string SessionTag(string? lease) => string.IsNullOrEmpty(lease) ? "" :
        Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(lease.Trim().ToLowerInvariant())))[..8].ToLowerInvariant();
}

/// <summary>
/// Monotonic milestones of one connection. Each phase keeps its first time only. Thread-safe; the summary is
/// produced once, so a late player line or a second failure path cannot log the same connection twice.
/// </summary>
internal sealed class ConnectTimeline
{
    private readonly object gate = new();
    private readonly Func<long> clock;
    private readonly long origin;
    private readonly string role, os;
    private readonly string[] order;
    private readonly Dictionary<string, long> marks = new(StringComparer.Ordinal);
    private readonly SortedDictionary<string, string> notes = new(StringComparer.Ordinal);
    private string session = "";
    private bool finished;

    internal ConnectTimeline(string role, string os, Func<long>? clock = null)
    {
        if (role is not ("controller" or "host")) throw new ArgumentOutOfRangeException(nameof(role));
        this.role = role;
        this.os = os;
        order = role == "host" ? ConnectPhases.Host : ConnectPhases.Controller;
        this.clock = clock ?? Stopwatch.GetTimestamp;
        origin = this.clock();
    }

    /// <summary>Raised once with the summary line, outside the lock.</summary>
    internal event Action<string>? Completed;

    internal string Session { get { lock (gate) return session; } }

    internal long ElapsedMs => Ms(clock() - origin);

    private static long Ms(long ticks) => Math.Max(0, (long)Math.Round(ticks * 1000.0 / Stopwatch.Frequency));

    internal void Bind(string? lease)
    {
        lock (gate) if (session.Length == 0) session = ConnectPhases.SessionTag(lease);
    }

    /// <summary>Records <paramref name="phase"/> now. Returns false for an unknown or already recorded phase.</summary>
    internal bool Mark(string phase) => MarkAt(phase, ElapsedMs);

    internal bool MarkAt(string phase, long elapsedMs)
    {
        lock (gate)
        {
            if (finished || Array.IndexOf(order, phase) < 0 || marks.ContainsKey(phase)) return false;
            marks[phase] = Math.Max(0, elapsedMs);
            return true;
        }
    }

    internal long? this[string phase] { get { lock (gate) return marks.TryGetValue(phase, out var at) ? at : null; } }

    internal bool Has(string phase) => this[phase] is not null;

    internal void Note(string key, string value)
    {
        // Notes are fixed vocabulary (warm, pin, skipped…). Never accept free text that could carry an address.
        if (key.Length is 0 or > 24 || value.Length is 0 or > 32 ||
            !key.All(c => char.IsAsciiLetterOrDigit(c)) || !value.All(c => char.IsAsciiLetterOrDigit(c) || c is '-' or '.'))
            throw new ArgumentException("Timing notes use a short fixed vocabulary.");
        lock (gate) if (!finished) notes[key] = value;
    }

    internal bool Finished { get { lock (gate) return finished; } }

    /// <summary>Freezes the timeline and returns its summary; null when it was already finished.</summary>
    internal string? Finish(string outcome)
    {
        string line;
        lock (gate)
        {
            if (finished) return null;
            finished = true;
            line = ConnectPhases.Prefix + Json(outcome);
        }
        Completed?.Invoke(line);
        return line;
    }

    private string Json(string outcome)
    {
        using var buffer = new MemoryStream();
        using (var json = new Utf8JsonWriter(buffer))
        {
            json.WriteStartObject();
            json.WriteNumber("v", 1);
            json.WriteString("role", role);
            json.WriteString("os", os);
            json.WriteString("session", session);
            json.WriteString("outcome", outcome);
            json.WriteNumber("totalMs", ElapsedMs);
            json.WriteStartObject("phases");
            foreach (var phase in order)
                if (marks.TryGetValue(phase, out var at)) json.WriteNumber(phase, at);
            json.WriteEndObject();
            if (notes.Count > 0)
            {
                json.WriteStartObject("notes");
                foreach (var (key, value) in notes) json.WriteString(key, value);
                json.WriteEndObject();
            }
            json.WriteEndObject();
        }
        return Encoding.UTF8.GetString(buffer.ToArray());
    }
}

/// <summary>Moonlight 6.2 (moonlight-common-c) connection milestones in its log lines.</summary>
internal sealed class PlayerMilestones
{
    private bool global, packet;

    /// <summary>Returns the controller phase a log line proves, or null.</summary>
    internal string? Read(string line)
    {
        if (line.Contains("Global video stats", StringComparison.Ordinal)) { global = true; return null; }
        if (line.Contains("Starting video stream...", StringComparison.Ordinal)) global = false;
        if (line.Contains("Starting RTSP handshake", StringComparison.Ordinal)) return "rtsp";
        if (line.Contains("Starting input stream", StringComparison.Ordinal)) return "input";
        if (line.Contains("Received first video packet after ", StringComparison.Ordinal)) { packet = true; return "packet"; }
        // The test decoder before the stream and the end-of-stream summary also print this line. Only a live
        // statistic after the first packet is evidence of a rendered frame.
        const string prefix = "Rendering frame rate: ";
        int start = line.IndexOf(prefix, StringComparison.Ordinal);
        if (global || !packet || start < 0) return null;
        var rate = line.AsSpan(start + prefix.Length);
        int end = rate.IndexOf(" FPS", StringComparison.Ordinal);
        return end > 0 && double.TryParse(rate[..end], NumberStyles.AllowDecimalPoint, CultureInfo.InvariantCulture,
            out double fps) && double.IsFinite(fps) && fps > 0 ? "frame" : null;
    }
}

/// <summary>
/// Host-side timing for one lease. Sunshine writes a local wall-clock stamp on every line, so its milestones are
/// placed on the same timeline as the session-start event without depending on when the file was read.
/// </summary>
internal sealed class HostConnectTiming
{
    private readonly DateTime originLocal;
    private bool rtsp;

    internal HostConnectTiming(string lease, DateTime originLocal, Func<long>? clock = null)
    {
        Lease = lease;
        this.originLocal = originLocal;
        Timeline = new ConnectTimeline("host", "windows", clock);
        Timeline.Bind(lease);
        Timeline.MarkAt("event", 0);
    }

    internal string Lease { get; }
    internal ConnectTimeline Timeline { get; }

    /// <summary>True once the encoder was created for the session: the last host milestone Sunshine logs.</summary>
    internal bool Complete => Timeline.Has("encoder");

    internal void SunshineReady(bool alreadyRunning)
    {
        if (Timeline.Mark("sunshine")) Timeline.Note("sunshine", alreadyRunning ? "warm" : "started");
    }

    internal void Read(string line)
    {
        string? phase = null;
        if (line.Contains("Found H.264 encoder:", StringComparison.Ordinal)) phase = "sunshine";
        else if (line.Contains("Encoder reenumeration is required", StringComparison.Ordinal)) phase = "reprobe";
        else if (line.Contains("Executing [Desktop]", StringComparison.Ordinal)) phase = "launch";
        else if (line.Contains("New streaming session started", StringComparison.Ordinal)) { phase = "rtsp"; rtsp = true; }
        else if (line.Contains("CLIENT CONNECTED", StringComparison.Ordinal)) phase = "connected";
        // The encoder probe also creates encoders. Count only one created for the RTSP session.
        else if (rtsp && line.Contains("Creating encoder ", StringComparison.Ordinal)) phase = "encoder";
        if (phase is null) return;
        long at = Stamp(line) is { } stamp ? (long)Math.Round((stamp - originLocal).TotalMilliseconds) : Timeline.ElapsedMs;
        if (at < -2000) return; // a line from before this session
        if (phase == "sunshine")
        {
            if (Timeline.MarkAt("sunshine", at)) Timeline.Note("sunshine", "started");
            return;
        }
        if (phase == "reprobe" && Timeline.Has("launch")) return;
        Timeline.MarkAt(phase, at);
    }

    /// <summary>Sunshine's "[yyyy-MM-dd HH:mm:ss.fff]: " local-time prefix.</summary>
    internal static DateTime? Stamp(string line) =>
        line.Length >= 25 && line[0] == '[' && line[24] == ']' &&
        DateTime.TryParseExact(line.AsSpan(1, 23), "yyyy-MM-dd HH:mm:ss.fff", CultureInfo.InvariantCulture,
            DateTimeStyles.AssumeLocal, out var stamp) ? stamp : null;
}

/// <summary>
/// Follows a log another process appends to and may rotate. Only complete lines are delivered, each once; a file
/// that became shorter was replaced, so reading restarts at its beginning.
/// </summary>
internal sealed class LogFollower(string path, long offset)
{
    private long offset = Math.Max(0, offset);

    internal long Offset => offset;

    internal async Task ReadAsync(Action<string> line, CancellationToken token)
    {
        if (!File.Exists(path)) return;
        await using var file = new FileStream(path, FileMode.Open, FileAccess.Read,
            FileShare.ReadWrite | FileShare.Delete, bufferSize: 4096, useAsync: true);
        long end = file.Length;
        if (end < offset) offset = 0;
        // Bound one read. Anything older than the last 256 KiB is not a fresh milestone.
        if (end - offset > 262_144) offset = end - 262_144;
        if (end == offset) return;
        file.Position = offset;
        var bytes = new byte[checked((int)(end - offset))];
        int length = await file.ReadAtLeastAsync(bytes, bytes.Length, false, token);
        if (length == 0) return;
        int last = Array.LastIndexOf(bytes, (byte)'\n', length - 1);
        if (last < 0) return;
        foreach (var text in Encoding.UTF8.GetString(bytes, 0, last).Split('\n'))
            line(text.TrimEnd('\r'));
        offset += last + 1;
    }
}

/// <summary>A bounded, append-only file of summary lines for "复制诊断" and the measurement scripts.</summary>
internal static class TimingLog
{
    internal const int Keep = 40;

    private static readonly object Gate = new();

    internal static void Append(string path, string line, int keep = Keep)
    {
        if (!line.StartsWith(ConnectPhases.Prefix, StringComparison.Ordinal) || line.Contains('\n')) return;
        lock (Gate) Write(path, line, keep);
    }

    private static void Write(string path, string line, int keep)
    {
        var lines = File.Exists(path) ? File.ReadAllLines(path).Where(l => l.StartsWith(ConnectPhases.Prefix, StringComparison.Ordinal)).ToList() : [];
        lines.Add(line);
        string temporary = path + ".new";
        File.WriteAllLines(temporary, lines.Skip(Math.Max(0, lines.Count - keep)));
        File.Move(temporary, path, overwrite: true);
    }

    internal static string[] Tail(string path, int count)
    {
        try
        {
            if (!File.Exists(path)) return [];
            var lines = File.ReadAllLines(path).Where(l => l.StartsWith(ConnectPhases.Prefix, StringComparison.Ordinal)).ToArray();
            return lines[Math.Max(0, lines.Length - count)..];
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return []; }
    }
}
