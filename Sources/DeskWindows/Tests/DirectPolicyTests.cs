using System.Net;
using System.Net.Http.Headers;
using System.Text.Json;
using Xunit;

namespace DeskWindows.Tests;

public sealed class DirectPolicyTests
{
    private static readonly Uri Coordinator = new("https://mesh.example:8443/");

    [Theory]
    [InlineData(0, null, true)]
    [InlineData(1, null, true)]
    [InlineData(2, null, false)]
    [InlineData(3, false, false)]
    [InlineData(4, null, false)]
    [InlineData(4, true, false)]
    [InlineData(4, false, true)]
    public void TrayDoesNotCompeteWithAnUnconfirmedOrRegisteredService(int status, bool? registered, bool allowed) =>
        Assert.Equal(allowed, ClientPolicy.CanHostInTray((uint)status, registered));

    [Fact]
    public void LoginStartupPreservesForeignValuesAndDefaultsOff()
    {
        const string installed = "\"C:\\Program Files\\Desk Remote\\Desk Remote.exe\" --desktop-autostart";
        Assert.False(ClientPolicy.LoginStartupSetting(null, installed));
        Assert.True(ClientPolicy.LoginStartupSetting(installed.ToLowerInvariant(), installed));
        Assert.Null(ClientPolicy.LoginStartupSetting(installed + " --host-service", installed));
        Assert.Null(ClientPolicy.LoginStartupSetting("C:\\Downloads\\Desk.exe", installed));
        Assert.Null(ClientPolicy.LoginStartupSetting(1, installed));
    }

    [Theory]
    [InlineData(1366, 728, 120, 1238, 728)]
    [InlineData(1366, 708, 144, 1366, 708)]
    [InlineData(1920, 1040, 144, 1485, 1040)]
    [InlineData(1024, 728, 144, 1024, 728)]
    [InlineData(820, 585, 96, 820, 585)]
    public void MainWindowAndMinimumSizeFitTheWorkingArea(int width, int height, int dpi, int expectedWidth, int expectedHeight)
    {
        var bounds = ClientPolicy.WindowBounds(width, height, dpi);
        Assert.Equal((expectedWidth, expectedHeight), (bounds.Width, bounds.Height));
        Assert.InRange(bounds.MinWidth, 1, bounds.Width);
        Assert.InRange(bounds.MinHeight, 1, bounds.Height);
    }

    [Theory]
    [InlineData("123456789")]
    [InlineData("123 456 789")]
    [InlineData(" 123-456-789 ")]
    [InlineData("123\t456\u00A0789")]
    public void DeviceCodesRoundTripWithGrouping(string input)
    {
        Assert.Equal("123456789", ClientPolicy.DeviceCode(input));
        Assert.Equal("123 456 789", ClientPolicy.DisplayCode(input));
        Assert.Null(ClientPolicy.TargetIssue(input, "900 000 001", "Abc 123"));
    }

    [Theory]
    [InlineData(null)]
    [InlineData("")]
    [InlineData("012345678")]
    [InlineData("1234567890")]
    [InlineData("123 456 789 + caller")]
    [InlineData("ABC123456789")]
    [InlineData("12345678")]
    [InlineData("１２３４５６７８９")]
    public void NeverTruncateAnInvalidPasteToAnotherDevice(string? input)
    {
        Assert.Null(ClientPolicy.DeviceCode(input));
        Assert.NotNull(ClientPolicy.TargetIssue(input, null, "example"));
    }

    [Fact]
    public void RefuseLocalTargetAndMissingOrShortPasswords()
    {
        Assert.Contains("本机", ClientPolicy.TargetIssue("123456789", "123 456 789", "example"));
        Assert.NotNull(ClientPolicy.TargetIssue("123456789", null, "  12345  "));
        Assert.NotNull(ClientPolicy.TargetIssue("123456789", null, new string('a', 65)));
    }

    [Theory]
    [InlineData(true, false, true, true, "Upgrade")]
    [InlineData(false, true, true, false, "Repair")]
    [InlineData(false, false, false, false, "Setup")]
    [InlineData(false, false, false, true, "Setup")]
    [InlineData(false, true, false, false, "SignIn")]
    [InlineData(false, true, false, true, "Connect")]
    public void PrimaryActionCannotBypassAuthorizationOrPreparation(bool upgrade, bool ready, bool repair, bool authorized, string expected)
        => Assert.Equal(expected, ClientPolicy.NextStep(upgrade, ready, repair, authorized).ToString());

    [Fact]
    public void BadDevicePasswordDoesNotDiscardControllerLogin()
    {
        Assert.True(ClientPolicy.ControllerRejected("CONTROLLER_UNAUTHORIZED"));
        Assert.True(ClientPolicy.ControllerRejected("CONTROLLER_DISABLED"));
        Assert.False(ClientPolicy.ControllerRejected("BAD_CREDENTIALS"));
        Assert.False(ClientPolicy.ControllerRejected("DEVICE_UNAUTHORIZED"));
        Assert.Contains("临时", ClientPolicy.ConnectionHint("BAD_CREDENTIALS"));
        Assert.Contains("直连", ClientPolicy.ConnectionHint("DIRECT_REQUIRED"));
    }

    [Fact]
    public void DiagnosticCopiesOnlyKnownCategories()
    {
        string summary = ClientPolicy.StartupSummary(["timeout https://example.invalid/auth/secret",
            "Access is denied: user/Alice", "Error creating interface 1.2.3.4", "unknown token"]);
        Assert.Contains("访问被拒绝", summary);
        Assert.Contains("超时", summary);
        Assert.Contains("网卡", summary);
        Assert.DoesNotContain("Alice", summary);
        Assert.DoesNotContain("secret", summary);
        Assert.DoesNotContain("1.2.3.4", summary);
        Assert.DoesNotContain("token", summary);
    }

    [Fact]
    public void MachineIdentitySurvivesUnreadableFilesAndCrossDeviceOrCrossServerEnrollment()
    {
        var original = ("https://a.invalid/", "device", "sample");
        ClientPolicy.CheckHostReplacement(false, null, original);
        ClientPolicy.CheckHostReplacement(true, original, original);
        Assert.Throws<InvalidDataException>(() => ClientPolicy.CheckHostReplacement(true, null, original));
        foreach (var other in new[] {
            ("https://b.invalid/", "device", "sample"),
            ("https://a.invalid/", "other", "sample"),
            ("https://a.invalid/", "device", "other") })
            Assert.Throws<InvalidOperationException>(() => ClientPolicy.CheckHostReplacement(true, original, other));
    }

    [Fact]
    public void UpdatesRequestInstalledPackageWithCompatibilityForOlderServers()
    {
        const string basic = "v1/client/version?platform=windows&version=1.0.1";
        Assert.Equal(basic + "&package=exe", ClientPolicy.VersionRoute("1.0.1", false));
        Assert.Equal(basic + "&package=msi", ClientPolicy.VersionRoute("1.0.1", true));
        Assert.Equal(basic, ClientPolicy.VersionRoute("1.0.1", null));
        Assert.True(ClientPolicy.PolicyUpdateAvailable("1.0.9", "1.0.10", true, false));
        Assert.True(ClientPolicy.PolicyUpdateAvailable("1.0.9", "1.0.10", false, true));
        Assert.False(ClientPolicy.PolicyUpdateAvailable("1.0.9", "1.0.10", false, false));
        Assert.False(ClientPolicy.PolicyUpdateAvailable("1.0.9", "1.0.9", true, false));
        Assert.False(ClientPolicy.PolicyUpdateAvailable("1.0.9", "unexpected", true, false));
    }

    [Theory]
    [InlineData("http://example.invalid/update.exe")]
    [InlineData("https://user@example.invalid/update.exe")]
    [InlineData("https://example.invalid/update.exe#fragment")]
    [InlineData("file:///C:/update.exe")]
    public void RejectUnsafeUpdateTargetsIncludingRedirects(string raw)
        => Assert.Throws<InvalidOperationException>(() => ClientPolicy.UpdateUri(raw));

    [Fact]
    public void UpdateFormatMustMatchInstalledProductAndAdvertisedVersion()
    {
        var exe = ClientPolicy.UpdateUri("https://example.invalid/update.EXE?version=1.0.2");
        var msi = ClientPolicy.UpdateUri("https://example.invalid/update.msi");
        Assert.Equal(".exe", ClientPolicy.UpdateExtension(exe, false));
        Assert.Equal(".msi", ClientPolicy.UpdateExtension(msi, true));
        Assert.Throws<InvalidOperationException>(() => ClientPolicy.UpdateExtension(exe, true));
        Assert.Throws<InvalidOperationException>(() => ClientPolicy.UpdateExtension(msi, false));
        Assert.Throws<InvalidOperationException>(() => ClientPolicy.UpdateExtension(
            ClientPolicy.UpdateUri("https://example.invalid/manual?name=update.exe"), false));
        Assert.True(ClientPolicy.ValidUpgradeVersion(new(1, 0, 1), new(1, 0, 2), "v1.0.2"));
        Assert.False(ClientPolicy.ValidUpgradeVersion(new(1, 0, 1), new(1, 0, 2), "1.0.3"));
        Assert.False(ClientPolicy.ValidUpgradeVersion(new(1, 0, 1), new(1, 0, 0), "1.0.0"));
        Assert.False(ClientPolicy.ValidUpgradeVersion(new(1, 0, 1), new(1, 0, 1), "1.0.1"));
    }

    [Theory]
    [InlineData("NeedsLogin", true, "https://mesh.example:8443", true)]
    [InlineData("NeedsLogin", false, null, true)]
    [InlineData("Stopped", true, null, false)]
    [InlineData("Starting", true, null, false)]
    [InlineData("Running", true, null, false)]
    public void RequestsTicketForFreshOrVerifiedExpiredNodeOnly(string state, bool own, string? local, bool ticket)
    {
        Assert.Equal(ticket, ClientPolicy.RequiresNetworkTicket(own, false, state, Coordinator, local));
    }

    [Theory]
    [InlineData(null)]
    [InlineData("https://mesh.example")]
    [InlineData("https://other.example:8443")]
    [InlineData("https://user@mesh.example:8443")]
    [InlineData("https://mesh.example:8443/#other")]
    [InlineData("http://mesh.example:8443")]
    [InlineData("https://mesh.example:8443/login")]
    public void SameTagWithoutMatchingControlServerCannotTriggerEnrollment(string? control)
    {
        Assert.Throws<InvalidOperationException>(() =>
            ClientPolicy.RequiresNetworkTicket(true, false, "NeedsLogin", Coordinator, control));
    }

    [Fact]
    public void WillNotReplaceAnotherIdentityEvenWhenTheCoordinatorMatches()
    {
        Assert.Throws<InvalidOperationException>(() =>
            ClientPolicy.RequiresNetworkTicket(false, true, "NeedsLogin", Coordinator, Coordinator.AbsoluteUri));
        Assert.Throws<InvalidOperationException>(() =>
            ClientPolicy.RequiresNetworkTicket(false, false, "Running", Coordinator, Coordinator.AbsoluteUri));
    }

    [Theory]
    [InlineData(true, false, true, true)]
    [InlineData(null, false, true, false)]
    [InlineData(true, null, true, false)]
    [InlineData(true, false, null, false)]
    [InlineData(true, true, true, false)]
    [InlineData(false, false, true, false)]
    public void RequiresBothLeaseAndStreamToBeDirectOnly(bool? lease, bool? relay, bool? stream, bool allowed)
    {
        Assert.Equal(allowed, ClientPolicy.AllowsDirectStream(lease, relay, stream));
    }

    private const string Host = "100.64.0.5";
    private const string Direct = "pong from studio (100.64.0.5) via 203.0.113.9:41641 in 7ms";
    private const string Derp = "pong from studio (100.64.0.5) via DERP(sha) in 48ms";

    [Theory]
    [InlineData(Direct, 7)]
    [InlineData(Derp + "\r\n" + Direct + "\r\n", 7)]
    [InlineData("pong from studio (100.64.0.5) via 192.168.1.22:1234 in 0s", 0)]
    [InlineData("pong from studio (100.64.0.5, 1026) via [2001:db8::1]:4189 in 1.201s", 1201)]
    public void OnlyTheFinalPongCounts(string output, int milliseconds)
    {
        var path = NetworkPath.Parse(Host, 0, output);
        path.RequireDirect();
        Assert.True(path.Direct);
        Assert.Equal(milliseconds, path.LatencyMs);
    }

    [Theory]
    [InlineData(0, "")]
    [InlineData(1, Direct)]
    [InlineData(0, Derp)]
    [InlineData(0, Direct + "\n" + Derp)]
    [InlineData(0, Direct + "\nno reply")]
    [InlineData(0, "pong from studio (100.64.0.5) via peer-relay(another-device) in 7ms")]
    [InlineData(0, "pong from studio (100.64.0.5) via tsmp in 7ms")]
    [InlineData(0, "pong from studio (100.64.0.4) via 203.0.113.9:41641 in 7ms")]
    [InlineData(0, "pong from studio (100.64.0.5) via 0.0.0.0:1 in 7ms")]
    [InlineData(0, "pong from studio (100.64.0.5) via 203.0.113.9:0 in 7ms")]
    [InlineData(0, "pong from studio (100.64.0.5) via 203.0.113.9:41641 in 7ms extra")]
    public void RefusesUnknownRelayedOrWrongPeer(int code, string output)
    {
        var path = NetworkPath.Parse(Host, code, output);
        Assert.False(path.Direct);
        Assert.Throws<InvalidOperationException>(path.RequireDirect);
    }

    [Theory]
    [InlineData(0, "{\"long\":\"1.106.4-deskremote-direct-only\",\"daemonLong\":\"1.106.4-deskremote-direct-only\"}", true)]
    [InlineData(1, "{\"long\":\"1.106.4-deskremote-direct-only\",\"daemonLong\":\"1.106.4-deskremote-direct-only\"}", false)]
    [InlineData(0, "{\"long\":\"1.106.4-deskremote-direct-only\",\"daemonLong\":\"1.106.4-deskremote\"}", false)]
    [InlineData(0, "{\"long\":\"1.106.4-deskremote\",\"daemonLong\":\"1.106.4-deskremote-direct-only\"}", false)]
    [InlineData(0, "{\"long\":\"1.106.4-deskremote-direct-only\"}", false)]
    [InlineData(0, "1.106.4-deskremote-direct-only", false)]
    [InlineData(0, "{}", false)]
    public void RequiresBothTheInstalledClientAndRunningServiceToMatch(int code, string output, bool expected)
    {
        Assert.Equal(expected, ClientPolicy.DirectComponents(code, output));
    }

    [Fact]
    public void RegistrationHonorsChannelFlagsAndSupportsOlderServers()
    {
        const string email = "test@example.org";
        var options = JsonSerializer.Deserialize<AuthOptionsInfo>(
            """{"emailPassword":true,"emailCodeRequired":true,"smsEnabled":false}""", JsonSerializerOptions.Web)!;
        Assert.True(options.RequiresCode(email));
        Assert.False(options.RequiresCode("+8613012345678"));
        Assert.Null(new AuthOptionsInfo().RequiresCode(email));
        Assert.False(ClientPolicy.UseEmailCode(false, email));
        Assert.True(ClientPolicy.ValidCode("001234"));
        Assert.False(ClientPolicy.ValidCode("１２３４５６"));
        Assert.False(ClientPolicy.ValidCode("12345"));
    }

    [Fact]
    public void SameVersionDifferentBuildsUseSeparateComponentCaches()
    {
        Guid module = Guid.NewGuid();
        string path = ClientPolicy.ComponentDirectory("1.0.1", module);
        Assert.Equal(path, ClientPolicy.ComponentDirectory("1.0.1", module));
        Assert.NotEqual(path, ClientPolicy.ComponentDirectory("1.0.1", Guid.NewGuid()));
        Assert.False(ClientPolicy.SessionControlsEnabled);
    }

    [Fact]
    public async Task FileServerChecksAuthorizationBeforePathAndRefusesRevokedSessions()
    {
        int checks = 0;
        bool direct = false;
        Action? duringCheck = null;
        using var server = new PeerFileServer(() => throw new IOException("No files expected"), (_, _) => throw new InvalidOperationException(),
            _ => { }, _ => Task.CompletedTask, port: 0, meshOnly: false, directPath: _ =>
            {
                checks++;
                duringCheck?.Invoke();
                return Task.FromResult(direct);
            });
        Assert.True(server.Ensure("127.0.0.1"));
        string lease = Guid.NewGuid().ToString("D");
        server.UpdateSession(lease, new SessionTransfer("token", 1), "127.0.0.2");
        using var client = new HttpClient(new SocketsHttpHandler { UseProxy = false });
        async Task<HttpStatusCode> Ping(string key)
        {
            using var request = new HttpRequestMessage(HttpMethod.Get, $"http://127.0.0.1:{server.LocalPort}/v1/p2p/ping");
            request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", key);
            using var result = await client.SendAsync(request);
            return result.StatusCode;
        }
        Assert.Equal(HttpStatusCode.Unauthorized, await Ping("bad"));
        Assert.Equal(0, checks);
        Assert.Equal(HttpStatusCode.Forbidden, await Ping("token")); // correct token from a different controller
        Assert.Equal(0, checks);
        server.UpdateSession(lease, new SessionTransfer("token", 1), "127.0.0.1");
        Assert.Equal(HttpStatusCode.Forbidden, await Ping("token"));
        Assert.Equal(1, checks);
        direct = true;
        Assert.Equal(HttpStatusCode.OK, await Ping("token"));
        duringCheck = () => server.UpdateSession(null, null);
        // Revocation aborts the old transport immediately, including mid-probe.
        await Assert.ThrowsAsync<HttpRequestException>(() => Ping("token"));
        Assert.Null(server.ActiveLease);
        Assert.Equal(HttpStatusCode.Forbidden, await Ping("token"));
    }
}
