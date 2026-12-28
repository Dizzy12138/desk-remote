using System.Diagnostics;
using System.Text.Json;
using Xunit;

namespace DeskWindows.Tests;

public sealed class ConnectTimingTests
{
    private sealed class FakeClock
    {
        internal long Ticks = 1_000_000;
        internal void Advance(int ms) => Ticks += ms * Stopwatch.Frequency / 1000;
        internal long Now() => Ticks;
    }

    private static JsonElement Parse(string line)
    {
        Assert.StartsWith(ConnectPhases.Prefix, line);
        Assert.DoesNotContain('\n', line);
        return JsonDocument.Parse(line[ConnectPhases.Prefix.Length..]).RootElement.Clone();
    }

    [Fact]
    public void ControllerTimelineKeepsFirstMarksInSchemaOrder()
    {
        var clock = new FakeClock();
        var timeline = new ConnectTimeline("controller", "windows", clock.Now);
        clock.Advance(420);
        Assert.True(timeline.Mark("lease"));
        clock.Advance(80);
        Assert.True(timeline.Mark("player"));
        Assert.True(timeline.MarkAt("direct", 450));
        clock.Advance(500);
        Assert.False(timeline.Mark("lease"));
        Assert.False(timeline.Mark("sunshine")); // a host phase
        Assert.False(timeline.Mark("unknown"));
        timeline.Note("pairing", "skipped");
        timeline.Bind("3F2504E0-4F89-11D3-9A0C-0305E82C3301");
        timeline.Bind("another");
        string? emitted = null;
        timeline.Completed += line => emitted = line;
        var line = timeline.Finish("packet");
        Assert.Equal(line, emitted);
        Assert.Null(timeline.Finish("failed"));
        Assert.False(timeline.Mark("frame"));

        var json = Parse(line!);
        Assert.Equal(1, json.GetProperty("v").GetInt32());
        Assert.Equal("controller", json.GetProperty("role").GetString());
        Assert.Equal("windows", json.GetProperty("os").GetString());
        Assert.Equal("packet", json.GetProperty("outcome").GetString());
        Assert.Equal(1000, json.GetProperty("totalMs").GetInt64());
        Assert.Equal(ConnectPhases.SessionTag("3f2504e0-4f89-11d3-9a0c-0305e82c3301"), json.GetProperty("session").GetString());
        Assert.Equal(8, json.GetProperty("session").GetString()!.Length);
        var phases = json.GetProperty("phases").EnumerateObject().Select(p => (p.Name, p.Value.GetInt64())).ToArray();
        Assert.Equal(new[] { ("lease", 420L), ("direct", 450L), ("player", 500L) }, phases);
        Assert.Equal("skipped", json.GetProperty("notes").GetProperty("pairing").GetString());
        Assert.DoesNotContain("3F2504E0", line, StringComparison.OrdinalIgnoreCase);
    }

    [Theory]
    [InlineData("pairing", "100.64.0.1:47989")]
    [InlineData("pairing", "has space")]
    [InlineData("bad key", "pin")]
    [InlineData("", "pin")]
    public void NotesRejectFreeText(string key, string value)
    {
        var timeline = new ConnectTimeline("host", "windows");
        Assert.Throws<ArgumentException>(() => timeline.Note(key, value));
    }

    [Fact]
    public void SessionTagMatchesTheMacClient()
    {
        Assert.Equal("cfdd1a8f", ConnectPhases.SessionTag("lease-a"));
        Assert.Equal("cfdd1a8f", ConnectPhases.SessionTag(" LEASE-A "));
        Assert.Equal("", ConnectPhases.SessionTag(null));
        Assert.Equal("network", ConnectPhases.Controller[0]);
    }

    [Fact]
    public void RoleIsFixed() =>
        Assert.Throws<ArgumentOutOfRangeException>(() => new ConnectTimeline("relay", "windows"));

    [Fact]
    public void ConcurrentMarksRecordOnce()
    {
        var timeline = new ConnectTimeline("controller", "mac");
        int recorded = 0;
        Parallel.For(0, 64, _ => { if (timeline.Mark("packet")) Interlocked.Increment(ref recorded); });
        Assert.Equal(1, recorded);
        int summaries = 0;
        Parallel.For(0, 16, _ => { if (timeline.Finish("frame") is not null) Interlocked.Increment(ref summaries); });
        Assert.Equal(1, summaries);
    }

    [Fact]
    public void PlayerMilestonesFromMoonlightLog()
    {
        var reader = new PlayerMilestones();
        string?[] phases =
        [
            reader.Read("00:00:01 - SDL Info (0): Test decode successful"),
            reader.Read("00:00:01 - SDL Info (0): Rendering frame rate: 142.00 FPS"),
            reader.Read("00:00:06 - SDL Info (0): Starting RTSP handshake..."),
            reader.Read("00:00:06 - SDL Info (0): Starting video stream..."),
            reader.Read("00:00:06 - SDL Info (0): Starting input stream..."),
            reader.Read("00:00:07 - SDL Info (0): Received first video packet after 200 ms"),
            reader.Read("00:00:08 - SDL Info (0): Rendering frame rate: 0.00 FPS"),
            reader.Read("00:00:09 - SDL Info (0): Rendering frame rate: 59.94 FPS"),
        ];
        // The test decoder's statistics precede the first packet and never count as a rendered frame.
        Assert.Equal(new string?[] { null, null, "rtsp", null, "input", "packet", null, "frame" }, phases);
        Assert.Null(reader.Read("00:01:00 - SDL Info (0): Global video stats"));
        Assert.Null(reader.Read("00:01:00 - SDL Info (0): Rendering frame rate: 59.94 FPS"));
    }

    [Fact]
    public void ControllerTimelineIgnoresTheTestDecodeBeforeThePlayerStreams()
    {
        var timeline = new ConnectTimeline("controller", "windows");
        var reader = new PlayerMilestones();
        foreach (var line in new[] { "Rendering frame rate: 140.00 FPS", "Starting RTSP handshake...",
                     "Received first video packet after 10 ms", "Rendering frame rate: 60.00 FPS" })
            if (reader.Read(line) is { } phase) timeline.Mark(phase);
        Assert.True(timeline.Has("rtsp") && timeline.Has("packet") && timeline.Has("frame"));
        Assert.True(timeline["frame"] >= timeline["packet"]);
    }

    private static string Stamp(DateTime at, string text) => $"[{at:yyyy-MM-dd HH:mm:ss.fff}]: Info: {text}";

    [Fact]
    public void HostTimingPlacesSunshineMilestonesByTheirOwnStamps()
    {
        var origin = new DateTime(2026, 12, 13, 10, 0, 0, 0, DateTimeKind.Local);
        var timing = new HostConnectTiming("lease-a", origin);
        timing.SunshineReady(alreadyRunning: true);
        timing.Read(Stamp(origin.AddMilliseconds(-5000), "Executing [Desktop]")); // a previous session
        timing.Read(Stamp(origin.AddMilliseconds(900), "Encoder reenumeration is required"));
        timing.Read(Stamp(origin.AddMilliseconds(950), "Creating encoder [h264_nvenc]")); // the probe, not the session
        timing.Read(Stamp(origin.AddMilliseconds(3100), "Executing [Desktop]"));
        timing.Read(Stamp(origin.AddMilliseconds(3200), "Encoder reenumeration is required"));
        Assert.False(timing.Complete);
        timing.Read(Stamp(origin.AddMilliseconds(3400), "New streaming session started [active sessions: 1]"));
        timing.Read(Stamp(origin.AddMilliseconds(3450), "CLIENT CONNECTED"));
        timing.Read(Stamp(origin.AddMilliseconds(3600), "Creating encoder [h264_nvenc]"));
        Assert.True(timing.Complete);
        var json = Parse(timing.Timeline.Finish("encoder")!);
        Assert.Equal("host", json.GetProperty("role").GetString());
        var phases = json.GetProperty("phases").EnumerateObject().ToDictionary(p => p.Name, p => p.Value.GetInt64());
        // Stamped by the running clock, unlike the log lines, so a busy machine may add a few milliseconds.
        Assert.True(phases.Remove("sunshine", out var ready));
        Assert.InRange(ready, 0, 899);
        Assert.Equal(new Dictionary<string, long>
        {
            ["event"] = 0, ["reprobe"] = 900, ["launch"] = 3100, ["rtsp"] = 3400,
            ["connected"] = 3450, ["encoder"] = 3600,
        }, phases);
        Assert.Equal("warm", json.GetProperty("notes").GetProperty("sunshine").GetString());
        Assert.Equal(ConnectPhases.SessionTag("lease-a"), json.GetProperty("session").GetString());
    }

    [Fact]
    public void HostTimingMarksAColdSunshineWhenItsEncoderIsFound()
    {
        var origin = new DateTime(2026, 12, 13, 10, 0, 0, DateTimeKind.Local);
        var timing = new HostConnectTiming("lease-b", origin);
        timing.Read(Stamp(origin.AddMilliseconds(2500), "Found H.264 encoder: h264_nvenc [nvenc]"));
        timing.SunshineReady(alreadyRunning: true); // too late to count as warm
        timing.Read("unstamped Creating encoder line");
        Assert.Equal(2500, timing.Timeline["sunshine"]);
        var json = Parse(timing.Timeline.Finish("ended")!);
        Assert.Equal("started", json.GetProperty("notes").GetProperty("sunshine").GetString());
        Assert.False(json.GetProperty("phases").TryGetProperty("encoder", out _));
    }

    [Theory]
    [InlineData("[2026-12-13 10:00:01.250]: Info: x", true)]
    [InlineData("[2026-13-13 10:00:01.250]: Info: x", false)]
    [InlineData("2026-12-13 10:00:01.250: Info: x", false)]
    [InlineData("[short]", false)]
    public void SunshineStamp(string line, bool valid) => Assert.Equal(valid, HostConnectTiming.Stamp(line) is not null);

    [Fact]
    public async Task LogFollowerDeliversCompleteLinesOnceAndRestartsAfterRotation()
    {
        var path = Path.GetTempFileName();
        try
        {
            File.WriteAllText(path, "old line\n");
            var follower = new LogFollower(path, new FileInfo(path).Length);
            var seen = new List<string>();
            await follower.ReadAsync(seen.Add, default);
            Assert.Empty(seen);
            File.AppendAllText(path, "first\r\nsecond par");
            await follower.ReadAsync(seen.Add, default);
            Assert.Equal(new[] { "first" }, seen);
            File.AppendAllText(path, "tial\n");
            await follower.ReadAsync(seen.Add, default);
            Assert.Equal(new[] { "first", "second partial" }, seen);
            File.WriteAllText(path, "new\n"); // rotated: shorter than the offset
            await follower.ReadAsync(seen.Add, default);
            Assert.Equal(new[] { "first", "second partial", "new" }, seen);
            File.Delete(path);
            await follower.ReadAsync(seen.Add, default);
            Assert.Equal(3, seen.Count);
        }
        finally { File.Delete(path); }
    }

    [Fact]
    public void TimingLogKeepsTheNewestSummariesOnly()
    {
        var path = Path.Combine(Path.GetTempPath(), $"desk-timing-{Guid.NewGuid():N}.log");
        try
        {
            Assert.Empty(TimingLog.Tail(path, 3));
            for (int i = 0; i < 6; i++) TimingLog.Append(path, ConnectPhases.Prefix + $"{{\"n\":{i}}}", keep: 4);
            TimingLog.Append(path, "not a summary");
            TimingLog.Append(path, ConnectPhases.Prefix + "{}\ninjected");
            var lines = File.ReadAllLines(path);
            Assert.Equal(4, lines.Length);
            Assert.EndsWith("{\"n\":5}", lines[^1]);
            Assert.Equal(new[] { lines[2], lines[3] }, TimingLog.Tail(path, 2));
        }
        finally { File.Delete(path); }
    }

    [Fact]
    public async Task ReadinessReturnsAsSoonAsTheProbeFinishes()
    {
        var answers = new Queue<string?>(["starting", "starting", null]);
        var waits = new List<TimeSpan>();
        var result = await HostReadiness.AwaitStart("starting", () => Task.FromResult(answers.Dequeue()), default,
            delay: (span, _) => { waits.Add(span); return Task.CompletedTask; });
        Assert.Null(result);
        Assert.Equal(3, waits.Count);
        Assert.All(waits, wait => Assert.Equal(HostReadiness.Interval, wait));
        Assert.True(HostReadiness.Interval <= TimeSpan.FromMilliseconds(250));
    }

    [Theory]
    [InlineData(null)]
    [InlineData("stream")]
    [InlineData("capture")]
    public async Task ReadinessNeverWaitsUnlessStarting(string? issue)
    {
        var result = await HostReadiness.AwaitStart(issue, () => throw new InvalidOperationException(), default);
        Assert.Equal(issue, result);
    }

    [Fact]
    public async Task ReadinessGivesUpAtItsLimitAndReportsAFailedStart()
    {
        int reads = 0;
        var result = await HostReadiness.AwaitStart("starting", () => { reads++; return Task.FromResult<string?>("starting"); },
            default, interval: TimeSpan.FromMilliseconds(5), limit: TimeSpan.FromMilliseconds(60));
        Assert.Equal("starting", result);
        Assert.InRange(reads, 1, 13);
        Assert.Equal("stream", await HostReadiness.AwaitStart("starting", () => Task.FromResult<string?>("stream"), default,
            interval: TimeSpan.Zero));
    }

    private static readonly NetworkPath Direct = new(true, null, 5);

    [Theory]
    [InlineData(true, "skipped")]
    [InlineData(false, "pin")]
    public async Task PrepareMarksDirectAndPairing(bool paired, string note)
    {
        var timeline = new ConnectTimeline("controller", "windows");
        bool pairedNow = paired;
        await StreamLifecycle.Prepare("active", "0123", _ => Task.FromResult(Direct),
            () => Task.FromResult(pairedNow), (_, _) => { pairedNow = true; return Task.CompletedTask; },
            () => Task.CompletedTask, default, () => PlaybackIdentity.Saved, timeline);
        Assert.True(timeline["direct"] <= timeline["paired"]);
        var json = JsonDocument.Parse(timeline.Finish("packet")![ConnectPhases.Prefix.Length..]).RootElement;
        Assert.Equal(note, json.GetProperty("notes").GetProperty("pairing").GetString());
    }

    [Fact]
    public async Task SavedPairListOverlapsTheFirstDirectCheck()
    {
        var probe = new TaskCompletionSource<NetworkPath>(TaskCreationOptions.RunContinuationsAsynchronously);
        var calls = new List<string>();
        var prepare = StreamLifecycle.Prepare("active", "0123",
            discover => { calls.Add(discover ? "discover" : "direct"); return discover ? probe.Task : Task.FromResult(Direct); },
            () => { lock (calls) calls.Add("list"); return Task.FromResult(true); },
            (_, _) => throw new InvalidOperationException("an existing pair must not send the PIN"),
            () => { lock (calls) calls.Add("complete"); return Task.CompletedTask; }, default, () => PlaybackIdentity.Saved);
        // The list ran while the first probe was still outstanding.
        Assert.Equal(new[] { "discover", "list" }, calls);
        probe.SetResult(Direct);
        Assert.Same(Direct, await prepare);
        Assert.Equal("discover list complete direct", string.Join(" ", calls));
    }

    [Fact]
    public async Task RelayedFirstCheckDiscardsTheOverlappingListAndNeverPairs()
    {
        bool paired = false, completed = false;
        var list = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        await Assert.ThrowsAsync<DirectPathException>(() => StreamLifecycle.Prepare("active", "0123",
            _ => Task.FromResult(new NetworkPath(false, "derp", 40)), () => list.Task,
            (_, _) => { paired = true; return Task.CompletedTask; },
            () => { completed = true; return Task.CompletedTask; }, default, () => PlaybackIdentity.Saved));
        list.SetException(new InvalidOperationException("late list failure is observed, not thrown"));
        Assert.False(paired);
        Assert.False(completed);
    }

    [Fact]
    public async Task FreshIdentityNeverListsBeforeTheDirectCheck()
    {
        var calls = new List<string>();
        await StreamLifecycle.Prepare("active", "0123",
            discover => { calls.Add(discover ? "discover" : "direct"); return Task.FromResult(Direct); },
            () => { calls.Add("list"); return Task.FromResult(calls.Contains("pair")); },
            (_, _) => { calls.Add("pair"); return Task.CompletedTask; },
            () => { calls.Add("complete"); return Task.CompletedTask; }, default, () => PlaybackIdentity.Fresh);
        Assert.Equal("discover pair list complete direct", string.Join(" ", calls));
    }

    [Fact]
    public async Task PairingIsConfirmedSoonAfterTheIdentityLands()
    {
        // The pair dialog stays open after success. Confirm with the first list after the keys are written,
        // instead of after a growing back-off.
        var identity = PlaybackIdentity.Fresh;
        var started = Stopwatch.StartNew();
        TimeSpan? listedAt = null;
        await StreamLifecycle.Prepare("active", "0123", _ => Task.FromResult(Direct),
            () => { listedAt ??= started.Elapsed; return Task.FromResult(true); },
            async (_, ct) =>
            {
                await Task.Delay(300, ct);
                identity = PlaybackIdentity.Saved;
                await Task.Delay(System.Threading.Timeout.Infinite, ct);
            },
            () => Task.CompletedTask, new CancellationTokenSource(TimeSpan.FromSeconds(10)).Token, () => identity);
        Assert.NotNull(listedAt);
        Assert.InRange(listedAt!.Value.TotalMilliseconds, 300, 900);
    }

    [Fact]
    public async Task PlayerPipesFeedTheTimelineAndExitFinishesIt()
    {
        bool win = OperatingSystem.IsWindows();
        var info = new ProcessStartInfo(win ? Path.Combine(Environment.SystemDirectory, "cmd.exe") : "/bin/sh")
        {
            UseShellExecute = false, CreateNoWindow = true
        };
        if (win) info.ArgumentList.Add("/d");
        info.ArgumentList.Add(win ? "/c" : "-c");
        info.ArgumentList.Add(win
            ? "echo Starting RTSP handshake... & echo Starting input stream... & echo Received first video packet after 5 ms"
            : "echo Starting RTSP handshake...; echo Starting input stream...; echo Received first video packet after 5 ms >&2");
        var timeline = new ConnectTimeline("controller", "windows");
        string? summary = null;
        timeline.Completed += line => summary = line;
        using var child = StreamPlayer.Start(info, default, timeline);
        await child.WaitForExitAsync(default).WaitAsync(TimeSpan.FromSeconds(8));
        await child.Observe(_ => { }, default).WaitAsync(TimeSpan.FromSeconds(8));
        Assert.NotNull(summary);
        var json = Parse(summary!);
        Assert.Equal("exited", json.GetProperty("outcome").GetString());
        var phases = json.GetProperty("phases");
        foreach (var phase in new[] { "player", "rtsp", "input", "packet" }) Assert.True(phases.TryGetProperty(phase, out _), phase);
        Assert.False(phases.TryGetProperty("frame", out _));
    }
}
