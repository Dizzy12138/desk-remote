using System.Text;
using System.Text.Json;

namespace DeskWindows;

/// <summary>
/// Plain-language reading of <c>tailscale netcheck --format=json</c> (tailscale v1.106 <c>net/netcheck.Report</c>,
/// marshalled without JSON tags, so the keys are the Go field names). Desk Remote is direct-only: there is no relay
/// to fall back to, so the person needs to know which side of the network to change.
/// </summary>
internal sealed record NetworkDiagnosis(
    bool Completed,
    bool? Udp,
    bool? SymmetricNat,
    string? PublicV4,
    string? PublicV6,
    bool CaptivePortal,
    string? Failure = null)
{
    internal const string UdpBlocked = "当前网络屏蔽了 UDP，无法建立点对点直连。";
    internal const string SymmetricNatText = "检测到对称 NAT（常见于公司网络或运营商级 NAT），对方在同类网络时通常无法直连。";
    internal const string NoPublicAddress = "未检测到可用的公网 IPv4 或 IPv6 地址。";
    internal const string CaptivePortalText = "当前网络可能需要先在浏览器中登录（如酒店、机场或访客 Wi-Fi）。";

    internal static NetworkDiagnosis ServiceUnavailable { get; } = new(false, null, null, null, null, false,
        "本机组网服务未运行或版本不符。请先点「修复组网」，再重新检测。");

    internal static NetworkDiagnosis Failed(string reason) => new(false, null, null, null, null, false, reason);

    /// <summary>True when nothing in the report explains a failed direct path on this side.</summary>
    internal bool LocalLooksGood => Completed && Udp == true && SymmetricNat != true && !CaptivePortal &&
        (PublicV4 is not null || PublicV6 is not null);

    internal static NetworkDiagnosis FromNetcheck(int exitCode, string output)
    {
        // The CLI prints a warning about JSON stability to stderr, but be tolerant of anything before the object.
        int start = output.IndexOf('{');
        if (start < 0)
            return Failed(exitCode == 0 ? "网络检测没有返回结果。" : $"网络检测未完成（代码 {exitCode}）。");
        try
        {
            using var document = JsonDocument.Parse(output.AsMemory(start));
            var root = document.RootElement;
            if (root.ValueKind != JsonValueKind.Object) return Failed("网络检测结果格式无法识别。");
            return new NetworkDiagnosis(true,
                Flag(root, "UDP"),
                Flag(root, "MappingVariesByDestIP"),
                Address(root, "GlobalV4"),
                Address(root, "GlobalV6"),
                Flag(root, "CaptivePortal") == true);
        }
        catch (JsonException)
        {
            return Failed("网络检测结果格式无法识别。");
        }
    }

    // Go bools are JSON booleans; opt.Bool is true, false or null (unknown).
    private static bool? Flag(JsonElement root, string name) =>
        root.TryGetProperty(name, out var value) ? value.ValueKind switch
        {
            JsonValueKind.True => true,
            JsonValueKind.False => false,
            JsonValueKind.String when value.GetString() == "true" => true,
            JsonValueKind.String when value.GetString() == "false" => false,
            _ => null,
        } : null;

    // netip.AddrPort marshals as "ip:port", or "" when nothing was observed.
    private static string? Address(JsonElement root, string name) =>
        root.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.String &&
        value.GetString() is { Length: > 0 } text && System.Net.IPEndPoint.TryParse(text, out _) ? text : null;

    internal IReadOnlyList<string> Findings
    {
        get
        {
            var findings = new List<string>();
            if (!Completed)
            {
                findings.Add(Failure ?? "无法完成网络检测。");
                return findings;
            }
            if (CaptivePortal) findings.Add(CaptivePortalText);
            if (Udp == false) findings.Add(UdpBlocked);
            if (SymmetricNat == true) findings.Add(SymmetricNatText);
            if (Udp != false && PublicV4 is null && PublicV6 is null) findings.Add(NoPublicAddress);
            if (findings.Count == 0)
            {
                string address = PublicV4 is not null && PublicV6 is not null ? "IPv4 与 IPv6"
                    : PublicV4 is not null ? "IPv4" : "IPv6";
                findings.Add(SymmetricNat is null
                    ? $"本机 UDP 正常，已取得公网 {address} 地址；NAT 类型未能完全确认。"
                    : $"本机 UDP 正常，已取得公网 {address} 地址，NAT 类型适合直连。");
            }
            return findings;
        }
    }

    internal IReadOnlyList<string> Advice
    {
        get
        {
            var advice = new List<string>();
            if (LocalLooksGood)
                advice.Add("本机网络未发现问题，请让对方也在 Desk Remote 设置中点「网络检测」，并检查对方网络。");
            if (!Completed && Failure == ServiceUnavailable.Failure)
                advice.Add("点击「修复组网」后重试连接。");
            if (CaptivePortal) advice.Add("先在浏览器中完成网络登录，再重试连接。");
            advice.Add("换一个网络再试，例如临时改用手机热点。");
            advice.Add("请网络管理员放行出站 UDP（例如端口 41641）和 STUN（UDP 3478）。");
            advice.Add("两台电脑都需要开机联网并运行 Desk Remote。Desk Remote 只走直连，不经中转服务器。");
            return advice;
        }
    }

    internal string Report(string? headline = null)
    {
        var text = new StringBuilder();
        if (!string.IsNullOrWhiteSpace(headline)) text.AppendLine(headline.Trim()).AppendLine();
        text.AppendLine("本机网络检测：");
        foreach (var finding in Findings) text.Append("• ").AppendLine(finding);
        text.AppendLine().AppendLine("建议：");
        int index = 1;
        foreach (var item in Advice) text.Append(index++).Append(". ").AppendLine(item);
        return text.ToString().TrimEnd();
    }
}

/// <summary>Raised when a path could not be proven direct (no pong, or only a relay pong).</summary>
internal sealed class DirectPathException(string message, string? relay) : InvalidOperationException(message)
{
    internal string? Relay { get; } = relay;
}

internal static class DirectFailure
{
    /// <summary>A failure that a network diagnosis can explain: no direct path between the two devices.</summary>
    internal static bool Explains(Exception? error) => error switch
    {
        null => false,
        DirectPathException => true,
        DeskApiException api => api.Code == "DIRECT_REQUIRED",
        AggregateException aggregate => aggregate.InnerExceptions.Any(Explains),
        _ => Explains(error.InnerException),
    };
}

/// <summary>Text written to %ProgramData%\DeskRemote\msi-error.log by the privileged maintenance entry point.</summary>
internal static class MaintenanceLog
{
    internal const int MaxDetail = 4000;

    internal static string Entry(DateTimeOffset time, string level, string action, string message) =>
        $"{time:yyyy-MM-ddTHH:mm:ss.fffzzz} [{level}] {action}: {message.Trim()}{Environment.NewLine}";

    /// <summary>The exception type, message, HRESULT and every inner exception, then a trimmed stack trace.</summary>
    internal static string Describe(Exception error)
    {
        var text = new StringBuilder();
        void Append(Exception current, int depth)
        {
            if (depth > 8) return;
            string indent = new(' ', depth * 2);
            text.Append(indent).Append(current.GetType().FullName).Append(": ").Append(current.Message.Trim())
                .Append(" (HRESULT 0x").Append(current.HResult.ToString("X8")).Append(')');
            if (current is System.ComponentModel.Win32Exception native) text.Append(" Win32 ").Append(native.NativeErrorCode);
            text.AppendLine();
            if (current is AggregateException aggregate)
            {
                foreach (var inner in aggregate.InnerExceptions) Append(inner, depth + 1);
            }
            else if (current.InnerException is { } inner) Append(inner, depth + 1);
        }
        Append(error, 0);
        if (error.StackTrace is { } stack)
            text.AppendLine(stack.Length > MaxDetail ? stack[..MaxDetail] : stack);
        return text.ToString().TrimEnd();
    }

    /// <summary>Exit codes for Windows Installer's log: never 0 for a failure, and 1603 only when nothing better is known.</summary>
    internal static int ExitCode(Exception error) => error switch
    {
        UnauthorizedAccessException => 5,
        TimeoutException => 1460,
        System.ComponentModel.Win32Exception { NativeErrorCode: > 0 } native => native.NativeErrorCode,
        _ => 1603,
    };

    /// <summary>A failed helper process, without echoing a secret that was passed on its command line.</summary>
    internal static string ToolFailure(string tool, int exitCode, string output, string error, string? secret)
    {
        string Clean(string value)
        {
            value = value.Trim();
            if (!string.IsNullOrEmpty(secret)) value = value.Replace(secret, "***", StringComparison.Ordinal);
            return value.Length > MaxDetail ? value[..MaxDetail] + "…" : value;
        }
        var text = new StringBuilder($"{tool} exited with code {exitCode}");
        if (Clean(error) is { Length: > 0 } stderr) text.Append("; stderr: ").Append(stderr);
        if (Clean(output) is { Length: > 0 } stdout) text.Append("; stdout: ").Append(stdout);
        return text.ToString();
    }
}
