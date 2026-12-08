using System.ComponentModel;
using System.Diagnostics;
using System.IO.Compression;
using System.Reflection;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using System.Text.Json;

namespace DeskWindows;

internal static class Installation
{
    internal static readonly string Revision = typeof(Installation).Assembly.GetName().Version!.ToString(3);
    internal static readonly string Components = Path.Combine(DeskClient.Data, "components-" + Revision);
    private const string CertificateName = "certificate.pem";
    private const string SetupMarker = "setup-complete";
    private static readonly Assembly Bundle = typeof(Installation).Assembly;

    internal static readonly string NetworkDirectory = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "Desk Remote", "Network");
    internal static readonly string NetworkCLI = Path.Combine(NetworkDirectory, "tailscale.exe");
    private static readonly string[] NetworkFiles = ["tailscale.exe", "tailscaled.exe", "wintun.dll", "LICENSE", "WINTUN-LICENSE.txt"];
    internal static bool Ready => File.Exists(NetworkCLI) && File.Exists(Path.Combine(Components, SetupMarker));

    internal static async Task<string[]> ReadStartupLog()
    {
        string path = Path.Combine(NetworkDirectory, "startup.log");
        await using var file = new FileStream(path, FileMode.Open, FileAccess.Read,
            FileShare.ReadWrite | FileShare.Delete, bufferSize: 4096, useAsync: true);
        using var reader = new StreamReader(file);
        var lines = new Queue<string>(15);
        while (await reader.ReadLineAsync() is { } line)
        {
            if (lines.Count == 15) lines.Dequeue();
            lines.Enqueue(line);
        }
        return lines.ToArray();
    }

    internal static Task PrepareComponents() => Task.Run(async () =>
    {
        string ready = Path.Combine(Components, "files-ready");
        if (File.Exists(ready)) return;
        Directory.CreateDirectory(Components);

        // Keep the directory in place. On Windows a scanner can hold extracted files
        // open, which prevents moving their parent directory even after extraction ends.
        await Prepare("Sunshine", () => Extract("Sunshine.zip", Components));
        await Prepare("Moonlight", () => Extract("Moonlight.zip", Path.Combine(Components, "Moonlight")));
        var network = Directory.CreateDirectory(Path.Combine(Components, "network")).FullName;
        foreach (string file in NetworkFiles)
            await Prepare("后台组网组件", () => Copy(file, Path.Combine(network, file)));
        await Prepare("许可信息", () => Copy("THIRD-PARTY.txt", Path.Combine(Components, "THIRD-PARTY.txt")));
        if (!File.Exists(Path.Combine(Components, "Sunshine", "sunshine.exe")) ||
            !File.Exists(Path.Combine(Components, "Moonlight", "Moonlight.exe")))
            throw new InvalidDataException("安装程序中的串流组件不完整。");
        await Prepare("安装记录", () => File.WriteAllTextAsync(ready, Revision));
    });

    private static async Task Prepare(string component, Func<Task> action)
    {
        for (int attempt = 0; ; attempt++)
        {
            try
            {
                await action();
                return;
            }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException)
            {
                if (attempt >= 3)
                    throw new IOException($"无法准备 {component}。Windows 拒绝访问安装文件或文件正被占用。{error.Message}", error);
                await Task.Delay(TimeSpan.FromMilliseconds(300 * (1 << attempt)));
            }
        }
    }

    private static Task Extract(string resource, string destination)
    {
        using var source = Required(resource);
        using var archive = new ZipArchive(source, ZipArchiveMode.Read);
        archive.ExtractToDirectory(destination, overwriteFiles: true);
        return Task.CompletedTask;
    }

    internal static async Task<Enrollment?> Profile()
    {
        using var stream = Bundle.GetManifestResourceStream("Desk.Install.enrollment.json");
        if (stream is null) return null;
        var profile = await JsonSerializer.DeserializeAsync<Enrollment>(stream, DeskClient.Json);
        return profile is { Deployment: true } && !string.IsNullOrWhiteSpace(profile.Invitation) ? profile : null;
    }

    internal static X509Certificate2? PilotCertificate()
    {
        using var stream = Bundle.GetManifestResourceStream("Desk.Install." + CertificateName);
        if (stream is null) return null;
        using var reader = new StreamReader(stream);
        return X509Certificate2.CreateFromPem(reader.ReadToEnd());
    }

    internal static Uri? PilotOrigin()
    {
        using var stream = Bundle.GetManifestResourceStream("Desk.Install.enrollment.json");
        if (stream is null) return null;
        var profile = JsonSerializer.Deserialize<Enrollment>(stream, DeskClient.Json);
        return profile is null ? null : DeskClient.SecureServer(profile.Server);
    }

    internal static async Task Configure()
    {
        static string Quote(string value) => "'" + value.Replace("'", "''") + "'";
        string sunshine = Quote(Path.Combine(Components, "Sunshine", "sunshine.exe"));
        string target = Quote(NetworkDirectory);
        string source = Quote(Path.Combine(Components, "network"));
        string setupLog = Quote(Path.Combine(DeskClient.Data, "network-setup.log"));
        using var checks = Required("network-hashes.json");
        var hashes = await JsonSerializer.DeserializeAsync<Dictionary<string, string>>(checks)
            ?? throw new InvalidDataException("缺少后台组网组件校验值。");
        var fileEntries = string.Join(";", NetworkFiles.Select(file => $"{Quote(file)}={Quote(hashes[file])}"));
        string script = $$"""
            $ErrorActionPreference = 'Stop'
            trap { $_.Exception.Message | Set-Content -LiteralPath {{setupLog}}; exit 1 }
            $source = {{source}}
            $target = {{target}}
            $hashes = @{ {{fileEntries}} }
            $service = Get-Service -Name 'DeskRemoteNetwork' -ErrorAction SilentlyContinue
            if ($service -and $service.Status -ne 'Stopped') { Stop-Service -Name 'DeskRemoteNetwork' -Force }
            New-Item -Path $target -ItemType Directory -Force | Out-Null
            foreach ($file in $hashes.Keys) {
                $original = Join-Path $source $file
                $installed = Join-Path $target $file
                Copy-Item -LiteralPath $original -Destination $installed -Force
                if ((Get-FileHash -LiteralPath $installed -Algorithm SHA256).Hash -ne $hashes[$file]) {
                    Remove-Item -LiteralPath $installed -Force
                    throw "后台组网文件校验失败：$file"
                }
            }
            if (-not $service) {
                $daemon = Join-Path $target 'tailscaled.exe'
                & $daemon install-system-daemon
                if ($LASTEXITCODE -ne 0) { throw "注册 Desk Remote 服务失败（$LASTEXITCODE）。" }
            }
            $networkSetup = Get-Service -Name 'NetSetupSvc'
            if ($networkSetup.Status -eq 'Stopped') { Start-Service -Name 'NetSetupSvc' }
            Start-Service -Name 'DeskRemoteNetwork'
            $program = {{sunshine}}
            if (Get-NetFirewallRule -Name 'DeskRemote.Stream.TCP' -ErrorAction SilentlyContinue) {
                Set-NetFirewallRule -Name 'DeskRemote.Stream.TCP' -Program $program -LocalAddress '100.64.0.0/10' -RemoteAddress '100.64.0.0/10' -LocalPort 47984,47989,48010
            } else {
                New-NetFirewallRule -Name 'DeskRemote.Stream.TCP' -DisplayName 'Desk Remote Streaming TCP' -Program $program -Direction Inbound -Action Allow -LocalAddress '100.64.0.0/10' -RemoteAddress '100.64.0.0/10' -Protocol TCP -LocalPort 47984,47989,48010 | Out-Null
            }
            if (Get-NetFirewallRule -Name 'DeskRemote.Stream.UDP' -ErrorAction SilentlyContinue) {
                Set-NetFirewallRule -Name 'DeskRemote.Stream.UDP' -Program $program -LocalAddress '100.64.0.0/10' -RemoteAddress '100.64.0.0/10' -LocalPort 47998,47999,48000,48002,48010
            } else {
                New-NetFirewallRule -Name 'DeskRemote.Stream.UDP' -DisplayName 'Desk Remote Streaming UDP' -Program $program -Direction Inbound -Action Allow -LocalAddress '100.64.0.0/10' -RemoteAddress '100.64.0.0/10' -Protocol UDP -LocalPort 47998,47999,48000,48002,48010 | Out-Null
            }
            """;
        var options = new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, "WindowsPowerShell", "v1.0", "powershell.exe"))
        {
            UseShellExecute = true, Verb = "runas", WindowStyle = ProcessWindowStyle.Hidden
        };
        foreach (var argument in new[] { "-NoProfile", "-NonInteractive", "-EncodedCommand",
            Convert.ToBase64String(Encoding.Unicode.GetBytes(script)) }) options.ArgumentList.Add(argument);
        try
        {
            using var process = Process.Start(options) ?? throw new InvalidOperationException("无法启动系统授权。");
            await process.WaitForExitAsync();
            if (process.ExitCode != 0)
            {
                string log = Path.Combine(DeskClient.Data, "network-setup.log");
                string detail = File.Exists(log) ? (await File.ReadAllTextAsync(log)).Trim() : $"退出码 {process.ExitCode}";
                throw new InvalidOperationException($"Desk Remote 后台服务配置失败。{detail}");
            }
            await File.WriteAllTextAsync(Path.Combine(Components, SetupMarker), Revision);
        }
        catch (Win32Exception error) when (error.NativeErrorCode == 1223)
        {
            throw new InvalidOperationException("系统授权已取消，可以从 Desk Remote 继续配置。");
        }
    }

    private static Stream Required(string name) => Bundle.GetManifestResourceStream("Desk.Install." + name)
        ?? throw new InvalidDataException($"安装程序缺少 {name}。");

    private static async Task Copy(string name, string path)
    {
        using var input = Required(name);
        using var output = File.Create(path);
        await input.CopyToAsync(output);
    }
}
