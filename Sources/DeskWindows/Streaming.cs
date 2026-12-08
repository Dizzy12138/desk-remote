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
        if (!DeskClient.TailnetAddress(address)) throw new InvalidDataException("被控端需要有效的组网地址。");
        if (customLauncher is not null) hostLauncher = customLauncher;
        int targetDisplay = Math.Max(0, displayIndex ?? currentDisplayIndex);
        if (host is { HasExited: false } && hostAddress == address && currentDisplayIndex == targetDisplay) return;
        StopHost();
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
            lines.Add($@"output_name = \\.\DISPLAY{currentDisplayIndex + 1}");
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
        host = hostLauncher is not null
            ? hostLauncher(SunshineExe, [config])
            : DeskClient.Launch(SunshineExe, [config]);
        hostAddress = address;
    }

    internal async Task SwitchHostDisplay(int displayIndex)
    {
        int clamped = Math.Max(0, displayIndex);
        if (clamped == currentDisplayIndex) return;
        currentDisplayIndex = clamped;
        if (hostAddress is { } address)
        {
            StopHost();
            await StartHost(address, clamped);
        }
    }

    internal async Task RestartHostIfRunning()
    {
        string? address = hostAddress;
        StopHost();
        if (address is not null)
        {
            await StartHost(address, currentDisplayIndex);
        }
    }

    internal void StopHost()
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
                    captureIssue = null;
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
        if (hostAddress is null || host is not { HasExited: false } || !File.Exists(FileInHost("cert.pem"))) return;
        Pairing? job = pushedJob;
        if (job is null)
        {
            var queue = await client.Host(HttpMethod.Get, "v1/pairing");
            job = queue.GetProperty("job").Deserialize<Pairing>(DeskClient.Json);
        }
        if (job is null || job.Lease == lastPairing || !DeskClient.TailnetAddress(job.Source) ||
            job.Pin.Length != 4 || !job.Pin.All(char.IsAsciiDigit)) return;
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
            lastPairing = job.Lease;
    }

    internal async Task<Process> OpenStream(StreamLease session, bool ultra, Action<string> reportStage)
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
        reportStage("正在打开远程画面");
        return DeskClient.Launch(MoonlightExe, ["stream", session.Address!, "Desktop", "--resolution", ultra ? "3840x2160" : "1920x1080", "--fps", "60",
            "--bitrate", ultra ? "40000" : "15000", "--display-mode", "windowed", "--absolute-mouse", "--no-game-optimization"]);
    }

    private static async Task<bool> ReadPaired(string address)
    {
        try { return (await DeskClient.Run(MoonlightExe, ["list", address], 6)).ExitCode == 0; }
        catch (TimeoutException) { return false; }
    }

    private string FileInHost(string name) => Path.Combine(sunshineData, name);
}

internal sealed class NetworkServiceException(string message, Exception? inner = null) : InvalidOperationException(message, inner);
