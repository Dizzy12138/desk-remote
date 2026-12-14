using System.Globalization;
using System.Net;
using System.Text.RegularExpressions;
using System.Text.Json;

namespace DeskWindows;

/// <summary>Only a successful pong for the requested peer with a concrete UDP endpoint proves a direct path.</summary>
internal sealed record NetworkPath(bool Direct, string? Relay, int? LatencyMs)
{
    internal static readonly NetworkPath Unknown = new(false, null, null);

    // A new lease can arrive over SSE before the peer map is published.
    // A missing peer is never evidence of a direct connection.
    internal static bool AwaitingPeer(bool discover, int attempt, int exitCode, string output, string error) =>
        discover && attempt < 6 && exitCode != 0 &&
        (output + "\n" + error).Trim().Equals("no matching peer", StringComparison.Ordinal);

    private static readonly Regex Pong = new(
        @"^pong from .* \((?<peer>[0-9a-fA-F:.]+)(?:, \d+)?\) via (?<via>\S+) in (?<ms>\d+(?:\.\d+)?)(?<unit>ms|s)$",
        RegexOptions.CultureInvariant | RegexOptions.NonBacktracking);

    internal static NetworkPath Parse(string address, int exitCode, string output)
    {
        if (exitCode != 0 || !IPAddress.TryParse(address, out var expected)) return Unknown;
        // A first DERP pong may be followed by a direct pong during discovery. Never keep a stale success after a
        // timeout, an unexpected response, a peer relay or a path change.
        string? line = output.Split('\n', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries).LastOrDefault();
        if (line is null) return Unknown;
        var match = Pong.Match(line);
        if (!match.Success || !IPAddress.TryParse(match.Groups["peer"].Value, out var peer) || !expected.Equals(peer))
            return Unknown;
        string via = match.Groups["via"].Value;
        if (!double.TryParse(match.Groups["ms"].Value, NumberStyles.Float, CultureInfo.InvariantCulture, out double ms))
            return Unknown;
        if (match.Groups["unit"].Value == "s") ms *= 1000;
        if (ms is < 0 or > 60000) return Unknown;
        int latency = (int)Math.Round(ms);
        if (via.StartsWith("DERP(", StringComparison.OrdinalIgnoreCase) && via.EndsWith(')'))
            return new(false, via[5..^1], latency);
        if (!IPEndPoint.TryParse(via, out var endpoint) || !string.Equals(via, endpoint.ToString(), StringComparison.OrdinalIgnoreCase) || endpoint.Port <= 0 ||
            endpoint.Address.Equals(IPAddress.Any) || endpoint.Address.Equals(IPAddress.IPv6Any))
            return Unknown;
        return new(true, null, latency);
    }

    internal void RequireDirect()
    {
        if (!Direct)
            throw new DirectPathException(Relay is null
                ? "暂时无法确认两台设备已直连。请检查两端网络和 UDP 连通性后重试。"
                : "当前只能通过中继连接。Desk Remote 仅支持直连，请更换网络后重试。", Relay);
    }
}

internal static class ClientPolicy
{
    // A running service with no fresh state may already own the stream port. Only
    // an explicit "unregistered" snapshot permits the tray app to take it over.
    internal static bool CanHostInTray(uint serviceStatus, bool? serviceRegistered) =>
        serviceStatus is 0 or 1 || serviceStatus == 4 && serviceRegistered == false;

    /// <summary>
    /// Whether to turn on start-at-login for this user now: once, the first time the installed single-file EXE runs
    /// with this PC bound as a host, so a colleague who reboots does not silently disappear. Never for the managed
    /// MSI (its administrator decides), never over an existing choice (<paramref name="decided"/>), and never over a
    /// foreign Run entry (<paramref name="current"/> null).
    /// </summary>
    internal static bool EnableLoginStartupByDefault(bool installedExe, bool managedMsi, bool hostBound, bool? current,
        bool decided) => installedExe && !managedMsi && hostBound && !decided && current == false;

    /// <summary>The default is spent once it was applied, or once the user's setting is already on.</summary>
    internal static bool LoginStartupDecided(bool decided, bool? current, bool applied) =>
        decided || applied || current == true;

    internal static bool? LoginStartupSetting(object? stored, string command) =>
        stored is null ? false : stored is string text &&
            string.Equals(text, command, StringComparison.OrdinalIgnoreCase) ? true : null;

    internal static (int MinWidth, int MinHeight, int Width, int Height) WindowBounds(int width, int height, int dpi)
    {
        int Scaled(int logical) => (int)Math.Round(logical * dpi / 96.0);
        return (Math.Min(width, Scaled(780)), Math.Min(height, Scaled(480)),
            Math.Min(width, Scaled(990)), Math.Min(height, Scaled(705)));
    }

    // Accept the grouped display/copy format without turning an invalid paste into a different target.
    internal static string? DeviceCode(string? input)
    {
        if (string.IsNullOrWhiteSpace(input)) return null;
        string digits = string.Concat(input.Where(ch => !char.IsWhiteSpace(ch) && ch != '-'));
        return digits.Length == 9 && digits[0] != '0' && digits.All(char.IsAsciiDigit) ? digits : null;
    }

    internal static string DisplayCode(string code) =>
        DeviceCode(code) is { } value ? $"{value[..3]} {value[3..6]} {value[6..]}" : "等待设备码";

    internal static string? TargetIssue(string? input, string? own, string password)
    {
        if (DeviceCode(input) is not { } target) return "请输入对方的 9 位设备码。";
        if (target == DeviceCode(own)) return "这是本机设备码，请输入另一台电脑的设备码。";
        if (password.Trim().Length is < 6 or > 64) return "请输入对方的连接密码或一次性临时密码（至少 6 位）。";
        return null;
    }

    internal static ConnectStep NextStep(bool forceUpgrade, bool ready, bool repair, bool authorized) =>
        forceUpgrade ? ConnectStep.Upgrade : repair ? ConnectStep.Repair : !ready ? ConnectStep.Setup :
        !authorized ? ConnectStep.SignIn : ConnectStep.Connect;

    internal static string? ConnectionHint(string? reason) => reason switch
    {
        "BAD_CREDENTIALS" => "请核对设备码和连接密码。跨组织连接请让对方在「临时协助」中生成新密码。",
        "CONTROLLER_UNAUTHORIZED" or "CONTROLLER_DISABLED" => "控制端授权已失效或被暂停。请重新登录，或联系管理员恢复权限。",
        "DIRECT_REQUIRED" => "两台设备未能建立直连。请换用允许 UDP 的网络后重试。",
        "NETWORK_NOT_CONFIGURED" => "服务端尚未启用自动组网，请联系管理员。",
        "SESSION_EXPIRED" => "本次连接已过期，请重新发起连接。",
        _ => null
    };

    internal static bool ControllerRejected(string? code) => code is "CONTROLLER_UNAUTHORIZED" or "CONTROLLER_DISABLED";

    internal static void CheckHostReplacement(bool fileExists,
        (string Server, string Id, string Credential)? existing, (string Server, string Id, string Credential) requested)
    {
        if (!fileExists) return;
        if (existing is null)
            throw new InvalidDataException("无法验证已保存的无人值守登记。原文件已保留，请联系管理员检查。");
        if (existing.Value != requested)
            throw new InvalidOperationException("检测到另一份无人值守登记，已保留原设备身份。请联系管理员核对服务地址和设备。");
    }

    internal static string VersionRoute(string version, bool? managedMsi) =>
        $"v1/client/version?platform=windows&version={Uri.EscapeDataString(version)}" +
        (managedMsi switch { true => "&package=msi", false => "&package=exe", null => "" });

    internal static bool PolicyUpdateAvailable(string current, string latest, bool enabled, bool forced) =>
        forced || enabled && Version.TryParse(current, out var installed) &&
            Version.TryParse(latest, out var available) && available > installed;

    internal static string StartupSummary(IEnumerable<string> lines)
    {
        // Copy allow-listed categories only. The daemon log can contain addresses, login URLs and user paths.
        var warnings = new HashSet<string>();
        foreach (var line in lines)
        {
            bool Has(string value) => line.Contains(value, StringComparison.OrdinalIgnoreCase);
            if (Has("Access is denied") || Has("拒绝访问")) warnings.Add("访问被拒绝");
            if (Has("Error creating interface")) warnings.Add("虚拟网卡创建失败");
            if (Has("already exists")) warnings.Add("已有同名组件");
            if (Has("certificate") || Has("x509")) warnings.Add("证书问题");
            if (Has("timed out") || Has("timeout")) warnings.Add("连接超时");
            if (Has("NeedsLogin")) warnings.Add("等待组网授权");
        }
        return warnings.Count == 0 ? "启动日志无已知问题标记" : string.Join("、", warnings);
    }

    internal static Uri UpdateUri(string url)
    {
        if (!Uri.TryCreate(url.Trim(), UriKind.Absolute, out var uri) || uri.Scheme != Uri.UriSchemeHttps ||
            uri.UserInfo.Length != 0 || uri.Fragment.Length != 0)
            throw new InvalidOperationException("更新下载地址必须使用 HTTPS。");
        return uri;
    }

    internal static string UpdateExtension(Uri uri, bool managedMsi)
    {
        string extension = managedMsi ? ".msi" : ".exe";
        if (!uri.AbsolutePath.EndsWith(extension, StringComparison.OrdinalIgnoreCase))
            throw new InvalidOperationException($"当前安装方式需要 {extension} 更新包，请核对更新地址或联系管理员。");
        return extension;
    }

    internal static bool ValidUpgradeVersion(Version current, Version incoming, string target)
    {
        if (!Version.TryParse(target.TrimStart('v', 'V'), out var expected) || expected.Build < 0) return false;
        return incoming > current && incoming.Major == expected.Major && incoming.Minor == expected.Minor &&
            incoming.Build == expected.Build;
    }

    // A stopped or starting node can reconnect using its existing identity. A
    // NeedsLogin node needs a ticket, but never point an existing profile at a
    // different coordinator, even if another deployment uses the same tag.
    internal static bool RequiresNetworkTicket(bool own, bool other, string? backend, Uri origin, string? controlUrl)
    {
        if (other || (!own && backend == "Running"))
            throw new InvalidOperationException("Desk Remote 后台服务已绑定其他设备身份。");
        if (!own) return true;
        if (backend != "NeedsLogin") return false;
        if (!Uri.TryCreate(controlUrl, UriKind.Absolute, out var configured) ||
            configured.Scheme != Uri.UriSchemeHttps || configured.UserInfo.Length != 0 ||
            configured.Query.Length != 0 || configured.Fragment.Length != 0 || configured != origin)
            throw new InvalidOperationException("本机已登记的组网服务与管理端不匹配，已保留原身份。请核对管理端配置。");
        return true;
    }

    // "version --daemon --json" obtains the version of the running daemon, not just the installed EXE.
    internal static bool DirectComponents(int exitCode, string output)
    {
        if (exitCode != 0) return false;
        try
        {
            using var response = JsonDocument.Parse(output);
            var root = response.RootElement;
            return root.ValueKind == JsonValueKind.Object &&
                root.TryGetProperty("long", out var cli) && cli.ValueKind == JsonValueKind.String &&
                root.TryGetProperty("daemonLong", out var service) && service.ValueKind == JsonValueKind.String &&
                cli.GetString() is { } version && version.EndsWith("-deskremote-direct-only", StringComparison.Ordinal) &&
                version == service.GetString();
        }
        catch (JsonException) { return false; }
    }

    internal static bool AllowsDirectStream(bool? leaseDirect, bool? relayAllowed, bool? streamDirect) =>
        leaseDirect == true && relayAllowed == false && streamDirect == true;

    // Single-file EXEs with a reused marketing version must never share extracted binaries or setup markers.
    internal static string ComponentDirectory(string revision, Guid moduleId) => $"components-{revision}-{moduleId:N}";

    internal static bool UseEmailCode(bool register, string account) => register && account.Contains('@');

    internal static bool ValidCode(string code) => code.Length == 6 && code.All(char.IsAsciiDigit);

    // Disabled on both sides pending end-to-end validation of capture exclusion, local recovery and lock reporting.
    internal static bool SessionControlsEnabled => false;
}

internal enum ConnectStep { Upgrade, Setup, Repair, SignIn, Connect }

internal sealed record AuthOptionsInfo(bool AllowSelfSignup = true, bool EmailPassword = true, bool PhonePassword = true,
    bool? EmailCodeRequired = null, bool? SmsEnabled = null)
{
    internal bool? RequiresCode(string account) => ClientPolicy.UseEmailCode(true, account) ? EmailCodeRequired : SmsEnabled;
}
