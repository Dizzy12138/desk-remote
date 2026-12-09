using System.Diagnostics;
using System.Net;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Net.Security;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text.Json;

namespace DeskWindows;

internal record Enrollment(string Server, string Invitation, bool Deployment = false, bool? HostOnly = true, string? Mode = null);

internal record Identity(
    string Server,
    string Id,
    string DeviceKey,
    string? ControllerKey,
    bool Registered,
    string? ControllerServer = null,
    string? AccountLabel = null
);

internal record AuthOptionsInfo(bool AllowSelfSignup = true, bool EmailPassword = true, bool PhonePassword = true, bool SmsEnabled = false);

internal record DirectAuthUser(string Id, string? Email, string? Phone, string Name, string Role)
{
    internal string DisplayAccount =>
        !string.IsNullOrWhiteSpace(Phone) ? Phone :
        !string.IsNullOrWhiteSpace(Email) ? Email : Name;
}

internal record DirectProvisionedController(string Id, string Name, string Key, string Server);
internal record DirectHostEnrollment(string Ticket, string Link, long Expires, string Server);
internal record DirectAuthOutcome(DirectAuthUser User, DirectProvisionedController? Controller, DirectHostEnrollment? HostEnrollment);

internal record DisplayInfo(int Index, string? Name, int Width, int Height, bool Primary = false)
{
    public override string ToString()
    {
        string label = string.IsNullOrWhiteSpace(Name) ? $"显示器 {Index + 1}" : Name;
        return $"{label} ({Width}×{Height}{(Primary ? " · 主屏" : "")})";
    }
}

internal record SessionCapabilities(bool Clipboard = true, bool FileTransfer = true, int MaxFileTransferMb = 50);
internal record ClipboardState(int Sequence, string? Direction, string? Text, bool Unchanged = false);
internal record TransferredFile(string Id, string Direction, string Name, long Size, string Sha256, long CreatedAt);

internal record Device(
    string Id,
    string Name,
    string? Code,
    string Status,
    bool Occupied,
    string? StatusDetail,
    bool Unattended = false,
    DisplayInfo[]? Displays = null
);

internal record StreamLease(
    string Lease,
    string? State,
    string? Address,
    string? Pin,
    long? Expires = null,
    int DisplayIndex = 0,
    DisplayInfo[]? Displays = null,
    SessionCapabilities? Capabilities = null,
    StreamNegotiation? Stream = null
);

/// <summary>One rung of the stream quality ladder negotiated by the server.</summary>
internal record StreamProfile(string Tier, int Width, int Height, int Fps, string Codec, int BitrateKbps);

/// <summary>Server-negotiated profiles for a direct (peer-to-peer) path and for a relayed path.</summary>
internal record StreamNegotiation(string Quality, string Codec, StreamProfile Direct, StreamProfile Relay);

internal record Pairing(string Lease, string Source, string Pin);
internal record Assistance(string Code, string Password, long Expires);

internal record HostSessionInfo(
    string Lease,
    string ControllerName,
    string ControllerOrgName,
    bool External,
    string Method,
    long? Expires,
    long? StartedAt,
    int DisplayIndex = 0
)
{
    internal string DisplayCaller =>
        string.IsNullOrWhiteSpace(ControllerOrgName) ? ControllerName : $"{ControllerOrgName} · {ControllerName}";
}

internal record LocalDeviceInfo(
    string Code,
    string? StatusDetail,
    string? HealthReason,
    HostSessionInfo? PendingSession,
    HostSessionInfo? ActiveSession
);

internal record UpdateInfo(
    bool Enabled,
    string LatestVersion,
    string MinVersion,
    bool UpdateAvailable,
    bool ForceUpdate,
    string? DownloadUrl,
    string? Notes
);

internal record ControllerApprovalDraft(string Server, string PendingKey, string Code, long Expires, Uri ApprovalUrl);

internal record HostEventEnvelope(
    string? Type,
    LocalDeviceInfo LocalDevice,
    Pairing? PairingJob,
    string? Lease = null,
    int? DisplayIndex = null,
    int? Sequence = null,
    string? Direction = null,
    string? FileId = null,
    string? Name = null
);

internal static class EnrollmentLink
{
    internal static Enrollment Parse(string raw)
    {
        if (!Uri.TryCreate(raw?.Trim(), UriKind.Absolute, out var uri) ||
            !string.Equals(uri.Scheme, "deskremote", StringComparison.OrdinalIgnoreCase) ||
            !string.Equals(uri.Host, "enroll", StringComparison.OrdinalIgnoreCase))
            throw new InvalidDataException("请输入有效的 deskremote://enroll 登记链接。");

        var query = ParseQuery(uri.Query);
        if (!query.TryGetValue("server", out var server) || string.IsNullOrWhiteSpace(server) ||
            !query.TryGetValue("ticket", out var ticket) || !ValidTicket(ticket))
            throw new InvalidDataException("登记链接缺少有效的服务地址或票据。");

        _ = DeskClient.SecureServer(server);
        string mode = query.TryGetValue("mode", out var m) && !string.IsNullOrWhiteSpace(m)
            ? m.ToLowerInvariant() : "invite";
        if (mode is not ("invite" or "deploy" or "controller")) mode = "invite";
        return new Enrollment(server, ticket, Deployment: mode == "deploy", HostOnly: true, Mode: mode);
    }

    private static Dictionary<string, string> ParseQuery(string query)
    {
        var result = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        foreach (string part in query.TrimStart('?').Split('&', StringSplitOptions.RemoveEmptyEntries))
        {
            int eq = part.IndexOf('=');
            if (eq <= 0) continue;
            result[Uri.UnescapeDataString(part[..eq])] = Uri.UnescapeDataString(part[(eq + 1)..]);
        }
        return result;
    }

    internal static bool ValidTicket(string value) =>
        value.Length is >= 32 and <= 128 &&
        value.All(ch => char.IsAsciiLetterOrDigit(ch) || ch is '-' or '_');
}

internal sealed class DeskClient
{
    internal const string ClientPlatform = "windows";
    internal const string OfficialServer = "https://183.195.251.174:44205";
    private const string PinnedBootstrapCertSha256 = "F66D8380DE5C03468C3CCC7AC32F9398D64CB7CA4031B731C194E07719C50EF8";
    private const string PinnedBootstrapPublicKeySha256 = "FABF4CE9C9EE1B172A8FB5E4E5BFF68EF8736C589C832F99C500C25D38884215";
    private static readonly HashSet<string> PinnedBootstrapHosts = new(StringComparer.OrdinalIgnoreCase)
    {
        "183.195.251.174",
        "remote.aifansuper.com",
        "mesh.remote.aifansuper.com",
        "derp.remote.aifansuper.com"
    };

    internal static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web);
    internal static readonly string Data = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "DeskRemote");
    internal static readonly string MachineData = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "DeskRemote");
    private static readonly string IdentityFile = Path.Combine(Data, "identity.dpapi");
    private static readonly string MachineIdentityFile = Path.Combine(MachineData, "host-identity.dpapi");
    private readonly bool machineScopeOnly;

    private static HttpClientHandler CreateHttpHandler() => new()
    {
        AllowAutoRedirect = false,
        ServerCertificateCustomValidationCallback = (request, certificate, chain, errors) =>
        {
            if (errors == SslPolicyErrors.None) return true;
            if (certificate is not null &&
                request.RequestUri?.Host is { } reqHost &&
                PinnedBootstrapHosts.Contains(reqHost))
            {
                string sha256 = certificate.GetCertHashString(HashAlgorithmName.SHA256);
                if (string.Equals(sha256, PinnedBootstrapCertSha256, StringComparison.OrdinalIgnoreCase))
                    return true;
                if (certificate is X509Certificate2 x509 && x509.GetRSAPublicKey() is { } rsa)
                {
                    using (rsa)
                    {
                        string keySha = Convert.ToHexString(SHA256.HashData(rsa.ExportRSAPublicKey()));
                        if (string.Equals(keySha, PinnedBootstrapPublicKeySha256, StringComparison.OrdinalIgnoreCase))
                            return true;
                    }
                }
            }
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
    };

    private static readonly HttpClient Http = new(CreateHttpHandler()) { Timeout = TimeSpan.FromSeconds(20) };
    private static readonly HttpClient StreamHttp = new(CreateHttpHandler()) { Timeout = Timeout.InfiniteTimeSpan };
    private static readonly HttpMethod Patch = new("PATCH");

    internal Identity? Local { get; private set; }
    internal bool Registered => Local?.Registered == true && !string.IsNullOrEmpty(Local.DeviceKey);
    internal bool HasController => !string.IsNullOrEmpty(Local?.ControllerKey) && !string.IsNullOrEmpty(ControllerOrigin);
    internal string? HostOrigin => Registered ? Local?.Server : null;
    internal string? ControllerOrigin => Local?.ControllerServer ?? (!string.IsNullOrEmpty(Local?.ControllerKey) ? Local?.Server : null);
    internal string? AnyOrigin => HostOrigin ?? ControllerOrigin ?? Installation.ReadManagedPolicy().Server ?? OfficialServer;
    internal string? AccountLabel => Local?.AccountLabel;

    internal DeskClient(bool machineScopeOnly = false)
    {
        this.machineScopeOnly = machineScopeOnly;
        ReloadIdentity();
    }

    internal void ReloadIdentity()
    {
        // A machine identity is only trusted from the protected folder: in a folder standard users can write to it
        // could have been planted to point the SYSTEM service at someone else's server.
        Identity? machineHost = MachineSecurity.IsPrivateDirectory(MachineData)
            ? TryReadIdentity(MachineIdentityFile, DataProtectionScope.LocalMachine)
            : null;
        Identity? userEntry = machineScopeOnly ? null : TryReadIdentity(IdentityFile, DataProtectionScope.CurrentUser);

        if (machineHost is not null && userEntry is not null)
        {
            Local = machineHost.Registered
                ? machineHost with
                {
                    ControllerKey = userEntry.ControllerKey,
                    ControllerServer = userEntry.ControllerServer,
                    AccountLabel = userEntry.AccountLabel
                }
                : userEntry;
        }
        else
        {
            Local = machineHost ?? userEntry;
        }
    }

    /// <summary>
    /// Writes the host identity into the protected machine folder so the LocalSystem service can use it before
    /// sign-in. Only SYSTEM or an elevated process may do this; returns false (and writes nothing) otherwise.
    /// </summary>
    internal bool PromoteHostIdentityToMachineScope()
    {
        if (Local is not { Registered: true } current || !MachineSecurity.IsPrivileged) return false;
        WriteMachineIdentity(new Identity(current.Server, current.Id, current.DeviceKey, null, true, null));
        return true;
    }

    /// <summary>
    /// Exports the host identity (without controller secrets) to a private temporary file for an elevated helper
    /// (<c>--install-machine-identity</c>) to install. The caller deletes the file.
    /// </summary>
    internal string ExportHostIdentityForElevation()
    {
        if (Local is not { Registered: true } current) throw new InvalidOperationException("请先完成本机被控登记。");
        var hostOnly = new Identity(current.Server, current.Id, current.DeviceKey, null, true, null);
        string path = Path.Combine(Path.GetTempPath(), $"desk-identity-{Guid.NewGuid():N}.dpapi");
        File.WriteAllBytes(path, ProtectedData.Protect(JsonSerializer.SerializeToUtf8Bytes(hostOnly, Json), null,
            DataProtectionScope.LocalMachine));
        return path;
    }

    /// <summary>Elevated helper entry point: validates an exported identity and installs it for the service.</summary>
    internal static void InstallMachineIdentity(string exportPath)
    {
        if (!MachineSecurity.IsPrivileged) throw new UnauthorizedAccessException("需要管理员权限。");
        var identity = TryReadIdentity(exportPath, DataProtectionScope.LocalMachine)
            ?? throw new InvalidDataException("无效的本机登记信息。");
        if (!identity.Registered || string.IsNullOrEmpty(identity.DeviceKey) || identity.ControllerKey is not null)
            throw new InvalidDataException("无效的本机登记信息。");
        SecureServer(identity.Server);
        // Rebinding an already installed machine identity to a different server is an explicit admin decision.
        if (TryReadIdentity(MachineIdentityFile, DataProtectionScope.LocalMachine) is { } existing &&
            !string.Equals(existing.Server, identity.Server, StringComparison.OrdinalIgnoreCase))
        {
            AppendMachineLog($"machine identity moved from {existing.Server} to {identity.Server}");
        }
        WriteMachineIdentity(identity);
    }

    private static void WriteMachineIdentity(Identity identity)
    {
        MachineSecurity.EnsurePrivateDirectory(MachineData);
        var encrypted = ProtectedData.Protect(JsonSerializer.SerializeToUtf8Bytes(identity, Json), null, DataProtectionScope.LocalMachine);
        string temp = MachineIdentityFile + ".new";
        File.WriteAllBytes(temp, encrypted);
        File.Move(temp, MachineIdentityFile, overwrite: true);
    }

    private static void AppendMachineLog(string message)
    {
        try { File.AppendAllText(Path.Combine(MachineData, "security.log"), $"{DateTimeOffset.Now:O} {message}{Environment.NewLine}"); }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
    }

    private static Identity? TryReadIdentity(string path, DataProtectionScope scope)
    {
        if (!File.Exists(path)) return null;
        try
        {
            var bytes = ProtectedData.Unprotect(File.ReadAllBytes(path), null, scope);
            return JsonSerializer.Deserialize<Identity>(bytes, Json);
        }
        catch
        {
            return null;
        }
    }

    internal static string RandomKey() => Convert.ToHexString(RandomNumberGenerator.GetBytes(32)).ToLowerInvariant();

    internal static Uri SecureServer(string value)
    {
        string normalized = value.Trim();
        if (!Uri.TryCreate(normalized, UriKind.Absolute, out var uri) || uri.Scheme != "https" ||
            uri.AbsolutePath != "/" || uri.UserInfo.Length != 0 || uri.Query.Length != 0 || uri.Fragment.Length != 0 ||
            uri.IsLoopback)
            throw new InvalidOperationException("需要此 Windows 可访问的 HTTPS 服务地址。本机回环地址 127.0.0.1 无法跨机使用。");
        return uri;
    }

    internal async Task<AuthOptionsInfo> FetchAuthOptions(string serverInput)
    {
        string origin = SecureServer(serverInput).AbsoluteUri;
        return (await SendTo(origin, HttpMethod.Get, "v1/auth/options")).Deserialize<AuthOptionsInfo>(Json)
            ?? new AuthOptionsInfo();
    }

    internal async Task SendSmsCode(string serverInput, string phone, string purpose)
    {
        string origin = SecureServer(serverInput).AbsoluteUri;
        await SendTo(origin, HttpMethod.Post, "v1/auth/sms/send", body: new { phone = phone.Trim(), purpose });
    }

    internal async Task<DirectAuthOutcome> DirectAuthenticate(
        bool register,
        string serverInput,
        string account,
        string? password,
        string? name,
        string? smsCode,
        string? totp,
        string? organization,
        bool bindHost)
    {
        string origin = SecureServer(serverInput).AbsoluteUri;
        var payload = new Dictionary<string, object?>
        {
            ["account"] = account.Trim(),
            ["controllerName"] = Environment.MachineName,
            ["bindHost"] = bindHost
        };
        if (!string.IsNullOrEmpty(password)) payload["password"] = password;
        if (!string.IsNullOrWhiteSpace(smsCode)) payload["smsCode"] = smsCode.Trim();
        if (register)
        {
            if (!string.IsNullOrWhiteSpace(name)) payload["name"] = name.Trim();
        }
        else
        {
            if (!string.IsNullOrWhiteSpace(totp)) payload["totp"] = totp.Trim();
            if (!string.IsNullOrWhiteSpace(organization)) payload["organization"] = organization.Trim().ToLowerInvariant();
        }

        string route = register ? "v1/auth/direct/register" : "v1/auth/direct/login";
        var response = await SendTo(origin, HttpMethod.Post, route, body: payload);
        var outcome = response.Deserialize<DirectAuthOutcome>(Json)
            ?? throw new InvalidDataException("无法解析登录响应。");
        if (outcome.Controller is not { } ctrl || string.IsNullOrWhiteSpace(ctrl.Key))
            throw new InvalidOperationException("当前企业组织要求先在网页后台开启两步验证（2FA），完成后再登录客户端。");

        var current = Local ?? new Identity(origin, Guid.NewGuid().ToString(), RandomKey(), null, false);
        Save(current with
        {
            ControllerKey = ctrl.Key,
            ControllerServer = origin,
            AccountLabel = outcome.User.DisplayAccount
        });

        if (bindHost && outcome.HostEnrollment is { } hostEnroll && !string.IsNullOrWhiteSpace(hostEnroll.Ticket))
        {
            await EnrollHostForDirectAuth(origin, hostEnroll.Ticket);
        }

        return outcome;
    }

    private async Task EnrollHostForDirectAuth(string origin, string ticket)
    {
        bool canRebind = string.IsNullOrWhiteSpace(Installation.ReadManagedPolicy().Server);
        var current = Local!;
        if (Registered && current.Server != origin && !canRebind)
            return;

        async Task DeployWithIdentity(string deviceId, string deviceKey)
        {
            var draft = current with { Server = origin, Id = deviceId, DeviceKey = deviceKey };
            Save(draft);
            var response = await SendTo(origin, HttpMethod.Post, "v1/deploy", body: new
            {
                invitation = ticket,
                credential = deviceKey,
                id = deviceId,
                name = Environment.MachineName
            });
            string confirmedId = response.GetProperty("id").GetString() ?? deviceId;
            Save(draft with { Id = confirmedId, Registered = true });
        }

        bool reuseExisting = Registered && current.Server == origin && !string.IsNullOrEmpty(current.Id) && !string.IsNullOrEmpty(current.DeviceKey);
        string firstId = reuseExisting ? current.Id : Guid.NewGuid().ToString();
        string firstKey = reuseExisting ? current.DeviceKey : RandomKey();

        try
        {
            await DeployWithIdentity(firstId, firstKey);
        }
        catch (DeskApiException ex) when (canRebind && reuseExisting && ex.StatusCode is 403 or 409)
        {
            await DeployWithIdentity(Guid.NewGuid().ToString(), RandomKey());
        }
    }

    internal async Task Enroll(Enrollment profile)
    {
        var origin = SecureServer(profile.Server).AbsoluteUri;
        if (string.IsNullOrWhiteSpace(profile.Invitation))
            throw new InvalidDataException("登记配置缺少有效票据。");

        if (string.Equals(profile.Mode, "controller", StringComparison.OrdinalIgnoreCase))
        {
            string key = RandomKey();
            await SendTo(origin, HttpMethod.Post, "v1/controller-enroll", key, new { invitation = profile.Invitation });
            var baseIdentity = Local ?? new Identity(origin, Guid.NewGuid().ToString(), RandomKey(), null, false);
            Save(baseIdentity with { ControllerKey = key, ControllerServer = origin });
            return;
        }

        if (Registered && Local!.Server != origin)
            throw new InvalidOperationException("本机已登记到其他管理服务。");
        if (Registered) return;

        bool bidirectional = profile.Deployment && profile.HostOnly == false;
        string deviceId = !string.IsNullOrEmpty(Local?.Id) ? Local.Id : Guid.NewGuid().ToString();
        string deviceKey = !string.IsNullOrEmpty(Local?.DeviceKey) ? Local.DeviceKey : RandomKey();
        string? controllerKey = bidirectional ? (Local?.ControllerKey ?? RandomKey()) : Local?.ControllerKey;
        var identity = new Identity(origin, deviceId, deviceKey, controllerKey, false, Local?.ControllerServer, Local?.AccountLabel);
        Save(identity);

        if (profile.Deployment)
        {
            object body = bidirectional
                ? new { profile.Invitation, credential = identity.DeviceKey, controllerKey, identity.Id, name = Environment.MachineName }
                : new { profile.Invitation, credential = identity.DeviceKey, identity.Id, name = Environment.MachineName };
            var response = await SendTo(origin, HttpMethod.Post, "v1/deploy", body: body);
            if (response.GetProperty("id").GetString() != identity.Id)
                throw new InvalidDataException("登记返回了无效设备身份。");
            bool hostOnly = !response.TryGetProperty("hostOnly", out var ho) || ho.GetBoolean();
            Save(identity with
            {
                Registered = true,
                ControllerKey = hostOnly ? Local?.ControllerKey : controllerKey,
                ControllerServer = hostOnly ? Local?.ControllerServer : origin
            });
        }
        else
        {
            var response = await SendTo(origin, HttpMethod.Post, "v1/enroll", body: new
            {
                invitation = profile.Invitation, credential = identity.DeviceKey, identity.Id, name = Environment.MachineName
            });
            string enrolledId = response.GetProperty("id").GetString() ?? identity.Id;
            Save(identity with { Id = enrolledId, Registered = true });
        }
    }

    internal async Task<ControllerApprovalDraft> BeginControllerSignIn(string serverInput)
    {
        var uri = SecureServer(serverInput);
        string origin = uri.AbsoluteUri;
        string pendingKey = RandomKey();
        var response = await SendTo(origin, HttpMethod.Post, "v1/controller-request", pendingKey, new
        {
            name = Environment.MachineName
        });
        string code = response.GetProperty("code").GetString()!;
        long expires = response.GetProperty("expires").GetInt64();
        var approvalUrl = new Uri(uri, $"admin#approve={code}");
        return new ControllerApprovalDraft(origin, pendingKey, code, expires, approvalUrl);
    }

    internal async Task<bool> CompleteControllerSignInIfApproved(ControllerApprovalDraft draft)
    {
        var response = await SendTo(draft.Server, HttpMethod.Get, "v1/controller-request", draft.PendingKey);
        if (response.GetProperty("state").GetString() != "approved") return false;
        var current = Local ?? new Identity(draft.Server, Guid.NewGuid().ToString(), RandomKey(), null, false);
        Save(current with { ControllerKey = draft.PendingKey, ControllerServer = draft.Server });
        return true;
    }

    internal void SignOutController()
    {
        if (Local is null) return;
        Save(Local with { ControllerKey = null, ControllerServer = null, AccountLabel = null });
    }

    internal async Task BindControllerToLocalHostIfPossible()
    {
        if (!Registered || !HasController || Local!.Server != ControllerOrigin) return;
        try
        {
            await Control(HttpMethod.Post, "v1/network/controller/bind-host", new { deviceCredential = Local.DeviceKey });
        }
        catch
        {
            // Non-fatal: controller can still use its own node if host binding is unavailable.
        }
    }

    private void Save(Identity identity)
    {
        Local = identity;
        if (!machineScopeOnly)
        {
            Directory.CreateDirectory(Data);
            var bytes = ProtectedData.Protect(JsonSerializer.SerializeToUtf8Bytes(identity, Json), null, DataProtectionScope.CurrentUser);
            var temporary = IdentityFile + ".new";
            File.WriteAllBytes(temporary, bytes);
            File.Move(temporary, IdentityFile, overwrite: true);
        }
        if (identity.Registered)
        {
            try
            {
                PromoteHostIdentityToMachineScope();
            }
            catch
            {
                if (machineScopeOnly) throw;
            }
        }
    }

    internal static DisplayInfo[] ScreenInventory()
    {
        try
        {
            var screens = Screen.AllScreens;
            if (screens.Length == 0) return [new DisplayInfo(0, "主显示器", 1920, 1080, true)];
            return screens.Select((scr, idx) => new DisplayInfo(
                idx,
                scr.Primary ? "主显示器" : $"显示器 {idx + 1}",
                Math.Max(1, scr.Bounds.Width),
                Math.Max(1, scr.Bounds.Height),
                scr.Primary
            )).Take(16).ToArray();
        }
        catch
        {
            return [new DisplayInfo(0, "主显示器", 1920, 1080, true)];
        }
    }

    internal Task<JsonElement> Send(HttpMethod method, string route, string? key = null, object? body = null) =>
        SendTo(AnyOrigin ?? throw new InvalidOperationException("尚未配置管理服务地址。"), method, route, key, body);

    internal async Task<JsonElement> SendTo(string serverOrigin, HttpMethod method, string route, string? key = null, object? body = null)
    {
        using var request = new HttpRequestMessage(method, new Uri(SecureServer(serverOrigin), route));
        request.Headers.TryAddWithoutValidation("X-Desk-Client-Platform", ClientPlatform);
        request.Headers.TryAddWithoutValidation("X-Desk-Client-Version", Installation.Revision);
        if (key is not null) request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", key);
        if (body is not null) request.Content = JsonContent.Create(body, options: Json);
        using var response = await Http.SendAsync(request);
        var payload = await response.Content.ReadFromJsonAsync<JsonElement>();
        if (!response.IsSuccessStatusCode)
        {
            string? code = payload.ValueKind == JsonValueKind.Object && payload.TryGetProperty("code", out var c) ? c.GetString() : null;
            string text = payload.ValueKind == JsonValueKind.Object && payload.TryGetProperty("message", out var message) && message.GetString() is { } msg
                ? msg : $"管理服务返回 HTTP {(int)response.StatusCode}。";
            throw new DeskApiException(text, (int)response.StatusCode, code);
        }
        return payload;
    }

    internal Task<JsonElement> Host(HttpMethod method, string route, object? body = null) =>
        SendTo(Local!.Server, method, route, Local.DeviceKey, body);

    internal Task<JsonElement> Control(HttpMethod method, string route, object? body = null) =>
        SendTo(ControllerOrigin ?? throw new InvalidOperationException("请先登录控制端账号。"), method, route, Local!.ControllerKey, body);

    internal async Task<LocalDeviceInfo> LocalDeviceStatus() =>
        (await Host(HttpMethod.Get, "v1/local-device")).Deserialize<LocalDeviceInfo>(Json)
            ?? throw new InvalidDataException("无法读取本机设备状态。");

    internal async Task<string> Code() => (await LocalDeviceStatus()).Code;
    internal async Task<string> Password() => (await Host(HttpMethod.Post, "v1/connection-password")).GetProperty("password").GetString()!;
    internal async Task<Assistance> GenerateAssistance() =>
        (await Host(HttpMethod.Post, "v1/assistance-password")).Deserialize<Assistance>(Json)
            ?? throw new InvalidDataException("未能生成临时密码。");

    internal Task DecideHostSession(string lease, bool approve) =>
        Host(HttpMethod.Post, $"v1/host/sessions/{Guid.Parse(lease):D}/decision", new { approve });

    internal Task DisconnectHostSession(string lease) =>
        Host(HttpMethod.Delete, $"v1/host/sessions/{Guid.Parse(lease):D}");

    internal async Task<Device[]> Devices() => (await Control(HttpMethod.Get, "v1/devices")).Deserialize<Device[]>(Json) ?? [];

    internal async Task<StreamLease> Acquire(string? id, string code, string password, int displayIndex = 0, string quality = "auto")
    {
        var payload = id is null
            ? await Control(HttpMethod.Post, "v1/direct-session", new { code, password, displayIndex, quality })
            : await Control(HttpMethod.Post, $"v1/devices/{Guid.Parse(id):D}/session", new { displayIndex, quality });
        return payload.Deserialize<StreamLease>(Json) ?? throw new InvalidDataException("会话未创建。");
    }

    internal Task SwitchDisplay(string lease, int displayIndex) =>
        Control(Patch, $"v1/sessions/{Guid.Parse(lease):D}/display", new { displayIndex });

    internal async Task<int> PushClipboard(string lease, string text, bool asHost = false)
    {
        string route = $"v1/sessions/{Guid.Parse(lease):D}/clipboard";
        var res = asHost
            ? await Host(HttpMethod.Post, route, new { text })
            : await Control(HttpMethod.Post, route, new { text });
        return res.GetProperty("sequence").GetInt32();
    }

    internal async Task<ClipboardState> PullClipboard(string lease, int after = 0, bool asHost = false)
    {
        string route = $"v1/sessions/{Guid.Parse(lease):D}/clipboard?after={after}";
        var res = asHost ? await Host(HttpMethod.Get, route) : await Control(HttpMethod.Get, route);
        return res.Deserialize<ClipboardState>(Json) ?? new ClipboardState(after, null, null, true);
    }

    internal async Task<TransferredFile[]> ListSessionFiles(string lease, bool asHost = false)
    {
        string route = $"v1/sessions/{Guid.Parse(lease):D}/files";
        var res = asHost ? await Host(HttpMethod.Get, route) : await Control(HttpMethod.Get, route);
        return res.GetProperty("files").Deserialize<TransferredFile[]>(Json) ?? [];
    }

    internal async Task<TransferredFile> UploadSessionFile(string lease, string filePath, bool asHost = false)
    {
        var info = new FileInfo(filePath);
        if (!info.Exists || info.Length == 0)
            throw new InvalidDataException("请选择有效的非空文件。");

        string origin = asHost
            ? (HostOrigin ?? throw new InvalidOperationException("本机尚未登记。"))
            : (ControllerOrigin ?? throw new InvalidOperationException("请先登录控制端账号。"));
        string key = asHost
            ? (Local?.DeviceKey ?? throw new InvalidOperationException("本机尚未登记。"))
            : (Local?.ControllerKey ?? throw new InvalidOperationException("请先登录控制端账号。"));

        string shaHex;
        await using (var hashStream = File.OpenRead(filePath))
        {
            byte[] digest = await SHA256.HashDataAsync(hashStream);
            shaHex = Convert.ToHexString(digest).ToLowerInvariant();
        }

        await using var bodyStream = File.OpenRead(filePath);
        using var request = new HttpRequestMessage(HttpMethod.Post, new Uri(SecureServer(origin), $"v1/sessions/{Guid.Parse(lease):D}/files"));
        request.Headers.TryAddWithoutValidation("X-Desk-Client-Platform", ClientPlatform);
        request.Headers.TryAddWithoutValidation("X-Desk-Client-Version", Installation.Revision);
        request.Headers.TryAddWithoutValidation("X-Desk-File-Name", Uri.EscapeDataString(info.Name));
        request.Headers.TryAddWithoutValidation("X-Desk-SHA256", shaHex);
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", key);
        request.Content = new StreamContent(bodyStream);
        request.Content.Headers.ContentType = new MediaTypeHeaderValue("application/octet-stream");

        using var response = await StreamHttp.SendAsync(request);
        var payload = await response.Content.ReadFromJsonAsync<JsonElement>();
        if (!response.IsSuccessStatusCode)
        {
            string? errCode = payload.ValueKind == JsonValueKind.Object && payload.TryGetProperty("code", out var c) ? c.GetString() : null;
            string text = payload.ValueKind == JsonValueKind.Object && payload.TryGetProperty("message", out var m) && m.GetString() is { } msg
                ? msg : $"文件上传失败（HTTP {(int)response.StatusCode}）。";
            throw new DeskApiException(text, (int)response.StatusCode, errCode);
        }
        return payload.Deserialize<TransferredFile>(Json) ?? throw new InvalidDataException("文件上传响应无效。");
    }

    internal async Task DownloadSessionFile(string lease, string fileId, string targetPath, bool asHost = false)
    {
        string origin = asHost
            ? (HostOrigin ?? throw new InvalidOperationException("本机尚未登记。"))
            : (ControllerOrigin ?? throw new InvalidOperationException("请先登录控制端账号。"));
        string key = asHost
            ? (Local?.DeviceKey ?? throw new InvalidOperationException("本机尚未登记。"))
            : (Local?.ControllerKey ?? throw new InvalidOperationException("请先登录控制端账号。"));

        using var request = new HttpRequestMessage(HttpMethod.Get,
            new Uri(SecureServer(origin), $"v1/sessions/{Guid.Parse(lease):D}/files/{Guid.Parse(fileId):D}"));
        request.Headers.TryAddWithoutValidation("X-Desk-Client-Platform", ClientPlatform);
        request.Headers.TryAddWithoutValidation("X-Desk-Client-Version", Installation.Revision);
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", key);

        using var response = await StreamHttp.SendAsync(request, HttpCompletionOption.ResponseHeadersRead);
        if (!response.IsSuccessStatusCode)
        {
            throw new DeskApiException($"文件下载失败（HTTP {(int)response.StatusCode}）。", (int)response.StatusCode);
        }

        string? expectedSha = response.Headers.TryGetValues("X-Desk-SHA256", out var vals)
            ? vals.FirstOrDefault()?.Trim().ToLowerInvariant()
            : null;

        Directory.CreateDirectory(Path.GetDirectoryName(targetPath)!);
        string tempFile = targetPath + ".part";
        try
        {
            await using (var input = await response.Content.ReadAsStreamAsync())
            await using (var output = File.Create(tempFile))
            {
                await input.CopyToAsync(output);
            }
            if (!string.IsNullOrEmpty(expectedSha))
            {
                await using var verifyStream = File.OpenRead(tempFile);
                string actualSha = Convert.ToHexString(await SHA256.HashDataAsync(verifyStream)).ToLowerInvariant();
                if (actualSha != expectedSha)
                    throw new InvalidDataException("下载文件 SHA-256 校验不一致，已拒绝保存。");
            }
            File.Move(tempFile, targetPath, overwrite: true);
        }
        catch
        {
            try { File.Delete(tempFile); } catch { }
            throw;
        }
    }

    internal async Task<StreamLease> PollSession(string lease) =>
        (await Control(HttpMethod.Get, $"v1/sessions/{Guid.Parse(lease):D}")).Deserialize<StreamLease>(Json)
            ?? throw new InvalidDataException("无法读取会话确认状态。");

    internal async Task WatchHostEvents(
        Func<HostEventEnvelope, Task> onEvent,
        Action<bool>? onStateChanged,
        CancellationToken token)
    {
        if (!Registered || Local is null) return;
        await ReadSseStream(
            Local.Server,
            "v1/host/events",
            Local.DeviceKey,
            onConnected: () => onStateChanged?.Invoke(true),
            onFrame: async (eventType, data) =>
            {
                if (eventType is "snapshot" or "update")
                {
                    var envelope = JsonSerializer.Deserialize<HostEventEnvelope>(data, Json);
                    if (envelope is not null) await onEvent(envelope);
                }
                return false;
            },
            token: token);
    }

    internal async Task<StreamLease> WaitForConsent(string lease, CancellationToken token)
    {
        string normalized = Guid.Parse(lease).ToString("D");
        while (!token.IsCancellationRequested)
        {
            try
            {
                StreamLease? resolved = null;
                string origin = ControllerOrigin ?? throw new InvalidOperationException("请先登录控制端账号。");
                string key = Local?.ControllerKey ?? throw new InvalidOperationException("请先登录控制端账号。");
                await ReadSseStream(
                    origin,
                    $"v1/controller/events?lease={normalized}",
                    key,
                    onConnected: null,
                    onFrame: (eventType, data) =>
                    {
                        if (eventType == "session")
                        {
                            var status = JsonSerializer.Deserialize<StreamLease>(data, Json);
                            if (status is not null && status.State != "pending")
                            {
                                resolved = status;
                                return Task.FromResult(true);
                            }
                        }
                        else if (eventType == "ended")
                        {
                            using var doc = JsonDocument.Parse(data);
                            var root = doc.RootElement;
                            int codeStatus = root.TryGetProperty("status", out var s) ? s.GetInt32() : 409;
                            string? errCode = root.TryGetProperty("code", out var c) ? c.GetString() : null;
                            string msg = root.TryGetProperty("message", out var m) && m.GetString() is { } text ? text : "会话已结束";
                            throw new DeskApiException(msg, codeStatus, errCode);
                        }
                        return Task.FromResult(false);
                    },
                    token: token);
                if (resolved is not null) return resolved;
            }
            catch (DeskApiException) { throw; }
            catch (OperationCanceledException) when (token.IsCancellationRequested) { throw; }
            catch
            {
                // Fallback to HTTP polling when an intermediate proxy buffers or drops SSE.
            }
            await Task.Delay(2000, token);
            var polled = await PollSession(normalized);
            if (polled.State != "pending") return polled;
        }
        throw new OperationCanceledException(token);
    }

    private static async Task ReadSseStream(
        string serverOrigin,
        string route,
        string key,
        Action? onConnected,
        Func<string, string, Task<bool>> onFrame,
        CancellationToken token)
    {
        using var request = new HttpRequestMessage(HttpMethod.Get, new Uri(SecureServer(serverOrigin), route));
        request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("text/event-stream"));
        request.Headers.TryAddWithoutValidation("X-Desk-Client-Platform", ClientPlatform);
        request.Headers.TryAddWithoutValidation("X-Desk-Client-Version", Installation.Revision);
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", key);
        using var response = await StreamHttp.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, token);
        if (!response.IsSuccessStatusCode)
        {
            throw new DeskApiException($"事件流返回 HTTP {(int)response.StatusCode}。", (int)response.StatusCode);
        }
        onConnected?.Invoke();
        await using var stream = await response.Content.ReadAsStreamAsync(token);
        using var reader = new StreamReader(stream);
        string currentEvent = "message";
        var dataLines = new List<string>();
        while (!token.IsCancellationRequested)
        {
            using var readBudget = CancellationTokenSource.CreateLinkedTokenSource(token);
            readBudget.CancelAfter(TimeSpan.FromSeconds(60));
            string? line = await reader.ReadLineAsync(readBudget.Token);
            if (line is null) break;
            if (line.Length == 0)
            {
                if (dataLines.Count > 0)
                {
                    string payload = string.Join("\n", dataLines);
                    dataLines.Clear();
                    if (await onFrame(currentEvent, payload)) return;
                }
                currentEvent = "message";
                continue;
            }
            if (line.StartsWith(':')) continue;
            if (line.StartsWith("event:", StringComparison.Ordinal))
            {
                currentEvent = line[6..].Trim();
            }
            else if (line.StartsWith("data:", StringComparison.Ordinal))
            {
                string value = line[5..];
                if (value.StartsWith(' ')) value = value[1..];
                dataLines.Add(value);
            }
        }
    }

    internal Task Heartbeat(string? issue, string? address, bool unattended = false, DisplayInfo[]? displays = null,
        IReadOnlyCollection<string>? encoders = null) =>
        Host(HttpMethod.Post, "v1/heartbeat", new
        {
            ready = issue is null,
            address,
            healthReason = issue,
            platform = ClientPlatform,
            clientVersion = Installation.Revision,
            unattended,
            displays = displays ?? ScreenInventory(),
            // Hardware encoders Sunshine reported; the server negotiates codec and bitrate from them.
            media = encoders is { Count: > 0 } ? new { encoders = encoders.ToArray(), maxFps = 60 } : null
        });

    internal Task Complete(string lease) => Control(HttpMethod.Post, $"v1/sessions/{Guid.Parse(lease):D}/pairing-complete");
    internal Task Renew(string lease) => Control(Patch, $"v1/sessions/{Guid.Parse(lease):D}");
    internal Task Release(string lease) => Control(HttpMethod.Delete, $"v1/sessions/{Guid.Parse(lease):D}");

    internal async Task<UpdateInfo?> CheckVersion()
    {
        var policy = Installation.ReadManagedPolicy();
        string? origin = AnyOrigin;
        if (string.IsNullOrWhiteSpace(origin)) return null;
        var payload = await SendTo(origin, HttpMethod.Get, $"v1/client/version?platform=windows&version={Uri.EscapeDataString(Installation.Revision)}");
        var info = payload.Deserialize<UpdateInfo>(Json);
        if (info is null) return null;
        if (policy.DisableAutoUpdate && !info.ForceUpdate) return null;
        if (!string.IsNullOrWhiteSpace(policy.UpdateUrl))
            info = info with { DownloadUrl = policy.UpdateUrl };
        return info;
    }

    internal static async Task DownloadAndLaunchUpdate(string downloadUrl)
    {
        var uri = SecureServerOriginAllowed(downloadUrl);
        if (!uri.AbsolutePath.EndsWith(".msi", StringComparison.OrdinalIgnoreCase))
        {
            Process.Start(new ProcessStartInfo(uri.AbsoluteUri) { UseShellExecute = true });
            return;
        }
        string tempDir = Path.Combine(Path.GetTempPath(), $"desk-update-{Guid.NewGuid():N}");
        Directory.CreateDirectory(tempDir);
        string msiPath = Path.Combine(tempDir, "DeskRemote-Update.msi");
        using var response = await Http.GetAsync(uri, HttpCompletionOption.ResponseHeadersRead);
        response.EnsureSuccessStatusCode();
        await using (var output = File.Create(msiPath))
        {
            await response.Content.CopyToAsync(output);
        }
        // msiexec runs elevated; only hand it a package signed by the same publisher as this build. Anything else
        // (including every package for unsigned development builds) is offered as a manual download instead.
        if (!MachineSecurity.SignedBySamePublisher(msiPath))
        {
            try { Directory.Delete(tempDir, recursive: true); } catch (IOException) { } catch (UnauthorizedAccessException) { }
            Process.Start(new ProcessStartInfo(uri.AbsoluteUri) { UseShellExecute = true });
            throw new InvalidOperationException("更新包未通过发布者签名校验，已改为在浏览器中打开下载页面，请确认来源后手动安装。");
        }
        Process.Start(new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, "msiexec.exe"))
        {
            UseShellExecute = true,
            ArgumentList = { "/i", msiPath, "/passive" }
        });
    }

    private static Uri SecureServerOriginAllowed(string url)
    {
        if (!Uri.TryCreate(url.Trim(), UriKind.Absolute, out var uri) || uri.Scheme != "https" || uri.UserInfo.Length != 0)
            throw new InvalidOperationException("更新下载地址必须使用 HTTPS。");
        return uri;
    }

    internal static bool TailnetAddress(string? address) =>
        IPAddress.TryParse(address, out var ip) && ip.AddressFamily == AddressFamily.InterNetwork &&
        ip.GetAddressBytes() is [100, >= 64 and <= 127, _, _];

    internal static string Vendor(string component, string binary) =>
        Path.Combine(Installation.Components, component, binary);

    internal static Process Launch(string binary, IEnumerable<string> args, bool capture = false)
    {
        if (!File.Exists(binary)) throw new FileNotFoundException($"缺少 {Path.GetFileName(binary)}。请重新安装 Desk Remote。");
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

internal sealed class DeskApiException(string message, int statusCode, string? code = null) : InvalidOperationException(message)
{
    internal int StatusCode { get; } = statusCode;
    internal string? Code { get; } = code;
}
