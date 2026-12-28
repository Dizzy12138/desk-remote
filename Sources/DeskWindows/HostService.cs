using System.ComponentModel;
using System.Diagnostics;
using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;

namespace DeskWindows;

/// <summary>
/// Boot-time LocalSystem Windows Service (<c>DeskRemoteHost</c>, launched via <c>--host-service</c>).
/// Maintains persistent Tailscale connectivity and spawns Sunshine inside the active physical/console
/// Windows session using a duplicated <c>winlogon.exe</c> SYSTEM token on <c>winsta0\default</c>, enabling
/// unattended remote control across the pre-login welcome screen, lock screen, and UAC secure desktop.
/// </summary>
internal static class HostService
{
    internal const string ServiceName = "DeskRemoteHost";

    private const uint SERVICE_WIN32_OWN_PROCESS = 0x00000010;
    private const uint SERVICE_START_PENDING = 0x00000002;
    private const uint SERVICE_RUNNING = 0x00000004;
    private const uint SERVICE_STOP_PENDING = 0x00000003;
    private const uint SERVICE_STOPPED = 0x00000001;
    private const uint SERVICE_ACCEPT_STOP = 0x00000001;
    private const uint SERVICE_ACCEPT_SHUTDOWN = 0x00000004;
    private const uint SERVICE_CONTROL_STOP = 0x00000001;
    private const uint SERVICE_CONTROL_SHUTDOWN = 0x00000005;

    private const uint SC_MANAGER_CONNECT = 0x0001;
    private const uint SERVICE_QUERY_STATUS = 0x0004;
    private const uint SERVICE_CHANGE_CONFIG = 0x0002;
    private const uint SERVICE_START = 0x0010;
    private const uint ERROR_SERVICE_SPECIFIC_ERROR = 1066;
    private const uint SERVICE_CONFIG_FAILURE_ACTIONS = 2;
    private const uint SERVICE_CONFIG_FAILURE_ACTIONS_FLAG = 4;
    private const int SC_ACTION_RESTART = 1;

    private const uint TOKEN_DUPLICATE = 0x0002;
    private const uint TOKEN_ASSIGN_PRIMARY = 0x0001;
    private const uint TOKEN_QUERY = 0x0008;
    private const uint MAXIMUM_ALLOWED = 0x02000000;
    private const int SecurityIdentification = 1;
    private const int TokenPrimary = 1;
    private const uint CREATE_NO_WINDOW = 0x08000000;
    private const uint CREATE_UNICODE_ENVIRONMENT = 0x00000400;

    [StructLayout(LayoutKind.Sequential)]
    private struct SERVICE_STATUS
    {
        public uint dwServiceType;
        public uint dwCurrentState;
        public uint dwControlsAccepted;
        public uint dwWin32ExitCode;
        public uint dwServiceSpecificExitCode;
        public uint dwCheckPoint;
        public uint dwWaitHint;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct SERVICE_TABLE_ENTRY
    {
        public string? lpServiceName;
        public ServiceMainProc? lpServiceProc;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct STARTUPINFO
    {
        public int cb;
        public string? lpReserved;
        public string? lpDesktop;
        public string? lpTitle;
        public int dwX;
        public int dwY;
        public int dwXSize;
        public int dwYSize;
        public int dwXCountChars;
        public int dwYCountChars;
        public int dwFillAttribute;
        public int dwFlags;
        public short wShowWindow;
        public short cbReserved2;
        public IntPtr lpReserved2;
        public IntPtr hStdInput;
        public IntPtr hStdOutput;
        public IntPtr hStdError;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct PROCESS_INFORMATION
    {
        public IntPtr hProcess;
        public IntPtr hThread;
        public int dwProcessId;
        public int dwThreadId;
    }

    [StructLayout(LayoutKind.Sequential)]
    private readonly struct SC_ACTION(int type, uint delay)
    {
        public readonly int Type = type;
        public readonly uint Delay = delay;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct SERVICE_FAILURE_ACTIONS
    {
        public uint dwResetPeriod;
        public IntPtr lpRebootMsg;
        public IntPtr lpCommand;
        public uint cActions;
        public IntPtr lpsaActions;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct SERVICE_FAILURE_ACTIONS_FLAG
    {
        public int fFailureActionsOnNonCrashFailures;
    }

    private delegate void ServiceMainProc(int argc, IntPtr argv);
    private delegate uint ServiceControlHandlerEx(uint control, uint eventType, IntPtr eventData, IntPtr context);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool StartServiceCtrlDispatcherW([In] SERVICE_TABLE_ENTRY[] lpServiceTable);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr RegisterServiceCtrlHandlerExW(string lpServiceName, ServiceControlHandlerEx lpHandlerProc, IntPtr lpContext);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool SetServiceStatus(IntPtr hServiceStatus, ref SERVICE_STATUS lpServiceStatus);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr OpenSCManagerW(string? machineName, string? databaseName, uint dwAccess);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr OpenServiceW(IntPtr hSCManager, string lpServiceName, uint dwDesiredAccess);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool QueryServiceStatus(IntPtr hService, out SERVICE_STATUS lpServiceStatus);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool CloseServiceHandle(IntPtr hSCObject);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool ChangeServiceConfig2W(IntPtr hService, uint dwInfoLevel, ref SERVICE_FAILURE_ACTIONS lpInfo);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool ChangeServiceConfig2W(IntPtr hService, uint dwInfoLevel, ref SERVICE_FAILURE_ACTIONS_FLAG lpInfo);

    [DllImport("kernel32.dll")]
    private static extern uint WTSGetActiveConsoleSessionId();

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool OpenProcessToken(IntPtr processHandle, uint desiredAccess, out IntPtr tokenHandle);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool DuplicateTokenEx(
        IntPtr existingToken,
        uint desiredAccess,
        IntPtr tokenAttributes,
        int impersonationLevel,
        int tokenType,
        out IntPtr newToken);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool CreateProcessAsUserW(
        IntPtr hToken,
        string? lpApplicationName,
        StringBuilder lpCommandLine,
        IntPtr lpProcessAttributes,
        IntPtr lpThreadAttributes,
        bool bInheritHandles,
        uint dwCreationFlags,
        IntPtr lpEnvironment,
        string? lpCurrentDirectory,
        ref STARTUPINFO lpStartupInfo,
        out PROCESS_INFORMATION lpProcessInformation);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr hObject);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern uint WaitForSingleObject(IntPtr hHandle, uint dwMilliseconds);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetExitCodeProcess(IntPtr hProcess, out uint lpExitCode);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool TerminateProcess(IntPtr hProcess, uint uExitCode);

    private static IntPtr statusHandle;
    private static ServiceMainProc? pinnedMain;
    private static ServiceControlHandlerEx? pinnedHandler;
    private static CancellationTokenSource? serviceCts;

    internal static bool IsRunning() => ServiceStatus(ServiceName) == SERVICE_RUNNING;

    internal static uint ServiceStatus(string name)
    {
        IntPtr scm = OpenSCManagerW(null, null, SC_MANAGER_CONNECT);
        if (scm == IntPtr.Zero) return 0;
        try
        {
            IntPtr svc = OpenServiceW(scm, name, SERVICE_QUERY_STATUS);
            if (svc == IntPtr.Zero) return 0;
            try
            {
                return QueryServiceStatus(svc, out var st) ? st.dwCurrentState : 0;
            }
            finally
            {
                CloseServiceHandle(svc);
            }
        }
        finally
        {
            CloseServiceHandle(scm);
        }
    }

    internal static void Run()
    {
        pinnedMain = ServiceMain;
        var table = new SERVICE_TABLE_ENTRY[]
        {
            new() { lpServiceName = ServiceName, lpServiceProc = pinnedMain },
            new() { lpServiceName = null, lpServiceProc = null }
        };
        if (!StartServiceCtrlDispatcherW(table))
        {
            // Support direct console/foreground debugging if invoked outside SCM.
            using var debugCts = new CancellationTokenSource();
            Console.CancelKeyPress += (_, e) => { e.Cancel = true; debugCts.Cancel(); };
            RunServiceLoopAsync(debugCts.Token).GetAwaiter().GetResult();
        }
    }

    private static void ServiceMain(int argc, IntPtr argv)
    {
        serviceCts = new CancellationTokenSource();
        pinnedHandler = HandleServiceControl;
        statusHandle = RegisterServiceCtrlHandlerExW(ServiceName, pinnedHandler, IntPtr.Zero);
        if (statusHandle == IntPtr.Zero) return;

        ReportStatus(SERVICE_START_PENDING, 0, 5000);
        ReportStatus(SERVICE_RUNNING, SERVICE_ACCEPT_STOP | SERVICE_ACCEPT_SHUTDOWN, 0);
        EnsureRecoveryActions();

        uint exitCode = 0;
        try
        {
            RunServiceLoopAsync(serviceCts.Token).GetAwaiter().GetResult();
        }
        catch (Exception ex)
        {
            LogService($"Fatal error: {ex}");
            // A non-zero exit code makes the SCM apply the restart actions; exiting "cleanly" would leave an
            // unattended machine unreachable until someone signs in.
            exitCode = 1;
        }
        finally
        {
            ReportStatus(SERVICE_STOPPED, 0, 0, exitCode);
        }
    }

    private static uint HandleServiceControl(uint control, uint eventType, IntPtr eventData, IntPtr context)
    {
        if (control is SERVICE_CONTROL_STOP or SERVICE_CONTROL_SHUTDOWN)
        {
            ReportStatus(SERVICE_STOP_PENDING, 0, 5000);
            serviceCts?.Cancel();
            return 0;
        }
        return 0;
    }

    private static void ReportStatus(uint state, uint controlsAccepted, uint waitHint, uint serviceSpecificExitCode = 0)
    {
        if (statusHandle == IntPtr.Zero) return;
        var status = new SERVICE_STATUS
        {
            dwServiceType = SERVICE_WIN32_OWN_PROCESS,
            dwCurrentState = state,
            dwControlsAccepted = controlsAccepted,
            dwWin32ExitCode = serviceSpecificExitCode == 0 ? 0 : ERROR_SERVICE_SPECIFIC_ERROR,
            dwServiceSpecificExitCode = serviceSpecificExitCode,
            dwWaitHint = waitHint
        };
        SetServiceStatus(statusHandle, ref status);
    }

    /// <summary>
    /// Restart the service after a crash or failed start (5 s, 10 s, then every 60 s), also when it stops with an
    /// error code. Applied by the service itself so MSI and in-app installs get the same recovery policy.
    /// </summary>
    private static void EnsureRecoveryActions()
    {
        IntPtr scm = OpenSCManagerW(null, null, SC_MANAGER_CONNECT);
        if (scm == IntPtr.Zero) return;
        IntPtr actions = IntPtr.Zero;
        try
        {
            IntPtr svc = OpenServiceW(scm, ServiceName, SERVICE_CHANGE_CONFIG | SERVICE_START);
            if (svc == IntPtr.Zero) return;
            try
            {
                var steps = new[] { new SC_ACTION(SC_ACTION_RESTART, 5000), new SC_ACTION(SC_ACTION_RESTART, 10_000), new SC_ACTION(SC_ACTION_RESTART, 60_000) };
                int size = Marshal.SizeOf<SC_ACTION>();
                actions = Marshal.AllocHGlobal(size * steps.Length);
                for (int i = 0; i < steps.Length; i++) Marshal.StructureToPtr(steps[i], actions + i * size, false);
                var failure = new SERVICE_FAILURE_ACTIONS
                {
                    dwResetPeriod = 86_400, lpRebootMsg = IntPtr.Zero, lpCommand = IntPtr.Zero,
                    cActions = (uint)steps.Length, lpsaActions = actions
                };
                if (!ChangeServiceConfig2W(svc, SERVICE_CONFIG_FAILURE_ACTIONS, ref failure))
                    LogService($"Setting service recovery actions failed: {Marshal.GetLastWin32Error()}");
                var flag = new SERVICE_FAILURE_ACTIONS_FLAG { fFailureActionsOnNonCrashFailures = 1 };
                if (!ChangeServiceConfig2W(svc, SERVICE_CONFIG_FAILURE_ACTIONS_FLAG, ref flag))
                    LogService($"Setting service recovery flag failed: {Marshal.GetLastWin32Error()}");
            }
            finally
            {
                CloseServiceHandle(svc);
            }
        }
        finally
        {
            if (actions != IntPtr.Zero) Marshal.FreeHGlobal(actions);
            CloseServiceHandle(scm);
        }
    }

    private static async Task RunServiceLoopAsync(CancellationToken token)
    {
        // Lock ProgramData\DeskRemote to SYSTEM and Administrators before reading anything from it (repairs folders
        // created by older builds with the default, user-writable ProgramData ACL).
        MachineSecurity.EnsurePrivateDirectory(DeskClient.MachineData);
        Installation.SecureInstallTicket();
        await Installation.PrepareComponents();
        if (!Installation.Ready) throw new InvalidDataException("Desk Remote 安装文件不完整，请先在客户端修复。");
        var client = new DeskClient(machineScopeOnly: true);
        var streaming = new Streaming(client, DeskClient.MachineData)
        {
            RtcLauncher = LaunchRtcInConsoleSession,
            RtcFiles = TransfersDirectory,
            TimingReport = line =>
            {
                LogService(line);
                try { HostServiceState.AppendTiming(line); }
                catch (Exception error) when (error is IOException or UnauthorizedAccessException)
                {
                    LogService($"Publishing connection timing failed: {error.Message}");
                }
            }
        };
        using var sseCts = CancellationTokenSource.CreateLinkedTokenSource(token);
        // Direct (mesh) file port. The service owns the heartbeat, so it also owns port 47900 while it hosts; files
        // are accepted only on an authenticated direct path.
        using var peer = new PeerFileServer(
            receiveDirectory: TransfersDirectory,
            targetPath: DeskClient.AvailableFilePath,
            log: LogService,
            directPath: Streaming.IsDirect,
            onReceived: async file =>
            {
                await client.ReportPeerFile(file.Lease, file.FileId, file.Name, file.Size, file.Sha256, "delivered", asHost: true,
                    token: token);
                LogService($"P2P file received: {file.SavedPath}");
            });
        var reconciliation = HostAuthorization.Reconcile(async budget =>
        {
            if (!client.Registered) { streaming.StopHost(); return; }
            long revision = streaming.HostRevision;
            var local = await client.LocalDeviceStatus(budget);
            budget.ThrowIfCancellationRequested();
            if (!streaming.ObserveHost(local.ActiveSession, peer, LogService, revision)) return;
            if (!Rtc.Enabled && local.ActiveSession is { } active)
            {
                await streaming.SwitchHostDisplay(active.DisplayIndex, active.Lease);
                await streaming.PollPairing(LogService, budget);
            }
        }, streaming.StopHost, LogService, sseCts.Token, signals: client.HostAccess);
        Task? sseTask = null;
        DisplayInfo[]? displays = null;
        uint displaysSession = uint.MaxValue;
        long displaysAt = 0;
        string? code = null;
        string? codeFor = null;
        long codeAt = 0;
        long nextEnrollAttempt = 0;
        bool identityWarning = false;
        int recoveryChecks = 0;

        try
        {
            while (!token.IsCancellationRequested)
            {
                long generation = streaming.HostGeneration;
                bool recovering = false;
                try
                {
                    client.ReloadIdentity();
                    // A DPAPI error or a damaged file is not permission to
                    // create a replacement device in the deployment account.
                    bool unreadableIdentity = !client.Registered &&
                        File.Exists(Path.Combine(DeskClient.MachineData, "host-identity.dpapi"));
                    if (unreadableIdentity && !identityWarning)
                        LogService("本机登记信息无法读取，已停止自动登记。请管理员恢复原登记信息或核对目录权限。");
                    identityWarning = unreadableIdentity;
                    if (!unreadableIdentity && !client.Registered && Environment.TickCount64 >= nextEnrollAttempt &&
                        await Installation.Profile() is { } profile && profile.Mode != "controller")
                    {
                        try
                        {
                            await client.Enroll(profile);
                            if (client.Registered) Installation.ForgetInstallTicket();
                        }
                        catch (DeskApiException error) when (error.StatusCode is >= 400 and < 500 and not 408 and not 429)
                        {
                            // An expired or revoked ticket will not start working on its own: retry rarely rather
                            // than every 14 s for the lifetime of the machine.
                            nextEnrollAttempt = Environment.TickCount64 + 30 * 60_000;
                            LogService($"Enrollment rejected ({error.StatusCode} {error.Code}): {error.Message}");
                        }
                    }

                    if (client.Registered)
                    {
                        if (sseTask is null || sseTask.IsCompleted)
                        {
                            sseTask = StartHostEventWatcher(client, streaming, sseCts.Token);
                        }

                        uint activeConsole = WTSGetActiveConsoleSessionId();
                        uint launched = sunshineSession;
                        if (activeConsole != uint.MaxValue && launched != uint.MaxValue && launched != activeConsole)
                        {
                            // Sunshine runs in another session than the physical console (login/logout, Fast User
                            // Switching, or it was started in session 0 before a console session existed): respawn it
                            // into the active desktop.
                            streaming.StopHost();
                            sunshineSession = uint.MaxValue;
                        }

                        if (activeConsole != displaysSession || Environment.TickCount64 - displaysAt > 300_000)
                        {
                            var inventory = await QueryConsoleDisplays(activeConsole, token);
                            displays = inventory?.Select(entry => entry.Info).ToArray();
                            streaming.DisplayDevices = inventory?.Select(entry => entry.Device).ToArray();
                            displaysSession = activeConsole;
                            displaysAt = Environment.TickCount64;
                        }

                        string? address = null;
                        string? issue;
                        try
                        {
                            // 2.0 starts its media process per session, so there is nothing to keep running here.
                            if (Rtc.Enabled) issue = null;
                            else
                            {
                                address = await streaming.Join(forController: false);
                                await streaming.StartHost(address, customLauncher: LaunchInActiveConsoleSession);
                                issue = await streaming.HostIssue(address);
                            }
                        }
                        catch (Exception ex) when (ex is not OperationCanceledException || !token.IsCancellationRequested)
                        {
                            // A confirmed profile mismatch or rejected ticket cannot leave the
                            // previous Sunshine instance serving a different network identity.
                            if (ex is NetworkServiceException || HostAuthorization.Denied(ex) ||
                                (address is null && !HostAuthorization.Transient(ex)))
                            {
                                streaming.StopHost();
                                peer.UpdateSession(null, null);
                                peer.Stop();
                            }
                            LogService($"Host stream cycle warning: {ex.Message}");
                            issue = address is null ? "network" : "stream";
                        }

                        // Session-0 display data would be wrong (one virtual 1024x768 screen) and would cap the stream
                        // profile the server negotiates, so displays are only sent when the console helper read them.
                        recovering = issue is "starting" or "stream";
                        bool p2pFiles = !Rtc.Enabled && streaming.EnsureHostFiles(peer, address);
                        await client.Heartbeat(issue, address, unattended: true, displays: displays, encoders: streaming.Encoders,
                            p2pFiles: p2pFiles);
                        if (issue == "starting" && address is { } starting)
                        {
                            // Report a finished encoder probe at once: the coordinator turns controllers away while
                            // this host says "starting".
                            string? settled = await HostReadiness.AwaitStart(issue,
                                () => streaming.StartingIssue(starting), token);
                            if (settled != issue)
                            {
                                issue = settled;
                                recovering = issue is "starting" or "stream";
                                await client.Heartbeat(issue, address, unattended: true, displays: displays,
                                    encoders: streaming.Encoders, p2pFiles: streaming.EnsureHostFiles(peer, address));
                            }
                        }
                        if (code is null || codeFor != client.Local?.Id || Environment.TickCount64 - codeAt > 600_000)
                        {
                            code = (await client.LocalDeviceStatus()).Code;
                            codeFor = client.Local?.Id;
                            codeAt = Environment.TickCount64;
                        }
                    }
                    else streaming.StopHost();
                }
                catch (OperationCanceledException) when (token.IsCancellationRequested)
                {
                    break;
                }
                catch (Exception ex)
                {
                    if (HostAuthorization.Denied(ex)) streaming.StopHost();
                    LogService($"Heartbeat cycle error: {ex.Message}");
                }

                PublishState(client, code);
                if (!recovering) recoveryChecks = 0;
                int seconds = recovering && recoveryChecks < 23 ? 2 : 14;
                if (seconds == 2) recoveryChecks++;
                // A session that ended stopped Sunshine. Restart it as soon as the revocation has been reconciled
                // (one authenticated read the end event already requested), so an immediate reconnect finds it ready.
                long until = Environment.TickCount64 + seconds * 1000L;
                long changed = 0;
                while (Environment.TickCount64 < until)
                {
                    await Task.Delay(200, token);
                    if (!client.Registered || streaming.HostGeneration == generation) continue;
                    if (changed == 0) changed = Environment.TickCount64;
                    if (!streaming.HostSuspended || Environment.TickCount64 - changed >= 3000) break;
                }
            }
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested)
        {
            // Normal service shutdown.
        }
        finally
        {
            sseCts.Cancel();
            streaming.StopHost();
            await reconciliation.ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing);
            if (sseTask is not null)
            {
                try { await sseTask.WaitAsync(TimeSpan.FromSeconds(3)); }
                catch (Exception error) when (error is OperationCanceledException or TimeoutException) { }
            }
            streaming.StopHost();
            HostServiceState.Delete();
        }
    }

    /// <summary>Received files are for the person at the console: readable by interactive users only.</summary>
    private static string TransfersDirectory()
    {
        string transfers = Path.Combine(DeskClient.MachineData, "Transfers");
        MachineSecurity.EnsurePrivateDirectory(transfers, interactiveRead: true);
        return transfers;
    }

    /// <summary>
    /// Tells the signed-in user's tray app which device this service hosts (no secrets: id, server, device code), so
    /// the tray only stands down when the service really hosts the same device and can offer to hand its own
    /// enrollment over otherwise.
    /// </summary>
    private static void PublishState(DeskClient client, string? code)
    {
        try
        {
            var local = client.Registered ? client.Local : null;
            HostServiceState.Write(new HostServiceState(local is not null, local?.Id, local?.Server, local is null ? null : code,
                DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()));
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            LogService($"Publishing service state failed: {error.Message}");
        }
    }

    /// <summary>
    /// Reads the console session's monitors by running this executable with <c>--display-inventory</c> inside that
    /// session (the service itself only sees session 0). Null when there is no console session or the helper fails.
    /// </summary>
    private static async Task<DisplayInventory.Entry[]?> QueryConsoleDisplays(uint consoleSession, CancellationToken token)
    {
        if (consoleSession == uint.MaxValue || Environment.ProcessPath is not { } exe) return null;
        string output = Path.Combine(DeskClient.MachineData, "console-displays.json");
        try
        {
            File.Delete(output);
            int? exit = await Task.Run(() => RunInConsoleSession(exe, ["--display-inventory", output], 15_000), token);
            if (exit != 0) return null;
            if (!File.Exists(output)) return null;
            var entries = JsonSerializer.Deserialize<DisplayInventoryFile[]>(await File.ReadAllBytesAsync(output, token), DeskClient.Json);
            if (entries is not { Length: > 0 }) return null;
            return entries.Take(16).Select((entry, index) => new DisplayInventory.Entry(
                new DisplayInfo(index, string.IsNullOrWhiteSpace(entry.Name) ? $"显示器 {index + 1}" : entry.Name[..Math.Min(80, entry.Name.Length)],
                    Math.Clamp(entry.Width, 1, 32768), Math.Clamp(entry.Height, 1, 32768), entry.Primary),
                entry.Device ?? "")).ToArray();
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or JsonException or Win32Exception
            or InvalidOperationException or ArgumentException)
        {
            LogService($"Console display inventory failed: {error.Message}");
            return null;
        }
    }

    /// <summary>File format written by <see cref="WriteDisplayInventory"/>.</summary>
    private sealed record DisplayInventoryFile(int Index, string Name, int Width, int Height, bool Primary, string? Device);

    /// <summary><c>--display-inventory &lt;path&gt;</c>: writes this session's monitors as JSON (run by the service).</summary>
    internal static int WriteDisplayInventory(string path)
    {
        try
        {
            var entries = DisplayInventory.Query()
                .Select(entry => new DisplayInventoryFile(entry.Info.Index, entry.Info.Name ?? "", entry.Info.Width,
                    entry.Info.Height, entry.Info.Primary, entry.Device))
                .ToArray();
            File.WriteAllBytes(path, JsonSerializer.SerializeToUtf8Bytes(entries, DeskClient.Json));
            return 0;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            return 1;
        }
    }

    private static Task StartHostEventWatcher(
        DeskClient client,
        Streaming streaming,
        CancellationToken token) => Task.Run(async () =>
    {
        int backoff = 1;
        while (!token.IsCancellationRequested)
        {
            var source = client.HostAccess.Epoch;
            try
            {
                await client.WatchHostEvents(
                    onEvent: envelope =>
                    {
                        token.ThrowIfCancellationRequested();
                        backoff = 1;
                        streaming.HostHint(source, envelope);
                        return Task.CompletedTask;
                    },
                    source: source,
                    onStateChanged: null,
                    token: token);
                backoff = 1;
            }
            catch (OperationCanceledException) when (token.IsCancellationRequested)
            {
                return;
            }
            catch (Exception ex)
            {
                if (HostAuthorization.Denied(ex)) streaming.StopHost(source);
                LogService($"Host event stream error: {ex.Message}");
                backoff = Math.Min(backoff * 2, 15);
            }
            try { await Task.Delay(TimeSpan.FromSeconds(backoff), token); }
            catch (OperationCanceledException) { return; }
        }
    }, token);

    private static volatile uint sunshineSession = uint.MaxValue;

    /// <summary>
    /// Sunshine launcher for <see cref="Streaming.StartHost"/>: inside the active console session when there is one,
    /// otherwise directly (session 0, retried in the console session once one appears).
    /// </summary>
    private static Process LaunchInActiveConsoleSession(string binary, IEnumerable<string> args)
    {
        var arguments = args.ToArray();
        var process = TryLaunchInConsoleSession(binary, arguments, out uint session);
        if (process is not null)
        {
            sunshineSession = session;
            return process;
        }
        process = DeskClient.Launch(binary, arguments);
        sunshineSession = 0;
        return process;
    }

    /// <summary>
    /// 2.0 media process in the console session. Handles cannot be inherited across sessions, so it connects back
    /// through three pipes with random names that only SYSTEM may open.
    /// </summary>
    private static IRtcHelper LaunchRtcInConsoleSession(IReadOnlyDictionary<string, string> settings)
    {
        string name = "DeskRTC-" + Guid.NewGuid().ToString("N");
        var pipes = new List<NamedPipeServerStream>();
        Process? process = null;
        try
        {
            foreach (var (suffix, direction) in new[] { ("in", PipeDirection.Out), ("out", PipeDirection.In), ("err", PipeDirection.In) })
                pipes.Add(new NamedPipeServerStream($"{name}-{suffix}", direction, 1, PipeTransmissionMode.Byte,
                    PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly | PipeOptions.FirstPipeInstance));
            process = TryLaunchInConsoleSession(RtcProcess.Executable, ["host", "session", "--pipes", name], out _, settings)
                ?? throw new InvalidOperationException("没有可共享的 Windows 桌面。");
            using var limit = new CancellationTokenSource(TimeSpan.FromSeconds(10));
            Task.WaitAll(pipes.Select(pipe => pipe.WaitForConnectionAsync(limit.Token)).ToArray());
            return new RtcProcess(process, new StreamWriter(pipes[0], new UTF8Encoding(false)), new StreamReader(pipes[1], Encoding.UTF8),
                new StreamReader(pipes[2], Encoding.UTF8));
        }
        catch (Exception error)
        {
            foreach (var pipe in pipes) pipe.Dispose();
            try { process?.Kill(); }
            catch (Exception gone) when (gone is InvalidOperationException or Win32Exception) { }
            process?.Dispose();
            if (error is AggregateException) throw new InvalidOperationException("串流组件未能启动。", error);
            throw;
        }
    }

    /// <summary>This process's environment plus <paramref name="extra"/>, in the format CreateProcess expects.</summary>
    internal static string EnvironmentBlock(IReadOnlyDictionary<string, string> extra)
    {
        var values = new SortedDictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        foreach (System.Collections.DictionaryEntry entry in Environment.GetEnvironmentVariables())
            values[(string)entry.Key] = (string?)entry.Value ?? "";
        foreach (var (key, value) in extra) values[key] = value;
        return string.Concat(values.Select(pair => $"{pair.Key}={pair.Value}\0")) + "\0";
    }

    private static Process? TryLaunchInConsoleSession(string binary, IEnumerable<string> args, out uint sessionId,
        IReadOnlyDictionary<string, string>? settings = null)
    {
        if (CreateInConsoleSession(binary, args, out sessionId, settings) is not { } pi) return null;
        try
        {
            // Look the process up while its handle is still open, so the PID cannot have been reused by an unrelated
            // process that a later Kill() would then terminate as SYSTEM.
            return Process.GetProcessById(pi.dwProcessId);
        }
        catch (ArgumentException)
        {
            throw new InvalidOperationException($"{Path.GetFileName(binary)} 启动后立即退出。");
        }
        finally
        {
            CloseHandle(pi.hProcess);
        }
    }

    /// <summary>Runs a short-lived helper in the console session; its exit code, or null if it could not run in time.</summary>
    private static int? RunInConsoleSession(string binary, IEnumerable<string> args, uint timeoutMilliseconds)
    {
        if (CreateInConsoleSession(binary, args, out _) is not { } pi) return null;
        try
        {
            if (WaitForSingleObject(pi.hProcess, timeoutMilliseconds) != 0)
            {
                TerminateProcess(pi.hProcess, 1);
                return null;
            }
            return GetExitCodeProcess(pi.hProcess, out uint code) ? (int)code : null;
        }
        finally
        {
            CloseHandle(pi.hProcess);
        }
    }

    /// <summary>
    /// Spawns <paramref name="binary"/> inside the active console session as <c>SYSTEM</c> on <c>winsta0\default</c>
    /// by duplicating <c>winlogon.exe</c>'s primary token, allowing capture of login screen, lock screen, and UAC prompts.
    /// Returns null when no console session (or its winlogon) is available; the caller owns <c>hProcess</c>.
    /// </summary>
    private static PROCESS_INFORMATION? CreateInConsoleSession(string binary, IEnumerable<string> args, out uint sessionId,
        IReadOnlyDictionary<string, string>? settings = null)
    {
        sessionId = WTSGetActiveConsoleSessionId();
        if (sessionId == 0xFFFFFFFF) return null;
        uint target = sessionId;

        var candidates = Process.GetProcessesByName("winlogon");
        Process? winlogon = candidates.FirstOrDefault(p => (uint)p.SessionId == target);
        foreach (var other in candidates)
        {
            if (!ReferenceEquals(other, winlogon)) other.Dispose();
        }
        if (winlogon is null) return null;

        using (winlogon)
        {
            IntPtr procToken;
            try
            {
                if (!OpenProcessToken(winlogon.Handle, TOKEN_DUPLICATE | TOKEN_ASSIGN_PRIMARY | TOKEN_QUERY, out procToken))
                    return null;
            }
            catch (Exception error) when (error is Win32Exception or InvalidOperationException)
            {
                // winlogon exited (logoff) between enumeration and opening it.
                return null;
            }
            try
            {
                if (!DuplicateTokenEx(procToken, MAXIMUM_ALLOWED, IntPtr.Zero, SecurityIdentification, TokenPrimary, out IntPtr primaryToken))
                    return null;
                IntPtr environment = settings is null ? IntPtr.Zero : Marshal.StringToHGlobalUni(EnvironmentBlock(settings));
                try
                {
                    var cmd = new StringBuilder(QuoteArgument(binary));
                    foreach (string arg in args) cmd.Append(' ').Append(QuoteArgument(arg));

                    var si = new STARTUPINFO
                    {
                        cb = Marshal.SizeOf<STARTUPINFO>(),
                        lpDesktop = @"winsta0\default"
                    };

                    if (!CreateProcessAsUserW(
                        primaryToken,
                        binary,
                        cmd,
                        IntPtr.Zero,
                        IntPtr.Zero,
                        false,
                        CREATE_NO_WINDOW | CREATE_UNICODE_ENVIRONMENT,
                        environment,
                        Path.GetDirectoryName(binary),
                        ref si,
                        out var pi))
                    {
                        throw new Win32Exception(Marshal.GetLastWin32Error());
                    }
                    CloseHandle(pi.hThread);
                    return pi;
                }
                finally
                {
                    Marshal.FreeHGlobal(environment);
                    CloseHandle(primaryToken);
                }
            }
            finally
            {
                CloseHandle(procToken);
            }
        }
    }

    /// <summary>Quotes one argument for CommandLineToArgvW / the MSVC runtime (backslashes before quotes doubled).</summary>
    internal static string QuoteArgument(string argument)
    {
        if (argument.Length > 0 && argument.IndexOfAny([' ', '\t', '\n', '\v', '"']) < 0) return argument;
        var quoted = new StringBuilder("\"");
        int backslashes = 0;
        foreach (char ch in argument)
        {
            if (ch == '\\')
            {
                backslashes++;
                continue;
            }
            if (ch == '"')
            {
                quoted.Append('\\', backslashes * 2 + 1).Append('"');
            }
            else
            {
                quoted.Append('\\', backslashes).Append(ch);
            }
            backslashes = 0;
        }
        quoted.Append('\\', backslashes * 2).Append('"');
        return quoted.ToString();
    }

    private static readonly object LogGate = new();

    private static void LogService(string message)
    {
        try
        {
            lock (LogGate)
            {
                string path = Path.Combine(DeskClient.MachineData, "host-service.log");
                // The loop logs every 14 s while something is wrong; keep one rotated generation instead of
                // growing without bound on a machine nobody looks at.
                var info = new FileInfo(path);
                if (info.Exists && info.Length > 2 * 1024 * 1024) File.Move(path, path + ".1", overwrite: true);
                File.AppendAllText(path, $"{DateTimeOffset.UtcNow:O} {message}{Environment.NewLine}");
            }
        }
        catch
        {
            // Ignore logging I/O errors.
        }
    }
}

/// <summary>
/// Non-secret status the SYSTEM service publishes for the signed-in user's tray app in an interactive-readable
/// folder: whether it hosts a device, which one, and its device code.
/// </summary>
internal sealed record HostServiceState(bool Registered, string? Id, string? Server, string? Code, long UpdatedAt)
{
    private static string Folder => Path.Combine(DeskClient.MachineData, "Public");
    private static string FilePath => Path.Combine(Folder, "service-state.json");

    /// <summary>Connection timing summaries the service wrote, readable by interactive users for "复制组网诊断".</summary>
    internal static string TimingPath => Path.Combine(Folder, "connect-timing.log");

    internal static void AppendTiming(string line)
    {
        MachineSecurity.EnsurePrivateDirectory(Folder, interactiveRead: true);
        TimingLog.Append(TimingPath, line);
    }

    /// <summary>The service writes every 14 s; older state belongs to a service that hung or stopped.</summary>
    internal bool Fresh => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() - UpdatedAt < 90_000;

    internal static void Write(HostServiceState state)
    {
        MachineSecurity.EnsurePrivateDirectory(Folder, interactiveRead: true);
        string temporary = FilePath + ".new";
        File.WriteAllBytes(temporary, JsonSerializer.SerializeToUtf8Bytes(state, DeskClient.Json));
        File.Move(temporary, FilePath, overwrite: true);
    }

    internal static void Delete()
    {
        try { File.Delete(FilePath); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
    }

    /// <summary>Current state, or null when the service publishes none (not installed, stopped, or older build).</summary>
    internal static HostServiceState? Read()
    {
        try
        {
            // Only trust state SYSTEM/Administrators wrote: the folder is protected, but check the file too.
            if (!File.Exists(FilePath) || !MachineSecurity.IsAdminOwnedFile(FilePath)) return null;
            var state = JsonSerializer.Deserialize<HostServiceState>(File.ReadAllBytes(FilePath), DeskClient.Json);
            return state is { Fresh: true } ? state : null;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or JsonException)
        {
            return null;
        }
    }
}
