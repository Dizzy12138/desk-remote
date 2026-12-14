using System.Diagnostics;
using System.IO.Compression;
using System.Net;
using System.Net.Http.Headers;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Security.Principal;
using System.Text;
using System.Text.Json;

// Disposable companion to lan-lab.mjs ... mac-to-win stream. No service
// installation, production identity, input injection or system trust changes.
internal static class Program
{
    private const string SunshineHash = "233008e46f4c0e501a586cbfd6c4fd4a4c0d414a0b5fc7f13c070eb92ec3824b";
    private static string stage = "准备";

    public static async Task<int> Main(string[] args)
    {
        Console.OutputEncoding = Encoding.UTF8;
        int seconds = 600;
        if (args.Length is < 2 or > 3 || !PrivateIPv4(args[0]) || args[1].Length != 64 ||
            !args[1].All(char.IsAsciiHexDigit) ||
            args.Length == 3 && (!int.TryParse(args[2], out seconds) || seconds is < 60 or > 660))
        {
            Console.Error.WriteLine("desk-stream-host.exe <Mac LAN IPv4> <probe SHA-256> [seconds 60-660]");
            return 2;
        }
        if (!OperatingSystem.IsWindows() || Console.IsInputRedirected || !Environment.UserInteractive)
        {
            Console.Error.WriteLine("请在 Windows 本机交互式控制台运行。");
            return 2;
        }
        string root = Path.Combine(Path.GetTempPath(), $"desk-stream-{Guid.NewGuid():N}");
        if (root.StartsWith(@"\\") || root.IndexOfAny(['#', '=', '\r', '\n']) >= 0)
        {
            Console.Error.WriteLine("请使用本机临时目录。");
            return 2;
        }
        Console.WriteLine($"Desk Remote · 临时桌面串流测试\n目标 Mac  {args[0]}    最长 {seconds} 秒");
        Console.WriteLine("将分享当前桌面和可能的系统音频，请先关闭敏感窗口和音频。");
        Console.WriteLine("仅供本次测试，关闭键鼠、触控与手柄输入。不会安装服务或更改防火墙。");
        Console.WriteLine($"临时目录  {root}\n探针 SHA-256  {args[1]}");
        Console.Write("核对目标和摘要后输入 START 同意本次分享，其他输入取消。运行中按 Q 停止。 ");
        if (Console.ReadLine() != "START") return 0;

        bool created = false;
        using var stop = new CancellationTokenSource(TimeSpan.FromSeconds(seconds));
        ConsoleCancelEventHandler onCancel = (_, e) => { e.Cancel = true; stop.Cancel(); };
        Console.CancelKeyPress += onCancel;
        var clock = Stopwatch.StartNew();
        try
        {
            using var user = WindowsIdentity.GetCurrent();
            var permissions = new DirectorySecurity();
            permissions.SetAccessRuleProtection(true, false);
            permissions.AddAccessRule(new FileSystemAccessRule(user.User!, FileSystemRights.FullControl,
                InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit, PropagationFlags.None, AccessControlType.Allow));
            if (Directory.Exists(root)) throw new IOException();
            new DirectoryInfo(root).Create(permissions);
            created = true;
            using var job = new LabJob(root);
            var run = Run(root, job, args[0], args[1], stop.Token);
            while (!run.IsCompleted)
            {
                if (Console.KeyAvailable && Console.ReadKey(true).Key == ConsoleKey.Q) stop.Cancel();
                await Task.WhenAny(run, Task.Delay(200));
            }
            await run;
            return 0;
        }
        catch (OperationCanceledException) when (stop.IsCancellationRequested)
        {
            Console.WriteLine(clock.Elapsed.TotalSeconds >= seconds ? "测试时间已到。" : "已取消测试。");
            return 0;
        }
        catch (Exception e)
        {
            // No raw logs, URLs containing credentials, PINs or child command lines.
            Console.Error.WriteLine($"测试未完成 · {stage} · {e.GetType().Name}");
            return 1;
        }
        finally
        {
            Console.CancelKeyPress -= onCancel;
            if (created)
            {
                for (int i = 0; i < 12 && Directory.Exists(root); i++)
                {
                    try { Directory.Delete(root, recursive: true); }
                    catch (Exception e) when (e is IOException or UnauthorizedAccessException) { await Task.Delay(250); }
                }
                Console.WriteLine(Directory.Exists(root) ? $"请核对尚未清理的临时目录 {root}" : "已停止本次进程并清理临时文件。");
            }
        }
    }

    private static bool PrivateIPv4(string value)
    {
        if (!IPAddress.TryParse(value, out var ip) || ip.AddressFamily != AddressFamily.InterNetwork ||
            ip.ToString() != value) return false;
        var b = ip.GetAddressBytes();
        return b[0] == 10 || b[0] == 172 && b[1] is >= 16 and <= 31 || b[0] == 192 && b[1] == 168;
    }

    private static async Task<string> Download(HttpClient http, string root, string name, string hash, CancellationToken token)
    {
        stage = $"下载 {name}";
        Console.WriteLine(stage);
        var dest = Path.Combine(root, name);
        using var response = await http.GetAsync(name, HttpCompletionOption.ResponseHeadersRead, token);
        if (response.StatusCode != HttpStatusCode.OK) throw new HttpRequestException();
        await using var input = await response.Content.ReadAsStreamAsync(token);
        await using var output = new FileStream(dest, FileMode.CreateNew, FileAccess.ReadWrite, FileShare.None, 65536, true);
        byte[] buffer = new byte[65536];
        int read;
        while ((read = await input.ReadAsync(buffer, token)) > 0)
        {
            if (output.Length + read > 80L * 1024 * 1024) throw new InvalidDataException();
            await output.WriteAsync(buffer.AsMemory(0, read), token);
        }
        stage = $"核对 {name} SHA-256";
        output.Position = 0;
        if (!CryptographicOperations.FixedTimeEquals(await SHA256.HashDataAsync(output, token), Convert.FromHexString(hash)))
            throw new InvalidDataException();
        Console.WriteLine($"{name} SHA-256 OK");
        return dest;
    }

    private static async Task Run(string root, LabJob job, string mac, string probeHash, CancellationToken token)
    {
        using var http = new HttpClient(new HttpClientHandler { UseProxy = false, AllowAutoRedirect = false })
            { BaseAddress = new Uri($"http://{mac}:18528/"), Timeout = TimeSpan.FromSeconds(35) };
        string archive = await Download(http, root, "sunshine.zip", SunshineHash, token);
        string probeExe = await Download(http, root, "d.exe", probeHash, token);
        stage = "解压已验证的 Sunshine";
        ZipFile.ExtractToDirectory(archive, root);
        string engine = Path.Combine(root, "Sunshine");
        string sunExe = Path.Combine(engine, "sunshine.exe");
        string config = Path.Combine(root, "lab.conf");
        string cert = Path.Combine(root, "cert.pem");
        string pinFile = Path.Combine(root, "pair-once.txt");
        string credentials = Path.Combine(root, "credentials.json");
        await File.WriteAllTextAsync(Path.Combine(root, "apps.json"),
            """{"env":{},"apps":[{"name":"Desktop","exclude-global-prep-cmd":true}]}""", token);
        await File.WriteAllLinesAsync(config, [
            "port = 48989", "bind_address = 127.0.0.1", "address_family = ipv4", "origin_web_ui_allowed = pc",
            "upnp = disabled", "system_tray = disabled", "install_steam_audio_drivers = disabled",
            "dd_configuration_option = disabled", "mouse = disabled", "keyboard = disabled",
            "controller = disabled", "native_pen_touch = disabled", "lan_encryption_mode = 2", "wan_encryption_mode = 2",
            $"credentials_file = {credentials}", $@"file_state = {root}\state.json", $@"file_apps = {root}\apps.json",
            $@"log_path = {root}\sunshine.log", $"cert = {cert}", $@"pkey = {root}\private.pem"
        ], token);
        stage = "创建一次性 Sunshine 身份";
        string password = Convert.ToHexString(RandomNumberGenerator.GetBytes(32));
        var setup = job.Start(sunExe, engine, config, "--creds", "desk-lab", password);
        await setup.WaitForExitAsync(token).WaitAsync(TimeSpan.FromSeconds(15), token);
        if (setup.ExitCode != 0 || !File.Exists(credentials)) throw new InvalidOperationException();
        stage = "启动本机串流和一次性直连";
        var sun = job.Start(sunExe, engine, config);
        var probe = job.Start(probeExe, root, "--accept-stream");
        Console.WriteLine($"Sunshine PID {sun.Id} · 探针 PID {probe.Id} · 等待直连。按 Q 停止。");
        void CheckProcesses()
        {
            token.ThrowIfCancellationRequested();
            if (!sun.HasExited && !probe.HasExited) return;
            stage = sun.HasExited ? $"Sunshine 已退出 ({sun.ExitCode})" : $"直连探针已退出 ({probe.ExitCode})";
            throw new InvalidOperationException();
        }
        var waiting = Stopwatch.StartNew();
        while (!File.Exists(pinFile) || !File.Exists(cert))
        {
            CheckProcesses();
            if (waiting.Elapsed.TotalSeconds > 90) throw new TimeoutException();
            await Task.Delay(200, token);
        }
        stage = "验证本次 Sunshine 证书和本机配对来源";
        using var expected = X509Certificate2.CreateFromPem(await File.ReadAllTextAsync(cert, token));
        byte[] fingerprint = expected.GetCertHash(HashAlgorithmName.SHA256);
        using var local = new HttpClient(new HttpClientHandler
        {
            UseProxy = false, AllowAutoRedirect = false,
            ServerCertificateCustomValidationCallback = (_, presented, _, _) => presented != null &&
                CryptographicOperations.FixedTimeEquals(presented.GetCertHash(HashAlgorithmName.SHA256), fingerprint)
        }) { BaseAddress = new Uri("https://127.0.0.1:48990/"), Timeout = TimeSpan.FromSeconds(4) };
        local.DefaultRequestHeaders.Authorization = new AuthenticationHeaderValue("Basic",
            Convert.ToBase64String(Encoding.ASCII.GetBytes($"desk-lab:{password}")));
        bool ready = false;
        while (true)
        {
            CheckProcesses();
            string pending;
            try { pending = await local.GetStringAsync("api/pin", token); }
            catch (HttpRequestException e) when (!ready && waiting.Elapsed.TotalSeconds < 60 && e.StatusCode is null)
            {
                await Task.Delay(300, token);
                continue;
            }
            using var json = JsonDocument.Parse(pending);
            var queue = json.RootElement.GetProperty("pairings");
            if (!ready)
            {
                ready = true;
                Console.WriteLine("STREAM READY · 请在指定 Mac 发起配对。");
            }
            if (queue.GetArrayLength() == 0) { await Task.Delay(300, token); continue; }
            if (queue.GetArrayLength() != 1 || queue[0].GetProperty("address").GetString() is not ("127.0.0.1" or "::ffff:127.0.0.1"))
                throw new InvalidDataException();
            var id = queue[0].GetProperty("id").GetString();
            var pin = (await File.ReadAllTextAsync(pinFile, token)).Trim();
            if (id is not { Length: 32 } || !id.All(char.IsAsciiHexDigit) || pin.Length != 4 || !pin.All(char.IsAsciiDigit))
                throw new InvalidDataException();
            stage = "提交一次性配对";
            CheckProcesses();
            string body = $$"""{"pairing_id":"{{id}}","pin":"{{pin}}","name":"Desk Lab Mac"}""";
            using var content = new StringContent(body, Encoding.UTF8, "application/json");
            using var response = await local.PostAsync("api/pin", content, token);
            response.EnsureSuccessStatusCode();
            using var result = JsonDocument.Parse(await response.Content.ReadAsStringAsync(token));
            if (!result.RootElement.GetProperty("status").GetBoolean()) throw new InvalidDataException();
            break;
        }
        Console.WriteLine("已提交配对。请在 Mac 确认 Desktop 可见，再开始播放。按 Q 停止。");
        stage = "临时串流";
        while (!probe.HasExited)
        {
            CheckProcesses();
            await Task.Delay(300, token);
        }
        Console.WriteLine("直连探针已停止。");
    }
}

// The private job contains only this run's children. The kernel closes them
// even on console termination. Normal exits also remove the private directory.
internal sealed class LabJob : IDisposable
{
    [StructLayout(LayoutKind.Sequential)]
    private struct BasicLimits
    {
        public long ProcessTime, JobTime;
        public uint Flags;
        public nuint MinSet, MaxSet;
        public uint ProcessLimit;
        public nuint Affinity;
        public uint Priority, Scheduling;
    }
    [StructLayout(LayoutKind.Sequential)]
    private struct ExtendedLimits
    {
        public BasicLimits Basic;
        public ulong Reads, Writes, Others, ReadBytes, WriteBytes, OtherBytes;
        public nuint ProcessMemory, JobMemory, PeakProcess, PeakJob;
    }
    [DllImport("kernel32.dll", EntryPoint = "CreateJobObjectW")] private static extern nint CreateJobObject(nint attrs, nint name);
    [DllImport("kernel32.dll")] private static extern bool SetInformationJobObject(nint job, int type, ref ExtendedLimits limits, int size);
    [DllImport("kernel32.dll")] private static extern bool AssignProcessToJobObject(nint job, nint process);
    [DllImport("kernel32.dll")] private static extern bool CloseHandle(nint handle);
    private readonly List<Process> children = [];
    private readonly string temporary;
    private nint job;

    internal LabJob(string temporary)
    {
        this.temporary = temporary;
        job = CreateJobObject(0, 0);
        var limits = new ExtendedLimits();
        limits.Basic.Flags = 0x2000; // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
        if (job == 0 || !SetInformationJobObject(job, 9, ref limits, Marshal.SizeOf<ExtendedLimits>()))
        {
            Dispose();
            throw new InvalidOperationException();
        }
    }

    internal Process Start(string exe, string directory, params string[] args)
    {
        var info = new ProcessStartInfo(exe)
        {
            UseShellExecute = false, WorkingDirectory = directory,
            RedirectStandardOutput = true, RedirectStandardError = true, RedirectStandardInput = true
        };
        foreach (var arg in args) info.ArgumentList.Add(arg);
        info.Environment["TEMP"] = info.Environment["TMP"] = temporary;
        var child = Process.Start(info) ?? throw new InvalidOperationException();
        children.Add(child);
        if (!AssignProcessToJobObject(job, child.Handle) && !child.HasExited)
        {
            child.Kill();
            throw new InvalidOperationException();
        }
        child.StandardInput.Close();
        child.BeginOutputReadLine();
        child.BeginErrorReadLine();
        return child;
    }

    public void Dispose()
    {
        if (job != 0) { CloseHandle(job); job = 0; }
        foreach (var child in children)
        {
            try { child.WaitForExit(3000); } catch (InvalidOperationException) { }
            child.Dispose();
        }
    }
}
