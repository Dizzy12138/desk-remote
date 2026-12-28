using System.Diagnostics;
using System.IO.Pipes;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Security.Cryptography.X509Certificates;
using System.Security.Principal;
using System.Text;
using System.Text.Json;

namespace DeskWindows;

internal sealed class Streaming
{
    private readonly DeskClient client;
    internal Streaming(DeskClient client, string? dataRoot = null)
    {
        this.client = client;
        workRoot = dataRoot ?? DeskClient.Data;
        sunshineData = Path.Combine(workRoot, "Sunshine");
        authorization = client.HostAccess;
        authorization.IdentityLost += ClearHostLocked;
    }
    private const string NetworkStatusUrl = "http://local-tailscaled.sock/localapi/v0/status?peers=false";
    private const string NetworkPrefsUrl = "http://local-tailscaled.sock/localapi/v0/prefs";
    private readonly SemaphoreSlim joining = new(1);
    private static readonly HttpClient LocalNetwork = new(new SocketsHttpHandler
    {
        UseProxy = false,
        PooledConnectionLifetime = TimeSpan.Zero,
        ConnectCallback = async (_, cancellation) =>
        {
            var pipe = new NamedPipeClientStream(".", @"ProtectedPrefix\Administrators\DeskRemote\tailscaled",
                PipeAccessRights.ReadWrite | PipeAccessRights.Synchronize, PipeOptions.Asynchronous,
                TokenImpersonationLevel.Identification, HandleInheritability.None);
            try
            {
                await pipe.ConnectAsync(3000, cancellation);
                return pipe;
            }
            catch
            {
                await pipe.DisposeAsync();
                throw;
            }
        },
    }) { Timeout = TimeSpan.FromSeconds(8) };

    private static string SunshineExe => DeskClient.Vendor("Sunshine", "sunshine.exe");
    private static string MoonlightExe => DeskClient.Vendor("Moonlight", "Moonlight.exe");
    private readonly string workRoot;
    private readonly string sunshineData;
    private Func<string, IEnumerable<string>, Process>? hostLauncher;
    private Process? host;
    private string? hostAddress;
    private int currentDisplayIndex;
    private readonly PairingRetry pairing = new();
    private long startupLogOffset;
    private string? captureIssue;
    // The service's 14 s loop and its SSE watcher both drive Sunshine; without a lock two StartHost calls could each
    // launch a SYSTEM Sunshine and orphan one of them.
    private readonly SemaphoreSlim hostLock = new(1, 1);
    // StopHost must never wait for hostLock: it is called on the UI thread while a StartHost continuation may need
    // that thread. It bumps the generation instead, and a start that finishes afterwards discards its process.
    private readonly HostAuthorization authorization;
    private object stateGate => authorization.Gate;
    internal long HostRevision => authorization.Revision;
    private PeerFileServer? hostFiles;

    /// <summary>2.0 only: starts the media process with the given settings, and where received files go.</summary>
    internal Func<IReadOnlyDictionary<string, string>, IRtcHelper> RtcLauncher { get; init; } = RtcProcess.Start;
    internal Func<string> RtcFiles { get; init; } = () => throw new InvalidOperationException("未设置接收目录。");
    private long hostGeneration;
    internal long HostGeneration => Interlocked.Read(ref hostGeneration);

    /// <summary>True while this instance's Sunshine process is alive.</summary>
    internal bool HostRunning
    {
        get { lock (stateGate) return host is { HasExited: false }; }
    }

    /// <summary>
    /// <see cref="HostIssue"/> for the readiness wait. Sunshine logs its encoder before its HTTP listeners accept
    /// connections, so a refused serverinfo from a live process still means "starting" there.
    /// </summary>
    internal async Task<string?> StartingIssue(string address)
    {
        var issue = await HostIssue(address);
        return issue == "stream" && HostRunning ? "starting" : issue;
    }

    /// <summary>True while hosting waits for an authenticated snapshot after a revocation, or for a blocked lease.</summary>
    internal bool HostSuspended
    {
        get { lock (stateGate) return authorization.Suspended || blockedLease is not null; }
    }
    private (string Lease, string Address)? watchedHost;
    private string? blockedLease;
    private CancellationTokenSource? hostWatch;

    private readonly HashSet<string> encoders = [];

    // One host timeline per lease, from its session-start event to the session's encoder (or the end of the lease).
    private HostConnectTiming? hostTiming;
    // The tray also watches host events while the service hosts. Only the instance that runs Sunshine times them.
    private bool hostedHere;
    private CancellationTokenSource? hostTimingStop;
    internal static readonly TimeSpan HostTimingLimit = TimeSpan.FromSeconds(90);

    /// <summary>Receives one DESK-TIMING summary line per hosted connection.</summary>
    internal Action<string>? TimingReport { get; set; }

    /// <summary>
    /// GDI device names by display index, supplied by the SYSTEM service (which runs in session 0 and learns them
    /// from a helper in the console session). Null means: query the current session.
    /// </summary>
    internal IReadOnlyList<string>? DisplayDevices { get; set; }

    private static readonly int OwnSessionId = GetOwnSessionId();

    private static int GetOwnSessionId()
    {
        using var self = Process.GetCurrentProcess();
        return self.SessionId;
    }

    /// <summary>Hardware encoders the running Sunshine reported (h264, hevc, av1).</summary>
    internal IReadOnlyCollection<string> Encoders
    {
        get { lock (encoders) return encoders.ToArray(); }
    }

    internal static async Task VerifyNetworkComponents(CancellationToken token = default)
    {
        const string repair = "无法确认本机组网组件支持仅直连。请点「修复组网」，仍失败请重新安装最新版 Desk Remote。";
        try
        {
            var result = await DeskClient.Run(Installation.NetworkCLI, ["version", "--daemon", "--json"], 5, token);
            if (!ClientPolicy.DirectComponents(result.ExitCode, result.Output)) throw new NetworkServiceException(repair);
        }
        catch (Exception error) when (error is TimeoutException or IOException or UnauthorizedAccessException
            or System.ComponentModel.Win32Exception || error is InvalidOperationException and not NetworkServiceException)
        {
            throw new NetworkServiceException(repair, error);
        }
    }

    internal async Task<string> Join(bool forController = false, CancellationToken token = default)
    {
        await joining.WaitAsync(token);
        try
        {
            await VerifyNetworkComponents(token);
            string cli = Installation.NetworkCLI;
            object source = authorization.Epoch;
            bool useHostIdentity = !forController || (client.Registered && client.HostOrigin == client.ControllerOrigin);
            if (forController && useHostIdentity)
            {
                await client.BindControllerToLocalHostIfPossible(token);
            }

            string serverOrigin = useHostIdentity
                ? (client.HostOrigin ?? throw new InvalidOperationException("本机尚未登记为被控设备。"))
                : (client.ControllerOrigin ?? throw new InvalidOperationException("请先登录控制端账号。"));
            var credential = useHostIdentity ? client.Local?.DeviceKey : client.Local?.ControllerKey;
            void RequireCurrentIdentity()
            {
                token.ThrowIfCancellationRequested();
                if (string.IsNullOrEmpty(credential) || (useHostIdentity ? authorization.Epoch != source :
                    client.ControllerOrigin != serverOrigin || client.Local?.ControllerKey != credential))
                    throw new InvalidOperationException("组网身份已更改，正在等待重新验证。");
            }

            if (!(await client.SendTo(serverOrigin, HttpMethod.Get, "v1/network", token: token)).GetProperty("managed").GetBoolean())
                throw new InvalidOperationException(ClientPolicy.ConnectionHint("NETWORK_NOT_CONFIGURED"));

            string route = useHostIdentity ? "v1/network/host" : "v1/network/controller";
            RequireCurrentIdentity();
            var identity = await client.SendTo(serverOrigin, HttpMethod.Get, route, credential, token: token);

            var origin = DeskClient.SecureServer(identity.GetProperty("server").GetString()!);
            string tag = identity.GetProperty("tag").GetString()!;
            if (string.IsNullOrWhiteSpace(tag)) throw new InvalidDataException("管理服务未确认本机组网身份。");
            var status = await ReadNetwork(tag, token);
            RequireCurrentIdentity();
            if (status.Address is not null) return status.Address;
            var flags = new List<string>
            {
                "up", $"--login-server={origin.GetLeftPart(UriPartial.Authority)}",
                "--accept-dns=false", "--accept-routes=false", "--unattended=true", "--timeout=18s"
            };
            string? controlUrl = null;
            if (status.Own && status.Backend == "NeedsLogin")
            {
                var prefs = await LocalNetwork.GetFromJsonAsync<JsonElement>(NetworkPrefsUrl, token);
                if (prefs.TryGetProperty("ControlURL", out var url)) controlUrl = url.GetString();
            }
            if (!ClientPolicy.RequiresNetworkTicket(status.Own, status.Other, status.Backend, origin, controlUrl))
            {
                await ApplyNetwork(cli, flags, token);
            }
            else
            {
                RequireCurrentIdentity();
                var ticket = await client.SendTo(serverOrigin, HttpMethod.Post, route, credential, token: token);
                RequireCurrentIdentity();
                if (DeskClient.SecureServer(ticket.GetProperty("server").GetString()!) != origin)
                    throw new InvalidDataException("入网凭据与组网服务不匹配。");
                Directory.CreateDirectory(workRoot);
                var keyFile = Path.Combine(workRoot, $"join-{Guid.NewGuid():N}");
                try
                {
                    await File.WriteAllTextAsync(keyFile, ticket.GetProperty("key").GetString(), token);
                    flags.Add($"--auth-key=file:{keyFile}");
                    RequireCurrentIdentity();
                    await ApplyNetwork(cli, flags, token);
                }
                finally { File.Delete(keyFile); }
            }
            var joined = await ReadNetwork(tag, token);
            RequireCurrentIdentity();
            return joined.Address ??
                throw new InvalidOperationException("后台服务尚未获得组网地址，请稍后重试。");
        }
        finally { joining.Release(); }
    }

    private static async Task ApplyNetwork(string cli, List<string> flags, CancellationToken token)
    {
        (int ExitCode, string Output, string Error) update;
        try { update = await DeskClient.Run(cli, flags, 24, token); }
        catch (TimeoutException error)
        {
            throw new InvalidOperationException("后台已响应，但接入协调服务器时超时。", error);
        }
        if (update.ExitCode == 0) return;
        string detail = update.Error + "\n" + update.Output;
        if (detail.Contains("Access is denied", StringComparison.OrdinalIgnoreCase) ||
            detail.Contains("拒绝访问", StringComparison.Ordinal))
            throw new NetworkServiceException("Windows 拒绝访问后台组网管道。请点「修复组网」重新配置。");
        if (detail.Contains("timeout waiting for Tailscale service to enter a Running state", StringComparison.OrdinalIgnoreCase))
            throw new InvalidOperationException("本机组网服务已响应，但连接协调服务器并完成入网超时。");
        if (detail.Contains("certificate", StringComparison.OrdinalIgnoreCase))
            throw new InvalidOperationException("协调服务器的证书验证失败。");
        throw new InvalidOperationException($"后台入网命令失败（{update.ExitCode}），请检查服务地址及网络。");
    }

    private static async Task<(string? Address, string? Backend, bool Own, bool Other)> ReadNetwork(string tag, CancellationToken token)
    {
        JsonElement payload;
        try
        {
            payload = await LocalNetwork.GetFromJsonAsync<JsonElement>(NetworkStatusUrl, token);
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { throw; }
        catch (HttpRequestException error) when (error.InnerException is UnauthorizedAccessException)
        {
            throw new NetworkServiceException("Windows 拒绝访问后台组网管道。请点「修复组网」重新配置。", error);
        }
        catch (Exception error) when (error is HttpRequestException or OperationCanceledException or IOException or UnauthorizedAccessException)
        {
            throw new NetworkServiceException(await LocalNetworkError(error), error);
        }
        string? backend = payload.GetProperty("BackendState").GetString();
        var node = payload.GetProperty("Self");
        if (node.ValueKind != JsonValueKind.Object) return (null, backend, false, false);
        var tags = Strings(node, "Tags");
        bool own = tags.Contains(tag);
        var address = backend == "Running" && own ? Strings(node, "TailscaleIPs").FirstOrDefault(DeskClient.TailnetAddress) : null;
        bool other = !own && (tags.Length > 0 || Strings(node, "TailscaleIPs").Length > 0 ||
            (payload.TryGetProperty("CurrentTailnet", out var tailnet) && tailnet.ValueKind == JsonValueKind.Object));
        return (address, backend, own, other);
    }

    internal static async Task<string> NetworkDiagnostic()
    {
        try
        {
            var status = await LocalNetwork.GetFromJsonAsync<JsonElement>(NetworkStatusUrl);
            return $"后台状态：{status.GetProperty("BackendState").GetString()}";
        }
        catch (HttpRequestException error) when (error.StatusCode is { } status)
        {
            return $"后台接口 HTTP {(int)status}";
        }
        catch (Exception error) when (error is HttpRequestException or OperationCanceledException
            or IOException or UnauthorizedAccessException or JsonException or KeyNotFoundException)
        {
            var cause = error.GetBaseException();
            return $"后台接口错误：{cause.GetType().Name} (0x{cause.HResult:X8})";
        }
    }

    private static async Task<string> LocalNetworkError(Exception failure)
    {
        try
        {
            var lines = await Installation.ReadStartupLog();
            if (lines.Any(line => line.Contains("Error creating interface", StringComparison.OrdinalIgnoreCase) &&
                (line.Contains("already exists", StringComparison.OrdinalIgnoreCase) ||
                 line.Contains("已存在", StringComparison.Ordinal))))
                return "Windows 拒绝创建组网网卡，因为网卡标识已存在。可复制组网诊断。";
            string? line = lines.LastOrDefault();
            if (line is not null)
            {
                if (line.Contains("safesocket.Listen", StringComparison.OrdinalIgnoreCase))
                    return "后台服务无法创建组网管道。可复制组网诊断。";
                if (line.Contains("Access is denied", StringComparison.OrdinalIgnoreCase) ||
                    line.Contains("拒绝访问", StringComparison.Ordinal))
                    return "Windows 拒绝创建组网网卡。请点「修复组网」重新授权。";
                if (line.Contains("wintun.dll", StringComparison.OrdinalIgnoreCase) &&
                    line.Contains("error", StringComparison.OrdinalIgnoreCase))
                    return "Windows 未能加载组网驱动。请点「修复组网」。";
                if (line.Contains("tstun.New", StringComparison.Ordinal) ||
                    line.Contains("creating TUN", StringComparison.OrdinalIgnoreCase))
                    return "后台已启动，但 Windows 组网网卡初始化失败。请点「修复组网」。";
            }
        }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
        try
        {
            var service = await DeskClient.Run(Path.Combine(Environment.SystemDirectory, "sc.exe"), ["query", "DeskRemoteNetwork"], 4);
            if (service.ExitCode != 0 || service.Output.Contains("STOPPED", StringComparison.OrdinalIgnoreCase))
                return "Windows 后台组网服务未运行。请点「修复组网」。";
        }
        catch (TimeoutException) { }
        if (failure.GetBaseException() is TimeoutException)
            return "Windows 后台组网管道未在规定时间内响应。可复制组网诊断。";
        return failure is HttpRequestException { StatusCode: { } status }
            ? $"后台组网接口返回 HTTP {(int)status}。可复制组网诊断。"
            : $"后台组网服务尚未就绪（{failure.GetBaseException().GetType().Name}）。可复制组网诊断。";
    }

    private static string[] Strings(JsonElement element, string property) =>
        element.TryGetProperty(property, out var items) && items.ValueKind == JsonValueKind.Array
            ? items.EnumerateArray().Select(x => x.GetString()!).ToArray() : [];

    internal async Task StartHost(
        string address,
        int? displayIndex = null,
        Func<string, IEnumerable<string>, Process>? customLauncher = null)
    {
        await hostLock.WaitAsync();
        try { await StartHostCore(address, displayIndex, customLauncher); }
        finally { hostLock.Release(); }
    }

    private async Task StartHostCore(
        string address,
        int? displayIndex,
        Func<string, IEnumerable<string>, Process>? customLauncher)
    {
        if (!DeskClient.TailnetAddress(address)) throw new InvalidDataException("被控端需要有效的组网地址。");
        lock (stateGate)
        {
            if (authorization.Suspended || blockedLease is not null)
                throw new InvalidOperationException("直连已中断，正在等待远程会话结束。");
        }
        if (customLauncher is not null) hostLauncher = customLauncher;
        int targetDisplay = Math.Max(0, displayIndex ?? currentDisplayIndex);
        if (host is { HasExited: false } && hostAddress == address && currentDisplayIndex == targetDisplay) return;
        StopHostCore();
        long generation = Interlocked.Read(ref hostGeneration);
        currentDisplayIndex = targetDisplay;
        Directory.CreateDirectory(sunshineData);
        string config = FileInHost("sunshine.conf");
        var lines = new List<string>
        {
            "address_family = ipv4", $"bind_address = {address}", "origin_web_ui_allowed = lan",
            "upnp = disabled", "system_tray = disabled", "lan_encryption_mode = 2", "wan_encryption_mode = 2",
            StreamLifecycle.GamepadOption(Installation.DesktopPolicy("EnableGamepad")),
            $"credentials_file = {FileInHost("credentials.json")}", $"file_state = {FileInHost("state.json")}",
            $"file_apps = {FileInHost("apps.json")}", $"log_path = {FileInHost("sunshine.log")}",
            $"cert = {FileInHost("cert.pem")}", $"pkey = {FileInHost("key.pem")}"
        };
        var codecPolicy = Installation.DesktopPolicy("FastStartH264");
        var screens = codecPolicy is null && OwnSessionId != 0 && currentDisplayIndex == 0
            ? DeskClient.ScreenInventory() : Array.Empty<DisplayInfo>();
        var screen = screens.Length == 1 ? screens[0] : null;
        lines.AddRange(StreamLifecycle.EncoderOptions(codecPolicy, screens.Length,
            screen?.Width ?? 0, screen?.Height ?? 0));
        if (currentDisplayIndex > 0)
        {
            // Index 0 is the primary monitor, which Sunshine captures by default. Other indexes map to the GDI device
            // of the same inventory the heartbeat reported; DISPLAY numbers can have gaps, so n+1 is only a fallback.
            var devices = DisplayDevices ?? (OwnSessionId != 0
                ? DisplayInventory.Query().Select(entry => entry.Device).ToArray() : null);
            string output = devices is not null && currentDisplayIndex < devices.Count && !string.IsNullOrEmpty(devices[currentDisplayIndex])
                ? devices[currentDisplayIndex]
                : $@"\\.\DISPLAY{currentDisplayIndex + 1}";
            lines.Add($"output_name = {output}");
        }
        await File.WriteAllLinesAsync(config, lines);
        await File.WriteAllTextAsync(FileInHost("apps.json"), """{"env":{},"apps":[{"name":"Desktop","exclude-global-prep-cmd":true}]}""");
        if (!File.Exists(FileInHost("local-password")))
            await File.WriteAllTextAsync(FileInHost("local-password"), DeskClient.RandomKey());
        if (!File.Exists(FileInHost("credentials.json")))
        {
            string secret = await File.ReadAllTextAsync(FileInHost("local-password"));
            var credentials = await DeskClient.Run(SunshineExe, [config, "--creds", "desk-local", secret]);
            if (credentials.ExitCode != 0 || !File.Exists(FileInHost("credentials.json")))
            {
                string detail = MaintenanceLog.ToolFailure("sunshine.exe --creds", credentials.ExitCode,
                    credentials.Output, credentials.Error, secret);
                if (credentials.ExitCode == 0) detail += "; credentials.json was not created";
                SessionGuard.Log($"Sunshine credential setup failed: {detail}");
                throw new InvalidOperationException(
                    $"无法初始化 Windows 串流组件（代码 {credentials.ExitCode}）。请稍后重试；仍失败请重新运行安装包修复，或联系管理员查看日志。");
            }
        }
        var log = new FileInfo(FileInHost("sunshine.log"));
        startupLogOffset = log.Exists ? log.Length : 0;
        captureIssue = "starting";
        lock (encoders) encoders.Clear();
        var launched = hostLauncher is not null
            ? hostLauncher(SunshineExe, [config])
            : DeskClient.Launch(SunshineExe, [config]);
        lock (stateGate)
        {
            if (generation != Interlocked.Read(ref hostGeneration) || authorization.Suspended || blockedLease is not null)
            {
                // StopHost ran while this start was in progress.
                try { launched.Kill(); } catch (InvalidOperationException) { } catch (System.ComponentModel.Win32Exception) { }
                launched.Dispose();
                return;
            }
            host = launched;
            hostAddress = address;
            hostedHere = true;
        }
    }

    internal async Task SwitchHostDisplay(int displayIndex, string lease)
    {
        await hostLock.WaitAsync();
        try
        {
            lock (stateGate)
            {
                if (watchedHost?.Lease != lease || authorization.Suspended || blockedLease is not null) return;
            }
            int clamped = Math.Max(0, displayIndex);
            if (clamped == currentDisplayIndex) return;
            currentDisplayIndex = clamped;
            if (hostAddress is { } address)
            {
                StopHostCore();
                await StartHostCore(address, clamped, null);
            }
        }
        finally { hostLock.Release(); }
    }

    /// <summary>
    /// Watch the authorized controller even when the tray is closed. An old policy
    /// or missing verified address must not grant access to the host or its files.
    /// </summary>
    internal bool HostHint(object source, HostEventEnvelope envelope)
    {
        bool ended = envelope.Type is "session-released" or "session-revoked" or "session-expired" or "host-disconnected";
        if (envelope.Type is "session-started" or "consent-approved" &&
            (envelope.Lease ?? envelope.LocalDevice.ActiveSession?.Lease) is { Length: > 0 } started &&
            authorization.Epoch == source && !Rtc.Enabled)
            BeginHostTiming(started, "event");
        return authorization.Hint(source, envelope.LocalDevice.ActiveSession is null, ClearHostLocked,
            ended ? envelope.Lease : null);
    }

    internal bool ObserveHost(HostSessionInfo? current, PeerFileServer files, Action<string> report,
        long expectedRevision)
    {
        lock (stateGate)
        {
            if (expectedRevision != HostRevision) return false;
            hostFiles = files;
            if (current?.Lease != blockedLease) blockedLease = null;
            if (blockedLease is not null) return false;
            bool authorized = current?.DirectOnly == true &&
                (Rtc.Enabled ? current.Rtc == true : DeskClient.TailnetAddress(current.ControllerAddress));
            // A 2.0 session has no network address: the two devices find each other through the session mailbox.
            (string Lease, string Address)? next = current is null ? null :
                (current.Lease, !authorized ? string.Empty : Rtc.Enabled ? "rtc" : current.ControllerAddress!);
            if (!authorization.Observe(next, current?.Expires, ClearHostLocked))
            {
                report("被控会话已失效，或协调服务未确认直连和控制端地址。");
                return false;
            }
            if (!Rtc.Enabled) files.UpdateSession(current?.Lease, current?.Transfer, current?.ControllerAddress);
            pairing.Observe(next?.Lease, next?.Address);
            if (watchedHost == next) return true;
            // A missed SSE event still gets a timeline, starting at this authenticated snapshot instead.
            if (next is { } observed && !Rtc.Enabled) BeginHostTiming(observed.Lease, "snapshot");
            hostWatch?.Cancel();
            hostWatch?.Dispose();
            hostWatch = null;
            watchedHost = next;
            if (next is not { } target) return true;
            hostWatch = new CancellationTokenSource();
            _ = Rtc.Enabled ? ShareScreen(target, current!, report, hostWatch.Token) : WatchHostPath(target, report, hostWatch.Token);
            return true;
        }
    }

    private async Task WatchHostPath((string Lease, string Address) target,
        Action<string> report, CancellationToken token)
    {
        bool discover = true;
        try
        {
            while (!token.IsCancellationRequested)
            {
                await RequireDirect(target.Address, discover, token);
                discover = false;
                await Task.Delay(TimeSpan.FromSeconds(3), token);
            }
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
        catch (Exception error) { await EndHostSession(target, $"已停止远程会话：{error.Message}", report, token); }
    }

    /// <summary>
    /// 2.0: runs the media process while this session is authorized. Every way of withdrawing access (disconnect,
    /// expiry, pause, identity change) cancels <paramref name="token"/>, which ends the process.
    /// </summary>
    private async Task ShareScreen((string Lease, string Address) target, HostSessionInfo session,
        Action<string> report, CancellationToken token)
    {
        string outcome = "远程会话已结束。";
        try
        {
            // Off the caller's thread: it holds the state lock and may be the UI thread.
            await Task.Run(() => RtcSession.Run(
                () => RtcLauncher(Rtc.Settings(session.Stun, session.RtcFileMB, RtcFiles)),
                (sent, after, messages, stop) => client.ExchangeSignals(true, session.Lease, sent, after, messages, stop),
                SessionGuard.Log, token), token);
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { return; }
        catch (Exception error) { outcome = $"已停止远程会话：{error.Message}"; }
        await EndHostSession(target, outcome, report, token);
    }

    private async Task EndHostSession((string Lease, string Address) target, string outcome,
        Action<string> report, CancellationToken token)
    {
        lock (stateGate)
        {
            if (token.IsCancellationRequested || watchedHost != target) return;
            blockedLease = target.Lease;
            authorization.Revoke(ClearHostLocked);
        }
        report(outcome);
        try { await client.DisconnectHostSession(target.Lease); }
        catch (DeskApiException error) when (error.StatusCode is 404 or 409 or 410) { } // The viewer already released it.
        catch (Exception failure) { report($"会话已在本机停止，通知管理服务失败：{failure.Message}"); }
    }

    internal void StopHost() => authorization.Revoke(ClearHostLocked);
    internal bool StopHost(object source)
    {
        lock (stateGate)
        {
            if (authorization.Epoch != source) return false;
            StopHost();
            return true;
        }
    }

    internal void BlockHostLease(string lease)
    {
        lock (stateGate)
        {
            if (watchedHost?.Lease != lease) return;
            blockedLease = lease;
            StopHost();
        }
    }

    // Called with stateGate held. Invalidate pending starts before they can publish a
    // replacement process, and revoke transfer tokens before stopping the listener.
    private void ClearHostLocked()
    {
        hostTimingStop?.Cancel();
        hostWatch?.Cancel();
        hostWatch?.Dispose();
        hostWatch = null;
        watchedHost = null;
        pairing.Observe(null, null);
        Interlocked.Increment(ref hostGeneration);
        StopHostLocked();
        hostFiles?.UpdateSession(null, null);
        hostFiles?.Stop();
    }

    internal bool EnsureHostFiles(PeerFileServer files, string? address)
    {
        lock (stateGate)
        {
            hostFiles = files;
            return !authorization.Suspended && blockedLease is null && files.Ensure(address);
        }
    }

    private void StopHostCore()
    {
        lock (stateGate) StopHostLocked();
    }

    private void StopHostLocked()
    {
        if (host is { HasExited: false })
        {
            try { host.Kill(); } catch { }
        }
        host?.Dispose();
        host = null;
        hostAddress = null;
    }

    internal async Task<string?> HostIssue(string address)
    {
        var log = FileInHost("sunshine.log");
        try
        {
            await using var file = new FileStream(log, FileMode.Open, FileAccess.Read,
                FileShare.ReadWrite | FileShare.Delete, bufferSize: 4096, useAsync: true);
            long end = file.Length;
            if (end < startupLogOffset)
            {
                captureIssue = "starting";
                startupLogOffset = 0;
            }
            file.Position = Math.Max(startupLogOffset, end - 65_536);
            var bytes = new byte[checked((int)(end - file.Position))];
            int length = await file.ReadAtLeastAsync(bytes, bytes.Length, false);
            using var lines = new StringReader(Encoding.UTF8.GetString(bytes, 0, length));
            while (lines.ReadLine() is { } line)
            {
                if (line.Contains("Found H.264 encoder:", StringComparison.Ordinal))
                {
                    captureIssue = null;
                    lock (encoders) encoders.Add("h264");
                }
                else if (line.Contains("Found HEVC encoder:", StringComparison.Ordinal))
                {
                    lock (encoders) encoders.Add("hevc");
                }
                else if (line.Contains("Found AV1 encoder:", StringComparison.Ordinal))
                {
                    lock (encoders) encoders.Add("av1");
                }
                else if (line.Contains("Unable to find display or encoder", StringComparison.Ordinal) ||
                         line.Contains("Video failed to find working encoder", StringComparison.Ordinal))
                    captureIssue = "capture";
            }
        }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { return "stream"; }
        if (captureIssue == "capture") return captureIssue;
        if (host is not { HasExited: false }) return "stream";
        if (captureIssue == "starting") return captureIssue;
        using var http = new HttpClient(new HttpClientHandler { UseProxy = false, AllowAutoRedirect = false }) { Timeout = TimeSpan.FromSeconds(2) };
        try
        {
            var info = await http.GetStringAsync($"http://{address}:47989/serverinfo");
            return info.Contains("<hostname>") && info.Contains("<appversion>") ? null : "stream";
        }
        catch (HttpRequestException) { return "stream"; }
        catch (TaskCanceledException) { return "stream"; }
    }

    private void QueuePairing(Pairing? job, Action<string> report)
    {
        if (job is not null && !DeskClient.TailnetAddress(job.Source)) return;
        _ = pairing.Schedule(job, PendingPairing, TryPair, report);
    }

    private async Task<Pairing?> PendingPairing(CancellationToken token)
    {
        var source = authorization.Epoch;
        try { return await client.PendingPairing(token); }
        catch (Exception error) when (HostAuthorization.Denied(error))
        {
            if (!token.IsCancellationRequested) StopHost(source);
            throw;
        }
    }

    internal async Task PollPairing(Action<string> report, CancellationToken token)
    {
        lock (stateGate)
        {
            if (watchedHost is null || blockedLease is not null) return;
        }
        var job = await PendingPairing(token);
        token.ThrowIfCancellationRequested();
        // A stale null must not cancel a newer pending request.
        if (job is not null) QueuePairing(job, report);
    }

    private const int LocalPinPolls = 10;
    private static readonly TimeSpan LocalPinInterval = TimeSpan.FromMilliseconds(200);

    private async Task<bool> TryPair(Pairing job, CancellationToken token)
    {
        // Take a consistent snapshot, then release the lock before any network I/O. Disconnect, display
        // switch and subsequent server events must never wait for an absent Moonlight pairing request.
        string address;
        long generation;
        lock (stateGate)
        {
            if (hostAddress is null || host is not { HasExited: false } || blockedLease is not null ||
                watchedHost != (job.Lease, job.Source) || !File.Exists(FileInHost("cert.pem"))) return false;
            address = hostAddress;
            generation = Interlocked.Read(ref hostGeneration);
        }
        using var expected = X509Certificate2.CreateFromPem(await File.ReadAllTextAsync(FileInHost("cert.pem"), token));
        using var http = new HttpClient(new HttpClientHandler
        {
            UseProxy = false, AllowAutoRedirect = false,
            ServerCertificateCustomValidationCallback = (_, cert, _, _) =>
                cert is not null && cert.RawData.AsSpan().SequenceEqual(expected.RawData)
        }) { BaseAddress = new Uri($"https://{address}:47990"), Timeout = TimeSpan.FromSeconds(4) };
        var localPassword = await File.ReadAllTextAsync(FileInHost("local-password"), token);
        http.DefaultRequestHeaders.Authorization = new AuthenticationHeaderValue("Basic",
            Convert.ToBase64String(Encoding.UTF8.GetBytes($"desk-local:{localPassword}")));
        // The controller's pair request reaches this local API moments after the job appears. Watch it in short
        // local steps for a while before going back to the coordinator, which PairingRetry asks between attempts.
        JsonElement[] matches;
        for (int poll = 0; ; poll++)
        {
            var pending = await http.GetFromJsonAsync<JsonElement>("/api/pin", token);
            matches = pending.GetProperty("pairings").EnumerateArray().Where(item =>
                item.GetProperty("address").GetString() is string source && (source == job.Source || source == $"::ffff:{job.Source}")).ToArray();
            if (matches.Length == 1) break;
            if (matches.Length > 1 || poll >= LocalPinPolls) return false;
            await Task.Delay(LocalPinInterval, token);
            lock (stateGate)
            {
                if (generation != Interlocked.Read(ref hostGeneration) || watchedHost != (job.Lease, job.Source) ||
                    blockedLease is not null) return false;
            }
        }
        await RequireDirect(job.Source, token: token);
        token.ThrowIfCancellationRequested();
        // The PIN or session may have changed while the direct path was being established.
        if (await PendingPairing(token) != job) return false;
        lock (stateGate)
        {
            if (hostAddress != address || generation != Interlocked.Read(ref hostGeneration) ||
                watchedHost != (job.Lease, job.Source) || blockedLease is not null) return false;
        }
        token.ThrowIfCancellationRequested();
        using var response = await http.PostAsJsonAsync("/api/pin", new
        {
            pairing_id = matches[0].GetProperty("id").GetString(), pin = job.Pin, name = $"Desk Remote {job.Source}"
        }, token);
        bool accepted = response.IsSuccessStatusCode &&
            (await response.Content.ReadFromJsonAsync<JsonElement>(token)).GetProperty("status").GetBoolean();
        if (accepted && Volatile.Read(ref hostTiming) is { } timing && timing.Lease == job.Lease)
        {
            timing.Timeline.Note("pairing", "pin");
            timing.Timeline.Mark("pin");
        }
        return accepted;
    }

    /// <summary>
    /// Starts the host timeline for <paramref name="lease"/> once. Sunshine's own log stamps place the launch, RTSP
    /// and encoder milestones; a short local poll of the log is all this costs while a connection starts.
    /// </summary>
    private void BeginHostTiming(string lease, string origin)
    {
        HostConnectTiming timing;
        CancellationTokenSource stop;
        long offset;
        lock (stateGate)
        {
            if (!hostedHere || hostTiming?.Lease == lease) return;
            hostTimingStop?.Cancel();
            timing = new HostConnectTiming(lease, DateTime.Now);
            timing.Timeline.Note("origin", origin);
            timing.Timeline.Completed += line => TimingReport?.Invoke(line);
            bool warm = host is { HasExited: false } && captureIssue is null;
            if (warm) timing.SunshineReady(alreadyRunning: true);
            // While Sunshine is still probing, read from its start so a ready line just before the event counts.
            var log = new FileInfo(FileInHost("sunshine.log"));
            long length = log.Exists ? log.Length : 0;
            offset = warm || startupLogOffset > length ? length : startupLogOffset;
            hostTiming = timing;
            hostTimingStop = stop = new CancellationTokenSource(HostTimingLimit);
        }
        _ = TrackHostTiming(timing, offset, stop);
    }

    private async Task TrackHostTiming(HostConnectTiming timing, long offset, CancellationTokenSource stop)
    {
        string outcome = "timeout";
        var reader = new LogFollower(FileInHost("sunshine.log"), offset);
        try
        {
            while (true)
            {
                await reader.ReadAsync(timing.Read, stop.Token);
                if (timing.Complete) { outcome = "encoder"; break; }
                await Task.Delay(200, stop.Token);
            }
        }
        catch (OperationCanceledException) when (stop.IsCancellationRequested)
        {
            outcome = timing.Timeline.ElapsedMs >= HostTimingLimit.TotalMilliseconds - 50 ? "timeout" : "ended";
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { outcome = "unreadable"; }
        finally
        {
            lock (stateGate) if (hostTimingStop == stop) hostTimingStop = null;
            stop.Dispose();
        }
        timing.Timeline.Finish(outcome);
    }

    private ProcessStartInfo Playback(string address, StreamProfile profile) =>
        StreamLifecycle.ConfigureRenderer(Moonlight(StreamProfiles.MoonlightArguments(address, profile)),
            profile, Installation.DesktopPolicy("Renderer1080p60"));

    private ProcessStartInfo Moonlight(string[] args) =>
        MoonlightProfile.Configure(DeskClient.StartInfo(MoonlightExe, args), DeskClient.Data,
            client.ControllerOrigin ?? throw new InvalidOperationException("请先登录控制端账号。"));

    internal async Task<StreamPlayer> OpenStream(StreamLease session, string quality, Action<string> reportStage,
        CancellationToken token, ConnectTimeline? timeline = null)
    {
        if (!ClientPolicy.AllowsDirectStream(session.Capabilities?.DirectOnly, session.Capabilities?.RelayAllowed, session.Stream?.DirectOnly))
            throw new InvalidDataException("协调服务尚未启用仅直连模式，请升级服务后再连接。");
        if (!DeskClient.TailnetAddress(session.Address))
            throw new InvalidDataException("串流会话缺少有效的组网地址。");
        string address = session.Address!;
        string origin = client.ControllerOrigin ?? throw new InvalidOperationException("请先登录控制端账号。");
        void CheckOrigin()
        {
            token.ThrowIfCancellationRequested();
            if (client.ControllerOrigin != origin)
                throw new InvalidOperationException("连接账号已变更，请重新连接。");
        }
        var listCommand = Moonlight(["list", address]);
        reportStage("正在确认两台设备可直连");
        var path = await StreamLifecycle.Prepare(session.State, session.Pin,
            discover => ProbePath(address, discover, token),
            async () =>
            {
                CheckOrigin();
                reportStage("正在确认配对状态");
                return await ReadPaired(listCommand, token);
            },
            (pin, stopPair) =>
            {
                CheckOrigin();
                reportStage("正在配对");
                return MoonlightProfile.RunPair(Moonlight(["pair", address, "--pin", pin]), stopPair);
            },
            () => { CheckOrigin(); return client.Complete(session.Lease, token); }, token,
            () => MoonlightProfile.Identity(listCommand.WorkingDirectory), timeline);
        CheckOrigin();
        var profile = StreamProfiles.Choose(session.Stream, quality, path.Direct);
        LastPath = path;
        LastProfile = profile;
        reportStage($"正在打开远程画面（{StreamProfiles.Describe(profile, path)}）");
        return StreamPlayer.Start(Playback(address, profile), token, timeline);
    }

    internal async Task<StreamPlayer?> Downshift(StreamAdaptation adaptation, StreamLease session,
        StreamPlayer old, DownshiftCause cause, Action<string> progress, CancellationToken token)
    {
        if (LastProfile is not { } current || !DeskClient.TailnetAddress(session.Address)) return null;
        var address = session.Address!;
        return await adaptation.Switch(current, cause,
            async () =>
            {
                var active = await client.PollSession(session.Lease, token);
                bool allowed = PlaybackLease.MatchesSession(session.Lease, address, active.Lease, active.State,
                    active.Address, active.StreamPath, active.Capabilities?.DirectOnly, active.Capabilities?.RelayAllowed);
                return new PlaybackLease(allowed, active.Expires, active.Stream);
            },
            () => RequireDirect(address, token: token),
            () => old.Downshift() == cause,
            async () =>
            {
                progress(cause == DownshiftCause.Decoder
                    ? "解码器启动失败，正在降低一档重新打开画面…"
                    : "检测到持续丢帧，正在降低一档重新打开画面…");
                if (!old.HasExited) old.Kill();
                else if (cause != DownshiftCause.Decoder) throw new InvalidOperationException("播放器已退出。");
                await old.WaitForExitAsync(token).WaitAsync(TimeSpan.FromSeconds(5), token);
                token.ThrowIfCancellationRequested();
                // Reset the host's capture size. A decoder failure may have already ended the app.
                await DeskClient.Run(Moonlight(["quit", address]), 10, token);
            },
            (profile, path) =>
            {
                var next = StreamPlayer.Start(Playback(address, profile), token);
                LastPath = path;
                LastProfile = profile;
                return next;
            }, token);
    }

    /// <summary>Network path measured for the last stream (direct peer-to-peer or relayed) and its latency.</summary>
    internal NetworkPath? LastPath { get; private set; }

    internal void RecordPath(NetworkPath path)
    {
        path.RequireDirect();
        LastPath = path;
    }

    /// <summary>Profile the last stream was opened with.</summary>
    internal StreamProfile? LastProfile { get; private set; }

    /// <summary>
    /// Asks the mesh daemon to reach the host directly. <c>tailscale ping</c> keeps trying until NAT traversal yields a
    /// direct path (or gives up), so the last pong says whether traffic will flow peer-to-peer or through DERP.
    /// </summary>
    internal static async Task<NetworkPath> ProbePath(string address, bool discover = false, CancellationToken token = default)
    {
        if (!DeskClient.TailnetAddress(address)) return NetworkPath.Unknown;
        await VerifyNetworkComponents(token);
        try
        {
            for (int attempt = 0; ; attempt++)
            {
                var result = await DeskClient.Run(Installation.NetworkCLI,
                    ["ping", "--c", discover ? "4" : "1", "--timeout", "2s", address], discover ? 10 : 4, token);
                if (!NetworkPath.AwaitingPeer(discover, attempt, result.ExitCode, result.Output, result.Error))
                    return NetworkPath.Parse(address, result.ExitCode, result.Output);
                await Task.Delay(400, token);
            }
        }
        catch (Exception error) when (error is TimeoutException or IOException or InvalidOperationException
            or UnauthorizedAccessException or System.ComponentModel.Win32Exception)
        {
            return NetworkPath.Unknown;
        }
    }

    /// <summary>
    /// Runs <c>tailscale netcheck</c> through the bundled CLI (its default pipe is our DeskRemoteNetwork daemon, which
    /// supplies the coordinator's STUN map). Never throws: a failed check is itself a finding.
    /// </summary>
    internal static async Task<NetworkDiagnosis> CheckNetwork(CancellationToken token = default)
    {
        try { await VerifyNetworkComponents(token); }
        catch (NetworkServiceException) { return NetworkDiagnosis.ServiceUnavailable; }
        try
        {
            var result = await DeskClient.Run(Installation.NetworkCLI, ["netcheck", "--format=json"], 30, token);
            var diagnosis = NetworkDiagnosis.FromNetcheck(result.ExitCode, result.Output);
            if (!diagnosis.Completed)
                SessionGuard.Log("netcheck: " + MaintenanceLog.ToolFailure("tailscale netcheck", result.ExitCode, "", result.Error, null));
            return diagnosis;
        }
        catch (TimeoutException) { return NetworkDiagnosis.Failed("网络检测超时，当前网络可能拦截了 UDP 或 STUN。"); }
        catch (Exception error) when (error is IOException or InvalidOperationException or UnauthorizedAccessException
            or System.ComponentModel.Win32Exception)
        {
            return NetworkDiagnosis.Failed($"无法运行网络检测：{error.Message}");
        }
    }

    internal static async Task<bool> IsDirect(string address)
    {
        try { return (await ProbePath(address)).Direct; }
        catch (NetworkServiceException) { return false; }
    }

    internal static async Task<NetworkPath> RequireDirect(string address, bool discover = false, CancellationToken token = default)
    {
        var path = await ProbePath(address, discover, token);
        path.RequireDirect();
        return path;
    }

    private static async Task<bool> ReadPaired(ProcessStartInfo list, CancellationToken token)
    {
        try
        {
            var result = await DeskClient.Run(list, 6, token);
            return MoonlightProfile.Paired(result.ExitCode, result.Output);
        }
        catch (TimeoutException) { return false; }
    }

    private string FileInHost(string name) => Path.Combine(sunshineData, name);
}

/// <summary>Turns a negotiated profile into Moonlight arguments, with a local fallback for older servers.</summary>
internal static class StreamProfiles
{
    private static readonly Dictionary<string, StreamProfile> Fallback = new()
    {
        ["2160p60"] = new("2160p60", 3840, 2160, 60, "h264", 80_000),
        ["1440p60"] = new("1440p60", 2560, 1440, 60, "h264", 40_000),
        ["1080p60"] = new("1080p60", 1920, 1080, 60, "h264", 20_000),
    };

    internal static StreamProfile Choose(StreamNegotiation? negotiated, string quality, bool direct)
    {
        if (!direct) throw new InvalidOperationException("尚未建立直连，无法开始串流。");
        if (negotiated is not null) return negotiated.Direct;
        return Fallback.GetValueOrDefault(quality) ?? Fallback["2160p60"];
    }

    internal static string Describe(StreamProfile profile, NetworkPath path)
    {
        string route = path.Direct ? "直连" : path.Relay is { } region ? $"中继 {region}" : "中继";
        string latency = path.LatencyMs is { } ms ? $" {ms} ms" : "";
        return $"{profile.Height}p{profile.Fps} · {profile.Codec.ToUpperInvariant()} · {route}{latency}";
    }

    internal static string[] MoonlightArguments(string address, StreamProfile profile) =>
    [
        "stream", address, "Desktop",
        "--resolution", $"{profile.Width}x{profile.Height}",
        "--fps", profile.Fps.ToString(System.Globalization.CultureInfo.InvariantCulture),
        "--bitrate", profile.BitrateKbps.ToString(System.Globalization.CultureInfo.InvariantCulture),
        // Let Moonlight pick the best codec both ends decode in hardware (AV1 > HEVC > H.264); the bitrate above was
        // sized for the best codec the host can encode.
        "--video-codec", "auto",
        "--display-mode", StreamLifecycle.DisplayMode(profile, Installation.DesktopPolicy("Fullscreen1080p60")),
        "--absolute-mouse", "--no-game-optimization",
        .. StreamLifecycle.PresentationOptions(profile, Installation.DesktopPolicy("FramePacing1080p60"))
    ];
}

internal sealed class NetworkServiceException(string message, Exception? inner = null) : InvalidOperationException(message, inner);

/// <summary>
/// Monitors attached to the desktop of the calling process's session, primary first (index 0 is what Sunshine
/// captures without an <c>output_name</c>). Uses EnumDisplayDevices/EnumDisplaySettings so sizes are physical pixels
/// whatever the process's DPI awareness, and keeps each monitor's GDI device name (<c>\\.\DISPLAYn</c>) so a display
/// index maps to the right Sunshine output even when DISPLAY numbers have gaps.
/// </summary>
internal static class DisplayInventory
{
    internal sealed record Entry(DisplayInfo Info, string Device);

    private const int ENUM_CURRENT_SETTINGS = -1;
    private const int DISPLAY_DEVICE_ATTACHED_TO_DESKTOP = 0x1;
    private const int DISPLAY_DEVICE_PRIMARY_DEVICE = 0x4;
    private const int DISPLAY_DEVICE_MIRRORING_DRIVER = 0x8;

    [System.Runtime.InteropServices.StructLayout(System.Runtime.InteropServices.LayoutKind.Sequential,
        CharSet = System.Runtime.InteropServices.CharSet.Unicode)]
    private struct DISPLAY_DEVICE
    {
        public int cb;
        [System.Runtime.InteropServices.MarshalAs(System.Runtime.InteropServices.UnmanagedType.ByValTStr, SizeConst = 32)]
        public string DeviceName;
        [System.Runtime.InteropServices.MarshalAs(System.Runtime.InteropServices.UnmanagedType.ByValTStr, SizeConst = 128)]
        public string DeviceString;
        public int StateFlags;
        [System.Runtime.InteropServices.MarshalAs(System.Runtime.InteropServices.UnmanagedType.ByValTStr, SizeConst = 128)]
        public string DeviceID;
        [System.Runtime.InteropServices.MarshalAs(System.Runtime.InteropServices.UnmanagedType.ByValTStr, SizeConst = 128)]
        public string DeviceKey;
    }

    /// <summary>DEVMODEW, display variant of the union (220 bytes).</summary>
    [System.Runtime.InteropServices.StructLayout(System.Runtime.InteropServices.LayoutKind.Sequential,
        CharSet = System.Runtime.InteropServices.CharSet.Unicode)]
    private struct DEVMODE
    {
        [System.Runtime.InteropServices.MarshalAs(System.Runtime.InteropServices.UnmanagedType.ByValTStr, SizeConst = 32)]
        public string dmDeviceName;
        public ushort dmSpecVersion;
        public ushort dmDriverVersion;
        public ushort dmSize;
        public ushort dmDriverExtra;
        public uint dmFields;
        public int dmPositionX;
        public int dmPositionY;
        public uint dmDisplayOrientation;
        public uint dmDisplayFixedOutput;
        public short dmColor;
        public short dmDuplex;
        public short dmYResolution;
        public short dmTTOption;
        public short dmCollate;
        [System.Runtime.InteropServices.MarshalAs(System.Runtime.InteropServices.UnmanagedType.ByValTStr, SizeConst = 32)]
        public string dmFormName;
        public ushort dmLogPixels;
        public uint dmBitsPerPel;
        public uint dmPelsWidth;
        public uint dmPelsHeight;
        public uint dmDisplayFlags;
        public uint dmDisplayFrequency;
        public uint dmICMMethod;
        public uint dmICMIntent;
        public uint dmMediaType;
        public uint dmDitherType;
        public uint dmReserved1;
        public uint dmReserved2;
        public uint dmPanningWidth;
        public uint dmPanningHeight;
    }

    [System.Runtime.InteropServices.DllImport("user32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode)]
    [return: System.Runtime.InteropServices.MarshalAs(System.Runtime.InteropServices.UnmanagedType.Bool)]
    private static extern bool EnumDisplayDevicesW(string? lpDevice, uint iDevNum, ref DISPLAY_DEVICE lpDisplayDevice, uint dwFlags);

    [System.Runtime.InteropServices.DllImport("user32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode)]
    [return: System.Runtime.InteropServices.MarshalAs(System.Runtime.InteropServices.UnmanagedType.Bool)]
    private static extern bool EnumDisplaySettingsW(string lpszDeviceName, int iModeNum, ref DEVMODE lpDevMode);

    internal static Entry[] Query()
    {
        var found = new List<(string Device, int Width, int Height, bool Primary)>();
        try
        {
            for (uint i = 0; i < 64; i++)
            {
                var device = new DISPLAY_DEVICE { cb = System.Runtime.InteropServices.Marshal.SizeOf<DISPLAY_DEVICE>() };
                if (!EnumDisplayDevicesW(null, i, ref device, 0)) break;
                if ((device.StateFlags & DISPLAY_DEVICE_ATTACHED_TO_DESKTOP) == 0 ||
                    (device.StateFlags & DISPLAY_DEVICE_MIRRORING_DRIVER) != 0 || string.IsNullOrEmpty(device.DeviceName))
                    continue;
                var mode = new DEVMODE { dmSize = (ushort)System.Runtime.InteropServices.Marshal.SizeOf<DEVMODE>() };
                if (!EnumDisplaySettingsW(device.DeviceName, ENUM_CURRENT_SETTINGS, ref mode) ||
                    mode.dmPelsWidth == 0 || mode.dmPelsHeight == 0)
                    continue;
                found.Add((device.DeviceName, (int)Math.Min(mode.dmPelsWidth, 32768), (int)Math.Min(mode.dmPelsHeight, 32768),
                    (device.StateFlags & DISPLAY_DEVICE_PRIMARY_DEVICE) != 0));
            }
        }
        catch (Exception error) when (error is EntryPointNotFoundException or DllNotFoundException)
        {
            found.Clear();
        }
        if (found.Count == 0)
        {
            try
            {
                found.AddRange(Screen.AllScreens.Select(screen =>
                    (screen.DeviceName, Math.Max(1, screen.Bounds.Width), Math.Max(1, screen.Bounds.Height), screen.Primary)));
            }
            catch (Exception error) when (error is InvalidOperationException or System.ComponentModel.Win32Exception) { }
        }
        if (found.Count == 0) return [new Entry(new DisplayInfo(0, "主显示器", 1920, 1080, true), "")];
        return found
            .OrderByDescending(item => item.Primary)
            .Take(16)
            .Select((item, index) => new Entry(
                new DisplayInfo(index, item.Primary ? "主显示器" : $"显示器 {index + 1}", item.Width, item.Height, item.Primary),
                item.Device))
            .ToArray();
    }
}
