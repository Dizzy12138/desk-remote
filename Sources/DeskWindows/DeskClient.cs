using System.Diagnostics;
using System.Net;
using System.Net.Http.Headers;
using System.Net.Security;
using System.Net.Http.Json;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text.Json;

namespace DeskWindows;

internal record Enrollment(string Server, string Invitation, bool Deployment);
internal record Identity(string Server, string Id, string DeviceKey, string ControllerKey, bool Registered);
internal record Device(string Id, string Name, string? Code, string Status, bool Occupied, string? StatusDetail);
internal record StreamLease(string Lease, string Address, string? Pin);
internal record Pairing(string Lease, string Source, string Pin);
internal record Assistance(string Code, string Password, long Expires);

internal sealed class DeskClient
{
    internal static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web);
    internal static readonly string Data = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "DeskRemote");
    private static readonly string IdentityFile = Path.Combine(Data, "identity.dpapi");
    private static readonly HttpClient Http = new(new HttpClientHandler
    {
        AllowAutoRedirect = false,
        ServerCertificateCustomValidationCallback = (request, certificate, chain, errors) =>
        {
            if (errors == SslPolicyErrors.None) return true;
            if (errors != SslPolicyErrors.RemoteCertificateChainErrors || certificate is null ||
                request.RequestUri?.GetLeftPart(UriPartial.Authority) != Installation.PilotOrigin()?.GetLeftPart(UriPartial.Authority))
                return false;
            using var ca = Installation.PilotCertificate();
            if (ca is null) return false;
            using var trusted = new X509Chain();
            trusted.ChainPolicy.TrustMode = X509ChainTrustMode.CustomRootTrust;
            trusted.ChainPolicy.CustomTrustStore.Add(ca);
            trusted.ChainPolicy.ApplicationPolicy.Add(new Oid("1.3.6.1.5.5.7.3.1"));
            trusted.ChainPolicy.RevocationMode = X509RevocationMode.NoCheck;
            if (chain is not null)
                foreach (var element in chain.ChainElements) trusted.ChainPolicy.ExtraStore.Add(element.Certificate);
            return trusted.Build(certificate);
        }
    }) { Timeout = TimeSpan.FromSeconds(20) };
    private static readonly HttpMethod Patch = new("PATCH");

    internal Identity? Local { get; private set; }
    internal bool Registered => Local?.Registered == true;

    internal DeskClient()
    {
        if (File.Exists(IdentityFile))
        {
            var bytes = ProtectedData.Unprotect(File.ReadAllBytes(IdentityFile), null, DataProtectionScope.CurrentUser);
            Local = JsonSerializer.Deserialize<Identity>(bytes, Json) ?? throw new InvalidDataException("本机登记文件无法读取。");
        }
    }

    internal static string RandomKey() => Convert.ToHexString(RandomNumberGenerator.GetBytes(32)).ToLowerInvariant();

    internal static Uri SecureServer(string value)
    {
        if (!Uri.TryCreate(value, UriKind.Absolute, out var uri) || uri.Scheme != "https" ||
            uri.AbsolutePath != "/" || uri.UserInfo.Length != 0 || uri.Query.Length != 0 || uri.Fragment.Length != 0 ||
            uri.IsLoopback) throw new InvalidOperationException("需要此 Windows 可访问的 HTTPS 服务地址。Mac 上的 127.0.0.1 无法跨机使用。");
        return uri;
    }

    internal async Task Enroll(Enrollment profile)
    {
        var origin = SecureServer(profile.Server).AbsoluteUri;
        if (!profile.Deployment || string.IsNullOrWhiteSpace(profile.Invitation))
            throw new InvalidDataException("请选择后台下载的跨平台登记配置。");
        if (Local is not null && Local.Server != origin)
            throw new InvalidOperationException("本机已登记到其他管理服务。");
        if (Registered) return;
        var identity = Local ?? new Identity(origin, Guid.NewGuid().ToString(), RandomKey(), RandomKey(), false);
        Save(identity);
        var response = await Send(HttpMethod.Post, "v1/deploy", body: new
        {
            profile.Invitation, credential = identity.DeviceKey, controllerKey = identity.ControllerKey,
            identity.Id, name = Environment.MachineName
        });
        if (response.GetProperty("id").GetString() != identity.Id) throw new InvalidDataException("登记返回了无效设备身份。");
        Save(identity with { Registered = true });
    }

    private void Save(Identity identity)
    {
        Directory.CreateDirectory(Data);
        var bytes = ProtectedData.Protect(JsonSerializer.SerializeToUtf8Bytes(identity, Json), null, DataProtectionScope.CurrentUser);
        var temporary = IdentityFile + ".new";
        File.WriteAllBytes(temporary, bytes);
        File.Move(temporary, IdentityFile, overwrite: true);
        Local = identity;
    }

    internal async Task<JsonElement> Send(HttpMethod method, string route, string? key = null, object? body = null)
    {
        using var request = new HttpRequestMessage(method, new Uri(SecureServer(Local!.Server), route));
        if (key is not null) request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", key);
        if (body is not null) request.Content = JsonContent.Create(body, options: Json);
        using var response = await Http.SendAsync(request);
        var payload = await response.Content.ReadFromJsonAsync<JsonElement>();
        if (!response.IsSuccessStatusCode)
            throw new InvalidOperationException(payload.TryGetProperty("message", out var message)
                ? message.GetString() : $"管理服务返回 HTTP {(int)response.StatusCode}。");
        return payload;
    }

    internal Task<JsonElement> Host(HttpMethod method, string route, object? body = null) => Send(method, route, Local!.DeviceKey, body);
    internal Task<JsonElement> Control(HttpMethod method, string route, object? body = null) => Send(method, route, Local!.ControllerKey, body);
    internal async Task<string> Code() => (await Host(HttpMethod.Get, "v1/local-device")).GetProperty("code").GetString()!;
    internal async Task<string> Password() => (await Host(HttpMethod.Post, "v1/connection-password")).GetProperty("password").GetString()!;
    internal async Task<Assistance> GenerateAssistance() =>
        (await Host(HttpMethod.Post, "v1/assistance-password")).Deserialize<Assistance>(Json)
            ?? throw new InvalidDataException("未能生成临时密码。");
    internal async Task<Device[]> Devices() => (await Control(HttpMethod.Get, "v1/devices")).Deserialize<Device[]>(Json) ?? [];
    internal async Task<StreamLease> Acquire(string? id, string code, string password)
    {
        var payload = id is null
            ? await Control(HttpMethod.Post, "v1/direct-session", new { code, password })
            : await Control(HttpMethod.Post, $"v1/devices/{Guid.Parse(id):D}/session");
        return payload.Deserialize<StreamLease>(Json) ?? throw new InvalidDataException("会话未创建。");
    }

    internal Task Heartbeat(string? issue, string? address) =>
        Host(HttpMethod.Post, "v1/heartbeat", new { ready = issue is null, address, healthReason = issue });
    internal Task Complete(string lease) => Control(HttpMethod.Post, $"v1/sessions/{Guid.Parse(lease):D}/pairing-complete");
    internal Task Renew(string lease) => Control(Patch, $"v1/sessions/{Guid.Parse(lease):D}");
    internal Task Release(string lease) => Control(HttpMethod.Delete, $"v1/sessions/{Guid.Parse(lease):D}");

    internal static bool TailnetAddress(string? address) =>
        IPAddress.TryParse(address, out var ip) && ip.AddressFamily == AddressFamily.InterNetwork &&
        ip.GetAddressBytes() is [100, >= 64 and <= 127, _, _];

    internal static string Vendor(string component, string binary) =>
        Path.Combine(Installation.Components, component, binary);

    internal static Process Launch(string binary, IEnumerable<string> args, bool capture = false)
    {
        if (!File.Exists(binary)) throw new FileNotFoundException($"缺少 {Path.GetFileName(binary)}。请重新下载 Desk Remote。");
        var info = new ProcessStartInfo(binary)
        {
            UseShellExecute = false, CreateNoWindow = true, WorkingDirectory = Path.GetDirectoryName(binary)!,
            RedirectStandardOutput = capture, RedirectStandardError = capture
        };
        foreach (string arg in args) info.ArgumentList.Add(arg);
        return Process.Start(info) ?? throw new InvalidOperationException("无法启动连接组件。");
    }

    internal static async Task<(int ExitCode, string Output, string Error)> Run(string binary, IEnumerable<string> args, int seconds = 15)
    {
        using Process process = Launch(binary, args, capture: true);
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(seconds));
        var output = process.StandardOutput.ReadToEndAsync(timeout.Token);
        var drainErrors = process.StandardError.ReadToEndAsync(timeout.Token);
        try
        {
            await process.WaitForExitAsync(timeout.Token);
            return (process.ExitCode, await output, await drainErrors);
        }
        catch (OperationCanceledException)
        {
            if (!process.HasExited) process.Kill(entireProcessTree: true);
            throw new TimeoutException($"{Path.GetFileName(binary)} 响应超时。");
        }
    }
}
