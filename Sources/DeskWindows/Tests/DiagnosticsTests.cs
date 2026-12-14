using System.ComponentModel;
using Xunit;

namespace DeskWindows.Tests;

public sealed class DiagnosticsTests
{
    // Shape of `tailscale netcheck --format=json` (v1.106: json.MarshalIndent of net/netcheck.Report, no JSON tags).
    private const string Healthy = """
        {
        	"Now": "2026-12-14T08:00:00.000000000+08:00",
        	"UDP": true,
        	"IPv6": false,
        	"IPv4": true,
        	"IPv6CanSend": false,
        	"IPv4CanSend": true,
        	"OSHasIPv6": true,
        	"ICMPv4": false,
        	"MappingVariesByDestIP": false,
        	"UPnP": null,
        	"PMP": false,
        	"PCP": false,
        	"PreferredDERP": 900,
        	"RegionLatency": { "900": 12000000 },
        	"RegionV4Latency": { "900": 12000000 },
        	"RegionV6Latency": {},
        	"GlobalV4Counters": { "203.0.113.7:41641": 2 },
        	"GlobalV6Counters": null,
        	"GlobalV4": "203.0.113.7:41641",
        	"GlobalV6": "",
        	"CaptivePortal": ""
        }
        """;

    private static string With(string field, string value) =>
        System.Text.RegularExpressions.Regex.Replace(Healthy, $"\"{field}\": [^,\\n]+", $"\"{field}\": {value}");

    [Fact]
    public void HealthyReportPointsAtTheOtherSide()
    {
        var diagnosis = NetworkDiagnosis.FromNetcheck(0, "# Warning: this JSON format is not yet considered a stable interface\n" + Healthy);
        Assert.True(diagnosis.Completed);
        Assert.True(diagnosis.Udp);
        Assert.False(diagnosis.SymmetricNat);
        Assert.Equal("203.0.113.7:41641", diagnosis.PublicV4);
        Assert.Null(diagnosis.PublicV6);
        Assert.True(diagnosis.LocalLooksGood);
        Assert.Single(diagnosis.Findings);
        Assert.Contains("NAT 类型适合直连", diagnosis.Findings[0]);
        Assert.Contains("对方", diagnosis.Advice[0]);
        Assert.Contains(diagnosis.Advice, line => line.Contains("手机热点"));
        Assert.Contains(diagnosis.Advice, line => line.Contains("41641") && line.Contains("3478"));
        Assert.Contains(diagnosis.Advice, line => line.Contains("两台电脑"));
    }

    [Fact]
    public void BlockedUdpIsReportedWithoutClaimingMissingAddresses()
    {
        string json = With("UDP", "false").Replace("\"GlobalV4\": \"203.0.113.7:41641\"", "\"GlobalV4\": \"\"");
        var diagnosis = NetworkDiagnosis.FromNetcheck(0, json);
        Assert.False(diagnosis.Udp);
        Assert.False(diagnosis.LocalLooksGood);
        Assert.Contains(NetworkDiagnosis.UdpBlocked, diagnosis.Findings);
        Assert.DoesNotContain(NetworkDiagnosis.NoPublicAddress, diagnosis.Findings);
        Assert.Contains("当前网络屏蔽了 UDP", diagnosis.Report());
    }

    [Fact]
    public void MappingThatVariesByDestinationIsSymmetricNat()
    {
        var diagnosis = NetworkDiagnosis.FromNetcheck(0, With("MappingVariesByDestIP", "true"));
        Assert.True(diagnosis.SymmetricNat);
        Assert.False(diagnosis.LocalLooksGood);
        Assert.Contains(NetworkDiagnosis.SymmetricNatText, diagnosis.Findings);
        Assert.Contains("对称 NAT", diagnosis.Report());
        Assert.Contains("运营商级 NAT", diagnosis.Report());
    }

    [Fact]
    public void UnknownMappingIsNotCalledSymmetric()
    {
        var diagnosis = NetworkDiagnosis.FromNetcheck(0, With("MappingVariesByDestIP", "null"));
        Assert.Null(diagnosis.SymmetricNat);
        Assert.True(diagnosis.LocalLooksGood);
        Assert.Contains("未能完全确认", diagnosis.Findings[0]);
    }

    [Fact]
    public void NoGlobalAddressIsReported()
    {
        string json = Healthy.Replace("\"GlobalV4\": \"203.0.113.7:41641\"", "\"GlobalV4\": \"\"");
        var diagnosis = NetworkDiagnosis.FromNetcheck(0, json);
        Assert.Null(diagnosis.PublicV4);
        Assert.Contains(NetworkDiagnosis.NoPublicAddress, diagnosis.Findings);
        Assert.False(diagnosis.LocalLooksGood);
    }

    [Fact]
    public void Ipv6OnlyStillCountsAsAPublicAddress()
    {
        string json = Healthy.Replace("\"GlobalV4\": \"203.0.113.7:41641\"", "\"GlobalV4\": \"\"")
            .Replace("\"GlobalV6\": \"\"", "\"GlobalV6\": \"[2001:db8::7]:41641\"");
        var diagnosis = NetworkDiagnosis.FromNetcheck(0, json);
        Assert.Equal("[2001:db8::7]:41641", diagnosis.PublicV6);
        Assert.True(diagnosis.LocalLooksGood);
        Assert.Contains("IPv6", diagnosis.Findings[0]);
    }

    [Fact]
    public void CaptivePortalComesFirst()
    {
        var diagnosis = NetworkDiagnosis.FromNetcheck(0, With("CaptivePortal", "true"));
        Assert.True(diagnosis.CaptivePortal);
        Assert.Equal(NetworkDiagnosis.CaptivePortalText, diagnosis.Findings[0]);
        Assert.Contains(diagnosis.Advice, line => line.Contains("浏览器"));
    }

    [Theory]
    [InlineData(1, "")]
    [InlineData(0, "")]
    [InlineData(0, "{ not json")]
    [InlineData(0, "[1, 2]")]
    public void UnreadableOutputIsAFailedCheckNotAHealthyOne(int exitCode, string output)
    {
        var diagnosis = NetworkDiagnosis.FromNetcheck(exitCode, output);
        Assert.False(diagnosis.Completed);
        Assert.False(diagnosis.LocalLooksGood);
        Assert.Single(diagnosis.Findings);
        Assert.Contains(diagnosis.Advice, line => line.Contains("手机热点"));
    }

    [Fact]
    public void InvalidAddressesAreIgnored()
    {
        var diagnosis = NetworkDiagnosis.FromNetcheck(0, Healthy.Replace("203.0.113.7:41641\"", "not-an-address\""));
        Assert.Null(diagnosis.PublicV4);
    }

    [Fact]
    public void ServiceUnavailableSuggestsRepair()
    {
        var report = NetworkDiagnosis.ServiceUnavailable.Report("两台设备未能建立直连。");
        Assert.StartsWith("两台设备未能建立直连。", report);
        Assert.Contains("修复组网", report);
    }

    [Fact]
    public void OnlyDirectPathFailuresAreExplainedByTheNetworkCheck()
    {
        Assert.True(DirectFailure.Explains(new DirectPathException("relay", "tok")));
        Assert.True(DirectFailure.Explains(new DeskApiException("x", 409, "DIRECT_REQUIRED")));
        Assert.True(DirectFailure.Explains(new InvalidOperationException("wrapped", new DirectPathException("x", null))));
        Assert.True(DirectFailure.Explains(new AggregateException(new TimeoutException(), new DirectPathException("x", null))));
        Assert.False(DirectFailure.Explains(new DeskApiException("x", 409, "DEVICE_BUSY")));
        Assert.False(DirectFailure.Explains(new InvalidOperationException("x")));
        Assert.False(DirectFailure.Explains(null));
    }

    [Fact]
    public void RequireDirectRaisesATypedFailure()
    {
        var relayed = Assert.Throws<DirectPathException>(() => new NetworkPath(false, "tok", 40).RequireDirect());
        Assert.Equal("tok", relayed.Relay);
        Assert.IsAssignableFrom<InvalidOperationException>(relayed);
        Assert.Null(Assert.Throws<DirectPathException>(() => NetworkPath.Unknown.RequireDirect()).Relay);
        new NetworkPath(true, null, 5).RequireDirect();
    }

    [Fact]
    public void MaintenanceLogKeepsInnerFailures()
    {
        Exception error;
        try { throw new AggregateException("部分设置无法自动恢复", new TimeoutException("服务超时"), new Win32Exception(5, "拒绝访问")); }
        catch (Exception caught) { error = caught; }
        string text = MaintenanceLog.Describe(error);
        Assert.Contains("System.AggregateException", text);
        Assert.Contains("System.TimeoutException: 服务超时", text);
        Assert.Contains("Win32 5", text);
        Assert.Contains("HRESULT 0x", text);
        Assert.Contains(nameof(MaintenanceLogKeepsInnerFailures), text);
        Assert.Matches(@"^\d{4}-\d\d-\d\dT[^ ]+ \[ERROR\] --desk-msi-configure: a$",
            MaintenanceLog.Entry(DateTimeOffset.Now, "ERROR", "--desk-msi-configure", " a ").TrimEnd());
    }

    [Fact]
    public void MaintenanceExitCodesAreNeverSuccess()
    {
        Assert.Equal(5, MaintenanceLog.ExitCode(new UnauthorizedAccessException()));
        Assert.Equal(1460, MaintenanceLog.ExitCode(new TimeoutException()));
        Assert.Equal(1072, MaintenanceLog.ExitCode(new Win32Exception(1072)));
        Assert.Equal(1603, MaintenanceLog.ExitCode(new Win32Exception(0)));
        Assert.Equal(1603, MaintenanceLog.ExitCode(new InvalidOperationException()));
    }

    [Fact]
    public void ToolFailureIncludesExitCodeAndStderrButNotTheSecret()
    {
        string text = MaintenanceLog.ToolFailure("sunshine.exe --creds", 3, "saved hunter22", " Error: cannot write hunter22 \n", "hunter22");
        Assert.Contains("exited with code 3", text);
        Assert.Contains("stderr: Error: cannot write ***", text);
        Assert.Contains("stdout: saved ***", text);
        Assert.DoesNotContain("hunter22", text);
        Assert.Equal("x exited with code 0", MaintenanceLog.ToolFailure("x", 0, " ", "", null));
        Assert.True(MaintenanceLog.ToolFailure("x", 1, new string('a', 10000), "", null).Length < 4100);
    }

    [Theory]
    [InlineData(true, false, true, false, false, true)]   // first bound run of the installed EXE
    [InlineData(true, false, true, false, true, false)]   // the user already decided once
    [InlineData(true, false, true, true, false, false)]   // already on
    [InlineData(true, false, true, null, false, false)]   // foreign Run entry: never replace
    [InlineData(true, false, false, false, false, false)] // not bound as a host yet
    [InlineData(true, true, true, false, false, false)]   // managed MSI: administrator decides
    [InlineData(false, false, true, false, false, false)] // downloaded, not installed
    public void LoginStartupDefaultsOnOnceForABoundExeHost(bool installed, bool msi, bool bound, bool? current,
        bool decided, bool expected) =>
        Assert.Equal(expected, ClientPolicy.EnableLoginStartupByDefault(installed, msi, bound, current, decided));

    [Fact]
    public void LoginStartupDefaultIsSpentOnceAppliedOrAlreadyOn()
    {
        Assert.True(ClientPolicy.LoginStartupDecided(false, false, applied: true));
        Assert.True(ClientPolicy.LoginStartupDecided(false, true, applied: false));
        Assert.True(ClientPolicy.LoginStartupDecided(true, false, applied: false));
        Assert.False(ClientPolicy.LoginStartupDecided(false, false, applied: false));
        Assert.False(ClientPolicy.LoginStartupDecided(false, null, applied: false));
    }
}
