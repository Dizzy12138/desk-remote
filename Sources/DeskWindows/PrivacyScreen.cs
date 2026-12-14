using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.Win32;

namespace DeskWindows;

/// <summary>
/// Applies the controller's session controls on the host, in the signed-in user's session (the SYSTEM service cannot
/// show UI there, so the tray app owns this in both normal and unattended mode):
/// <list type="bullet">
/// <item><c>privacyScreen</c>: a black, click-through, topmost window on every monitor that is excluded from capture
/// (<c>WDA_EXCLUDEFROMCAPTURE</c>), so the person at the PC sees black while Sunshine still captures the real desktop.</item>
/// <item><c>blockInput</c>: low-level keyboard/mouse hooks that drop physical input and pass injected input (Sunshine
/// forwards the remote side with <c>SendInput</c>).</item>
/// <item><c>lockOnEnd</c>: locks the workstation when the session ends.</item>
/// </list>
/// Everything is undone when the session ends, when the host loses contact with the server for too long, on app exit,
/// and on fatal errors (<see cref="ReleaseAll"/>). Local escape hatch: Ctrl+Alt+Del cannot be blocked; locking the PC
/// from there suspends input blocking for the rest of the session, so whoever can unlock the PC regains control.
/// All members must be called on the UI thread.
/// </summary>
internal sealed class SessionGuard : IDisposable
{
    private static readonly List<SessionGuard> Live = [];

    /// <summary>How long controls stay applied while the host cannot confirm the session with the server.</summary>
    private static readonly TimeSpan StaleAfter = TimeSpan.FromSeconds(75);

    private readonly Func<bool> eventStreamConnected;
    private readonly Action<string> notify;
    private readonly PrivacyOverlay overlay = new();
    private readonly InputBlocker blocker = new();
    private readonly System.Windows.Forms.Timer watchdog = new() { Interval = 3000 };

    private string? activeLease;
    private SessionControls applied = new();
    private bool lockOnEnd;
    private string? blockSuspendedForLease;
    private DateTime lastSnapshotUtc = DateTime.UtcNow;
    private long expectLockUntil;
    private bool privacyUnsupportedReported;
    private bool disposed;

    internal SessionGuard(Func<bool> eventStreamConnected, Action<string> notify)
    {
        this.eventStreamConnected = eventStreamConnected;
        this.notify = notify;
        watchdog.Tick += (_, _) => Watch();
        SystemEvents.SessionSwitch += OnSessionSwitch;
        SystemEvents.DisplaySettingsChanged += OnDisplaySettingsChanged;
        lock (Live) Live.Add(this);
    }

    /// <summary>Short human-readable state for the host UI, or null when nothing is applied.</summary>
    internal string? Status
    {
        get
        {
            if (activeLease is null) return null;
            var parts = new List<string>();
            if (overlay.Visible) parts.Add("隐私屏已开启");
            else if (applied.PrivacyScreen && !PrivacyOverlay.Supported) parts.Add("隐私屏不受此 Windows 版本支持");
            if (blocker.Active) parts.Add("本机键鼠已被屏蔽（Ctrl+Alt+Del 锁屏可恢复）");
            else if (applied.BlockInput && blockSuspendedForLease == activeLease) parts.Add("本机键鼠屏蔽已因本地锁屏解除");
            if (lockOnEnd) parts.Add("断开后将锁屏");
            return parts.Count == 0 ? null : string.Join(" · ", parts);
        }
    }

    /// <summary>
    /// Applies the host snapshot's active session (null = no session). A transition from a session to none removes
    /// the overlay and hooks and, when the last known <c>lockOnEnd</c> was set, locks the workstation.
    /// </summary>
    internal void Update(HostSessionInfo? session, SessionControls? pushed = null)
    {
        if (disposed || !ClientPolicy.SessionControlsEnabled) return;
        lastSnapshotUtc = DateTime.UtcNow;
        if (session is null)
        {
            if (activeLease is not null) EndSession("会话已结束");
            return;
        }
        if (activeLease is not null && activeLease != session.Lease) EndSession(null);
        activeLease = session.Lease;
        var controls = pushed ?? session.Controls ?? new SessionControls();
        lockOnEnd = controls.LockOnEnd;
        Apply(controls);
    }

    /// <summary>Handles <c>lock-requested</c> from the controller.</summary>
    internal void LockNow(string? lease)
    {
        if (!ClientPolicy.SessionControlsEnabled || disposed || activeLease is null || lease != activeLease) return;
        LockWorkstation();
    }

    private void Apply(SessionControls controls)
    {
        applied = controls;
        try
        {
            if (controls.PrivacyScreen)
            {
                if (!overlay.Show() && !privacyUnsupportedReported)
                {
                    privacyUnsupportedReported = true;
                    Log("Privacy screen unsupported: SetWindowDisplayAffinity(WDA_EXCLUDEFROMCAPTURE) failed.");
                    notify("此 Windows 版本不支持隐私屏（需 Windows 10 2004 或更高版本），本机屏幕未被隐藏。");
                }
            }
            else
            {
                overlay.Hide();
            }

            bool block = controls.BlockInput && blockSuspendedForLease != activeLease;
            if (block && !blocker.Active)
            {
                blocker.Start();
                notify("远端已屏蔽本机键盘和鼠标。如需恢复，请按 Ctrl+Alt+Del 并锁定电脑。");
            }
            else if (!block && blocker.Active)
            {
                blocker.Stop();
            }
        }
        catch (Exception error)
        {
            // Never leave the person at the PC with blocked input because something half-applied.
            Log($"Applying session controls failed: {error}");
            overlay.Hide();
            blocker.Stop();
        }
        watchdog.Enabled = overlay.Visible || blocker.Active;
    }

    private void EndSession(string? reason)
    {
        bool shouldLock = lockOnEnd;
        ReleaseControls();
        activeLease = null;
        applied = new SessionControls();
        lockOnEnd = false;
        blockSuspendedForLease = null;
        if (shouldLock)
        {
            LockWorkstation();
            if (reason is not null) notify($"{reason}，已按远端设置锁定此电脑。");
        }
    }

    private void ReleaseControls()
    {
        watchdog.Enabled = false;
        try { overlay.Hide(); } catch (Exception error) { Log($"Hiding privacy screen failed: {error.Message}"); }
        blocker.Stop();
    }

    private void Watch()
    {
        if (disposed || activeLease is null) return;
        if (!eventStreamConnected() && DateTime.UtcNow - lastSnapshotUtc > StaleAfter)
        {
            // Lost contact with the server: the lease will expire there anyway. Treat it as the end of the session
            // rather than leaving the PC blacked out or without input indefinitely.
            Log("Session controls released: no server contact.");
            EndSession("与管理服务失去联系");
            return;
        }
        overlay.KeepOnTop();
    }

    private void LockWorkstation()
    {
        expectLockUntil = Environment.TickCount64 + 10_000;
        if (!NativeMethods.LockWorkStation())
            Log($"LockWorkStation failed: {Marshal.GetLastWin32Error()}");
    }

    private void OnSessionSwitch(object? sender, SessionSwitchEventArgs e)
    {
        if (disposed || e.Reason != SessionSwitchReason.SessionLock) return;
        if (Environment.TickCount64 < expectLockUntil || !blocker.Active || activeLease is null) return;
        // Physical Ctrl+Alt+Del -> Lock: the local escape hatch. Whoever unlocks the PC gets the input back.
        blockSuspendedForLease = activeLease;
        blocker.Stop();
        Log("Input blocking suspended by local workstation lock.");
        notify("本机已锁定，键鼠屏蔽已解除。");
    }

    private void OnDisplaySettingsChanged(object? sender, EventArgs e)
    {
        if (!disposed && overlay.Visible) overlay.Rebuild();
    }

    /// <summary>Removes overlays and hooks of every guard; safe to call from fatal-error paths on the UI thread.</summary>
    internal static void ReleaseAll()
    {
        SessionGuard[] guards;
        lock (Live) guards = Live.ToArray();
        foreach (var guard in guards)
        {
            try { guard.ReleaseControls(); } catch { }
        }
    }

    /// <summary>
    /// Releases everything. With <paramref name="honourLockOnEnd"/> (app exit during a session) the workstation is
    /// locked if the controller asked for that, since the session is effectively over for this PC.
    /// </summary>
    internal void Dispose(bool honourLockOnEnd)
    {
        if (disposed) return;
        bool shouldLock = honourLockOnEnd && activeLease is not null && lockOnEnd;
        disposed = true;
        lock (Live) Live.Remove(this);
        SystemEvents.SessionSwitch -= OnSessionSwitch;
        SystemEvents.DisplaySettingsChanged -= OnDisplaySettingsChanged;
        ReleaseControls();
        watchdog.Dispose();
        overlay.Dispose();
        blocker.Dispose();
        if (shouldLock) LockWorkstation();
    }

    public void Dispose() => Dispose(honourLockOnEnd: false);

    internal static void Log(string message)
    {
        try
        {
            Directory.CreateDirectory(DeskClient.Data);
            File.AppendAllText(Path.Combine(DeskClient.Data, "session-controls.log"),
                $"{DateTimeOffset.UtcNow:O} {message}{Environment.NewLine}");
        }
        catch
        {
            // Logging is best effort.
        }
    }
}

/// <summary>One capture-excluded black window per monitor.</summary>
internal sealed class PrivacyOverlay : IDisposable
{
    private readonly List<OverlayForm> forms = [];
    private static bool? supported;

    /// <summary>False once <c>SetWindowDisplayAffinity(WDA_EXCLUDEFROMCAPTURE)</c> has failed on this PC.</summary>
    internal static bool Supported => supported != false;

    internal bool Visible => forms.Count > 0;

    /// <summary>Shows the overlay on all screens; returns false (and shows nothing) when exclusion is unsupported.</summary>
    internal bool Show()
    {
        if (supported == false) return false;
        if (forms.Count > 0) return true;
        // WDA_EXCLUDEFROMCAPTURE exists from Windows 10 2004 (build 19041); older builds treat it as WDA_MONITOR or
        // fail, which would black out the remote picture too.
        if (!OperatingSystem.IsWindowsVersionAtLeast(10, 0, 19041))
        {
            supported = false;
            return false;
        }
        foreach (var screen in Screen.AllScreens)
        {
            var form = new OverlayForm(screen.Bounds);
            // Creating the handle applies the affinity before the window is ever visible, so no frame leaks.
            _ = form.Handle;
            if (!form.Excluded)
            {
                form.Dispose();
                supported = false;
                Hide();
                return false;
            }
            forms.Add(form);
        }
        supported = true;
        foreach (var form in forms) form.Show();
        KeepOnTop();
        return true;
    }

    internal void Hide()
    {
        foreach (var form in forms)
        {
            try
            {
                form.Hide();
                form.Dispose();
            }
            catch (ObjectDisposedException) { }
        }
        forms.Clear();
    }

    internal void Rebuild()
    {
        Hide();
        Show();
    }

    internal void KeepOnTop()
    {
        foreach (var form in forms)
        {
            if (form.IsDisposed) continue;
            NativeMethods.SetWindowPos(form.Handle, NativeMethods.HWND_TOPMOST, 0, 0, 0, 0,
                NativeMethods.SWP_NOMOVE | NativeMethods.SWP_NOSIZE | NativeMethods.SWP_NOACTIVATE | NativeMethods.SWP_SHOWWINDOW);
        }
    }

    public void Dispose() => Hide();

    private sealed class OverlayForm : Form
    {
        internal bool Excluded { get; private set; }

        internal OverlayForm(Rectangle bounds)
        {
            FormBorderStyle = FormBorderStyle.None;
            StartPosition = FormStartPosition.Manual;
            Bounds = bounds;
            ShowInTaskbar = false;
            TopMost = true;
            BackColor = Color.Black;
            ControlBox = false;
            Text = "Desk Remote Privacy";
            var label = new Label
            {
                Dock = DockStyle.Fill,
                TextAlign = ContentAlignment.MiddleCenter,
                ForeColor = Color.FromArgb(200, 205, 215),
                BackColor = Color.Black,
                Font = new Font("Microsoft YaHei UI", 22f, FontStyle.Regular),
                Text = "此电脑正在被远程协助，屏幕已隐藏",
            };
            Controls.Add(label);
        }

        protected override bool ShowWithoutActivation => true;

        protected override CreateParams CreateParams
        {
            get
            {
                var cp = base.CreateParams;
                cp.ExStyle |= NativeMethods.WS_EX_LAYERED | NativeMethods.WS_EX_TRANSPARENT |
                    NativeMethods.WS_EX_TOOLWINDOW | NativeMethods.WS_EX_NOACTIVATE | NativeMethods.WS_EX_TOPMOST;
                return cp;
            }
        }

        protected override void OnHandleCreated(EventArgs e)
        {
            base.OnHandleCreated(e);
            // A layered window draws nothing until its attributes are set; fully opaque keeps the screen black.
            NativeMethods.SetLayeredWindowAttributes(Handle, 0, 255, NativeMethods.LWA_ALPHA);
            Excluded = NativeMethods.SetWindowDisplayAffinity(Handle, NativeMethods.WDA_EXCLUDEFROMCAPTURE);
        }

        protected override void WndProc(ref Message m)
        {
            // Never take focus or answer hit tests: input passes through to whatever is underneath.
            if (m.Msg == NativeMethods.WM_MOUSEACTIVATE)
            {
                m.Result = NativeMethods.MA_NOACTIVATE;
                return;
            }
            if (m.Msg == NativeMethods.WM_NCHITTEST)
            {
                m.Result = NativeMethods.HTTRANSPARENT;
                return;
            }
            base.WndProc(ref m);
        }
    }
}

/// <summary>
/// Low-level keyboard and mouse hooks on a dedicated thread with its own message loop (so a busy UI thread can never
/// make Windows time the hooks out and silently remove them). Physical input is swallowed; input carrying the
/// injected flag (Sunshine's <c>SendInput</c>) passes.
/// </summary>
internal sealed class InputBlocker : IDisposable
{
    /// <summary>One hook thread. A run that is stopped before (or while) it installs its hooks never blocks input.</summary>
    private sealed class Run
    {
        internal volatile bool Cancelled;
        internal volatile bool Hooked;
        internal volatile uint ThreadId;
        internal Thread? Thread;
        // Delegates are fields so the GC cannot collect them while Windows still calls them.
        internal NativeMethods.HookProc? KeyboardProc;
        internal NativeMethods.HookProc? MouseProc;
        internal bool Blocking => Hooked && !Cancelled;
    }

    private readonly object gate = new();
    private Run? current;

    internal bool Active => current is { Blocking: true };

    internal void Start()
    {
        lock (gate)
        {
            if (current is not null) return;
            var run = new Run();
            // Not disposed here: if startup times out the thread may still signal it later.
            var ready = new ManualResetEventSlim();
            Exception? failure = null;
            run.Thread = new Thread(() =>
            {
                IntPtr keyboard = IntPtr.Zero, mouse = IntPtr.Zero;
                try
                {
                    // Create the message queue first: PostThreadMessage(WM_QUIT) fails for a thread without one.
                    NativeMethods.PeekMessage(out _, IntPtr.Zero, 0, 0, NativeMethods.PM_NOREMOVE);
                    run.ThreadId = NativeMethods.GetCurrentThreadId();
                    if (run.Cancelled) return;
                    run.KeyboardProc = (code, wParam, lParam) => KeyboardHook(run, code, wParam, lParam);
                    run.MouseProc = (code, wParam, lParam) => MouseHook(run, code, wParam, lParam);
                    IntPtr module = NativeMethods.GetModuleHandle(null);
                    keyboard = NativeMethods.SetWindowsHookEx(NativeMethods.WH_KEYBOARD_LL, run.KeyboardProc, module, 0);
                    if (keyboard == IntPtr.Zero) throw new Win32Exception(Marshal.GetLastWin32Error());
                    mouse = NativeMethods.SetWindowsHookEx(NativeMethods.WH_MOUSE_LL, run.MouseProc, module, 0);
                    if (mouse == IntPtr.Zero) throw new Win32Exception(Marshal.GetLastWin32Error());
                    // Stop() sets Cancelled before posting WM_QUIT, so a stop racing this line is still honoured:
                    // either it is seen here, or WM_QUIT is already queued for the loop below.
                    run.Hooked = true;
                    if (run.Cancelled) return;
                    ready.Set();
                    while (NativeMethods.GetMessage(out var message, IntPtr.Zero, 0, 0) > 0)
                    {
                        NativeMethods.TranslateMessage(ref message);
                        NativeMethods.DispatchMessage(ref message);
                    }
                }
                catch (Exception error)
                {
                    failure = error;
                }
                finally
                {
                    run.Hooked = false;
                    if (mouse != IntPtr.Zero) NativeMethods.UnhookWindowsHookEx(mouse);
                    if (keyboard != IntPtr.Zero) NativeMethods.UnhookWindowsHookEx(keyboard);
                    ready.Set();
                }
            })
            {
                IsBackground = true,
                Name = "Desk Remote input blocker",
                Priority = ThreadPriority.Highest,
            };
            run.Thread.SetApartmentState(ApartmentState.STA);
            current = run;
            run.Thread.Start();
            ready.Wait(TimeSpan.FromSeconds(5));
            if (failure is not null || !run.Blocking)
            {
                StopLocked();
                SessionGuard.Log($"Input blocking failed to start: {failure?.Message ?? "timeout"}");
            }
        }
    }

    internal void Stop()
    {
        lock (gate) StopLocked();
    }

    private void StopLocked()
    {
        var run = current;
        if (run is null) return;
        current = null;
        run.Cancelled = true;
        if (run.ThreadId != 0) NativeMethods.PostThreadMessage(run.ThreadId, NativeMethods.WM_QUIT, IntPtr.Zero, IntPtr.Zero);
        if (run.Thread is { } thread && !thread.Join(TimeSpan.FromSeconds(3)))
            SessionGuard.Log("Input blocker thread did not stop in time; its hooks pass all input through.");
    }

    private static IntPtr KeyboardHook(Run run, int code, IntPtr wParam, IntPtr lParam)
    {
        if (code >= 0 && run.Blocking)
        {
            // KBDLLHOOKSTRUCT: vkCode, scanCode, flags, time, dwExtraInfo.
            int flags = Marshal.ReadInt32(lParam, 8);
            if ((flags & NativeMethods.LLKHF_INJECTED) == 0) return 1;
        }
        return NativeMethods.CallNextHookEx(IntPtr.Zero, code, wParam, lParam);
    }

    private static IntPtr MouseHook(Run run, int code, IntPtr wParam, IntPtr lParam)
    {
        if (code >= 0 && run.Blocking)
        {
            // MSLLHOOKSTRUCT: POINT pt, mouseData, flags, time, dwExtraInfo.
            int flags = Marshal.ReadInt32(lParam, 12);
            if ((flags & NativeMethods.LLMHF_INJECTED) == 0) return 1;
        }
        return NativeMethods.CallNextHookEx(IntPtr.Zero, code, wParam, lParam);
    }

    public void Dispose() => Stop();
}

internal static class NativeMethods
{
    internal const int WH_KEYBOARD_LL = 13;
    internal const int WH_MOUSE_LL = 14;
    internal const int LLKHF_INJECTED = 0x10;
    internal const int LLMHF_INJECTED = 0x01;
    internal const int WS_EX_TOPMOST = 0x00000008;
    internal const int WS_EX_TRANSPARENT = 0x00000020;
    internal const int WS_EX_TOOLWINDOW = 0x00000080;
    internal const int WS_EX_LAYERED = 0x00080000;
    internal const int WS_EX_NOACTIVATE = 0x08000000;
    internal const uint LWA_ALPHA = 0x2;
    internal const uint WDA_EXCLUDEFROMCAPTURE = 0x11;
    internal const int WM_QUIT = 0x0012;
    internal const int WM_MOUSEACTIVATE = 0x0021;
    internal const int WM_NCHITTEST = 0x0084;
    internal static readonly IntPtr MA_NOACTIVATE = 3;
    internal static readonly IntPtr HTTRANSPARENT = -1;
    internal static readonly IntPtr HWND_TOPMOST = -1;
    internal const uint SWP_NOSIZE = 0x0001;
    internal const uint SWP_NOMOVE = 0x0002;
    internal const uint SWP_NOACTIVATE = 0x0010;
    internal const uint SWP_SHOWWINDOW = 0x0040;
    internal const uint PM_NOREMOVE = 0x0000;

    internal delegate IntPtr HookProc(int code, IntPtr wParam, IntPtr lParam);

    [StructLayout(LayoutKind.Sequential)]
    internal struct MSG
    {
        public IntPtr hwnd;
        public uint message;
        public IntPtr wParam;
        public IntPtr lParam;
        public uint time;
        public int ptX;
        public int ptY;
        public uint lPrivate;
    }

    [DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    internal static extern IntPtr SetWindowsHookEx(int idHook, HookProc lpfn, IntPtr hMod, uint dwThreadId);

    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    internal static extern bool UnhookWindowsHookEx(IntPtr hhk);

    [DllImport("user32.dll")]
    internal static extern IntPtr CallNextHookEx(IntPtr hhk, int nCode, IntPtr wParam, IntPtr lParam);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    internal static extern IntPtr GetModuleHandle(string? lpModuleName);

    [DllImport("kernel32.dll")]
    internal static extern uint GetCurrentThreadId();

    [DllImport("user32.dll")]
    internal static extern int GetMessage(out MSG lpMsg, IntPtr hWnd, uint wMsgFilterMin, uint wMsgFilterMax);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    internal static extern bool PeekMessage(out MSG lpMsg, IntPtr hWnd, uint wMsgFilterMin, uint wMsgFilterMax, uint wRemoveMsg);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    internal static extern bool TranslateMessage(ref MSG lpMsg);

    [DllImport("user32.dll")]
    internal static extern IntPtr DispatchMessage(ref MSG lpMsg);

    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    internal static extern bool PostThreadMessage(uint idThread, int msg, IntPtr wParam, IntPtr lParam);

    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    internal static extern bool LockWorkStation();

    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    internal static extern bool SetWindowDisplayAffinity(IntPtr hWnd, uint dwAffinity);

    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    internal static extern bool SetLayeredWindowAttributes(IntPtr hwnd, uint crKey, byte bAlpha, uint dwFlags);

    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    internal static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int x, int y, int cx, int cy, uint uFlags);
}
