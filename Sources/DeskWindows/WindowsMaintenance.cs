using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using Microsoft.Win32;

namespace DeskWindows;

internal static class WindowsMaintenance
{
    internal static readonly string Root = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "Desk Remote");
    internal static readonly string InstalledExe = Path.Combine(Root, InstallationFiles.Main);
    private static readonly string Self = Environment.ProcessPath ?? throw new InvalidOperationException("无法定位 Desk Remote。");
    private const string UninstallKey = @"SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\DeskRemote";
    private const string ProtocolKey = @"SOFTWARE\Classes\deskremote";
    private const string StartupKey = @"SOFTWARE\Microsoft\Windows\CurrentVersion\Run";
    private const string ReadyPrefix = @"Local\DeskRemote.Setup.";
    private const string Title = "Desk Remote";
    private static string Included => Rtc.Enabled ? "所需组件已全部包含，无需另装其他软件。"
        : "一次安装播放器、桌面采集组件和直连服务，无需另装或登录 Tailscale。仅对组网地址开放串流端口。";
    internal static bool RunningInstalled => InstallationFiles.Compare.Equals(Self, InstalledExe);
    internal static bool IsManagedMsi => RunningInstalled && !Installation.Embedded;
    internal static string AutostartCommand => $"\"{InstalledExe}\" --desktop-autostart";

    private static bool Confirm(string text) => MessageBox.Show(text, Title,
        MessageBoxButtons.OKCancel, MessageBoxIcon.Information) == DialogResult.OK;

    // Called before the tray mutex. No path, URL or executable supplied by a
    // user is executed by the privileged helper. Its targets are fixed below.
    internal static bool HandleStartup(string[] args)
    {
        try
        {
            if (args.Contains("--desktop-autostart", StringComparer.OrdinalIgnoreCase))
                return !RunningInstalled || args.Length != 1;
            if (args.Length >= 1 && args[0].StartsWith("--desk-", StringComparison.Ordinal))
            {
                switch (args)
                {
                    case ["--desk-uninstall"] when RunningInstalled && Installation.Embedded:
                        RequireClientExit();
                        if (Confirm("卸载 Desk Remote 和它的后台服务？\n\n设备登记、配对、账号及传输文件都会保留。请先退出所有正在运行的 Desk Remote 客户端。"))
                        {
                            Elevate("--desk-remove");
                            RemoveUserStartup();
                        }
                        break;
                    case ["--desk-msi-user-cleanup"] when IsManagedMsi:
                        RemoveUserStartup();
                        break;
                    case ["--desk-modify"] when RunningInstalled && Installation.Embedded:
                        RequireClientExit();
                        if (Confirm("修复 Desk Remote 组件和后台服务？请先退出所有正在运行的客户端。"))
                            Elevate("--desk-repair");
                        break;
                    case ["--desk-upgrade", var pid, var nonce] when !RunningInstalled && Installation.Embedded:
                        Elevate("--desk-replace", pid, nonce);
                        LaunchInstalled(null);
                        break;
                    default:
                        Execute(args);
                        break;
                }
                return true;
            }
            if (RunningInstalled) return false;
            if (args.Contains("--host-service") || args.Contains("--display-inventory"))
                throw new InvalidOperationException("系统服务只能从已安装的 Desk Remote 运行。");
            if (!Installation.Embedded) return false; // developer build without packaged resources
            string? link = args is [var uri] && uri.StartsWith("deskremote://", StringComparison.OrdinalIgnoreCase) ? uri : null;
            if (args.Length != 0 && link is null) throw new ArgumentException("无法识别启动参数。");
            if (File.Exists(InstalledExe) && File.Exists(Path.Combine(Root, InstallationFiles.Manifest)) &&
                InstallationFiles.Compare.Equals(InstallationFiles.Digest(Self), InstallationFiles.Digest(InstalledExe)) &&
                InstallationFiles.CanReuse(Root))
            {
                LaunchInstalled(link);
                return true;
            }
            if (ManagedInstallVersion() is not null)
            {
                // The enterprise MSI owns this PC's installation. Never ask for UAC only to refuse:
                // open the installed client instead, with any enrollment link.
                if (!File.Exists(InstalledExe))
                    throw new InvalidOperationException("设备已有企业 MSI 安装，但程序文件缺失。请通过原 MSI 渠道修复。");
                LaunchInstalled(link);
                return true;
            }
            RequireClientExit();
            if (!Confirm($"安装或更新 Desk Remote {Installation.Revision} 到 {Root}？\n\n{Included}已有登记会保留，无人值守需要单独启用。\n\n升级前请先从托盘退出旧客户端。"))
                return true;
            Elevate("--desk-install");
            LaunchInstalled(link);
            return true;
        }
        catch (Exception error)
        {
            Environment.ExitCode = MaintenanceLog.ExitCode(error);
            string action = args.FirstOrDefault(a => a.StartsWith("--desk-", StringComparison.Ordinal)) ?? "startup";
            // Windows Installer runs these as SYSTEM without a desktop and only records the
            // exit code ("error 1722"), so keep the details where an administrator can read them.
            Log("ERROR", action, MaintenanceLog.Describe(error));
            try { Console.Error.WriteLine($"Desk Remote {action}: {MaintenanceLog.Describe(error)}"); }
            catch (IOException) { }
            if (Environment.UserInteractive)
                MessageBox.Show(error.Message, Title, MessageBoxButtons.OK, MessageBoxIcon.Error);
            return true;
        }
    }

    internal static readonly string ErrorLog = Path.Combine(DeskClient.MachineData, "msi-error.log");

    /// <summary>
    /// Appends to %ProgramData%\DeskRemote\msi-error.log. Only privileged maintenance writes there, after the
    /// folder has been locked to SYSTEM and Administrators. Logging never changes the outcome.
    /// </summary>
    internal static void Log(string level, string action, string message)
    {
        try
        {
            if (!MachineSecurity.IsPrivileged) return;
            MachineSecurity.EnsurePrivateDirectory(DeskClient.MachineData);
            InstallationFiles.NoLink(ErrorLog);
            var existing = new FileInfo(ErrorLog);
            if (existing.Exists && existing.Length > 1024 * 1024)
            {
                string previous = ErrorLog + ".1";
                InstallationFiles.NoLink(previous);
                File.Move(ErrorLog, previous, overwrite: true);
            }
            File.AppendAllText(ErrorLog, MaintenanceLog.Entry(DateTimeOffset.Now, level, action, message));
        }
        catch
        {
            // Best effort: a locked or redirected log must not turn a warning into a failure.
        }
    }

    /// <summary>The enterprise MSI's registry marker (written by its EnterpriseEnrollmentRegistry component).</summary>
    internal static string? ManagedInstallVersion()
    {
        try
        {
            using var managed = Registry.LocalMachine.OpenSubKey(@"SOFTWARE\DeskRemote");
            return managed?.GetValue("InstalledVersion") as string is { Length: > 0 } version ? version : null;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or System.Security.SecurityException)
        {
            return null;
        }
    }

    private static void RequireClientExit()
    {
        if (!Mutex.TryOpenExisting(@"Local\DeskRemote.User." + Environment.UserName, out var running)) return;
        running.Dispose();
        throw new InvalidOperationException("请从系统托盘退出 Desk Remote 后再安装、修复或卸载。");
    }

    private static void RemoveUserStartup()
    {
        // UAC may be approved by a different administrator. Remove only
        // the initiating user's opt-in, never other users' Run entries.
        using var run = Registry.CurrentUser.OpenSubKey(StartupKey, writable: true);
        if (InstallationFiles.Compare.Equals(run?.GetValue("DeskRemote") as string, AutostartCommand))
            run!.DeleteValue("DeskRemote", false);
    }

    private static void LaunchInstalled(string? link)
    {
        var start = new ProcessStartInfo(InstalledExe) { UseShellExecute = true, WorkingDirectory = Root };
        if (link is not null) start.ArgumentList.Add(link);
        using var client = Process.Start(start) ?? throw new InvalidOperationException("安装已完成，请从开始菜单启动 Desk Remote。");
    }

    internal static async Task BeginUpgradeAsync(string package)
    {
        if (!RunningInstalled || IsManagedMsi || !MachineSecurity.SignedBySamePublisher(package))
            throw new InvalidOperationException("更新包需要与当前 EXE 具有相同的可信签名。");
        string nonce = Guid.NewGuid().ToString("N");
        using var ready = new EventWaitHandle(false, EventResetMode.ManualReset, ReadyPrefix + nonce, out bool created);
        if (!created) throw new InvalidOperationException("无法创建本次升级的确认信号。");
        var start = new ProcessStartInfo(package) { UseShellExecute = false, WorkingDirectory = Root };
        start.ArgumentList.Add("--desk-upgrade");
        start.ArgumentList.Add(Environment.ProcessId.ToString());
        start.ArgumentList.Add(nonce);
        using var process = Process.Start(start) ?? throw new InvalidOperationException("无法启动更新。");
        long started = Stopwatch.GetTimestamp();
        while (!ready.WaitOne(0))
        {
            if (process.HasExited || Stopwatch.GetElapsedTime(started) > TimeSpan.FromMinutes(2))
                throw new InvalidOperationException("升级未获授权或安装包不可用。当前客户端仍在运行。");
            await Task.Delay(200);
        }
    }

    internal static Task MaintainAsync(params string[] args) => Task.Run(() => Elevate(args));

    private static void Elevate(params string[] args)
    {
        var info = new ProcessStartInfo(Self) { UseShellExecute = true, Verb = "runas", WorkingDirectory = Environment.SystemDirectory };
        foreach (var argument in args) info.ArgumentList.Add(argument);
        try
        {
            using var child = Process.Start(info) ?? throw new InvalidOperationException("无法请求管理员授权。");
            child.WaitForExit();
            if (child.ExitCode != 0) throw new InvalidOperationException("维护操作未完成。请核对上一个窗口的提示再重试。");
        }
        catch (Win32Exception error) when (error.NativeErrorCode == 1223)
        {
            throw new InvalidOperationException("已取消 Windows 管理员授权。");
        }
    }

    private static void Execute(string[] args)
    {
        if (!MachineSecurity.IsPrivileged) throw new UnauthorizedAccessException("请从 Desk Remote 重新发起管理员授权。");
        using var guard = new Mutex(true, @"Global\DeskRemote.Maintenance.1", out bool acquired);
        if (!acquired) throw new InvalidOperationException("另一项安装或维护正在进行。");
        if (!MachineSecurity.UnderProgramFiles(InstalledExe)) throw new UnauthorizedAccessException();
        // Keep the validated source immutable until the staged copy has been
        // checked and committed, including upgrades from a temporary download.
        using var source = RunningInstalled ? null : File.Open(Self, FileMode.Open, FileAccess.Read, FileShare.Read);
        VerifySignature(Self);
        InstallationFiles.NoLink(Root);
        if (Directory.Exists(Root)) CheckProtected(Root);
        if (args[0].StartsWith("--desk-msi-", StringComparison.Ordinal))
        {
            using var account = WindowsIdentity.GetCurrent();
            if (!account.IsSystem) throw new UnauthorizedAccessException("请通过 Windows Installer 维护企业安装。");
        }
        switch (args)
        {
            case ["--desk-install"] when Installation.Embedded && !RunningInstalled:
                Deploy();
                break;
            case ["--desk-replace", var pid, var nonce] when Installation.Embedded && !RunningInstalled:
                if (!int.TryParse(pid, out int id) || !Guid.TryParseExact(nonce, "N", out _) ||
                    !MachineSecurity.SignedBySamePublisher(InstalledExe))
                    throw new InvalidOperationException("升级请求未通过校验。");
                using (var client = Process.GetProcessById(id))
                using (var ready = EventWaitHandle.OpenExisting(ReadyPrefix + nonce))
                {
                    if (!InstallationFiles.Compare.Equals(client.MainModule?.FileName, InstalledExe))
                        throw new InvalidOperationException("升级请求与本机客户端不匹配。");
                    InstallationFiles.CheckUpgrade(InstallationFiles.Read(Root)?.Version, Installation.Revision);
                    ready.Set();
                    if (!client.WaitForExit(45000)) throw new TimeoutException("客户端没有退出，原版本仍保留。");
                }
                Deploy();
                break;
            case ["--desk-repair"] when RunningInstalled && Installation.Embedded:
                Deploy();
                break;
            case ["--desk-remove"] when RunningInstalled && Installation.Embedded:
                Uninstall();
                break;
            case ["--desk-enable-host", var exported] when RunningInstalled:
                if (!Path.IsPathFullyQualified(exported) || exported.StartsWith(@"\\") ||
                    !Path.GetFileName(exported).StartsWith("desk-identity-", StringComparison.Ordinal) ||
                    !exported.EndsWith(".dpapi", StringComparison.Ordinal))
                    throw new InvalidDataException("无法验证登记信息文件。");
                InstallationFiles.NoLink(exported);
                VerifyEngine();
                WindowsServices.EnableHost(exported);
                break;
            case ["--desk-repair"] when IsManagedMsi:
                VerifyEngine();
                using (var changes = new MaintenanceChanges())
                {
                    WindowsServices.Suspend(WindowsServices.Network, changes);
                    WindowsServices.ConfigureNetwork(changes);
                    changes.Commit();
                }
                break;
            case ["--desk-msi-configure"] when IsManagedMsi:
                VerifyEngine();
                using (var changes = new MaintenanceChanges())
                {
                    WindowsServices.Suspend(WindowsServices.Network, changes);
                    WindowsServices.ConfigureNetwork(changes, warning => Log("WARN", args[0], warning));
                    changes.Commit();
                }
                RemoveMeshLeftovers(args[0]);
                break;
            case ["--desk-msi-stop"] when IsManagedMsi:
                WindowsServices.Stop(WindowsServices.Host);
                WindowsServices.Stop(WindowsServices.Network);
                CloseInstalledProcesses(args[0]);
                break;
            case ["--desk-msi-host"] when IsManagedMsi:
                VerifyEngine();
                WindowsServices.EnableHost(null);
                break;
            case ["--desk-msi-cleanup"] when IsManagedMsi:
                CleanupManaged(args[0]);
                break;
            default:
                throw new InvalidOperationException("未识别的维护请求。");
        }
    }

    private static void VerifySignature(string path)
    {
#if !DESK_INSTALL_TEST
        using var publisher = MachineSecurity.TrustedSigner(path);
        if (publisher is null) throw new InvalidDataException("应用签名无效，请重新获取正式安装包。");
#endif
    }

    private static void CheckProtected(string folder)
    {
        InstallationFiles.NoLink(folder);
        var security = new DirectoryInfo(folder).GetAccessControl(AccessControlSections.Owner | AccessControlSections.Access);
        static bool Admin(SecurityIdentifier sid) => sid.IsWellKnown(WellKnownSidType.BuiltinAdministratorsSid) ||
            sid.IsWellKnown(WellKnownSidType.LocalSystemSid) ||
            sid.Value == "S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464"; // TrustedInstaller
        if (security.GetOwner(typeof(SecurityIdentifier)) is not SecurityIdentifier owner || !Admin(owner))
            throw new UnauthorizedAccessException($"安装目录的所有者不是系统管理员，已保留原目录 {folder}。");
        const FileSystemRights write = FileSystemRights.Write | FileSystemRights.Delete |
            FileSystemRights.DeleteSubdirectoriesAndFiles | FileSystemRights.ChangePermissions | FileSystemRights.TakeOwnership;
        foreach (FileSystemAccessRule rule in security.GetAccessRules(true, true, typeof(SecurityIdentifier)))
        {
            if (rule.AccessControlType == AccessControlType.Allow && (rule.FileSystemRights & write) != 0 &&
                (rule.PropagationFlags & PropagationFlags.InheritOnly) == 0 &&
                !Admin((SecurityIdentifier)rule.IdentityReference))
                throw new UnauthorizedAccessException($"安装目录允许其他用户写入。请管理员检查 {folder}。");
        }
    }

    private static void CreateProtected(string directory)
    {
        InstallationFiles.NoLink(directory);
        if (!Directory.Exists(directory))
        {
            var acl = new DirectorySecurity();
            acl.SetOwner(new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null));
            acl.SetAccessRuleProtection(true, false);
            const InheritanceFlags inherit = InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit;
            foreach (var account in new[] { WellKnownSidType.LocalSystemSid, WellKnownSidType.BuiltinAdministratorsSid,
                         WellKnownSidType.BuiltinUsersSid })
            {
                var rights = account == WellKnownSidType.BuiltinUsersSid
                    ? FileSystemRights.ReadAndExecute : FileSystemRights.FullControl;
                acl.AddAccessRule(new FileSystemAccessRule(new SecurityIdentifier(account, null), rights, inherit,
                    PropagationFlags.None, AccessControlType.Allow));
            }
            new DirectoryInfo(directory).Create(acl);
        }
        CheckProtected(directory);
    }

    private static void VerifyEngine()
    {
        CheckProtected(Root);
        foreach (string folder in Rtc.Enabled ? [] : InstallationFiles.MeshFolders)
            CheckProtected(Path.Combine(Root, folder));
        if (Installation.Embedded && InstallationFiles.Read(Root)?.Matches(Root) != true)
            throw new InvalidDataException("应用组件未通过校验。请重新运行安装包。");
        foreach (string name in InstallationFiles.Required)
        {
            string path = InstallationFiles.FileAt(Root, name);
            if (!File.Exists(path)) throw new InvalidDataException($"安装不完整，缺少 {name}。请使用原安装包修复。");
            if (name == Rtc.Helper || name.StartsWith("Network/", StringComparison.Ordinal) &&
                Path.GetExtension(name) is ".exe" or ".dll") VerifySignature(path);
        }
        if (!InstallationFiles.RuntimePresent(Root))
            throw new InvalidDataException("内置播放器或运行库不完整，请使用完整的 Desk Remote 安装包修复。");
        if (Rtc.Enabled) return;
        // Sunshine creates its executable-relative config directory even when all
        // data paths are absolute. A standard user cannot create it in Program Files.
        // Both EXE and MSI setup/repair reach this point while elevated.
        CreateProtected(Path.Combine(Root, "Sunshine", "config"));
    }

    private static void Deploy()
    {
        if (ManagedInstallVersion() is not null)
            throw new InvalidOperationException("设备已有企业 MSI 安装。请通过原 MSI 渠道更新或修复。");
        CheckRegistration();
        CreateProtected(Root);
        bool recover = false;
        InstallationFiles? previous = null;
        try { previous = InstallationFiles.Read(Root); }
        catch (Exception e) when (RunningInstalled && e is InvalidDataException or System.Text.Json.JsonException)
        {
            // Only the installed original payload may reconstruct its own
            // inventory. A downloaded package may not claim existing files.
        }
        if (previous is null && RunningInstalled)
        {
            using var registration = Registry.LocalMachine.OpenSubKey(UninstallKey);
            if (registration?.GetValue("DisplayVersion") as string != Installation.Revision)
                throw new InvalidOperationException("安装记录缺失，请管理员核对安装目录与原版本。");
            recover = true;
        }
        InstallationFiles.CheckUpgrade(previous?.Version, Installation.Revision);
        if (previous is not null && !RunningInstalled && File.Exists(InstalledExe))
        {
            using var old = MachineSecurity.TrustedSigner(InstalledExe);
            if (old is not null && !MachineSecurity.SignedBySamePublisher(InstalledExe))
                throw new InvalidOperationException("安装包与当前版本发布者不匹配。");
        }
        // 2.0 needs none of these, but an upgrade replaces the files in those that exist.
        foreach (string folder in InstallationFiles.MeshFolders.Where(f => !Rtc.Enabled || Directory.Exists(Path.Combine(Root, f))))
            CreateProtected(Path.Combine(Root, folder));
        string stage = Path.Combine(Root, $".stage-{Guid.NewGuid():N}");
        string backup = Path.Combine(Root, $".rollback-{Guid.NewGuid():N}");
        CreateProtected(stage);
        try
        {
            Installation.Stage(stage);
            string app = Path.Combine(stage, InstallationFiles.Main);
            File.Copy(Self, app);
            VerifySignature(app);
            var inventory = InstallationFiles.Inventory(stage, Installation.Revision);
            if (!InstallationFiles.RuntimePresent(stage))
                throw new InvalidDataException("安装包缺少运行组件，已停止更新。请重新下载完整安装包。");
            if (recover) previous = inventory;
            using var changes = new MaintenanceChanges();
            var host = WindowsServices.Suspend(WindowsServices.Host, changes);
            var network = WindowsServices.Suspend(WindowsServices.Network, changes);
            var swap = new InstallationSwap(Root, backup);
            changes.OnFailure(swap.Dispose);
            swap.Apply(stage, inventory, previous, network.HasValue);
            VerifyEngine();
            WindowsServices.ConfigureNetwork(changes);
            if (host is { WasRunning: true })
            {
                changes.OnFailure(() => WindowsServices.Stop(WindowsServices.Host));
                WindowsServices.Start(WindowsServices.Host);
            }
            CaptureRegistration(changes);
            Register();
            changes.Commit();
            swap.Commit();
            RemoveMeshLeftovers("upgrade");
        }
        finally { DeleteScratch(stage); }
    }

    /// <summary>
    /// 2.0: what 1.x components wrote beside their programs, and their empty folders. Best effort, because these files
    /// do nothing once the programs are gone.
    /// </summary>
    private static void RemoveMeshLeftovers(string action)
    {
        if (!Rtc.Enabled) return;
        try
        {
            DeleteOwnedFolder(Path.Combine(Root, "Sunshine", "config"));
            string log = Path.Combine(Root, "Network", "startup.log");
            InstallationFiles.NoLink(log);
            if (File.Exists(log)) File.Delete(log);
            foreach (string folder in InstallationFiles.MeshFolders.Select(f => Path.Combine(Root, f)).Where(Directory.Exists))
            {
                CheckProtected(folder);
                foreach (string empty in Directory.GetDirectories(folder, "*", SearchOption.AllDirectories)
                             .OrderByDescending(path => path.Length).Append(folder))
                    if (!Directory.EnumerateFileSystemEntries(empty).Any()) Directory.Delete(empty);
            }
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or InvalidDataException)
        {
            Log("WARN", action, MaintenanceLog.Describe(error));
        }
    }

    private static void DeleteScratch(string directory)
    {
        if (!Directory.Exists(directory)) return;
        try { Directory.Delete(directory, recursive: true); }
        catch (IOException) { } // A previous executable can stay mapped until its process exits.
        catch (UnauthorizedAccessException) { }
    }

    private static string Shortcut => Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.CommonPrograms), "Desk Remote.lnk");
    internal static string ProtocolCommand => $"\"{InstalledExe}\" \"%1\"";

    private static void CheckRegistration(bool uninstall = false)
    {
        using var registration = Registry.LocalMachine.OpenSubKey(UninstallKey);
        if (registration is not null &&
            !InstallationFiles.Compare.Equals(registration.GetValue("InstallLocation") as string, Root))
            throw new InvalidOperationException("系统中有同名卸载记录，请管理员核对原程序。");
        if (uninstall) return;
        using var handler = Registry.LocalMachine.OpenSubKey(ProtocolKey + @"\shell\open\command");
        if (handler is not null && !InstallationFiles.Compare.Equals(handler.GetValue("") as string, ProtocolCommand))
            throw new InvalidOperationException("deskremote 链接已关联其他程序，已保留原配置，请管理员核对。");
    }

    private static void RemoveEmptyKey(RegistryKey hive, string path)
    {
        using var key = hive.OpenSubKey(path);
        if (key is { ValueCount: 0, SubKeyCount: 0 }) hive.DeleteSubKey(path, throwOnMissingSubKey: false);
    }

    internal static void RemoveProtocol(RegistryKey hive, bool legacy)
    {
        using (var key = hive.OpenSubKey(ProtocolKey, writable: true))
        using (var command = key?.OpenSubKey(@"shell\open\command", writable: true))
        using (var icon = key?.OpenSubKey("DefaultIcon", writable: true))
        {
            if (key is null || command is null) return;
            string? target = command.GetValue("") as string;
            string? label = key.GetValue("") as string;
            if (legacy)
            {
                if (!InstallationFiles.LegacyProtocol(label, target, icon?.GetValue("") as string)) return;
                icon!.DeleteValue("", false);
            }
            else if (!InstallationFiles.Compare.Equals(target, ProtocolCommand)) return;
            command.DeleteValue("", false);
            if (label == "URL:Desk Remote Enrollment")
            {
                key.DeleteValue("", false);
                if (key.GetValue("URL Protocol") as string == "") key.DeleteValue("URL Protocol", false);
            }
        }
        foreach (string suffix in new[] { @"\shell\open\command", @"\shell\open", @"\shell", @"\DefaultIcon", "" })
            RemoveEmptyKey(hive, ProtocolKey + suffix);
    }

    private static readonly string[] InstallValues = [ "DisplayName", "DisplayVersion", "Publisher", "DisplayIcon",
        "InstallLocation", "UninstallString", "ModifyPath", "NoRepair" ];

    private static void CaptureRegistration(MaintenanceChanges changes)
    {
        void Snapshot(string path, params string[] names)
        {
            using var key = Registry.LocalMachine.OpenSubKey(path);
            bool existed = key is not null;
            var saved = names.Select(name =>
            {
                object? value = key?.GetValue(name, null, RegistryValueOptions.DoNotExpandEnvironmentNames);
                return (name, value, kind: value is null ? RegistryValueKind.Unknown : key!.GetValueKind(name));
            }).ToArray();
            changes.OnFailure(() =>
            {
                using (var target = existed ? Registry.LocalMachine.CreateSubKey(path) :
                           Registry.LocalMachine.OpenSubKey(path, writable: true))
                {
                    if (target is null) return;
                    foreach (var item in saved)
                    {
                        if (item.value is null) target.DeleteValue(item.name, false);
                        else target.SetValue(item.name, item.value, item.kind);
                    }
                }
                if (!existed) RemoveEmptyKey(Registry.LocalMachine, path);
            });
        }
        Snapshot(UninstallKey, InstallValues);
        Snapshot(ProtocolKey, "", "URL Protocol");
        Snapshot(ProtocolKey + @"\shell");
        Snapshot(ProtocolKey + @"\shell\open");
        Snapshot(ProtocolKey + @"\shell\open\command", "");
        InstallationFiles.NoLink(Shortcut);
        byte[]? original = File.Exists(Shortcut) ? File.ReadAllBytes(Shortcut) : null;
        changes.OnFailure(() =>
        {
            InstallationFiles.NoLink(Shortcut);
            if (original is null) File.Delete(Shortcut);
            else File.WriteAllBytes(Shortcut, original);
        });
    }

    private static void Register()
    {
        dynamic shell = Activator.CreateInstance(Type.GetTypeFromProgID("WScript.Shell", true)!)!;
        dynamic link = shell.CreateShortcut(Shortcut);
        if (File.Exists(Shortcut) && !InstallationFiles.Compare.Equals((string)link.TargetPath, InstalledExe))
            throw new InvalidOperationException("开始菜单有同名快捷方式，请管理员先核对。");
        link.TargetPath = InstalledExe;
        link.WorkingDirectory = Root;
        link.IconLocation = InstalledExe + ",0";
        link.Save();
        using var protocol = Registry.LocalMachine.CreateSubKey(ProtocolKey);
        protocol.SetValue("", "URL:Desk Remote Enrollment");
        protocol.SetValue("URL Protocol", "");
        using (var command = protocol.CreateSubKey(@"shell\open\command")) command.SetValue("", ProtocolCommand);
        using var uninstall = Registry.LocalMachine.CreateSubKey(UninstallKey);
        uninstall.SetValue("DisplayName", Title);
        uninstall.SetValue("DisplayVersion", Installation.Revision);
        uninstall.SetValue("Publisher", Title);
        uninstall.SetValue("DisplayIcon", InstalledExe + ",0");
        uninstall.SetValue("InstallLocation", Root);
        uninstall.SetValue("UninstallString", $"\"{InstalledExe}\" --desk-uninstall");
        uninstall.SetValue("ModifyPath", $"\"{InstalledExe}\" --desk-modify");
        uninstall.SetValue("NoRepair", 1, RegistryValueKind.DWord);
    }

    /// <summary>
    /// Uninstall (and rollback of a first install). Windows Installer ignores the result, so every step runs even
    /// when an earlier one failed, and each failure is logged. Identity under ProgramData is kept by design.
    /// </summary>
    private static void CleanupManaged(string action)
    {
        var failures = new List<Exception>();
        void Step(string name, Action step)
        {
            try { step(); }
            catch (Exception error)
            {
                failures.Add(error);
                Log("WARN", action, $"{name}: {MaintenanceLog.Describe(error)}");
            }
        }
        Step("stop host", () => WindowsServices.Stop(WindowsServices.Host));
        Step("stop network", () => WindowsServices.Stop(WindowsServices.Network));
        Step("close clients", () => CloseInstalledProcesses(action));
        Step("firewall", () =>
        {
            using var changes = new MaintenanceChanges();
            WindowsServices.SetFirewall(false, changes);
            changes.Commit();
        });
        Step("remove host", () => WindowsServices.Remove(WindowsServices.Host));
        Step("remove network", () => WindowsServices.Remove(WindowsServices.Network));
        // Files the MSI does not own, so RemoveFiles would leave the folder behind.
        Step("Sunshine config", () => DeleteOwnedFolder(Path.Combine(Root, "Sunshine", "config")));
        Step("startup log", () =>
        {
            string log = Path.Combine(Root, "Network", "startup.log");
            InstallationFiles.NoLink(log);
            if (File.Exists(log)) File.Delete(log);
        });
        if (failures.Count > 0) throw new AggregateException("部分卸载清理未完成，详见日志。", failures);
    }

    // Only the protected folder this product created; never follows a link out of Program Files.
    private static void DeleteOwnedFolder(string folder)
    {
        if (!Directory.Exists(folder)) return;
        CheckProtected(folder);
        foreach (var entry in new DirectoryInfo(folder).EnumerateFileSystemInfos("*", SearchOption.AllDirectories))
        {
            if (entry.Attributes.HasFlag(FileAttributes.ReparsePoint))
                throw new InvalidDataException($"{folder} 含重解析点，已保留。");
        }
        Directory.Delete(folder, recursive: true);
    }

    /// <summary>
    /// Ends any tray client, player or capture process still running from the installation folder (never this
    /// process and never a same-named program elsewhere), so upgrade, repair and uninstall do not hit files in use.
    /// The util:CloseApplication entry has already asked the tray client to exit gracefully where it could.
    /// </summary>
    private static void CloseInstalledProcesses(string action)
    {
        var targets = new (string Name, string Path)[]
        {
            ("Desk Remote", InstalledExe),
            ("DeskRTC", InstallationFiles.FileAt(Root, Rtc.Helper)),
            ("sunshine", InstallationFiles.FileAt(Root, "Sunshine/sunshine.exe")),
            ("Moonlight", InstallationFiles.FileAt(Root, "Moonlight/Moonlight.exe")),
        };
        foreach (var (name, path) in targets)
        {
            foreach (var process in Process.GetProcessesByName(name))
            {
                using (process)
                {
                    try
                    {
                        if (process.Id == Environment.ProcessId ||
                            !InstallationFiles.Compare.Equals(process.MainModule?.FileName, path)) continue;
                        process.Kill(entireProcessTree: false);
                        if (!process.WaitForExit(10000)) throw new TimeoutException($"{name} ({process.Id}) 未能退出。");
                        Log("INFO", action, $"已结束仍在运行的 {Path.GetFileName(path)} ({process.Id})。");
                    }
                    catch (Exception error) when (error is Win32Exception or InvalidOperationException or NotSupportedException)
                    {
                        // Exited meanwhile, or a process we may not inspect: it is not ours to end.
                    }
                }
            }
        }
    }

    private static void RemoveServices(MaintenanceChanges changes)
    {
        WindowsServices.SetFirewall(false, changes);
        WindowsServices.Remove(WindowsServices.Host);
        WindowsServices.Remove(WindowsServices.Network);
    }

    [DllImport("kernel32.dll", EntryPoint = "MoveFileExW", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool MoveFileEx(string existing, string? next, uint flags);

    private static void Uninstall()
    {
        CheckRegistration(uninstall: true);
        var files = InstallationFiles.Read(Root) ?? throw new InvalidDataException("安装记录缺失，请先使用原安装包修复。");
        var owned = files.Digests.Keys.Select(name => InstallationFiles.FileAt(Root, name)).ToArray();
        using var changes = new MaintenanceChanges();
        CaptureRegistration(changes);
        WindowsServices.Suspend(WindowsServices.Host, changes);
        WindowsServices.Suspend(WindowsServices.Network, changes);
        if (File.Exists(Shortcut))
        {
            dynamic shell = Activator.CreateInstance(Type.GetTypeFromProgID("WScript.Shell", true)!)!;
            dynamic link = shell.CreateShortcut(Shortcut);
            if (InstallationFiles.Compare.Equals((string)link.TargetPath, InstalledExe)) File.Delete(Shortcut);
        }
        RemoveProtocol(Registry.LocalMachine, legacy: false);
        string backup = Path.Combine(Root, $".removed-{Guid.NewGuid():N}");
        var swap = new InstallationSwap(Root, backup);
        changes.OnFailure(swap.Dispose);
        string retired = swap.PrepareRemoval(files);
        // If any of these steps fail, restore the old files before restoring
        // the services. A queued deletion never names the live application.
        if (!MoveFileEx(retired, null, 4)) throw new Win32Exception(Marshal.GetLastWin32Error());
        _ = MoveFileEx(backup, null, 4);
        RemoveServices(changes);
        using (var entry = Registry.LocalMachine.OpenSubKey(UninstallKey, writable: true))
        {
            foreach (string field in InstallValues)
                entry?.DeleteValue(field, false);
        }
        RemoveEmptyKey(Registry.LocalMachine, UninstallKey);
        changes.Commit();
        swap.Commit();
        foreach (string directory in owned.Select(f => Path.GetDirectoryName(f)!)
                     .Append(Path.Combine(Root, "Sunshine", "config")).Distinct()
                     .OrderByDescending(path => path.Length))
        {
            try { Directory.Delete(directory, recursive: false); }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
        }
        MessageBox.Show("已卸载 Desk Remote，登记身份和个人配置已保留。最后一个程序文件将在下次重启后移除。", Title);
    }
}
