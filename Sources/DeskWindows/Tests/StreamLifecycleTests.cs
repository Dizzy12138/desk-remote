using System.Diagnostics;
using Xunit;

namespace DeskWindows.Tests;

public sealed class StreamLifecycleTests
{
    [Theory]
    [InlineData(null, 1, 1920, 1080, true)]
    [InlineData(null, 0, 0, 0, false)]
    [InlineData(null, 2, 1920, 1080, false)]
    [InlineData(null, 1, 3840, 2160, false)]
    [InlineData("1", 1, 1920, 1080, false)]
    [InlineData(0, 1, 1920, 1080, false)]
    [InlineData(1, 0, 0, 0, true)]
    public void CodecProbeScope(object? policy, int count, int width, int height, bool fast)
    {
        var options = StreamLifecycle.EncoderOptions(policy, count, width, height);
        if (fast) Assert.Equal(new[] { "hevc_mode = 1", "av1_mode = 1" }, options);
        else Assert.Empty(options);
    }

    [Theory]
    [InlineData(null, 1920, 1080, 60, false)]
    [InlineData("1", 1920, 1080, 60, false)]
    [InlineData(1, 1920, 1080, 60, true)]
    [InlineData(1, 1920, 1080, 30, false)]
    [InlineData(1, 3840, 2160, 60, false)]
    public void AlternateRendererOnlyAffectsRequestedPlayer(object? policy, int w, int h, int fps, bool alternate)
    {
        var player = new ProcessStartInfo();
        player.Environment["D3D11VA_ENABLED"] = "1";
        player.Environment["DXVA2_ENABLED"] = "0";
        var profile = new StreamProfile("test", w, h, fps, "hevc", 12000);
        Assert.Same(player, StreamLifecycle.ConfigureRenderer(player, profile, policy));
        Assert.Equal(alternate ? "0" : "1", player.Environment["D3D11VA_ENABLED"]);
        Assert.Equal(alternate ? "1" : "0", player.Environment["DXVA2_ENABLED"]);
    }

    [Fact]
    public void FullScreenIsExplicitAndScopedToFullHd60()
    {
        var p = new StreamProfile("1080p60", 1920, 1080, 60, "hevc", 12000);
        Assert.Equal("windowed", StreamLifecycle.DisplayMode(p, null));
        Assert.Equal("windowed", StreamLifecycle.DisplayMode(p, "1"));
        Assert.Equal("fullscreen", StreamLifecycle.DisplayMode(p, 1));
        Assert.Equal("windowed", StreamLifecycle.DisplayMode(p with { Fps = 30 }, 1));
        Assert.Equal("windowed", StreamLifecycle.DisplayMode(p with { Width = 3840, Height = 2160 }, 1));
    }

    [Fact]
    public void PresentationDefaultsToLowLatencyOnlyForFullHd60()
    {
        var profile = new StreamProfile("1080p60", 1920, 1080, 60, "hevc", 12000);
        Assert.Equal(new[] { "--vsync", "--frame-pacing" }, StreamLifecycle.PresentationOptions(profile, 1));
        Assert.Equal(new[] { "--no-vsync", "--no-frame-pacing" }, StreamLifecycle.PresentationOptions(profile, 0));
        Assert.Equal(new[] { "--no-vsync", "--no-frame-pacing" }, StreamLifecycle.PresentationOptions(profile, null));
        Assert.Equal(new[] { "--vsync", "--no-frame-pacing" }, StreamLifecycle.PresentationOptions(profile, 2));
        Assert.Empty(StreamLifecycle.PresentationOptions(profile, 3));
        Assert.Empty(StreamLifecycle.PresentationOptions(profile, "1"));
        Assert.Empty(StreamLifecycle.PresentationOptions(profile with { Fps = 30 }, 1));
        Assert.Empty(StreamLifecycle.PresentationOptions(profile with { Width = 3840, Height = 2160 }, 1));
    }

    [Theory]
    [InlineData(null, "disabled")]
    [InlineData(0, "disabled")]
    [InlineData("1", "disabled")]
    [InlineData(2, "disabled")]
    [InlineData(1, "enabled")]
    public void OnlyExplicitMachinePolicyEnablesGamepadProbe(object? value, string expected) =>
        Assert.Equal($"controller = {expected}", StreamLifecycle.GamepadOption(value));

    [Theory]
    [InlineData(409, "DEVICE_UNAVAILABLE", "starting", true)]
    [InlineData(409, "DEVICE_UNAVAILABLE", "stream", true)]
    [InlineData(409, "DEVICE_UNAVAILABLE", "capture-permission", false)]
    [InlineData(409, "DEVICE_UNAVAILABLE", "offline", false)]
    [InlineData(409, "SESSION_BUSY", "stream", false)]
    [InlineData(403, "DEVICE_UNAVAILABLE", "stream", false)]
    public void OnlyRestartingHostsAllowResubmission(int status, string code, string reason, bool retry)
    {
        Assert.Equal(retry, new DeskApiException("test", status, code, reason).StreamRestarting);
    }

    [Fact]
    public void OnlyInitialPeerMapMissIsRetried()
    {
        Assert.True(NetworkPath.AwaitingPeer(true, 0, 1, "", "no matching peer\r\n"));
        Assert.True(NetworkPath.AwaitingPeer(true, 5, 1, "no matching peer", ""));
        Assert.False(NetworkPath.AwaitingPeer(true, 6, 1, "", "no matching peer"));
        Assert.False(NetworkPath.AwaitingPeer(false, 0, 1, "", "no matching peer"));
        Assert.False(NetworkPath.AwaitingPeer(true, 0, 1, "DERP", "no matching peer"));
        Assert.False(NetworkPath.AwaitingPeer(true, 0, 0, "", "no matching peer"));
    }

    private static readonly NetworkPath Direct = new(true, null, 5);
    private static readonly TimeSpan Timeout = TimeSpan.FromSeconds(8);

    [Theory]
    [InlineData(2, 2, 3)]
    [InlineData(4, 4, 5)]
    [InlineData(14, 15, 10)]
    [InlineData(15, 15, 10)]
    [InlineData(38, 40, 17)]
    public async Task ColdEncoderRecovery(int ready, int expectedTime, int posts)
    {
        int elapsed = 0, submitted = 0, grants = 0;
        var result = await StreamLifecycle.Acquire(_ => Task.CompletedTask, () =>
        {
            submitted++;
            if (elapsed < ready) throw new DeskApiException("starting", 409, "DEVICE_UNAVAILABLE", "starting");
            return Task.FromResult("active");
        }, _ => grants++, CancellationToken.None, delay: (interval, _) =>
        {
            elapsed += (int)interval.TotalSeconds;
            return Task.CompletedTask;
        });
        Assert.Equal("active", result);
        Assert.Equal(expectedTime, elapsed);
        Assert.Equal(posts, submitted);
        Assert.Equal(1, grants);
    }

    [Fact]
    public async Task RecoveryStopsAfterOneMinute()
    {
        int elapsed = 0, attempts = 0;
        await Assert.ThrowsAsync<DeskApiException>(() => StreamLifecycle.Acquire<int>(_ => Task.CompletedTask, () =>
        {
            attempts++;
            throw new DeskApiException("starting", 409, "DEVICE_UNAVAILABLE", "starting");
        }, _ => Assert.Fail("Unexpected grant"), CancellationToken.None, delay: (interval, _) =>
        {
            elapsed += (int)interval.TotalSeconds;
            return Task.CompletedTask;
        }));
        Assert.Equal(60, elapsed);
        Assert.Equal(21, attempts);
    }

    [Fact]
    public async Task CancelRecoveryPreventsAnotherPost()
    {
        using var stop = new CancellationTokenSource();
        int submitted = 0;
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => StreamLifecycle.Acquire<int>(
            _ => Task.CompletedTask, () =>
            {
                submitted++;
                throw new DeskApiException("starting", 409, "DEVICE_UNAVAILABLE", "starting");
            }, _ => Assert.Fail("Unexpected grant"), stop.Token, _ => stop.Cancel()));
        Assert.Equal(1, submitted);
    }

    [Fact]
    public async Task CancelWhileJoiningNeverSubmitsSession()
    {
        using var stop = new CancellationTokenSource();
        int submits = 0;
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => StreamLifecycle.Acquire(
            token => { stop.Cancel(); return Task.CompletedTask; },
            () => Task.FromResult(++submits), _ => Assert.Fail("Unexpected grant"), stop.Token));
        Assert.Equal(0, submits);
    }

    [Fact]
    public async Task CancelDuringRequestKeepsLateGrantForReleaseAndNeverPlays()
    {
        using var stop = new CancellationTokenSource();
        var grant = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
        string? held = null;
        var acquiring = StreamLifecycle.Acquire(_ => Task.CompletedTask, () => grant.Task,
            value => held = value, stop.Token);
        stop.Cancel();
        grant.SetResult("late");
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => acquiring.WaitAsync(Timeout));
        Assert.Equal("late", held);
    }

    [Theory]
    [InlineData("pending", "1234")]
    [InlineData("ended", null)]
    [InlineData("active", "123")]
    [InlineData("active", "１２３４")]
    public async Task InvalidLeaseNeverProbesOrPairs(string state, string? pin)
    {
        await Assert.ThrowsAsync<InvalidDataException>(() => StreamLifecycle.Prepare(state, pin,
            _ => throw new InvalidOperationException(), () => throw new InvalidOperationException(),
            (_, _) => throw new InvalidOperationException(), () => throw new InvalidOperationException(), default));
    }

    [Theory]
    [InlineData(true, true, "discover list complete direct")]
    [InlineData(false, true, "discover list pair list complete direct")]
    [InlineData(false, false, "discover list pair list complete direct")]
    public async Task PairingBeforeFinalDirectCheck(bool paired, bool accepted, string expected)
    {
        var calls = new List<string>();
        var path = await StreamLifecycle.Prepare("active", "0123",
            discover => { calls.Add(discover ? "discover" : "direct"); return Task.FromResult(Direct); },
            () => { calls.Add("list"); return Task.FromResult(paired || calls.Contains("pair")); },
            (pin, _) => { Assert.Equal("0123", pin); calls.Add("pair"); return Task.FromResult(accepted); },
            () => { calls.Add("complete"); return Task.CompletedTask; }, default);
        Assert.Same(Direct, path);
        Assert.Equal(expected, string.Join(" ", calls));
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task RefusesRelayBeforeAndAfterPairing(bool initial)
    {
        bool completed = false;
        bool paired = false;
        await Assert.ThrowsAsync<DirectPathException>(() => StreamLifecycle.Prepare("active", "0001",
            discover => Task.FromResult(discover == initial ? new NetworkPath(false, "derp", 1) : Direct),
            () => Task.FromResult(paired), (_, _) => Task.FromResult(paired = true),
            () => { completed = true; return Task.CompletedTask; }, default));
        Assert.Equal(!initial, completed);
    }

    [Fact]
    public async Task CancellationDuringPairingCannotCompleteOrStartPlayer()
    {
        using var stop = new CancellationTokenSource();
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => StreamLifecycle.Prepare("active", "1234",
            _ => Task.FromResult(Direct), () => Task.FromResult(false),
            (_, _) => { stop.Cancel(); return Task.CompletedTask; },
            () => throw new InvalidOperationException(), stop.Token));
    }

    [Theory]
    [InlineData("1234")]
    [InlineData(null)]
    public async Task MissingSavedPairNeverConsumesJobEvenWithSuccessfulExit(string? pin)
    {
        int attempts = 0;
        await Assert.ThrowsAsync<InvalidOperationException>(() => StreamLifecycle.Prepare("active", pin,
            _ => Task.FromResult(Direct), () => Task.FromResult(false),
            (_, _) => { attempts++; return Task.CompletedTask; },
            () => throw new Xunit.Sdk.XunitException("Consumed an unverified job"), default));
        Assert.Equal(pin is null ? 0 : 1, attempts);
    }

    [Fact]
    public async Task EstablishedPairWithoutPinRechecksPathBeforePlayback()
    {
        await Assert.ThrowsAsync<DirectPathException>(() => StreamLifecycle.Prepare("active", null,
            discover => Task.FromResult(discover ? Direct : NetworkPath.Unknown),
            () => Task.FromResult(true), (_, _) => throw new NotSupportedException(),
            () => throw new NotSupportedException(), default));
    }

    [Theory]
    [InlineData("1234", "discover pair list complete direct")]
    [InlineData(null, "discover list direct")]
    public async Task FreshProfileSkipsOnlyTheInitialListWhenAPinIsPresent(string? pin, string expected)
    {
        var calls = new List<string>();
        await StreamLifecycle.Prepare("active", pin,
            discover => { calls.Add(discover ? "discover" : "direct"); return Task.FromResult(Direct); },
            () => { calls.Add("list"); return Task.FromResult(true); },
            (value, _) => { Assert.Equal(pin, value); calls.Add("pair"); return Task.CompletedTask; },
            () => { calls.Add("complete"); return Task.CompletedTask; }, default, () => PlaybackIdentity.Fresh);
        Assert.Equal(expected, string.Join(" ", calls));
    }

    [Fact]
    public async Task VerifiedDesktopClosesOnlyTheOwnedDialogBeforeCompletingPairing()
    {
        using var stop = new CancellationTokenSource(Timeout);
        using var other = Process.Start(FakePlayer())!;
        try
        {
            var identity = PlaybackIdentity.Fresh;
            var calls = new List<string>();
            await StreamLifecycle.Prepare("active", "0012",
                initial => { calls.Add(initial ? "discover" : "direct"); return Task.FromResult(Direct); },
                () => { calls.Add("list"); return Task.FromResult(MoonlightProfile.Paired(0, "Desktop\r\n")); },
                async (pin, ct) =>
                {
                    Assert.Equal("0012", pin);
                    calls.Add("pair");
                    var child = FakePlayer();
                    child.RedirectStandardError = true;
                    identity = PlaybackIdentity.Saved;
                    try { await MoonlightProfile.RunPair(child, ct); }
                    finally { calls.Add("closed"); }
                },
                () => { calls.Add("complete"); return Task.CompletedTask; }, stop.Token, () => identity);
            Assert.Equal("discover pair list closed complete direct", string.Join(" ", calls));
            Assert.False(stop.IsCancellationRequested);
            Assert.False(other.HasExited);
        }
        finally
        {
            if (!other.HasExited) other.Kill();
            await other.WaitForExitAsync().WaitAsync(Timeout);
        }
    }

    [Fact]
    public async Task PendingIdentityAndFailedListRetrySeriallyWithoutASecondPin()
    {
        using var stop = new CancellationTokenSource(TimeSpan.FromSeconds(12));
        int reads = 0, pairs = 0, lists = 0, completed = 0;
        bool listing = false;
        var result = await StreamLifecycle.Prepare("active", "0123", _ => Task.FromResult(Direct),
            async () =>
            {
                Assert.False(listing);
                Assert.True(reads >= 3);
                listing = true;
                await Task.Delay(10, stop.Token);
                listing = false;
                return ++lists == 2;
            },
            (_, ct) => { pairs++; return Task.Delay(System.Threading.Timeout.Infinite, ct); },
            () => { completed++; return Task.CompletedTask; }, stop.Token,
            () => ++reads switch { 1 => PlaybackIdentity.Fresh, 2 => PlaybackIdentity.Unknown, _ => PlaybackIdentity.Saved });
        Assert.Same(Direct, result);
        Assert.Equal((1, 2, 1), (pairs, lists, completed));
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task CancellationOrMissingDesktopWhileDialogIsOpenCannotConsumePin(bool cancel)
    {
        using var stop = new CancellationTokenSource(Timeout);
        bool closed = false, completed = false;
        int lists = 0;
        Task Run() => StreamLifecycle.Prepare("active", "1234", _ => Task.FromResult(Direct),
            () =>
            {
                if (++lists == 1) return Task.FromResult(false);
                if (cancel) stop.Cancel();
                return Task.FromResult(MoonlightProfile.Paired(0, cancel ? "Desktop" : "Desktop 2"));
            },
            async (_, ct) =>
            {
                try { await Task.Delay(System.Threading.Timeout.Infinite, ct); }
                finally { closed = true; }
            },
            () => { completed = true; return Task.CompletedTask; }, stop.Token);
        if (cancel) await Assert.ThrowsAnyAsync<OperationCanceledException>(Run);
        else await Assert.ThrowsAsync<InvalidOperationException>(Run);
        Assert.True(closed);
        Assert.False(completed);
        Assert.Equal(2, lists);
    }

    [Fact]
    public void PortableProfileIsStablePerUserAndServerWithoutTouchingTheInstallDirectory()
    {
        var root = Directory.CreateTempSubdirectory("desk-test-player-");
        try
        {
            string install = Path.Combine(root.FullName, "Program Files", "Moonlight");
            string user = Path.Combine(root.FullName, "Example User");
            ProcessStartInfo Launch(string action, string origin = "https://example.invalid/") =>
                MoonlightProfile.Configure(new ProcessStartInfo(Path.Combine(install, "Moonlight.exe"), action)
                    { WorkingDirectory = install }, user, origin);
            var pair = Launch("pair");
            Assert.Equal(PlaybackIdentity.Fresh, MoonlightProfile.Identity(pair.WorkingDirectory));
            Assert.True(File.Exists(Path.Combine(pair.WorkingDirectory, "portable.dat")));
            string ini = Path.Combine(pair.WorkingDirectory, "Moonlight Game Streaming Project", "Moonlight.ini");
            Assert.Contains("mdns=false", File.ReadAllText(ini));
            Assert.Contains("confwarnings=false", File.ReadAllText(ini));
            Assert.DoesNotContain("connwarnings=false", File.ReadAllText(ini));
            File.AppendAllText(ini, "uniqueid=fake\r\n");
            Assert.Equal(PlaybackIdentity.Unknown, MoonlightProfile.Identity(pair.WorkingDirectory));
            File.AppendAllText(ini, "certificate=@ByteArray(fake)\r\nkey=@ByteArray(fake)\r\n");
            Assert.Equal(PlaybackIdentity.Saved, MoonlightProfile.Identity(pair.WorkingDirectory));
            foreach (string action in new[] { "list", "stream", "quit" })
            {
                var info = Launch(action);
                Assert.Equal(pair.WorkingDirectory, info.WorkingDirectory);
                Assert.True(info.RedirectStandardError && info.RedirectStandardOutput);
                Assert.Contains("uniqueid=fake", File.ReadAllText(ini));
            }
            Assert.NotEqual(pair.WorkingDirectory, Launch("pair", "https://other.invalid/").WorkingDirectory);
            Assert.False(Directory.Exists(install));
        }
        finally { root.Delete(recursive: true); }
    }

    [Fact]
    public void AppListMustOfferTheDesktopThatWillBeStreamed()
    {
        Assert.True(MoonlightProfile.Paired(0, "Loading app list...\r\nDesktop\r\n"));
        Assert.False(MoonlightProfile.Paired(1, "Desktop\r\n"));
        Assert.Throws<InvalidOperationException>(() => MoonlightProfile.Paired(0, "Desktop 2\r\n"));
    }

    [Fact]
    public async Task RenewalRemainsActiveWhilePairingAndAbortsOnRevocation()
    {
        using var stop = new CancellationTokenSource();
        var interval = TimeSpan.FromMilliseconds(8);
        int calls = 0;
        var renewal = StreamLifecycle.KeepAlive(_ => ++calls switch
        {
            1 => Task.FromException(new HttpRequestException()),
            2 => Task.CompletedTask,
            _ => Task.FromException(new UnauthorizedAccessException())
        }, e => e is HttpRequestException, e =>
        {
            Assert.IsType<UnauthorizedAccessException>(e);
            stop.Cancel();
        }, stop.Token, interval);
        var prepare = StreamLifecycle.Prepare("active", "0001", _ => Task.FromResult(Direct), () => Task.FromResult(false),
            (_, token) => Task.Delay(System.Threading.Timeout.Infinite, token),
            () => throw new InvalidOperationException(), stop.Token);
        await renewal.WaitAsync(Timeout);
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => prepare.WaitAsync(Timeout));
        Assert.Equal(3, calls);
    }

    [Fact]
    public async Task HungRenewalStopsBeforeTheLeaseCanLapse()
    {
        Exception? ended = null;
        await StreamLifecycle.KeepAlive(token => Task.Delay(System.Threading.Timeout.Infinite, token),
            _ => true, e => ended = e, default, TimeSpan.FromMilliseconds(5), TimeSpan.FromMilliseconds(100)).WaitAsync(Timeout);
        Assert.IsType<TimeoutException>(ended);
    }

    [Fact]
    public async Task RenewalDeadlineWorksEvenWhenTransportDoesNotObserveCancellation()
    {
        var blocked = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        Exception? ended = null;
        await StreamLifecycle.KeepAlive(_ => blocked.Task, _ => true, e => ended = e, default,
            TimeSpan.FromMilliseconds(5), TimeSpan.FromMilliseconds(75)).WaitAsync(Timeout);
        Assert.IsType<TimeoutException>(ended);
        blocked.SetResult();
    }

    [Fact]
    public async Task LostReleaseResponseRetriesOnceButAuthorizationFailureDoesNot()
    {
        int attempts = 0;
        var blocked = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        Assert.True(await StreamLifecycle.Release(_ => ++attempts == 1 ? blocked.Task : Task.CompletedTask,
            _ => false, TimeSpan.FromMilliseconds(75)).WaitAsync(Timeout));
        blocked.SetResult();
        Assert.Equal(2, attempts);
        attempts = 0;
        Assert.False(await StreamLifecycle.Release(_ =>
        {
            attempts++;
            return Task.FromException(new UnauthorizedAccessException());
        }, e => e is HttpRequestException).WaitAsync(Timeout));
        Assert.Equal(1, attempts);
    }

    [Theory]
    [InlineData("Initializing video stream...", "Unknown")]
    [InlineData("Rendering frame rate: 0.00 FPS", "Unknown")]
    [InlineData("Rendering frame rate: Infinity FPS", "Unknown")]
    [InlineData("No video traffic was ever received from the host!", "NoTraffic")]
    [InlineData("Decoder failed to initialize after successful test", "NoFrames")]
    [InlineData("Received first video packet after 25 ms", "Packet")]
    [InlineData("Rendering frame rate: 29.99 FPS", "Rendering")]
    [InlineData("Host returned: Failed to initialize video capture/encoding (503)", "CaptureFailed")]
    [InlineData("Received first video packet after 25 ms\nTerminating connection due to lack of a successful video frame", "NoFrames")]
    public void OnlyPositiveRenderingCountersConfirmVideo(string text, string expected) =>
        Assert.Equal(expected, StreamPlayer.Parse(text).ToString());

    [Fact]
    public void AZeroExitWithOnlyPacketsDoesNotConfirmPlayback()
    {
        Assert.Contains("未确认", StreamPlayer.ExitMessage(VideoEvidence.Packet, 0));
        Assert.Contains("未确认", StreamPlayer.ExitMessage(VideoEvidence.Unknown, 0));
        Assert.Contains("异常退出", StreamPlayer.ExitMessage(VideoEvidence.Rendering, 1));
        Assert.Equal("远程会话已结束。", StreamPlayer.ExitMessage(VideoEvidence.Rendering, 0));
    }

    [Fact]
    public async Task ReadsBothRedirectedPipesThroughExitWithoutAnyLogFile()
    {
        bool win = OperatingSystem.IsWindows();
        var info = new ProcessStartInfo(win ? Path.Combine(Environment.SystemDirectory, "cmd.exe") : "/bin/sh")
        {
            UseShellExecute = false, CreateNoWindow = true
        };
        if (win) info.ArgumentList.Add("/d");
        info.ArgumentList.Add(win ? "/c" : "-c");
        info.ArgumentList.Add(win
            ? "echo Received first video packet after 1 ms & echo Failed to recreate decoder after reset 1>&2"
            : "echo Received first video packet after 1 ms; echo Failed to recreate decoder after reset >&2");
        using var child = StreamPlayer.Start(info, default);
        await child.WaitForExitAsync(default).WaitAsync(Timeout);
        Assert.Equal(VideoEvidence.NoFrames, await child.Observe(_ => { }, default).WaitAsync(Timeout));
    }

    private static ProcessStartInfo FakePlayer() => new(
        OperatingSystem.IsWindows() ? Path.Combine(Environment.SystemDirectory, "findstr.exe") : "/bin/cat")
    {
        UseShellExecute = false, RedirectStandardInput = true, RedirectStandardOutput = true,
        CreateNoWindow = true, Arguments = OperatingSystem.IsWindows() ? "." : ""
    };

    [Fact]
    public async Task RealChildExitWithoutVideoIsNotSuccess()
    {
        var info = new ProcessStartInfo(OperatingSystem.IsWindows()
            ? Path.Combine(Environment.SystemDirectory, "cmd.exe") : "/usr/bin/false")
        {
            UseShellExecute = false, CreateNoWindow = true, Arguments = OperatingSystem.IsWindows() ? "/d /c exit 1" : ""
        };
        using var child = StreamPlayer.Start(info, default);
        await child.WaitForExitAsync(default).WaitAsync(Timeout);
        Assert.NotEqual(0, child.ExitCode);
        Assert.Equal(VideoEvidence.Unknown, await child.Observe(_ => Assert.Fail(), default).WaitAsync(Timeout));
    }

    [Fact]
    public async Task EvidenceIsIsolatedPerChildAndDecodingFailureEndsMonitoringWhileChildIsAlive()
    {
        var first = FakePlayer();
        var second = FakePlayer();
        using var stop = new CancellationTokenSource(Timeout);
        using (var one = StreamPlayer.Start(first, stop.Token))
        using (var two = StreamPlayer.Start(second, stop.Token))
        {
            try
            {
                var firstLog = Path.Combine(first.Environment["TEMP"]!, "Moonlight-1.log");
                var otherLog = Path.Combine(second.Environment["TEMP"]!, "Moonlight-1.log");
                Assert.NotEqual(firstLog, otherLog);
                File.WriteAllText(otherLog, "Rendering frame rate: 60.0 FPS");
                File.WriteAllText(firstLog, "Received first video packet after 10 ms\n");
                var reports = new List<VideoEvidence>();
                var result = await one.Observe(signal =>
                {
                    reports.Add(signal);
                    File.AppendAllText(firstLog, "Terminating connection due to lack of a successful video frame");
                }, stop.Token, TimeSpan.FromMilliseconds(10));
                Assert.Equal([VideoEvidence.Packet], reports);
                Assert.Equal(VideoEvidence.NoFrames, result);
                Assert.NotNull(StreamPlayer.Failure(result));
                Assert.False(one.HasExited);
                var noVideo = two.Observe(_ => stop.Cancel(), stop.Token, TimeSpan.FromMilliseconds(10));
                await Assert.ThrowsAnyAsync<OperationCanceledException>(() => noVideo.WaitAsync(Timeout));
            }
            finally
            {
                if (!one.HasExited) one.Kill();
                if (!two.HasExited) two.Kill();
                await one.WaitForExitAsync(default).WaitAsync(Timeout);
                await two.WaitForExitAsync(default).WaitAsync(Timeout);
            }
        }
        Assert.False(Directory.Exists(first.Environment["TEMP"]));
        Assert.False(Directory.Exists(second.Environment["TEMP"]));
    }

    [Fact]
    public void SoakStatsLogKeepsOnlyWhitelistedLinesAndIsOffByDefault()
    {
        Assert.Null(PlayerStatsLog.Open(null));
        Assert.Null(PlayerStatsLog.Open("relative"));
        var folder = Directory.CreateTempSubdirectory("desk-soak-test-");
        try
        {
            using (var log = PlayerStatsLog.Open(folder.FullName)!)
            {
                log.Write("00:00:01 - SDL Info (0): Resolving host 192.0.2.1");
                log.Write("00:00:02 - SDL Info (0): Received first video packet after 480 ms");
                log.Write("Rendering frame rate: 59.90 FPS");
                log.Dispose();
                log.Write("Rendering frame rate: 1.00 FPS");
            }
            string text = File.ReadAllText(Assert.Single(folder.GetFiles("player-*.log")).FullName);
            Assert.DoesNotContain("192.0.2.1", text);
            Assert.Contains("Received first video packet after 480 ms", text);
            Assert.Contains("Rendering frame rate: 59.90 FPS", text);
            Assert.DoesNotContain("1.00 FPS", text);
            Assert.Equal(2, text.Split('\n', StringSplitOptions.RemoveEmptyEntries).Length);
        }
        finally { folder.Delete(recursive: true); }
    }
}
