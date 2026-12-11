using System.Diagnostics;
using System.IO.Pipes;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Security.Cryptography.X509Certificates;
using System.Security.Principal;
using System.Text;
using System.Text.Json;

namespace DeskWindows;

internal sealed class Streaming(DeskClient client, string? dataRoot = null)
{
    private const string NetworkStatusUrl = "http://local-tailscaled.sock/localapi/v0/status?peers=false";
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
    private readonly string workRoot = dataRoot ?? DeskClient.Data;
    private readonly string sunshineData = Path.Combine(dataRoot ?? DeskClient.Data, "Sunshine");
    private Func<string, IEnumerable<string>, Process>? hostLauncher;
    private Process? host;
    private string? hostAddress;
    private int currentDisplayIndex;
    private string? lastPairing;
    private long startupLogOffset;
    private string? captureIssue;
    // The service's 14 s loop and its SSE watcher both drive Sunshine; without a lock two StartHost calls could each
    // launch a SYSTEM Sunshine and orphan one of them.
    private readonly SemaphoreSlim hostLock = new(1, 1);
    // StopHost must never wait for hostLock: it is called on the UI thread while a StartHost continuation may need
    // that thread. It bumps the generation instead, and a start that finishes afterwards discards its process.
    private readonly object stateGate = new();
    private long hostGeneration;
    private readonly HashSet<string> encoders = [];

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

    internal async Task<string> Join(bool forController = false)
    {
        await joining.WaitAsync();
        try
        {
            string cli = Installation.NetworkCLI;
            bool useHostIdentity = !forController || (client.Registered && client.HostOrigin == client.ControllerOrigin);
            if (forController && useHostIdentity)
            {
                await client.BindControllerToLocalHostIfPossible();
            }

            string serverOrigin = useHostIdentity
                ? (client.HostOrigin ?? throw new InvalidOperationException("本机尚未登记为被控设备。"))
                : (client.ControllerOrigin ?? throw new InvalidOperationException("请先登录控制端账号。"));

            if (!(await client.SendTo(serverOrigin, HttpMethod.Get, "v1/network")).GetProperty("managed").GetBoolean())
                throw new InvalidOperationException("管理服务还没启用 Headscale。");

            string route = useHostIdentity ? "v1/network/host" : "v1/network/controller";
            var identity = useHostIdentity
                ? await client.Host(HttpMethod.Get, route)
                : await client.Control(HttpMethod.Get, route);

            var origin = DeskClient.SecureServer(identity.GetProperty("server").GetString()!);
            string tag = identity.GetProperty("tag").GetString()!;
            var status = await ReadNetwork(tag);
            if (status.Address is not null) return status.Address;
            var flags = new List<string>
            {
                "up", $"--login-server={origin.GetLeftPart(UriPartial.Authority)}",
                "--accept-dns=false", "--accept-routes=false", "--unattended=true", "--timeout=18s"
            };
            if (status.Other || (status.Backend == "Running" && !status.Own))
                throw new InvalidOperationException("Desk Remote 后台服务已绑定其他设备身份。");
            if (status.Own)
            {
                await ApplyNetwork(cli, flags);
            }
            else
            {
                var ticket = useHostIdentity
                    ? await client.Host(HttpMethod.Post, route)
                    : await client.Control(HttpMethod.Post, route);
                if (DeskClient.SecureServer(ticket.GetProperty("server").GetString()!) != origin)
                    throw new InvalidDataException("入网凭据与组网服务不匹配。");
                Directory.CreateDirectory(workRoot);
                var keyFile = Path.Combine(workRoot, $"join-{Guid.NewGuid():N}");
                try
                {
                    await File.WriteAllTextAsync(keyFile, ticket.GetProperty("key").GetString());
                    flags.Add($"--auth-key=file:{keyFile}");
                    await ApplyNetwork(cli, flags);
                }
                finally { File.Delete(keyFile); }
            }
            return (await ReadNetwork(tag)).Address ??
                throw new InvalidOperationException("后台服务尚未获得组网地址，请稍后重试。");
        }
        finally { joining.Release(); }
    }

    private static async Task ApplyNetwork(string cli, List<string> flags)
    {
        (int ExitCode, string Output, string Error) update;
        try { update = await DeskClient.Run(cli, flags, 24); }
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

    private static async Task<(string? Address, string? Backend, bool Own, bool Other)> ReadNetwork(string tag)
    {
        JsonElement payload;
        try
        {
            payload = await LocalNetwork.GetFromJsonAsync<JsonElement>(NetworkStatusUrl);
        }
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
            "address_family = ipv4", $"bind_address = {address}", "origin_web_ui_allowed = wan",
            "upnp = disabled", "system_tray = disabled", "lan_encryption_mode = 2", "wan_encryption_mode = 2",
            $"credentials_file = {FileInHost("credentials.json")}", $"file_state = {FileInHost("state.json")}",
            $"file_apps = {FileInHost("apps.json")}", $"log_path = {FileInHost("sunshine.log")}",
            $"cert = {FileInHost("cert.pem")}", $"pkey = {FileInHost("key.pem")}"
        };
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
            var credentials = await DeskClient.Run(SunshineExe, [config, "--creds", "desk-local", await File.ReadAllTextAsync(FileInHost("local-password"))]);
            if (credentials.ExitCode != 0 || !File.Exists(FileInHost("credentials.json")))
                throw new InvalidOperationException("无法初始化 Windows 串流组件。");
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
            if (generation != Interlocked.Read(ref hostGeneration))
            {
                // StopHost ran while this start was in progress.
                try { launched.Kill(); } catch (InvalidOperationException) { } catch (System.ComponentModel.Win32Exception) { }
                launched.Dispose();
                return;
            }
            host = launched;
            hostAddress = address;
        }
    }

    internal async Task SwitchHostDisplay(int displayIndex)
    {
        await hostLock.WaitAsync();
        try
        {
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

    internal async Task RestartHostIfRunning()
    {
        await hostLock.WaitAsync();
        try
        {
            string? address = hostAddress;
            StopHostCore();
            if (address is not null)
            {
                await StartHostCore(address, currentDisplayIndex, null);
            }
        }
        finally { hostLock.Release(); }
    }

    internal void StopHost()
    {
        Interlocked.Increment(ref hostGeneration);
        StopHostCore();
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

    internal async Task AcceptPairing(Pairing? pushedJob = null)
    {
        await hostLock.WaitAsync();
        try { await AcceptPairingCore(pushedJob); }
        finally { hostLock.Release(); }
    }

    private async Task AcceptPairingCore(Pairing? pushedJob)
    {
        if (hostAddress is null || host is not { HasExited: false } || !File.Exists(FileInHost("cert.pem"))) return;
        Pairing? job = pushedJob;
        if (job is null)
        {
            var queue = await client.Host(HttpMethod.Get, "v1/pairing");
            job = queue.GetProperty("job").Deserialize<Pairing>(DeskClient.Json);
        }
        if (job is null || !DeskClient.TailnetAddress(job.Source) ||
            job.Pin is not { Length: 4 } || !job.Pin.All(char.IsAsciiDigit)) return;
        // Keyed on lease AND PIN: a mobile Moonlight generates its own PIN and the controller submits it later, so
        // the same lease must be accepted again whenever its PIN changes.
        string pairingKey = $"{job.Lease}:{job.Pin}";
        if (pairingKey == lastPairing) return;
        using var expected = X509Certificate2.CreateFromPem(await File.ReadAllTextAsync(FileInHost("cert.pem")));
        using var http = new HttpClient(new HttpClientHandler
        {
            UseProxy = false, AllowAutoRedirect = false,
            ServerCertificateCustomValidationCallback = (_, cert, _, _) =>
                cert is not null && cert.RawData.AsSpan().SequenceEqual(expected.RawData)
        }) { BaseAddress = new Uri($"https://{hostAddress}:47990"), Timeout = TimeSpan.FromSeconds(4) };
        var localPassword = await File.ReadAllTextAsync(FileInHost("local-password"));
        http.DefaultRequestHeaders.Authorization = new AuthenticationHeaderValue("Basic",
            Convert.ToBase64String(Encoding.UTF8.GetBytes($"desk-local:{localPassword}")));
        var pending = await http.GetFromJsonAsync<JsonElement>("/api/pin");
        var matches = pending.GetProperty("pairings").EnumerateArray().Where(item =>
            item.GetProperty("address").GetString() is string source && (source == job.Source || source == $"::ffff:{job.Source}")).ToArray();
        if (matches.Length != 1) return;
        using var response = await http.PostAsJsonAsync("/api/pin", new
        {
            pairing_id = matches[0].GetProperty("id").GetString(), pin = job.Pin, name = $"Desk Remote {job.Source}"
        });
        if (response.IsSuccessStatusCode && (await response.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("status").GetBoolean())
            lastPairing = pairingKey;
    }

    internal async Task<Process> OpenStream(StreamLease session, string quality, Action<string> reportStage)
    {
        if (!DeskClient.TailnetAddress(session.Address))
            throw new InvalidDataException("串流会话缺少有效的组网地址。");
        if (session.Pin is { Length: 4 } pin && pin.All(char.IsAsciiDigit))
        {
            reportStage("正在配对");
            if (await ReadPaired(session.Address!) == false)
            {
                var pairing = await DeskClient.Run(MoonlightExe, ["pair", session.Address!, "--pin", pin], 24);
                if (pairing.ExitCode != 0 && !await ReadPaired(session.Address!))
                    throw new InvalidOperationException("自动配对失败，请检查远端串流服务。");
            }
            await client.Complete(session.Lease);
        }
        reportStage("正在检测网络路径");
        var path = await ProbePath(session.Address!);
        var profile = StreamProfiles.Choose(session.Stream, quality, path.Direct);
        LastPath = path;
        LastProfile = profile;
        reportStage($"正在打开远程画面（{StreamProfiles.Describe(profile, path)}）");
        return DeskClient.Launch(MoonlightExe, StreamProfiles.MoonlightArguments(session.Address!, profile));
    }

    /// <summary>
    /// Restarts the player with a new profile mid-session: asks the host to end the running stream (so it re-inits
    /// capture at the new resolution) and launches Moonlight again. The caller has already stopped the old player.
    /// </summary>
    internal async Task<Process> Relaunch(string address, StreamProfile profile, NetworkPath path)
    {
        if (!DeskClient.TailnetAddress(address)) throw new InvalidDataException("串流会话缺少有效的组网地址。");
        try { await DeskClient.Run(MoonlightExe, ["quit", address], 10); }
        catch (Exception error) when (error is TimeoutException or InvalidOperationException or System.ComponentModel.Win32Exception) { }
        LastPath = path;
        LastProfile = profile;
        return DeskClient.Launch(MoonlightExe, StreamProfiles.MoonlightArguments(address, profile));
    }

    /// <summary>Network path measured for the last stream (direct peer-to-peer or relayed) and its latency.</summary>
    internal NetworkPath? LastPath { get; private set; }

    /// <summary>Profile the last stream was opened with.</summary>
    internal StreamProfile? LastProfile { get; private set; }

    /// <summary>
    /// Asks the mesh daemon to reach the host directly. <c>tailscale ping</c> keeps trying until NAT traversal yields a
    /// direct path (or gives up), so the last pong says whether traffic will flow peer-to-peer or through DERP.
    /// </summary>
    internal static async Task<NetworkPath> ProbePath(string address)
    {
        try
        {
            var result = await DeskClient.Run(Installation.NetworkCLI, ["ping", "--c", "8", "--timeout", "2s", address], 20);
            return NetworkPath.Parse(result.Output);
        }
        catch (Exception error) when (error is TimeoutException or FileNotFoundException or InvalidOperationException)
        {
            return new NetworkPath(Direct: false, Relay: null, LatencyMs: null);
        }
    }

    private static async Task<bool> ReadPaired(string address)
    {
        try { return (await DeskClient.Run(MoonlightExe, ["list", address], 6)).ExitCode == 0; }
        catch (TimeoutException) { return false; }
    }

    private string FileInHost(string name) => Path.Combine(sunshineData, name);
}

/// <summary>Result of a mesh ping: whether the path is direct, the DERP region when relayed, and round-trip time.</summary>
internal sealed record NetworkPath(bool Direct, string? Relay, int? LatencyMs)
{
    /// <summary>
    /// Path class reported to the server: <c>direct</c> or <c>relay</c>; null when the probe got no pong at all
    /// (inconclusive, must not trigger a switch).
    /// </summary>
    internal string? Kind => Direct ? "direct" : Relay is not null || LatencyMs is not null ? "relay" : null;

    private static readonly System.Text.RegularExpressions.Regex Pong = new(
        @"pong from .* via (?<via>\S+(?:\([^)]*\))?)(?: in (?<ms>\d+(?:\.\d+)?)ms)?",
        System.Text.RegularExpressions.RegexOptions.CultureInvariant);

    internal static NetworkPath Parse(string output)
    {
        NetworkPath result = new(false, null, null);
        foreach (string line in output.Split('\n'))
        {
            var match = Pong.Match(line);
            if (!match.Success) continue;
            string via = match.Groups["via"].Value;
            int? latency = double.TryParse(match.Groups["ms"].Value, System.Globalization.NumberStyles.Float,
                System.Globalization.CultureInfo.InvariantCulture, out double ms) ? (int)Math.Round(ms) : null;
            bool relayed = via.StartsWith("DERP(", StringComparison.OrdinalIgnoreCase);
            result = new NetworkPath(!relayed, relayed ? via[5..].TrimEnd(')') : null, latency);
        }
        return result;
    }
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
        if (negotiated is not null) return direct ? negotiated.Direct : negotiated.Relay;
        // Server predates negotiation: honour an explicit tier, otherwise 4K on direct paths and 1080p when relayed.
        string tier = quality != "auto" && Fallback.ContainsKey(quality) ? quality : direct ? "2160p60" : "1080p60";
        var profile = Fallback[tier];
        return direct ? profile : profile with { BitrateKbps = Math.Min(profile.BitrateKbps, 12_000) };
    }

    /// <summary>Height of a quality tier id such as <c>1440p60</c>; null for <c>auto</c> or unknown.</summary>
    internal static int? TierHeight(string tier)
    {
        int p = tier.IndexOf('p');
        return p > 0 && int.TryParse(tier.AsSpan(0, p), out int height) ? height : null;
    }

    /// <summary>True when two profiles would run the stream differently (codec is negotiated by Moonlight itself).</summary>
    internal static bool Differs(StreamProfile a, StreamProfile b) =>
        a.Width != b.Width || a.Height != b.Height || a.Fps != b.Fps || a.BitrateKbps != b.BitrateKbps;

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
        "--display-mode", "windowed", "--absolute-mouse", "--no-game-optimization"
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
