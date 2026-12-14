using System.Diagnostics;
using System.Text.Json;
using Xunit;

namespace DeskWindows.Tests;

public sealed class StreamAdaptationTests
{
    private static readonly StreamProfile[] Levels =
    [
        new("2160p60", 3840, 2160, 60, "hevc", 50000),
        new("1440p60", 2560, 1440, 60, "hevc", 25000),
        new("1080p60", 1920, 1080, 60, "hevc", 12000),
        new("1080p30", 1920, 1080, 30, "hevc", 6000)
    ];
    private static readonly StreamNegotiation Stream = new("auto", "hevc", Levels[0],
        new("disabled", 0, 0, 0, "hevc", 0), true, new(Levels));
    private static PlaybackLease Valid => new(true, DateTimeOffset.UtcNow.AddMinutes(1).ToUnixTimeMilliseconds(), Stream);
    private static NetworkPath Direct => new(true, null, 8);
    private const string Packet = "00:00:02 - SDL Info (0): Received first video packet after 203 ms";
    private const string Poor = "00:00:09 - SDL Info (0): Connection status update: 1";
    private const string Good = "00:00:19 - SDL Info (0): Connection status update: 0";
    private const string Failed = "00:00:05 - SDL Error (0): Failed to recreate decoder after reset";
    private static TimeSpan S(int seconds) => TimeSpan.FromSeconds(seconds);

    [Fact]
    public void LossRequiresPacketsAndTenSecondsOfUninterruptedPoorStatus()
    {
        var feed = new PlayerFeedback();
        feed.Read(Packet, S(2));
        feed.Read(Poor, S(9));
        feed.Read(Poor, S(11));
        Assert.Equal(DownshiftCause.None, feed.Reason(S(18), null));
        Assert.Equal(DownshiftCause.NetworkLoss, feed.Reason(S(19), null));
        feed.Read(Good, S(19));
        Assert.Equal(DownshiftCause.None, feed.Reason(S(45), null));
        feed.Read(Poor, S(46));
        Assert.Equal(DownshiftCause.None, feed.Reason(S(55), null));
        Assert.Equal(DownshiftCause.None, feed.Reason(S(56), 0)); // user quit
        Assert.Equal(DownshiftCause.None, new PlayerFeedback().Reason(S(75), null));
    }

    [Theory]
    [InlineData("")]
    [InlineData(Poor)]
    [InlineData(Packet)]
    [InlineData("Global video stats: Rendering frame rate: 3.00 FPS")]
    [InlineData("Resetting decoder due to consistent failure")]
    [InlineData("Test decode failed (testRenderFrame)")]
    public void InconclusiveEvidenceNeverTriggersAnAutomaticRestart(string line)
    {
        var feed = new PlayerFeedback();
        feed.Read(line, S(1));
        Assert.Equal(DownshiftCause.None, feed.Reason(S(600), null));
        Assert.Equal(DownshiftCause.None, feed.Reason(S(600), 1));
    }

    [Theory]
    [InlineData("Failed to initialize video capture/encoding (503)")]
    [InlineData("No video traffic was ever received from the host!")]
    [InlineData("Terminating connection due to lack of video traffic")]
    [InlineData("Terminating connection due to lack of a successful video frame")]
    public void NonDecoderFailuresStopWithoutRetry(string error)
    {
        var feed = new PlayerFeedback();
        foreach (string line in new[] { Packet, Poor, error, Failed }) feed.Read(line, S(1));
        Assert.Equal(DownshiftCause.None, feed.Reason(S(30), null));
        Assert.Equal(DownshiftCause.None, feed.Reason(S(30), 1));
    }

    [Theory]
    [InlineData("Decoder failed to initialize after successful test")]
    [InlineData("Failed to find ANY working H.264 or HEVC decoder!")]
    public void DecoderProbesMayRecoverOrFail(string message)
    {
        var feed = new PlayerFeedback();
        feed.Read(message, S(1));
        Assert.Equal(DownshiftCause.None, feed.Reason(S(2), null));
        Assert.Equal(DownshiftCause.None, feed.Reason(S(2), 0));
        Assert.Equal(DownshiftCause.Decoder, feed.Reason(S(2), 1));
        feed.Read(Packet, S(3));
        Assert.Equal(DownshiftCause.None, feed.Reason(S(4), 1));
        feed.Read(Failed, S(5));
        Assert.Equal(DownshiftCause.Decoder, feed.Reason(S(5), null));
    }

    [Fact]
    public void AcceptsOnlyDescendingAdjacentServerProfilesInAutomaticMode()
    {
        const DownshiftCause poor = DownshiftCause.NetworkLoss;
        var top = Levels[0];
        var next = Levels[1];
        var stream = JsonSerializer.Deserialize<StreamNegotiation>(JsonSerializer.Serialize(Stream,
            JsonSerializerOptions.Web), JsonSerializerOptions.Web)!;
        Assert.Equal(next, new StreamAdaptation("auto", stream).Next(top, poor));
        Assert.Null(new StreamAdaptation("auto", stream).Next(Levels[^1], poor));
        Assert.Null(new StreamAdaptation("auto", stream).Next(top, DownshiftCause.None));
        Assert.Null(new StreamAdaptation("2160p60", stream).Next(top, poor));
        Assert.Null(new StreamAdaptation("2160p60", stream).Next(top, DownshiftCause.Decoder));
        Assert.Null(new StreamAdaptation("auto", stream with { Ladder = null }).Next(top, poor));
        Assert.Null(new StreamAdaptation("auto", stream with { DirectOnly = false }).Next(top, poor));
        foreach (var invalid in new[] { top, next with { Height = 2400 }, next with { Fps = 0 }, next with { BitrateKbps = 51000 } })
            Assert.Null(new StreamAdaptation("auto", stream with { Ladder = new([top, invalid]) }).Next(top, poor));
    }

    [Fact]
    public async Task ExactlyTwoHandoffsWithBothAuthorizationAndPathChecksAroundEachStop()
    {
        var tuning = new StreamAdaptation("auto", Stream);
        var order = new List<string>();
        Task<StreamProfile?> Change(StreamProfile profile, DownshiftCause cause) =>
            tuning.Switch(profile, cause,
                () => { order.Add("lease"); return Task.FromResult(Valid); },
                () => { order.Add("path"); return Task.FromResult(Direct); },
                () => true, () => { order.Add("stop"); return Task.CompletedTask; },
                (next, _) => { order.Add("start"); return next; }, default);
        Assert.Equal(Levels[1], await Change(Levels[0], DownshiftCause.NetworkLoss));
        Assert.Equal(Levels[2], await Change(Levels[1], DownshiftCause.Decoder));
        Assert.Null(await Change(Levels[2], DownshiftCause.Decoder));
        Assert.Equal("lease path stop lease path start lease path stop lease path start", string.Join(" ", order));
    }

    [Theory]
    [InlineData("lease", "100.64.1.3", "active", "direct", true, false, true)]
    [InlineData("other", "100.64.1.3", "active", "direct", true, false, false)]
    [InlineData("lease", "100.64.1.4", "active", "direct", true, false, false)]
    [InlineData("lease", "100.64.1.3", "pending", "direct", true, false, false)]
    [InlineData("lease", "100.64.1.3", "active", "relay", true, false, false)]
    [InlineData("lease", "100.64.1.3", "active", "direct", true, true, false)]
    [InlineData("lease", "100.64.1.3", "active", "direct", null, false, false)]
    public void RestartCannotMoveToAnotherHostOrBroadenAccess(string lease, string address, string state, string path,
        bool? directOnly, bool relay, bool allowed) =>
        Assert.Equal(allowed, PlaybackLease.MatchesSession("lease", "100.64.1.3", lease, state, address, path, directOnly, relay));

    [Theory]
    [InlineData("relay", false)]
    [InlineData("relay", true)]
    [InlineData("denied", false)]
    [InlineData("denied", true)]
    [InlineData("expired", true)]
    [InlineData("unknown", true)]
    [InlineData("cancel", true)]
    [InlineData("capability", true)]
    [InlineData("recovered", false)]
    public async Task WithdrawalOrCancellationCannotLeaveOrphanedReplacement(string reason, bool afterStop)
    {
        var tuning = new StreamAdaptation("auto", Stream);
        using var stop = new CancellationTokenSource();
        bool stopped = false, launched = false;
        Task<StreamProfile?> Switch() => tuning.Switch(Levels[0], DownshiftCause.NetworkLoss,
            () => Task.FromResult(stopped != afterStop ? Valid : reason switch
            {
                "denied" => Valid with { Matches = false },
                "expired" => Valid with { Expires = 0 },
                "capability" => Valid with { Stream = Stream with { Ladder = null } },
                _ => Valid
            }),
            () => Task.FromResult(stopped != afterStop ? Direct : reason switch
            {
                "relay" => new NetworkPath(false, "test", 50),
                "unknown" => NetworkPath.Unknown,
                _ => Direct
            }),
            () => reason != "recovered",
            () => { stopped = true; if (reason == "cancel") stop.Cancel(); return Task.CompletedTask; },
            (next, _) => { launched = true; return next; }, stop.Token);
        if (reason == "recovered") Assert.Null(await Switch());
        else if (reason == "cancel") await Assert.ThrowsAnyAsync<OperationCanceledException>(Switch);
        else if (reason is "relay" or "unknown") await Assert.ThrowsAsync<DirectPathException>(Switch);
        else await Assert.ThrowsAsync<InvalidOperationException>(Switch);
        Assert.Equal(afterStop, stopped);
        Assert.False(launched);
    }

    [Fact]
    public async Task RealStderrStopsForTerminalDecoderFailureOnly()
    {
        bool windows = OperatingSystem.IsWindows();
        var info = new ProcessStartInfo(windows ? Path.Combine(Environment.SystemDirectory, "cmd.exe") : "/bin/sh")
        {
            UseShellExecute = false, CreateNoWindow = true
        };
        if (windows) info.ArgumentList.Add("/d");
        info.ArgumentList.Add(windows ? "/c" : "-c");
        info.ArgumentList.Add(windows
            ? "echo Decoder failed to initialize after successful test 1>&2 & echo Failed to recreate decoder after reset 1>&2"
            : "echo Decoder failed to initialize after successful test >&2; echo Failed to recreate decoder after reset >&2");
        using var stop = new CancellationTokenSource(S(5));
        using var child = StreamPlayer.Start(info, stop.Token);
        Assert.Equal(VideoEvidence.NoFrames, await child.Observe(_ => { }, stop.Token));
        Assert.Equal(DownshiftCause.Decoder, child.Downshift());
    }
}
