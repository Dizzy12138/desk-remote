using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;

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

    private static IntPtr statusHandle;
    private static ServiceMainProc? pinnedMain;
    private static ServiceControlHandlerEx? pinnedHandler;
    private static CancellationTokenSource? serviceCts;

    internal static bool IsRunning()
    {
        IntPtr scm = OpenSCManagerW(null, null, SC_MANAGER_CONNECT);
        if (scm == IntPtr.Zero) return false;
        try
        {
            IntPtr svc = OpenServiceW(scm, ServiceName, SERVICE_QUERY_STATUS);
            if (svc == IntPtr.Zero) return false;
            try
            {
                return QueryServiceStatus(svc, out var st) && st.dwCurrentState == SERVICE_RUNNING;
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

        try
        {
            RunServiceLoopAsync(serviceCts.Token).GetAwaiter().GetResult();
        }
        catch (Exception ex)
        {
            LogService($"Fatal error: {ex}");
        }
        finally
        {
            ReportStatus(SERVICE_STOPPED, 0, 0);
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

    private static void ReportStatus(uint state, uint controlsAccepted, uint waitHint)
    {
        if (statusHandle == IntPtr.Zero) return;
        var status = new SERVICE_STATUS
        {
            dwServiceType = SERVICE_WIN32_OWN_PROCESS,
            dwCurrentState = state,
            dwControlsAccepted = controlsAccepted,
            dwWin32ExitCode = 0,
            dwWaitHint = waitHint
        };
        SetServiceStatus(statusHandle, ref status);
    }

    private static async Task RunServiceLoopAsync(CancellationToken token)
    {
        // Lock ProgramData\DeskRemote to SYSTEM and Administrators before reading anything from it (repairs folders
        // created by older builds with the default, user-writable ProgramData ACL).
        MachineSecurity.EnsurePrivateDirectory(DeskClient.MachineData);
        await Installation.PrepareComponents();
        var client = new DeskClient(machineScopeOnly: true);
        var streaming = new Streaming(client, DeskClient.MachineData);
        using var sseCts = CancellationTokenSource.CreateLinkedTokenSource(token);
        Task? sseTask = null;
        bool sseConnected = false;
        uint trackedSessionId = uint.MaxValue;

        try
        {
            while (!token.IsCancellationRequested)
            {
                try
                {
                    client.ReloadIdentity();
                    if (!client.Registered && await Installation.Profile() is { } profile && profile.Mode != "controller")
                    {
                        await client.Enroll(profile);
                        if (client.Registered) Installation.ForgetInstallTicket();
                    }

                    if (client.Registered)
                    {
                        if (sseTask is null || sseTask.IsCompleted)
                        {
                            sseTask = StartHostEventWatcher(client, streaming, v => sseConnected = v, sseCts.Token);
                        }

                        uint activeConsole = WTSGetActiveConsoleSessionId();
                        if (trackedSessionId != uint.MaxValue && activeConsole != uint.MaxValue && activeConsole != trackedSessionId)
                        {
                            // Console session switched (login/logout/Fast User Switching): respawn Sunshine into the new active desktop.
                            streaming.StopHost();
                        }
                        trackedSessionId = activeConsole;

                        string? address = null;
                        string? issue;
                        try
                        {
                            address = await streaming.Join(forController: false);
                            await streaming.StartHost(address, customLauncher: LaunchInActiveConsoleSession);
                            issue = await streaming.HostIssue(address);
                        }
                        catch (Exception ex)
                        {
                            LogService($"Host stream cycle warning: {ex.Message}");
                            issue = address is null ? "network" : "stream";
                        }

                        await client.Heartbeat(issue, address, unattended: true, displays: DeskClient.ScreenInventory(), encoders: streaming.Encoders);
                        if (!sseConnected && address is not null)
                        {
                            await streaming.AcceptPairing();
                        }
                    }
                }
                catch (OperationCanceledException) when (token.IsCancellationRequested)
                {
                    break;
                }
                catch (Exception ex)
                {
                    LogService($"Heartbeat cycle error: {ex.Message}");
                }

                await Task.Delay(TimeSpan.FromSeconds(14), token);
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
        }
    }

    private static Task StartHostEventWatcher(
        DeskClient client,
        Streaming streaming,
        Action<bool> setConnected,
        CancellationToken token) => Task.Run(async () =>
    {
        int backoff = 1;
        while (!token.IsCancellationRequested)
        {
            try
            {
                await client.WatchHostEvents(
                    onEvent: async envelope =>
                    {
                        if (envelope.DisplayIndex is int nextDisplay)
                        {
                            try { await streaming.SwitchHostDisplay(nextDisplay); } catch { }
                        }
                        else if (envelope.LocalDevice.ActiveSession?.DisplayIndex is int sessionDisplay)
                        {
                            try { await streaming.SwitchHostDisplay(sessionDisplay); } catch { }
                        }

                        if (envelope.PairingJob is { } job)
                        {
                            try { await streaming.AcceptPairing(job); } catch { }
                        }

                        if (envelope.Type == "file-transferred" &&
                            envelope.Direction == "controller-to-host" &&
                            envelope.FileId is { } fileId &&
                            (envelope.Lease ?? envelope.LocalDevice.ActiveSession?.Lease) is { } lease)
                        {
                            string safeName = Path.GetFileName(envelope.Name ?? "received.bin");
                            if (string.IsNullOrWhiteSpace(safeName)) safeName = "received.bin";
                            string transfers = Path.Combine(DeskClient.MachineData, "Transfers");
                            // Received files are for the person at the console: readable by interactive users only.
                            MachineSecurity.EnsurePrivateDirectory(transfers, interactiveRead: true);
                            string target = Path.Combine(transfers, safeName);
                            try { await client.DownloadSessionFile(lease, fileId, target, asHost: true, token: token); }
                            catch (Exception ex) { LogService($"File receive failed: {ex.Message}"); }
                        }
                    },
                    onStateChanged: setConnected,
                    token: token);
                backoff = 1;
            }
            catch (OperationCanceledException) when (token.IsCancellationRequested)
            {
                return;
            }
            catch
            {
                backoff = Math.Min(backoff * 2, 15);
            }
            setConnected(false);
            try { await Task.Delay(TimeSpan.FromSeconds(backoff), token); }
            catch (OperationCanceledException) { return; }
        }
    }, token);

    /// <summary>
    /// Spawns <paramref name="binary"/> inside the active console session as <c>SYSTEM</c> on <c>winsta0\default</c>
    /// by duplicating <c>winlogon.exe</c>'s primary token, allowing capture of login screen, lock screen, and UAC prompts.
    /// Falls back to direct process launch if no console session is attached yet.
    /// </summary>
    private static Process LaunchInActiveConsoleSession(string binary, IEnumerable<string> args)
    {
        uint sessionId = WTSGetActiveConsoleSessionId();
        if (sessionId == 0xFFFFFFFF) return DeskClient.Launch(binary, args);

        Process? winlogon = Process.GetProcessesByName("winlogon")
            .FirstOrDefault(p => (uint)p.SessionId == sessionId);
        if (winlogon is null) return DeskClient.Launch(binary, args);

        using (winlogon)
        {
            if (!OpenProcessToken(winlogon.Handle, TOKEN_DUPLICATE | TOKEN_ASSIGN_PRIMARY | TOKEN_QUERY, out IntPtr procToken))
            {
                return DeskClient.Launch(binary, args);
            }
            try
            {
                if (!DuplicateTokenEx(procToken, MAXIMUM_ALLOWED, IntPtr.Zero, SecurityIdentification, TokenPrimary, out IntPtr primaryToken))
                {
                    return DeskClient.Launch(binary, args);
                }
                try
                {
                    var cmd = new StringBuilder();
                    cmd.Append('"').Append(binary).Append('"');
                    foreach (string arg in args)
                    {
                        cmd.Append(" \"").Append(arg.Replace("\"", "\\\"")).Append('"');
                    }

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
                        IntPtr.Zero,
                        Path.GetDirectoryName(binary),
                        ref si,
                        out var pi))
                    {
                        throw new Win32Exception(Marshal.GetLastWin32Error());
                    }

                    CloseHandle(pi.hThread);
                    CloseHandle(pi.hProcess);
                    return Process.GetProcessById(pi.dwProcessId);
                }
                finally
                {
                    CloseHandle(primaryToken);
                }
            }
            finally
            {
                CloseHandle(procToken);
            }
        }
    }

    private static void LogService(string message)
    {
        try
        {
            File.AppendAllText(
                Path.Combine(DeskClient.MachineData, "host-service.log"),
                $"{DateTimeOffset.UtcNow:O} {message}{Environment.NewLine}");
        }
        catch
        {
            // Ignore logging I/O errors.
        }
    }
}
