using System.Diagnostics;
using System.Runtime.InteropServices;
using Microsoft.Win32;

namespace DeskWindows;

// Restricted to this product's two fixed service names. Never adopt the
// official Tailscale service or a service registered to a different executable.
internal static class WindowsServices
{
    internal const string Network = "DeskRemoteNetwork";
    internal const string Host = HostService.ServiceName;
    private static readonly string Daemon = Path.Combine(Installation.NetworkDirectory, "tailscaled.exe");
    private static readonly string Sc = Path.Combine(Environment.SystemDirectory, "sc.exe");

    internal static bool Exists(string name)
    {
        if (name is not (Host or Network)) throw new ArgumentException(nameof(name));
        using var service = Registry.LocalMachine.OpenSubKey(@"SYSTEM\CurrentControlSet\Services\" + name);
        if (service is null) return false;
        if (!InstallationFiles.ServiceOwned(service.GetValue("ImagePath") as string,
            service.GetValue("ObjectName") as string, name == Network ? Daemon : WindowsMaintenance.InstalledExe, name == Host))
            throw new InvalidOperationException($"{name} 已指向其他程序或账户。已保留原服务，请管理员核对。");
        return true;
    }

    private static int Execute(string file, params string[] arguments)
    {
        var start = new ProcessStartInfo(file)
        {
            UseShellExecute = false, CreateNoWindow = true, WorkingDirectory = Path.GetDirectoryName(file)!
        };
        foreach (string value in arguments) start.ArgumentList.Add(value);
        using var child = Process.Start(start) ?? throw new InvalidOperationException("无法启动 Windows 服务管理程序。");
        if (!child.WaitForExit(30000))
        {
            try { child.Kill(); } catch (InvalidOperationException) { }
            throw new TimeoutException("Windows 服务管理命令超时，请稍后重试。");
        }
        return child.ExitCode;
    }

    private static void Wait(string name, uint expected)
    {
        var watch = Stopwatch.StartNew();
        while (HostService.ServiceStatus(name) != expected)
        {
            if (watch.Elapsed.TotalSeconds > 25)
                throw new TimeoutException($"Windows 服务 {name} 未能及时{(expected == 4 ? "启动" : "停止")}。");
            Thread.Sleep(200);
        }
    }

    internal static void Stop(string name)
    {
        if (!Exists(name) || HostService.ServiceStatus(name) == 1) return;
        int code = Execute(Sc, "stop", name);
        if (code is not (0 or 1062) && HostService.ServiceStatus(name) != 3)
            throw new InvalidOperationException($"无法停止 {name}（{code}）。");
        Wait(name, 1);
    }

    internal static void Start(string name)
    {
        if (!Exists(name)) throw new InvalidOperationException($"缺少 Windows 服务 {name}。");
        if (HostService.ServiceStatus(name) == 4) return;
        int code = Execute(Sc, "start", name);
        if (code is not (0 or 1056)) throw new InvalidOperationException($"无法启动 {name}（{code}）。");
        Wait(name, 4);
    }

    internal static PreviousService? Suspend(string name, MaintenanceChanges changes)
    {
        if (!Exists(name)) return null;
        using var key = Registry.LocalMachine.OpenSubKey(@"SYSTEM\CurrentControlSet\Services\" + name);
        var state = HostService.ServiceStatus(name);
        if (state is 2 or 3)
        {
            Wait(name, state == 2 ? 4u : 1u);
            state = HostService.ServiceStatus(name);
        }
        if (key?.GetValue("Start") is not int mode || state is not (1 or 4))
            throw new InvalidOperationException($"无法确认 {name} 的原始状态，维护操作已停止。");
        var before = new PreviousService(mode, key.GetValue("DelayedAutoStart") is 1, state == 4);
        _ = before.Startup; // validate before changing anything
        changes.OnFailure(() => Restore(name, before));
        Stop(name);
        return before;
    }

    private static void Restore(string name, PreviousService previous)
    {
        // InstallationSwap has already restored the binaries. Recreate only
        // an owned service whose registration we removed during uninstall.
        if (!Exists(name)) Create(name);
        if (!previous.WasRunning) Stop(name);
        if (previous is { WasRunning: true, Start: 4 })
        {
            // SCM allows disabling a running service, but not starting one.
            SetStartup(name, "demand");
            try { Start(name); }
            finally { SetStartup(name, previous.Startup); }
            return;
        }
        SetStartup(name, previous.Startup);
        if (previous.WasRunning) Start(name);
    }

    private static void SetStartup(string name, string mode)
    {
        if (!Exists(name) || Execute(Sc, "config", name, "start=", mode) != 0)
            throw new InvalidOperationException($"无法恢复 {name} 的启动设置。");
    }

    private static void Create(string name)
    {
        int code = name == Network ? Execute(Daemon, "install-system-daemon")
            : Execute(Sc, "create", Host, "binPath=", $"\"{WindowsMaintenance.InstalledExe}\" --host-service",
                "start=", "auto", "DisplayName=", "Desk Remote Unattended Host");
        if (code != 0 || !Exists(name)) throw new InvalidOperationException($"注册 {name} 失败（{code}）。");
    }

    /// <summary>
    /// Registers and starts the network daemon and opens the mesh-only firewall rules. With <paramref name="warn"/>
    /// (Windows Installer setup), a firewall rule that cannot be claimed and a daemon that is slow to start are
    /// reported instead of failing the whole installation: the client's 「修复组网」 finishes them later.
    /// Registering the service itself always has to succeed.
    /// </summary>
    internal static void ConfigureNetwork(MaintenanceChanges changes, Action<string>? warn = null)
    {
        if (Rtc.Enabled)
        {
            // Upgrade from 1.x: the virtual network is no longer used. The caller has recorded how to restore it.
            Remove(Network);
            SetFirewall(true, changes, warn);
            return;
        }
        if (Exists(Network))
        {
            changes.OnFailure(() => Stop(Network));
            SetStartup(Network, "auto");
        }
        else
        {
            // The daemon may fail after SCM created the registration.
            changes.OnFailure(() => Remove(Network));
            Create(Network);
        }
        SetFirewall(true, changes, warn);
        // This demand-start Windows service may already have gone idle by
        // the time SCM is queried. Only our own daemon has to stay running.
        if (HostService.ServiceStatus("NetSetupSvc") == 1) _ = Execute(Sc, "start", "NetSetupSvc");
        if (warn is null)
        {
            Start(Network);
            return;
        }
        try { Start(Network); }
        catch (Exception error) when (error is TimeoutException or InvalidOperationException)
        {
            // The registration and start mode are in place; SCM keeps starting it at boot.
            warn($"{Network} 未能在安装期间启动，已保留自动启动设置：{error.Message}");
        }
    }

    internal static void EnableHost(string? exportedIdentity)
    {
        using var changes = new MaintenanceChanges();
        var existing = Suspend(Host, changes);
        if (exportedIdentity is not null) DeskClient.InstallMachineIdentity(exportedIdentity);
        if (existing is not null) SetStartup(Host, "auto");
        else
        {
            changes.OnFailure(() => Remove(Host));
            Create(Host);
        }
        Start(Host);
        changes.Commit();
    }

    internal static void Remove(string name)
    {
        if (!Exists(name)) return;
        Stop(name);
        // SCM deletion removes only the service registration, never its network
        // identity or any state belonging to a separate Tailscale installation.
        int code = Execute(Sc, "delete", name);
        if (code is not (0 or 1072)) throw new InvalidOperationException($"移除 {name} 失败（{code}）。");
        // sc delete can return success while another process still holds an
        // SCM handle. Never declare success and then race a reinstall.
        var elapsed = Stopwatch.StartNew();
        while (Exists(name))
        {
            if (elapsed.Elapsed.TotalSeconds > 10)
                throw new TimeoutException($"{name} 尚在等待 Windows 移除，请关闭服务管理窗口或重启后重试。");
            Thread.Sleep(200);
        }
    }

    internal static void SetFirewall(bool enabled, MaintenanceChanges changes, Action<string>? warn = null)
    {
        dynamic policy = Activator.CreateInstance(Type.GetTypeFromProgID("HNetCfg.FwPolicy2", true)!)!;
        dynamic rules = policy.Rules;
        string sunshine = InstallationFiles.FileAt(WindowsMaintenance.Root, "Sunshine/sunshine.exe");
        dynamic? Find(string name)
        {
            try { return rules.Item(name); }
            catch (FileNotFoundException) { }
            catch (COMException e) when (e.HResult is unchecked((int)0x80070002) or unchecked((int)0x80070490)) { }
            return null;
        }
        void Set(string name, int protocol, string ports, string exe, bool obsolete = false, string addresses = "100.64.0.0/10")
        {
            // Earlier installs, repairs or a mix of EXE and MSI can leave several rules
            // with one name. Replace every copy we own so the result is a single rule.
            for (int copy = 0; Find(name) is { } previous; copy++)
            {
                if (copy >= 16) throw new InvalidOperationException($"无法清理同名防火墙规则 {name}。");
                string? app = previous.ApplicationName;
                bool matchingPath = InstallationFiles.Compare.Equals(app, exe);
                bool matchingRule = (int)previous.Protocol == protocol && (int)previous.Direction == 1 &&
                    InstallationFiles.SamePorts((string?)previous.LocalPorts, ports);
                if (!matchingRule || !matchingPath)
                {
                    // An older portable build registered its own file path. Only
                    // claim the exact Desk Remote mesh ports and a matching product.
                    if (!enabled || obsolete) return;
                    if (!matchingRule || app is null || !InstallationFiles.LegacyFirewallTarget(app, exe))
                        throw new InvalidOperationException($"发现同名防火墙规则 {name}，已保留原配置。");
                }
                rules.Remove(name);
                changes.OnFailure(() => rules.Add(previous));
            }
            if (!enabled || obsolete) return;
            dynamic rule = Activator.CreateInstance(Type.GetTypeFromProgID("HNetCfg.FWRule", true)!)!;
            rule.Name = name;
            rule.ApplicationName = exe;
            rule.Protocol = protocol;
            rule.Direction = 1;
            rule.LocalPorts = ports;
            rule.LocalAddresses = addresses;
            rule.RemoteAddresses = addresses;
            rule.Action = 1;
            rule.Enabled = true;
            rules.Add(rule);
            changes.OnFailure(() => rules.Remove(name));
        }
        void Apply(string name, int protocol, string ports, string exe, bool obsolete = false, string addresses = "100.64.0.0/10")
        {
            if (warn is null)
            {
                Set(name, protocol, ports, exe, obsolete, addresses);
                return;
            }
            try { Set(name, protocol, ports, exe, obsolete, addresses); }
            catch (Exception error) when (error is InvalidOperationException or COMException or UnauthorizedAccessException
                or Microsoft.CSharp.RuntimeBinder.RuntimeBinderException)
            {
                warn($"防火墙规则 {name} 未能配置：{error.Message}");
            }
        }
        // In 2.0 only the media process listens, on ports chosen per session. It runs only during an approved session,
        // and drops every packet that is not authenticated by the key exchange of that session.
        Apply("Desk Remote RTC UDP", 17, "*", InstallationFiles.FileAt(WindowsMaintenance.Root, Rtc.Helper),
            obsolete: !Rtc.Enabled, addresses: "*");
        Apply("Desk Remote Streaming TCP", 6, "47984,47989,48010", sunshine, obsolete: Rtc.Enabled);
        Apply("Desk Remote Streaming UDP", 17, "47998,47999,48000,48002,48010", sunshine, obsolete: Rtc.Enabled);
        // The pre-1.0.1 MSI used this display name without the TCP suffix.
        Apply("Desk Remote File Transfer", 6, PeerProtocol.Port.ToString(), WindowsMaintenance.InstalledExe, obsolete: true);
        Apply("Desk Remote File Transfer TCP", 6, PeerProtocol.Port.ToString(), WindowsMaintenance.InstalledExe, obsolete: Rtc.Enabled);
    }
}
