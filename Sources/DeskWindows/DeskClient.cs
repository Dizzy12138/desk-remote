using System.Diagnostics;
using System.Net;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Net.Security;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text;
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
    string? AccountLabel = null,
    string? LocalConnectionPassword = null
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

internal record SessionCapabilities(
    bool Clipboard = true,
    bool FileTransfer = true,
    int MaxFileTransferMb = 50,
    // Absent on servers that predate session controls: treat as not allowed.
    bool PrivacyScreen = false,
    bool RemoteLock = false,
    bool ResumableUpload = false);

/// <summary>Per-session host controls set by the controller (privacy screen, local input blocking, lock on end).</summary>
internal record SessionControls(bool PrivacyScreen = false, bool BlockInput = false, bool LockOnEnd = false)
{
    internal bool AnyActive => PrivacyScreen || BlockInput;
}

/// <summary>
/// State of a resumable upload kept by the UI so a transfer that ran out of retries can be continued later from the
/// offset the server already holds.
/// </summary>
internal sealed class PendingUpload(string lease, string filePath)
{
    internal string Lease { get; } = lease;
    internal string FilePath { get; } = filePath;
    internal string Name => Path.GetFileName(FilePath);
    internal string? UploadId { get; set; }
    internal string? Sha256 { get; set; }
    internal long Size { get; set; }
    internal DateTime LastWriteUtc { get; set; }
    /// <summary>Set once the direct (mesh) attempt failed: the transfer continues through the relay only.</summary>
    internal bool PeerFailed { get; set; }
    /// <summary>Id of the direct upload on the host (keeps its partial bytes addressable for HEAD and resume).</summary>
    internal string? PeerFileId { get; set; }
}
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
    StreamNegotiation? Stream = null,
    SessionControls? Controls = null,
    // Host's mesh file port for direct transfer; null = relay only.
    PeerEndpoint? P2p = null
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
    int DisplayIndex = 0,
    SessionControls? Controls = null,
    // Direct-transfer token for this session; null = direct transfer refused.
    SessionTransfer? Transfer = null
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
    string? Name = null,
    SessionControls? Controls = null
);

/// <summary>Controller event stream <c>update</c> during a session (<c>file-offered</c>, <c>file-transferred</c>, …).</summary>
internal record ControllerSessionEvent(
    string? Type,
    string? FileId = null,
    string? Name = null,
    long? Size = null,
    string? Sha256 = null,
    string? Direction = null,
    string? Via = null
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
                    AccountLabel = userEntry.AccountLabel,
                    LocalConnectionPassword = userEntry.LocalConnectionPassword ?? machineHost.LocalConnectionPassword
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
        WriteMachineIdentity(new Identity(current.Server, current.Id, current.DeviceKey, null, true, null, null, current.LocalConnectionPassword));
        return true;
    }

    /// <summary>
    /// Exports the host identity (without controller secrets) to a private temporary file for an elevated helper
    /// (<c>--install-machine-identity</c>) to install. The caller deletes the file.
    /// </summary>
    internal string ExportHostIdentityForElevation()
    {
        if (Local is not { Registered: true } current) throw new InvalidOperationException("请先完成本机被控登记。");
        var hostOnly = new Identity(current.Server, current.Id, current.DeviceKey, null, true, null, null, current.LocalConnectionPassword);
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

    /// <summary>Email verification code for direct registration (<c>POST /v1/auth/email/send</c>).</summary>
    internal async Task SendEmailCode(string serverInput, string email)
    {
        string origin = SecureServer(serverInput).AbsoluteUri;
        await SendTo(origin, HttpMethod.Post, "v1/auth/email/send", body: new { email = email.Trim(), purpose = "register" });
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
        bool bindHost,
        string? emailCode = null)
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
            // Required by the server when an email channel is configured (EMAIL_CODE_REQUIRED); login has no such field.
            if (!string.IsNullOrWhiteSpace(emailCode)) payload["emailCode"] = emailCode.Trim();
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
        await EnsureInitialConnectionPasswordAsync();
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
        var identity = new Identity(origin, deviceId, deviceKey, controllerKey, false, Local?.ControllerServer, Local?.AccountLabel, Local?.LocalConnectionPassword);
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
        await EnsureInitialConnectionPasswordAsync();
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

    /// <summary>Displays of the calling process's session (see <see cref="DisplayInventory"/>).</summary>
    internal static DisplayInfo[] ScreenInventory() => DisplayInventory.Query().Select(entry => entry.Info).ToArray();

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
        // A proxy or load balancer in front of the server answers outages with HTML or an empty body: report the
        // HTTP status instead of a JSON parse error.
        var payload = await ReadPayload(response, CancellationToken.None);
        if (!response.IsSuccessStatusCode)
            throw ApiError(response, payload, $"管理服务返回 HTTP {(int)response.StatusCode}。");
        return payload;
    }

    internal Task<JsonElement> Host(HttpMethod method, string route, object? body = null) =>
        SendTo(Local!.Server, method, route, Local.DeviceKey, body);

    internal Task<JsonElement> Control(HttpMethod method, string route, object? body = null) =>
        SendTo(ControllerOrigin ?? throw new InvalidOperationException("请先登录控制端账号。"), method, route, Local!.ControllerKey, body);

    internal async Task<LocalDeviceInfo> LocalDeviceStatus() =>
        (await Host(HttpMethod.Get, "v1/local-device")).Deserialize<LocalDeviceInfo>(Json)
            ?? throw new InvalidDataException("无法读取本机设备状态。");

    internal static string Sha256Hex(string value) =>
        Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(value))).ToLowerInvariant();

    internal static string GenerateLocalPassword(int length = 8)
    {
        const string alphabet = "ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789";
        var chars = new char[length];
        for (int i = 0; i < length; i++)
        {
            chars[i] = alphabet[RandomNumberGenerator.GetInt32(alphabet.Length)];
        }
        return new string(chars);
    }

    internal async Task<string> Code() => (await LocalDeviceStatus()).Code;

    internal async Task<string> GetOrCreateConnectionPassword()
    {
        if (Local?.LocalConnectionPassword is { Length: >= 6 } existing)
            return existing;
        return await RotateLocalConnectionPassword();
    }

    internal Task<string> RotateLocalConnectionPassword() =>
        SetConnectionPassword(GenerateLocalPassword(8));

    internal async Task<string> SetConnectionPassword(string customPassword)
    {
        if (!Registered || Local is null)
            throw new InvalidOperationException("请先登录并绑定本机后再设置连接密码。");
        string trimmed = customPassword.Trim();
        if (trimmed.Length is < 6 or > 32)
            throw new InvalidDataException("连接密码长度需在 6～32 位之间。");
        await Host(HttpMethod.Post, "v1/connection-password", new { passwordHash = Sha256Hex(trimmed) });
        Save(Local with { LocalConnectionPassword = trimmed });
        return trimmed;
    }

    internal async Task EnsureInitialConnectionPasswordAsync()
    {
        if (!Registered || !string.IsNullOrWhiteSpace(Local?.LocalConnectionPassword)) return;
        try
        {
            await RotateLocalConnectionPassword();
        }
        catch
        {
            // Non-fatal on initial enrollment; generated lazily when needed.
        }
    }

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
            ? await Control(HttpMethod.Post, "v1/direct-session", new { code, passwordHash = Sha256Hex(password.Trim()), displayIndex, quality })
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
        var payload = await ReadPayload(response, CancellationToken.None);
        if (!response.IsSuccessStatusCode)
            throw ApiError(response, payload, $"文件上传失败（HTTP {(int)response.StatusCode}）。");
        if (payload.ValueKind != JsonValueKind.Object) throw new InvalidDataException("文件上传响应无效。");
        return payload.Deserialize<TransferredFile>(Json) ?? throw new InvalidDataException("文件上传响应无效。");
    }

    private const int MaxTransferAttempts = 10;
    private const int PreferredChunkBytes = 8 * 1024 * 1024;

    private (string Origin, string Key) Endpoint(bool asHost) => asHost
        ? (HostOrigin ?? throw new InvalidOperationException("本机尚未登记。"),
            Local?.DeviceKey ?? throw new InvalidOperationException("本机尚未登记。"))
        : (ControllerOrigin ?? throw new InvalidOperationException("请先登录控制端账号。"),
            Local?.ControllerKey ?? throw new InvalidOperationException("请先登录控制端账号。"));

    private static HttpRequestMessage NewRequest(HttpMethod method, string origin, string route, string key)
    {
        var request = new HttpRequestMessage(method, new Uri(SecureServer(origin), route));
        request.Headers.TryAddWithoutValidation("X-Desk-Client-Platform", ClientPlatform);
        request.Headers.TryAddWithoutValidation("X-Desk-Client-Version", Installation.Revision);
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", key);
        return request;
    }

    private static async Task<JsonElement> ReadPayload(HttpResponseMessage response, CancellationToken token)
    {
        string text = await response.Content.ReadAsStringAsync(token);
        if (string.IsNullOrWhiteSpace(text)) return default;
        try { return JsonSerializer.Deserialize<JsonElement>(text, Json); }
        catch (JsonException) { return default; }
    }

    private static DeskApiException ApiError(HttpResponseMessage response, JsonElement payload, string fallback)
    {
        string? code = payload.ValueKind == JsonValueKind.Object && payload.TryGetProperty("code", out var c) ? c.GetString() : null;
        string text = payload.ValueKind == JsonValueKind.Object && payload.TryGetProperty("message", out var m) && m.GetString() is { } msg
            ? msg : fallback;
        return new DeskApiException(text, (int)response.StatusCode, code);
    }

    /// <summary>JSON request with cancellation, used by the transfer paths (the shared helper has no token).</summary>
    private static async Task<JsonElement> SendJson(string origin, string key, HttpMethod method, string route, object? body,
        CancellationToken token)
    {
        using var request = NewRequest(method, origin, route, key);
        if (body is not null) request.Content = JsonContent.Create(body, options: Json);
        using var response = await Http.SendAsync(request, token);
        var payload = await ReadPayload(response, token);
        if (!response.IsSuccessStatusCode)
            throw ApiError(response, payload, $"管理服务返回 HTTP {(int)response.StatusCode}。");
        return payload;
    }

    /// <summary>
    /// Network failures, timeouts and server-side (5xx / 408 / 429) errors are worth retrying; anything the server
    /// rejected on purpose (403 policy, 404 gone, 413 too large, checksum mismatch) is not.
    /// </summary>
    private static bool Transient(Exception error, CancellationToken token) =>
        !token.IsCancellationRequested && error switch
        {
            TransferInterruptedException => false,
            DeskApiException api => api.StatusCode >= 500 || api.StatusCode is 408 or 429,
            HttpRequestException or IOException or TimeoutException or OperationCanceledException => true,
            _ => false
        };

    private static TimeSpan Backoff(int attempt) =>
        TimeSpan.FromMilliseconds(Math.Min(30_000, 1000 * Math.Pow(2, Math.Max(0, attempt - 1))) + Random.Shared.Next(0, 400));

    internal static async Task<string> HashFile(string path, long size, IProgress<TransferProgress>? progress, CancellationToken token)
    {
        using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
        await using var input = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 16, useAsync: true);
        byte[] buffer = new byte[1 << 20];
        long done = 0;
        long lastReport = Environment.TickCount64;
        int read;
        while ((read = await input.ReadAsync(buffer, token)) > 0)
        {
            hash.AppendData(buffer, 0, read);
            done += read;
            if (Environment.TickCount64 - lastReport > 250)
            {
                lastReport = Environment.TickCount64;
                progress?.Report(new TransferProgress(done, size, "正在计算 SHA-256 校验值"));
            }
        }
        return Convert.ToHexString(hash.GetHashAndReset()).ToLowerInvariant();
    }

    /// <summary>
    /// Large-file upload in 8 MiB chunks (<c>POST/PUT/GET /v1/sessions/:id/uploads</c>). Each chunk is retried with
    /// exponential backoff; after a network error the server's committed offset is queried and the upload continues
    /// from there, and a 409 offset mismatch resumes from the offset the server returns. When the retries run out a
    /// <see cref="TransferInterruptedException"/> is thrown and <paramref name="upload"/> keeps the upload id, so
    /// calling this again with the same object continues where it stopped.
    /// </summary>
    internal async Task<TransferredFile> UploadSessionFileResumable(PendingUpload upload,
        IProgress<TransferProgress>? progress = null, CancellationToken token = default, bool asHost = false)
    {
        var info = new FileInfo(upload.FilePath);
        if (!info.Exists || info.Length == 0) throw new InvalidDataException("请选择有效的非空文件。");
        var (origin, key) = Endpoint(asHost);
        string uploads = $"v1/sessions/{Guid.Parse(upload.Lease):D}/uploads";

        if (upload.Sha256 is not null && (info.Length != upload.Size || info.LastWriteTimeUtc != upload.LastWriteUtc))
        {
            // The file changed since the interrupted attempt: the bytes on the server no longer match it.
            if (upload.UploadId is { } stale)
            {
                try { await SendJson(origin, key, HttpMethod.Delete, $"{uploads}/{Guid.Parse(stale):D}", null, token); }
                catch (Exception error) when (error is DeskApiException or HttpRequestException or IOException
                    or OperationCanceledException && !token.IsCancellationRequested) { }
            }
            upload.UploadId = null;
            upload.Sha256 = null;
        }
        if (upload.Sha256 is null)
        {
            progress?.Report(new TransferProgress(0, info.Length, "正在计算 SHA-256 校验值"));
            upload.Size = info.Length;
            upload.LastWriteUtc = info.LastWriteTimeUtc;
            upload.Sha256 = await HashFile(upload.FilePath, info.Length, progress, token);
        }

        long size = upload.Size;
        long offset = 0;
        int chunkLimit = PreferredChunkBytes;
        int failures = 0;
        while (true)
        {
            try
            {
                JsonElement state = upload.UploadId is null
                    ? await SendJson(origin, key, HttpMethod.Post, uploads, new { name = upload.Name, size, sha256 = upload.Sha256 }, token)
                    : await SendJson(origin, key, HttpMethod.Get, $"{uploads}/{Guid.Parse(upload.UploadId):D}", null, token);
                upload.UploadId = state.GetProperty("id").GetString() ?? throw new InvalidDataException("上传任务响应无效。");
                offset = state.GetProperty("offset").GetInt64();
                if (state.TryGetProperty("chunkLimit", out var limit) && limit.TryGetInt32(out int serverLimit) && serverLimit > 0)
                    chunkLimit = serverLimit;
                break;
            }
            catch (Exception error) when (Transient(error, token))
            {
                if (++failures >= MaxTransferAttempts) throw Interrupted(upload, error);
                progress?.Report(new TransferProgress(offset, size, $"网络异常，正在重试（{failures}/{MaxTransferAttempts}）"));
                await Task.Delay(Backoff(failures), token);
            }
        }

        string target = $"{uploads}/{Guid.Parse(upload.UploadId!):D}";
        int chunkSize = Math.Clamp(Math.Min(chunkLimit, PreferredChunkBytes), 64 * 1024, PreferredChunkBytes);
        byte[] buffer = new byte[chunkSize];
        await using var file = new FileStream(upload.FilePath, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 16, useAsync: true);
        if (file.Length != size) throw new InvalidDataException("文件在发送过程中被修改，请重新发送。");
        failures = 0;
        int mismatches = 0;
        while (true)
        {
            token.ThrowIfCancellationRequested();
            if (offset > size) throw new InvalidDataException("服务端续传偏移量超出文件大小，请重新发送。");
            int length = (int)Math.Min(chunkSize, size - offset);
            file.Position = offset;
            await file.ReadExactlyAsync(buffer.AsMemory(0, length), token);
            long chunkStart = offset;
            try
            {
                using var request = NewRequest(HttpMethod.Put, origin, target, key);
                request.Headers.TryAddWithoutValidation("X-Desk-Offset", chunkStart.ToString(System.Globalization.CultureInfo.InvariantCulture));
                request.Content = new ChunkContent(buffer, length, sent =>
                    progress?.Report(new TransferProgress(chunkStart + sent, size, "正在发送")));
                using var budget = CancellationTokenSource.CreateLinkedTokenSource(token);
                budget.CancelAfter(TimeSpan.FromMinutes(10));
                using var response = await StreamHttp.SendAsync(request, budget.Token);
                var payload = await ReadPayload(response, budget.Token);
                if (response.StatusCode == HttpStatusCode.Conflict && payload.ValueKind == JsonValueKind.Object &&
                    payload.TryGetProperty("offset", out var serverOffset) && serverOffset.TryGetInt64(out long resumeAt))
                {
                    // Another attempt already committed (part of) this chunk, or an earlier write was cut short.
                    if (++mismatches > MaxTransferAttempts) throw Interrupted(upload, null);
                    offset = resumeAt;
                    continue;
                }
                if (!response.IsSuccessStatusCode)
                {
                    var error = ApiError(response, payload, $"文件上传失败（HTTP {(int)response.StatusCode}）。");
                    if (!Transient(error, token)) upload.UploadId = null;
                    throw error;
                }
                failures = 0;
                mismatches = 0;
                if (payload.TryGetProperty("complete", out var complete) && complete.GetBoolean())
                {
                    progress?.Report(new TransferProgress(size, size, "已完成"));
                    return payload.Deserialize<TransferredFile>(Json) ?? throw new InvalidDataException("文件上传响应无效。");
                }
                offset = payload.GetProperty("offset").GetInt64();
            }
            catch (Exception error) when (Transient(error, token))
            {
                if (++failures >= MaxTransferAttempts) throw Interrupted(upload, error);
                progress?.Report(new TransferProgress(chunkStart, size, $"网络中断，正在续传（{failures}/{MaxTransferAttempts}）"));
                await Task.Delay(Backoff(failures), token);
                try
                {
                    var status = await SendJson(origin, key, HttpMethod.Get, target, null, token);
                    offset = status.GetProperty("offset").GetInt64();
                }
                catch (Exception probe) when (Transient(probe, token))
                {
                    // Still offline: retry the same chunk; a 409 will correct the offset once the server is reachable.
                }
            }
        }
    }

    private static TransferInterruptedException Interrupted(PendingUpload upload, Exception? cause) =>
        new($"网络多次中断，「{upload.Name}」已暂停发送。网络恢复后可点「继续传输」从断点续传。", cause);

    /// <summary>
    /// Resumable download: bytes go to <c>&lt;target&gt;.part</c>, a retry asks for <c>Range: bytes=&lt;have&gt;-</c>,
    /// and the finished file is checked against <c>X-Desk-SHA256</c> before it is renamed into place.
    /// </summary>
    internal async Task DownloadSessionFile(string lease, string fileId, string targetPath, bool asHost = false,
        IProgress<TransferProgress>? progress = null, CancellationToken token = default)
    {
        var (origin, key) = Endpoint(asHost);
        string route = $"v1/sessions/{Guid.Parse(lease):D}/files/{Guid.Parse(fileId):D}";
        Directory.CreateDirectory(Path.GetDirectoryName(Path.GetFullPath(targetPath))!);
        string part = targetPath + ".part";
        int failures = 0;
        bool restarted = false;
        byte[] buffer = new byte[1 << 16];
        while (true)
        {
            token.ThrowIfCancellationRequested();
            long have = File.Exists(part) ? new FileInfo(part).Length : 0;
            long received = 0;
            try
            {
                using var request = NewRequest(HttpMethod.Get, origin, route, key);
                if (have > 0) request.Headers.Range = new RangeHeaderValue(have, null);
                using var response = await StreamHttp.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, token);
                if (response.StatusCode == HttpStatusCode.RequestedRangeNotSatisfiable)
                {
                    // The partial file does not fit the server copy (it changed or is already complete): start over.
                    File.Delete(part);
                    if (++failures >= MaxTransferAttempts) throw new InvalidDataException("无法续传下载文件，请重新接收。");
                    continue;
                }
                if (!response.IsSuccessStatusCode)
                {
                    throw ApiError(response, await ReadPayload(response, token), $"文件下载失败（HTTP {(int)response.StatusCode}）。");
                }
                string? expectedSha = response.Headers.TryGetValues("X-Desk-SHA256", out var values)
                    ? values.FirstOrDefault()?.Trim().ToLowerInvariant() : null;
                bool append = response.StatusCode == HttpStatusCode.PartialContent && have > 0;
                long total;
                if (append)
                {
                    var range = response.Content.Headers.ContentRange;
                    if (range?.From != have)
                    {
                        File.Delete(part);
                        continue;
                    }
                    total = range.Length ?? -1;
                }
                else
                {
                    have = 0;
                    total = response.Content.Headers.ContentLength ?? -1;
                }

                await using (var output = new FileStream(part, append ? FileMode.Append : FileMode.Create, FileAccess.Write,
                    FileShare.None, 1 << 16, useAsync: true))
                await using (var input = await response.Content.ReadAsStreamAsync(token))
                {
                    long lastReport = 0;
                    while (true)
                    {
                        // The streaming client has no overall timeout; a stalled connection must still fail and resume.
                        using var idle = CancellationTokenSource.CreateLinkedTokenSource(token);
                        idle.CancelAfter(TimeSpan.FromSeconds(60));
                        int read = await input.ReadAsync(buffer, idle.Token);
                        if (read == 0) break;
                        await output.WriteAsync(buffer.AsMemory(0, read), token);
                        received += read;
                        if (Environment.TickCount64 - lastReport > 250)
                        {
                            lastReport = Environment.TickCount64;
                            progress?.Report(new TransferProgress(have + received, total, "正在接收"));
                        }
                    }
                }
                long final = have + received;
                if (total >= 0 && final < total) throw new IOException("下载连接提前中断。");
                if (!string.IsNullOrEmpty(expectedSha))
                {
                    progress?.Report(new TransferProgress(final, total, "正在校验 SHA-256"));
                    string actualSha;
                    await using (var verify = new FileStream(part, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 16, useAsync: true))
                        actualSha = Convert.ToHexString(await SHA256.HashDataAsync(verify, token)).ToLowerInvariant();
                    if (actualSha != expectedSha)
                    {
                        File.Delete(part);
                        // A stale .part from another file of the same name can poison the resume once; retry clean.
                        if (have > 0 && !restarted)
                        {
                            restarted = true;
                            continue;
                        }
                        throw new InvalidDataException("下载文件 SHA-256 校验不一致，已拒绝保存。");
                    }
                }
                File.Move(part, targetPath, overwrite: true);
                progress?.Report(new TransferProgress(final, final, "已完成"));
                return;
            }
            catch (Exception error) when (Transient(error, token))
            {
                if (received > 0) failures = 0;
                if (++failures >= MaxTransferAttempts)
                    throw new TransferInterruptedException("网络多次中断，已保留已下载部分，重新接收时将从断点续传。", error);
                progress?.Report(new TransferProgress(have + received, -1, $"网络中断，正在续传（{failures}/{MaxTransferAttempts}）"));
                await Task.Delay(Backoff(failures), token);
            }
        }
    }

    /// <summary>Merges the given host controls into the session (<c>PUT /v1/sessions/:id/controls</c>).</summary>
    internal async Task<SessionControls> SetSessionControls(string lease, bool? privacyScreen = null, bool? blockInput = null,
        bool? lockOnEnd = null)
    {
        var body = new Dictionary<string, bool>();
        if (privacyScreen is { } privacy) body["privacyScreen"] = privacy;
        if (blockInput is { } block) body["blockInput"] = block;
        if (lockOnEnd is { } lockEnd) body["lockOnEnd"] = lockEnd;
        if (body.Count == 0) throw new ArgumentException("至少需要修改一项会话控制。");
        var payload = await Control(HttpMethod.Put, $"v1/sessions/{Guid.Parse(lease):D}/controls", body);
        return payload.GetProperty("controls").Deserialize<SessionControls>(Json) ?? new SessionControls();
    }

    /// <summary>Locks the host workstation now (<c>POST /v1/sessions/:id/lock</c>).</summary>
    internal Task LockHost(string lease) => Control(HttpMethod.Post, $"v1/sessions/{Guid.Parse(lease):D}/lock");

    /// <summary>
    /// Reports the measured mesh path and the running tier; returns the profile the server recommends for that path.
    /// </summary>
    internal async Task<StreamProfile?> ReportStreamPath(string lease, string path, string? tier, int? latencyMs, string quality)
    {
        var body = new Dictionary<string, object> { ["path"] = path, ["quality"] = quality };
        if (!string.IsNullOrEmpty(tier)) body["tier"] = tier;
        if (latencyMs is { } ms) body["latencyMs"] = Math.Clamp(ms, 0, 60_000);
        var payload = await Control(HttpMethod.Post, $"v1/sessions/{Guid.Parse(lease):D}/stream", body);
        return payload.TryGetProperty("profile", out var profile) && profile.ValueKind == JsonValueKind.Object
            ? profile.Deserialize<StreamProfile>(Json) : null;
    }

    internal async Task<StreamLease> PollSession(string lease) =>
        (await Control(HttpMethod.Get, $"v1/sessions/{Guid.Parse(lease):D}")).Deserialize<StreamLease>(Json)
            ?? throw new InvalidDataException("无法读取会话确认状态。");

    /// <summary>Direct (mesh) transfer client used by the controller side.</summary>
    internal PeerTransferClient Peer { get; } = new();

    /// <summary>
    /// Peer-to-peer bookkeeping (<c>POST /v1/sessions/:id/p2p-files</c>): <c>offered</c> by the host for a file the
    /// controller may pull, <c>delivered</c> by the receiver once the SHA-256 matched.
    /// </summary>
    internal async Task ReportPeerFile(string lease, string fileId, string name, long size, string sha256, string stage,
        bool asHost, CancellationToken token = default)
    {
        var (origin, key) = Endpoint(asHost);
        await SendJson(origin, key, HttpMethod.Post, $"v1/sessions/{Guid.Parse(lease):D}/p2p-files",
            new { fileId = Guid.Parse(fileId).ToString("D"), name, size, sha256 = sha256.ToLowerInvariant(), stage }, token);
    }

    /// <summary>Controller: an offered file could not be pulled directly; the host sends it through the relay instead.</summary>
    internal async Task RequestPeerRelay(string lease, string fileId, CancellationToken token = default)
    {
        var (origin, key) = Endpoint(asHost: false);
        await SendJson(origin, key, HttpMethod.Post,
            $"v1/sessions/{Guid.Parse(lease):D}/p2p-files/{Guid.Parse(fileId):D}/relay", null, token);
    }

    /// <summary>
    /// Direct upload to the host, after the 2 s probe. Computes the SHA-256 into <paramref name="upload"/> (the relay
    /// fallback reuses it). Throws <see cref="PeerTransferException"/> when the relay should be used instead.
    /// </summary>
    internal async Task<TransferredFile> UploadSessionFilePeer(PendingUpload upload, PeerEndpoint endpoint, string fileId,
        IProgress<TransferProgress>? progress = null, CancellationToken token = default)
    {
        var info = new FileInfo(upload.FilePath);
        if (!info.Exists || info.Length == 0) throw new InvalidDataException("请选择有效的非空文件。");
        progress?.Report(new TransferProgress(0, info.Length, "正在探测直连线路"));
        if (!await Peer.Ping(endpoint, token)) throw new PeerTransferException("无法直连被控端。");
        if (upload.Sha256 is null || info.Length != upload.Size || info.LastWriteTimeUtc != upload.LastWriteUtc)
        {
            upload.Size = info.Length;
            upload.LastWriteUtc = info.LastWriteTimeUtc;
            upload.UploadId = null;
            upload.Sha256 = await HashFile(upload.FilePath, info.Length, progress, token);
        }
        string sha = await Peer.Upload(endpoint, fileId, upload.FilePath, upload.Name, upload.Size, upload.Sha256, progress, token);
        return new TransferredFile(fileId, "controller-to-host", upload.Name, upload.Size, sha,
            DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
    }

    /// <summary>
    /// Controller event stream for an active session; <paramref name="onUpdate"/> gets each <c>update</c> event.
    /// Returns when the stream closes or the session ended.
    /// </summary>
    internal async Task WatchControllerSession(string lease, Func<ControllerSessionEvent, Task> onUpdate, CancellationToken token)
    {
        var (origin, key) = Endpoint(asHost: false);
        await ReadSseStream(origin, $"v1/controller/events?lease={Guid.Parse(lease):D}", key, onConnected: null,
            onFrame: async (eventType, data) =>
            {
                if (eventType == "ended") return true;
                if (eventType != "update") return false;
                ControllerSessionEvent? update;
                try { update = JsonSerializer.Deserialize<ControllerSessionEvent>(data, Json); }
                catch (JsonException) { return false; }
                if (update is not null) await onUpdate(update);
                return false;
            }, token);
    }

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
            try
            {
                var polled = await PollSession(normalized);
                if (polled.State != "pending") return polled;
            }
            catch (Exception error) when (error is HttpRequestException or InvalidDataException ||
                error is TaskCanceledException && !token.IsCancellationRequested ||
                error is DeskApiException { StatusCode: >= 500 or 408 or 429 })
            {
                // Transient: keep waiting (the host has up to a minute to answer); a real rejection or expiry
                // arrives as a 4xx and ends the wait.
            }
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

    /// <summary>
    /// Reports host readiness. <paramref name="displays"/> null leaves the inventory the server already has (the
    /// SYSTEM service cannot see the console session's monitors directly). Absent values are omitted rather than sent
    /// as null: the server schema types <c>displays</c> and <c>media</c> as array/object and rejects null with 400.
    /// </summary>
    internal Task Heartbeat(string? issue, string? address, bool unattended = false, DisplayInfo[]? displays = null,
        IReadOnlyCollection<string>? encoders = null, bool p2pFiles = false)
    {
        var body = new Dictionary<string, object?>
        {
            ["ready"] = issue is null,
            ["address"] = address,
            ["healthReason"] = issue,
            ["platform"] = ClientPlatform,
            ["clientVersion"] = Installation.Revision,
            ["unattended"] = unattended,
            // Always sent: an omitted value keeps the last one on the server, so a closed port must be reported as null.
            ["p2pFilePort"] = p2pFiles ? PeerProtocol.Port : null,
        };
        if (displays is { Length: > 0 }) body["displays"] = displays.Take(16).ToArray();
        // Hardware encoders Sunshine reported; the server negotiates codec and bitrate from them.
        if (encoders is { Count: > 0 }) body["media"] = new { encoders = encoders.Take(3).ToArray(), maxFps = 60 };
        return Host(HttpMethod.Post, "v1/heartbeat", body);
    }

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
        // The shared API client has a 20 s overall timeout and no redirects; installers are large and usually served
        // from a CDN or release host that redirects. Follow HTTPS redirects only, and fail a stalled read.
        HttpResponseMessage? response = null;
        try
        {
            Uri current = uri;
            for (int hop = 0; ; hop++)
            {
                using var headers = new CancellationTokenSource(TimeSpan.FromSeconds(30));
                response = await StreamHttp.GetAsync(current, HttpCompletionOption.ResponseHeadersRead, headers.Token);
                if ((int)response.StatusCode is >= 300 and < 400 && response.Headers.Location is { } location)
                {
                    if (hop >= 5) throw new InvalidOperationException("更新下载地址重定向次数过多。");
                    current = SecureServerOriginAllowed(new Uri(current, location).AbsoluteUri);
                    response.Dispose();
                    response = null;
                    continue;
                }
                response.EnsureSuccessStatusCode();
                break;
            }
            await using var output = File.Create(msiPath);
            await using var input = await response.Content.ReadAsStreamAsync();
            byte[] buffer = new byte[1 << 16];
            while (true)
            {
                using var idle = new CancellationTokenSource(TimeSpan.FromSeconds(60));
                int read = await input.ReadAsync(buffer, idle.Token);
                if (read == 0) break;
                await output.WriteAsync(buffer.AsMemory(0, read));
            }
        }
        catch
        {
            try { Directory.Delete(tempDir, recursive: true); } catch (IOException) { } catch (UnauthorizedAccessException) { }
            throw;
        }
        finally
        {
            response?.Dispose();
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

    /// <summary>
    /// A path in <paramref name="directory"/> for a received file named <paramref name="name"/> (reduced to a plain
    /// file name) that does not overwrite an existing file: <c>name (1).ext</c>, <c>name (2).ext</c>, … A partial
    /// download of the same name is reused so an interrupted transfer resumes.
    /// </summary>
    internal static string AvailableFilePath(string directory, string? name)
    {
        string safe = Path.GetFileName((name ?? "").Replace('/', '\\'));
        foreach (char invalid in Path.GetInvalidFileNameChars()) safe = safe.Replace(invalid, '_');
        safe = safe.Trim().TrimEnd('.');
        if (string.IsNullOrWhiteSpace(safe)) safe = "received.bin";
        if (safe.Length > 180) safe = safe[..120] + Path.GetExtension(safe)[..Math.Min(20, Path.GetExtension(safe).Length)];
        string stem = Path.GetFileNameWithoutExtension(safe), extension = Path.GetExtension(safe);
        for (int attempt = 0; attempt < 1000; attempt++)
        {
            string candidate = Path.Combine(directory, attempt == 0 ? safe : $"{stem} ({attempt}){extension}");
            if (!File.Exists(candidate)) return candidate;
        }
        return Path.Combine(directory, $"{stem} ({Guid.NewGuid():N}){extension}");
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

/// <summary>A transfer ran out of retries; the partial state is kept so it can be resumed.</summary>
internal sealed class TransferInterruptedException(string message, Exception? inner = null) : IOException(message, inner);

/// <summary>Uploads one chunk from a shared buffer in 64 KiB writes, reporting bytes sent for progress.</summary>
internal sealed class ChunkContent : HttpContent
{
    private readonly byte[] buffer;
    private readonly int length;
    private readonly Action<long> onProgress;

    internal ChunkContent(byte[] buffer, int length, Action<long> onProgress)
    {
        this.buffer = buffer;
        this.length = length;
        this.onProgress = onProgress;
        Headers.ContentType = new MediaTypeHeaderValue("application/octet-stream");
    }

    protected override Task SerializeToStreamAsync(Stream stream, TransportContext? context) =>
        SerializeToStreamAsync(stream, context, CancellationToken.None);

    protected override async Task SerializeToStreamAsync(Stream stream, TransportContext? context, CancellationToken cancellationToken)
    {
        const int slice = 1 << 16;
        long lastReport = 0;
        for (int sent = 0; sent < length;)
        {
            int count = Math.Min(slice, length - sent);
            await stream.WriteAsync(buffer.AsMemory(sent, count), cancellationToken);
            sent += count;
            if (Environment.TickCount64 - lastReport > 250 || sent == length)
            {
                lastReport = Environment.TickCount64;
                onProgress(sent);
            }
        }
    }

    protected override bool TryComputeLength(out long length)
    {
        length = this.length;
        return true;
    }
}
