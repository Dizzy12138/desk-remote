using System.ComponentModel;
using System.Diagnostics;
using System.IO.Compression;
using System.Reflection;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using System.Text.Json;
using Microsoft.Win32;

namespace DeskWindows;

internal record ManagedPolicy(string? Server, string? Ticket, string Mode, string? UpdateUrl, bool DisableAutoUpdate)
{
    internal Enrollment? ToEnrollment()
    {
        if (string.IsNullOrWhiteSpace(Server) || string.IsNullOrWhiteSpace(Ticket) || !EnrollmentLink.ValidTicket(Ticket))
            return null;
        return new Enrollment(Server, Ticket, Deployment: Mode == "deploy", HostOnly: true, Mode: Mode);
    }
}

internal static class Installation
{
    internal static readonly string Revision = typeof(Installation).Assembly.GetName().Version!.ToString(3);
    private static readonly string ExtractedComponents = Path.Combine(DeskClient.Data, "components-" + Revision);
    private static readonly string InstalledBase = AppContext.BaseDirectory;
    private const string CertificateName = "certificate.pem";
    private const string SetupMarker = "setup-complete";
    private static readonly Assembly Bundle = typeof(Installation).Assembly;

    // Components next to a copy in Downloads or %LOCALAPPDATA% are user-writable and must never be launched by SYSTEM,
    // so only a Program Files installation counts.
    internal static bool IsMsiInstalled =>
        MachineSecurity.UnderProgramFiles(InstalledBase) &&
        File.Exists(Path.Combine(InstalledBase, "Sunshine", "sunshine.exe")) &&
        File.Exists(Path.Combine(InstalledBase, "Moonlight", "Moonlight.exe"));

    internal static string Components => IsMsiInstalled ? InstalledBase : ExtractedComponents;

    internal static readonly string NetworkDirectory = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "Desk Remote", "Network");
    internal static readonly string NetworkCLI = Path.Combine(NetworkDirectory, "tailscale.exe");
    private static readonly string[] NetworkFiles = ["tailscale.exe", "tailscaled.exe", "wintun.dll", "LICENSE", "WINTUN-LICENSE.txt"];
    internal static bool Ready => File.Exists(NetworkCLI) && (IsMsiInstalled || File.Exists(Path.Combine(ExtractedComponents, SetupMarker)));

    internal static ManagedPolicy ReadManagedPolicy()
    {
        string? server = null, ticket = null, mode = null, updateUrl = null;
        bool disableUpdate = false;

        foreach ((RegistryKey hive, string subKey) in new (RegistryKey, string)[]
        {
            (Registry.CurrentUser, @"SOFTWARE\DeskRemote"),
            (Registry.LocalMachine, @"SOFTWARE\DeskRemote"),
            (Registry.LocalMachine, @"SOFTWARE\Policies\DeskRemote"),
        })
        {
            try
            {
                using var key = hive.OpenSubKey(subKey);
                if (key is null) continue;
                if (key.GetValue("Server") is string s && !string.IsNullOrWhiteSpace(s)) server = s.Trim();
                if (key.GetValue("Ticket") is string t && !string.IsNullOrWhiteSpace(t)) ticket = t.Trim();
                if (key.GetValue("Mode") is string m && !string.IsNullOrWhiteSpace(m)) mode = m.Trim().ToLowerInvariant();
                // Update source and update switch are machine policy only: HKCU is writable by any process of the user.
                if (hive == Registry.CurrentUser) continue;
                if (key.GetValue("UpdateUrl") is string u && !string.IsNullOrWhiteSpace(u)) updateUrl = u.Trim();
                if (key.GetValue("DisableAutoUpdate") is int d) disableUpdate = d != 0;
                else if (key.GetValue("DisableAutoUpdate") is string ds && bool.TryParse(ds, out bool db)) disableUpdate = db;
            }
            catch
            {
                // Ignore inaccessible registry hives.
            }
        }

        if (string.IsNullOrWhiteSpace(ticket) && ReadSecuredTicket() is { } secured) ticket = secured;
        if (string.IsNullOrWhiteSpace(ticket))
        {
            string programDataProfile = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "DeskRemote", "enrollment.json");
            // Standard users can create files in ProgramData, so only trust a profile placed there by an administrator.
            if (File.Exists(programDataProfile) && MachineSecurity.IsAdminOwnedFile(programDataProfile))
            {
                try
                {
                    var profile = JsonSerializer.Deserialize<Enrollment>(File.ReadAllBytes(programDataProfile), DeskClient.Json);
                    if (profile is not null && !string.IsNullOrWhiteSpace(profile.Invitation))
                    {
                        server ??= profile.Server;
                        ticket = profile.Invitation;
                        mode ??= profile.Deployment ? "deploy" : "invite";
                    }
                }
                catch
                {
                    // Ignore malformed file.
                }
            }
        }

        string resolvedMode = mode is "invite" or "deploy" or "controller" ? mode : "deploy";
        return new ManagedPolicy(server, ticket, resolvedMode, updateUrl, disableUpdate);
    }

    /// <summary>
    /// Removes the one-time enrollment ticket the MSI stored under HKLM once it has been used: the key is readable by
    /// every local user, and a deployment ticket could otherwise be reused to enroll other machines.
    /// </summary>
    internal static void ForgetInstallTicket()
    {
        try
        {
            using var key = Registry.LocalMachine.OpenSubKey(@"SOFTWARE\DeskRemote", writable: true);
            key?.DeleteValue("Ticket", throwOnMissingValue: false);
        }
        catch (Exception error) when (error is UnauthorizedAccessException or System.Security.SecurityException or IOException)
        {
            // Best effort; the server also limits and expires deployment tickets.
        }
        try { File.Delete(SecuredTicketFile); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
    }

    private static string SecuredTicketFile => Path.Combine(DeskClient.MachineData, "install-ticket.dpapi");

    /// <summary>
    /// Called by the SYSTEM service first thing at start: moves the MSI's enrollment ticket out of
    /// <c>HKLM\SOFTWARE\DeskRemote</c> (readable by every local user) into the SYSTEM/Administrators-only
    /// ProgramData folder, so it stays exposed only between MSI install and service start rather than until a
    /// successful enrollment (which may never come if the server is unreachable).
    /// </summary>
    internal static void SecureInstallTicket()
    {
        if (!MachineSecurity.IsPrivileged || !MachineSecurity.IsPrivateDirectory(DeskClient.MachineData)) return;
        try
        {
            using var key = Registry.LocalMachine.OpenSubKey(@"SOFTWARE\DeskRemote", writable: true);
            if (key?.GetValue("Ticket") is not string raw) return;
            string ticket = raw.Trim();
            if (EnrollmentLink.ValidTicket(ticket))
            {
                string temporary = SecuredTicketFile + ".new";
                File.WriteAllBytes(temporary, System.Security.Cryptography.ProtectedData.Protect(
                    Encoding.UTF8.GetBytes(ticket), null, System.Security.Cryptography.DataProtectionScope.LocalMachine));
                File.Move(temporary, SecuredTicketFile, overwrite: true);
            }
            key.DeleteValue("Ticket", throwOnMissingValue: false);
        }
        catch (Exception error) when (error is UnauthorizedAccessException or System.Security.SecurityException or IOException
            or System.Security.Cryptography.CryptographicException)
        {
            // Best effort: if the move fails the ticket stays where the MSI put it and is removed after enrollment.
        }
    }

    /// <summary>The ticket moved by <see cref="SecureInstallTicket"/>; only SYSTEM/elevated processes can read it.</summary>
    private static string? ReadSecuredTicket()
    {
        try
        {
            if (!File.Exists(SecuredTicketFile) || !MachineSecurity.IsPrivateDirectory(DeskClient.MachineData)) return null;
            string ticket = Encoding.UTF8.GetString(System.Security.Cryptography.ProtectedData.Unprotect(
                File.ReadAllBytes(SecuredTicketFile), null, System.Security.Cryptography.DataProtectionScope.LocalMachine));
            return EnrollmentLink.ValidTicket(ticket) ? ticket : null;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException
            or System.Security.Cryptography.CryptographicException)
        {
            return null;
        }
    }

    internal static void EnsureProtocolRegistered()
    {
        try
        {
            using var systemKey = Registry.LocalMachine.OpenSubKey(@"SOFTWARE\Classes\deskremote");
            if (systemKey is not null) return; // Already registered machine-wide by MSI.

            string? exe = Environment.ProcessPath;
            if (string.IsNullOrWhiteSpace(exe) || !File.Exists(exe)) return;
            using var key = Registry.CurrentUser.CreateSubKey(@"Software\Classes\deskremote");
            key.SetValue("", "URL:Desk Remote Enrollment");
            key.SetValue("URL Protocol", "");
            using var icon = key.CreateSubKey("DefaultIcon");
            icon.SetValue("", $"\"{exe}\",0");
            using var command = key.CreateSubKey(@"shell\open\command");
            command.SetValue("", $"\"{exe}\" \"%1\"");
        }
        catch
        {
            // Non-fatal if user profile restricts HKCU\Software\Classes.
        }
    }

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
        if (IsMsiInstalled) return;
        string ready = Path.Combine(ExtractedComponents, "files-ready");
        if (File.Exists(ready)) return;
        Directory.CreateDirectory(ExtractedComponents);

        await Prepare("Sunshine", () => Extract("Sunshine.zip", ExtractedComponents));
        await Prepare("Moonlight", () => Extract("Moonlight.zip", Path.Combine(ExtractedComponents, "Moonlight")));
        var network = Directory.CreateDirectory(Path.Combine(ExtractedComponents, "network")).FullName;
        foreach (string file in NetworkFiles)
            await Prepare("后台组网组件", () => Copy(file, Path.Combine(network, file)));
        await Prepare("许可信息", () => Copy("THIRD-PARTY.txt", Path.Combine(ExtractedComponents, "THIRD-PARTY.txt")));
        if (!File.Exists(Path.Combine(ExtractedComponents, "Sunshine", "sunshine.exe")) ||
            !File.Exists(Path.Combine(ExtractedComponents, "Moonlight", "Moonlight.exe")))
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
        if (ReadManagedPolicy().ToEnrollment() is { } managed) return managed;
        using var stream = Bundle.GetManifestResourceStream("Desk.Install.enrollment.json");
        if (stream is null) return null;
        var profile = await JsonSerializer.DeserializeAsync<Enrollment>(stream, DeskClient.Json);
        return profile is not null && !string.IsNullOrWhiteSpace(profile.Invitation) ? profile : null;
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
        if (ReadManagedPolicy().Server is { } managedServer && Uri.TryCreate(managedServer, UriKind.Absolute, out _))
            return DeskClient.SecureServer(managedServer);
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
        string source = Quote(IsMsiInstalled ? NetworkDirectory : Path.Combine(ExtractedComponents, "network"));
        string setupLog = Quote(Path.Combine(DeskClient.Data, "network-setup.log"));

        string copyBlock = "";
        if (!IsMsiInstalled)
        {
            using var checks = Required("network-hashes.json");
            var hashes = await JsonSerializer.DeserializeAsync<Dictionary<string, string>>(checks)
                ?? throw new InvalidDataException("缺少后台组网组件校验值。");
            var fileEntries = string.Join(";", NetworkFiles.Select(file => $"{Quote(file)}={Quote(hashes[file])}"));
            copyBlock = $$"""
                $hashes = @{ {{fileEntries}} }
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
                """;
        }

        string script = $$"""
            $ErrorActionPreference = 'Stop'
            trap { $_.Exception.Message | Set-Content -LiteralPath {{setupLog}}; exit 1 }
            $source = {{source}}
            $target = {{target}}
            $service = Get-Service -Name 'DeskRemoteNetwork' -ErrorAction SilentlyContinue
            if ($service -and $service.Status -ne 'Stopped') { Stop-Service -Name 'DeskRemoteNetwork' -Force }
            {{copyBlock}}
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
            {{FileTransferFirewallRule(Environment.ProcessPath)}}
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
            if (!IsMsiInstalled)
                await File.WriteAllTextAsync(Path.Combine(ExtractedComponents, SetupMarker), Revision);
        }
        catch (Win32Exception error) when (error.NativeErrorCode == 1223)
        {
            throw new InvalidOperationException("系统授权已取消，可以从 Desk Remote 继续配置。");
        }
    }

    internal static async Task InstallUnattendedService(string exportedIdentity)
    {
        string exe = Environment.ProcessPath ?? throw new InvalidOperationException("无法定位当前程序路径。");
        // The service runs as LocalSystem, so its binary must not be replaceable by a standard user.
        if (!IsMsiInstalled || !MachineSecurity.UnderProgramFiles(exe))
            throw new InvalidOperationException("无人值守服务需要使用 MSI 安装版（安装到 Program Files）后再启用。");
        static string Quote(string value) => "'" + value.Replace("'", "''") + "'";
        string binCmd = $"\"{exe}\" --host-service";
        string script = $$"""
            $ErrorActionPreference = 'Stop'
            $helper = Start-Process -FilePath {{Quote(exe)}} -ArgumentList @('--install-machine-identity', {{Quote("\"" + exportedIdentity + "\"")}}) -Wait -PassThru -WindowStyle Hidden
            if ($helper.ExitCode -ne 0) { throw "写入本机登记信息失败（$($helper.ExitCode)）。" }
            $svc = Get-Service -Name '{{HostService.ServiceName}}' -ErrorAction SilentlyContinue
            if ($svc) {
                if ($svc.Status -ne 'Stopped') { Stop-Service -Name '{{HostService.ServiceName}}' -Force }
                # Windows PowerShell 5.1 does not escape embedded quotes for native programs, so "sc.exe config
                # binPath=" would receive a mangled path. Win32_Service.Change calls ChangeServiceConfig directly.
                $wmi = Get-CimInstance -ClassName Win32_Service -Filter "Name='{{HostService.ServiceName}}'"
                if ($wmi.StartName -ne 'LocalSystem') { throw "无人值守服务账户已被修改（$($wmi.StartName)），请先删除该服务。" }
                $changed = Invoke-CimMethod -InputObject $wmi -MethodName Change -Arguments @{ PathName = {{Quote(binCmd)}}; StartMode = 'Automatic' }
                if ($changed.ReturnValue -ne 0) { throw "更新无人值守服务配置失败（$($changed.ReturnValue)）。" }
            } else {
                New-Service -Name '{{HostService.ServiceName}}' -BinaryPathName {{Quote(binCmd)}} -DisplayName 'Desk Remote Unattended Host' -Description 'Desk Remote 无人值守远控服务（支持开机登录界面、锁屏与 UAC 远程控制）' -StartupType Automatic | Out-Null
            }
            {{FileTransferFirewallRule(exe)}}
            Start-Service -Name '{{HostService.ServiceName}}'
            """;

        var options = new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, "WindowsPowerShell", "v1.0", "powershell.exe"))
        {
            UseShellExecute = true, Verb = "runas", WindowStyle = ProcessWindowStyle.Hidden
        };
        foreach (string argument in new[] { "-NoProfile", "-NonInteractive", "-EncodedCommand",
            Convert.ToBase64String(Encoding.Unicode.GetBytes(script)) })
        {
            options.ArgumentList.Add(argument);
        }
        try
        {
            using var process = Process.Start(options) ?? throw new InvalidOperationException("无法请求管理员权限。");
            await process.WaitForExitAsync();
            if (process.ExitCode != 0)
                throw new InvalidOperationException($"注册无人值守系统服务失败（退出码 {process.ExitCode}）。");
        }
        catch (Win32Exception error) when (error.NativeErrorCode == 1223)
        {
            throw new InvalidOperationException("已取消管理员授权，未启用无人值守服务。");
        }
    }

    /// <summary>
    /// PowerShell that allows inbound TCP 47900 (peer-to-peer session files, <see cref="PeerProtocol.Port"/>) for this
    /// program, from and to the mesh range only. Without it Windows Firewall drops the controller's direct connection
    /// and transfers fall back to the server relay.
    /// </summary>
    private static string FileTransferFirewallRule(string? program)
    {
        if (string.IsNullOrWhiteSpace(program)) return "";
        string quoted = "'" + program.Replace("'", "''") + "'";
        return $$"""
            if (Get-NetFirewallRule -Name 'DeskRemote.Files.TCP' -ErrorAction SilentlyContinue) {
                Set-NetFirewallRule -Name 'DeskRemote.Files.TCP' -Program {{quoted}} -LocalAddress '100.64.0.0/10' -RemoteAddress '100.64.0.0/10' -LocalPort {{PeerProtocol.Port}}
            } else {
                New-NetFirewallRule -Name 'DeskRemote.Files.TCP' -DisplayName 'Desk Remote File Transfer TCP' -Program {{quoted}} -Direction Inbound -Action Allow -LocalAddress '100.64.0.0/10' -RemoteAddress '100.64.0.0/10' -Protocol TCP -LocalPort {{PeerProtocol.Port}} | Out-Null
            }
            """;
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
