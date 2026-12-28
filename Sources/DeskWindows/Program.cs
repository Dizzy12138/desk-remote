using System.Diagnostics;
using System.IO.Pipes;
using System.Text;
using System.Text.Json;
using Microsoft.Win32;

namespace DeskWindows;

internal static class Program
{
    // Scoped to the user SID and logon session: a user-name-only name is global, so another signed-in user could
    // create the pipe first and receive this user's forwarded enrollment links.
    internal static string PipeName =>
        $"DeskRemote.IPC.{System.Security.Principal.WindowsIdentity.GetCurrent().User?.Value}.{Process.GetCurrentProcess().SessionId}";

    [STAThread]
    private static void Main(string[] args)
    {
        if (WindowsMaintenance.HandleStartup(args)) return;
        bool autostart = args is [var action] && action.Equals("--desktop-autostart", StringComparison.OrdinalIgnoreCase);
        if (autostart && LoginStartup.Read() != true) return;
        if (args.Contains("--host-service", StringComparer.OrdinalIgnoreCase))
        {
            HostService.Run();
            return;
        }
        if (args.Length == 2 && string.Equals(args[0], "--display-inventory", StringComparison.OrdinalIgnoreCase))
        {
            // Helper the SYSTEM service runs inside the console session to learn its monitors.
            Environment.ExitCode = HostService.WriteDisplayInventory(args[1]);
            return;
        }
        ApplicationConfiguration.Initialize();
        // An unhandled UI exception must never leave the person at the PC behind a privacy screen or with blocked
        // input while an error dialog waits for a click they cannot make.
        Application.SetUnhandledExceptionMode(UnhandledExceptionMode.CatchException);
        Application.ThreadException += (_, e) =>
        {
            SessionGuard.ReleaseAll();
            MessageBox.Show(e.Exception.Message, "Desk Remote", MessageBoxButtons.OK, MessageBoxIcon.Error);
        };
        string? launchUri = args.FirstOrDefault(arg => arg.StartsWith("deskremote://", StringComparison.OrdinalIgnoreCase));
        using var mutex = new Mutex(true, "Local\\DeskRemote.User." + Environment.UserName, out bool first);
        if (!first)
        {
            if (!autostart) ForwardToRunningInstance(launchUri ?? "ACTIVATE");
            return;
        }
        try { Application.Run(new DeskWindow(launchUri)); }
        catch (Exception exception)
        {
            SessionGuard.ReleaseAll();
            MessageBox.Show(exception.Message, "Desk Remote", MessageBoxButtons.OK, MessageBoxIcon.Error);
        }
    }

    private static void ForwardToRunningInstance(string payload)
    {
        try
        {
            using var pipe = new NamedPipeClientStream(".", PipeName, PipeDirection.Out, PipeOptions.CurrentUserOnly);
            pipe.Connect(1500);
            byte[] bytes = Encoding.UTF8.GetBytes(payload);
            pipe.Write(bytes, 0, bytes.Length);
        }
        catch
        {
            // Ignore if existing instance is shutting down.
        }
    }
}

internal static class LoginStartup
{
    private const string Run = @"SOFTWARE\Microsoft\Windows\CurrentVersion\Run";
    private const string Name = "DeskRemote";
    private static bool? Read(RegistryKey? key) => ClientPolicy.LoginStartupSetting(
        key?.GetValue(Name, null, RegistryValueOptions.DoNotExpandEnvironmentNames), WindowsMaintenance.AutostartCommand);

    internal static bool? Read()
    {
        if (!WindowsMaintenance.RunningInstalled) return null;
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(Run);
            return Read(key);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or System.Security.SecurityException)
        { return null; }
    }

    internal static void Write(bool enabled)
    {
        if (!WindowsMaintenance.RunningInstalled) throw new InvalidOperationException("请从开始菜单启动已安装的 Desk Remote。");
        using var key = Registry.CurrentUser.CreateSubKey(Run);
        if (Read(key) is null) throw new InvalidOperationException("发现其他启动命令，已保留原设置。");
        if (enabled) key.SetValue(Name, WindowsMaintenance.AutostartCommand, RegistryValueKind.String);
        else key.DeleteValue(Name, throwOnMissingValue: false);
    }
}

internal sealed class DeskWindow : Form
{
    private static readonly Color Accent = Color.FromArgb(35, 87, 222);
    private static readonly Color Danger = Color.FromArgb(196, 43, 28);
    private static readonly Color ActiveBg = Color.FromArgb(228, 244, 236);
    private static readonly Color PendingBg = Color.FromArgb(232, 239, 254);
    private static readonly Color UpdateBg = Color.FromArgb(255, 240, 216);
    private static readonly Color Canvas = Color.FromArgb(243, 245, 250);
    private static readonly Color Line = Color.FromArgb(219, 227, 242);
    private static readonly Color Ink = Color.FromArgb(21, 33, 61);
    private static readonly Color Muted = Color.FromArgb(81, 96, 121);

    private readonly DeskClient client = new();
    private readonly Streaming streaming;
    private readonly System.Windows.Forms.Timer timer = new() { Interval = 2000 };
    private readonly string? initialLaunchUri;
    private readonly CancellationTokenSource ipcCts = new();

    private readonly Panel updateBar = new() { Dock = DockStyle.Top, AutoSize = true, BackColor = UpdateBg, Padding = new Padding(12, 8, 12, 8), Visible = false };
    private readonly Label updateLabel = new() { AutoSize = true, Anchor = AnchorStyles.Left };
    private readonly Button updateButton;

    private readonly Panel consentBar = new() { Dock = DockStyle.Top, AutoSize = true, BackColor = PendingBg, Padding = new Padding(12, 8, 12, 8), Visible = false };
    private readonly Label consentLabel = new() { AutoSize = true, Anchor = AnchorStyles.Left };
    private readonly Button approveSessionButton;
    private readonly Button rejectSessionButton;

    private readonly Panel activeHostBar = new() { Dock = DockStyle.Top, AutoSize = true, BackColor = ActiveBg, Padding = new Padding(12, 8, 12, 8), Visible = false };
    private readonly Label activeHostLabel = new() { AutoSize = true, Anchor = AnchorStyles.Left };
    private readonly Button disconnectHostButton;
    private readonly Button sendToControllerButton;

    private readonly Panel sessionToolsBar = new() { Dock = DockStyle.Top, AutoSize = true, BackColor = PendingBg, Padding = new Padding(12, 8, 12, 8), Visible = false };
    private readonly ComboBox sessionDisplaySelect = new() { DropDownStyle = ComboBoxStyle.DropDownList, Width = 190, Visible = false };
    private readonly Button sendFileButton;
    private readonly CheckBox privacyCheck = new() { Text = "隐私屏（被控端黑屏）", AutoSize = true, Anchor = AnchorStyles.Left };
    private readonly CheckBox blockInputCheck = new() { Text = "屏蔽对方键鼠", AutoSize = true, Anchor = AnchorStyles.Left };
    private readonly CheckBox lockOnEndCheck = new() { Text = "断开后锁屏", AutoSize = true, Anchor = AnchorStyles.Left };
    private readonly Button lockNowButton;
    private readonly ProgressBar transferBar = new() { Width = 180, Height = 18, Maximum = 1000, Visible = false, Anchor = AnchorStyles.Left };
    private readonly Button transferActionButton;
    private readonly Label transferLabel = new() { AutoSize = true, Anchor = AnchorStyles.Left, Text = "可将文件拖到此窗口发送给远端" };
    private readonly Label streamInfoLabel = new() { AutoSize = true, Anchor = AnchorStyles.Left };

    private readonly Label ownCode = new() { AutoSize = true, Text = "尚未绑定", Anchor = AnchorStyles.Left, AccessibleName = "本机设备码" };
    private readonly Label deviceHint = new() { Dock = DockStyle.Fill, TextAlign = ContentAlignment.MiddleCenter, ForeColor = Muted, UseMnemonic = false };
    private readonly Label connectHint = new() { AutoSize = true, MaximumSize = new Size(280, 0), ForeColor = Muted };
    private readonly Label passwordHint = new() { AutoSize = true, Anchor = AnchorStyles.Left, ForeColor = Muted };
    private readonly Label localHealth = new() { AutoSize = true, Text = "等待完成设置", Anchor = AnchorStyles.Left };
    private readonly Label status = new() { AutoSize = true, Text = "准备就绪。", Margin = new Padding(3, 8, 3, 8) };
    private readonly TextBox code = new() { PlaceholderText = "9 位设备码", Width = 135, AccessibleName = "远程设备码" };
    private readonly TextBox password = new() { PlaceholderText = "对方的连接密码 / 临时密码", UseSystemPasswordChar = true, Width = 160, AccessibleName = "远程连接密码" };
    private readonly TextBox search = new() { PlaceholderText = "按名称或设备码搜索", Width = 215, AccessibleName = "搜索我的设备" };
    private readonly ComboBox quality = new() { DropDownStyle = ComboBoxStyle.DropDownList, Width = 115 };
    private readonly ListBox devices = new() { Dock = DockStyle.Fill, IntegralHeight = false, AccessibleName = "已分配远程设备" };
    private readonly CheckBox receive = new() { Text = "允许连接此电脑", AutoSize = true, Checked = true, Anchor = AnchorStyles.Left };

    private readonly Button enrollLinkButton;
    private readonly Button enroll;
    private readonly Button controllerAccountButton;
    private readonly Button connect;
    private readonly Button connectAssigned;
    private readonly Button disconnect;
    private readonly Button generate;
    private readonly Button assistance;
    private readonly Button enableUnattendedButton;
    private readonly Button setup;
    private readonly Button copyDiagnostics;
    private readonly Button networkCheck;
    private readonly CheckBox launchOnLogin;
    private bool loginStartupSettled;
    private bool diagnosingDirectFailure;
    private readonly Button copyCode;
    private readonly Button copyPassword;
    private readonly Button bindThisComputer;
    private readonly Button retryRefresh;
    private readonly ToolStripMenuItem trayDisconnectItem;
    private readonly NotifyIcon tray = new() { Text = "Desk Remote" };
    private readonly ToolStripMenuItem trayDisconnectHostItem;

    private Device[] current = [];
    private UpdateInfo? latestUpdate;
    private int updateGeneration;
    private HostSessionInfo? pendingHostSession;
    private HostSessionInfo? activeHostSession;
    private StreamLease? activeOutgoingSession;
    private bool updatingDisplayCombo;
    private string? lastAlertedLease;
    private bool polling;
    private bool enrollmentRetry;
    private bool repairNeeded;
    private bool hostRejected;
    private bool controllerRejected;
    private bool devicesUnavailable;
    private bool trayHintShown;
    private bool updateHandover;
    private bool manualDisconnect;
    private static string PauseMarker => Path.Combine(DeskClient.Data, "receive-paused");
    private bool busy;
    private bool urgentBusy;
    private bool waitingForRemoteConsent;
    private bool closing;
    private bool closeAfterRelease;
    private bool releasingHost;
    private bool exitRequested;
    private volatile bool hostSseConnected;

    /// <summary>What the unattended SYSTEM service does for this PC, refreshed by <see cref="RefreshServiceRole"/>.</summary>
    private enum ServiceRole { None, Verifying, Unregistered, HostsThisDevice, OtherDevice }
    private ServiceRole serviceRole = ServiceRole.Verifying;
    private bool TrayHosts => serviceRole is ServiceRole.None or ServiceRole.Unregistered && !handingOverToService;
    private bool handingOverToService;
    private DateTimeOffset nextHostTick;
    private long observedHostGeneration;
    private int recoveryChecks;
    private long reconnectAfter;
    private long hostSnapshotVersion;
    private string? localAddress;
    private StreamPlayer? player;
#if DESK_RTC2
    private RtcViewer? viewer;
    private bool Showing => viewer is not null;
#else
    private bool Showing => player is not null;
#endif
    private CancellationTokenSource? stopStream;

    // Host side: applies privacy screen / input blocking / lock-on-end pushed by the controller.
    private readonly SessionGuard sessionGuard;
    // Host side: direct (mesh) file port 47900, open only while this app (not the service) hosts and reports it.
    private readonly PeerFileServer peerFiles;
    private readonly HashSet<string> handledOffers = new(StringComparer.Ordinal);
    private readonly SemaphoreSlim peerDownloads = new(2, 2);

    // Controller side: session controls, file transfer queue and mid-session stream adaptation.
    private bool updatingControlChecks;
    private bool controlsRequestInFlight;
    private readonly Queue<string> uploadQueue = new();
    private PendingUpload? pendingUpload;
    private CancellationTokenSource? transferCts;
    private bool transferring;
    private string sessionQuality = "auto";
    private CancellationTokenSource? adaptCts;

    internal DeskWindow(string? launchUri = null)
    {
        initialLaunchUri = launchUri;
        streaming = new(client)
        {
            TimingReport = RecordTiming,
            RtcFiles = () => Directory.CreateDirectory(ReceivedFilesDirectory).FullName
        };
        peerFiles = new PeerFileServer(
            receiveDirectory: () => Directory.CreateDirectory(ReceivedFilesDirectory).FullName,
            targetPath: DeskClient.AvailableFilePath,
            log: SessionGuard.Log,
            onReceived: OnPeerFileReceived, directPath: Streaming.IsDirect);
        sessionGuard = new SessionGuard(() => hostSseConnected, message =>
        {
            if (closing) return;
            status.Text = message;
            tray.ShowBalloonTip(5000, "Desk Remote", message, ToolTipIcon.Info);
        });
        Text = $"Desk Remote v{Installation.Revision}";
        SuspendLayout();
        AutoScaleDimensions = new SizeF(96, 96);
        AutoScaleMode = AutoScaleMode.Dpi;
        StartPosition = FormStartPosition.CenterScreen;
        ClientSize = new Size(970, 665);
        Font = new Font("Segoe UI", 10);
        BackColor = Canvas;
        ForeColor = Ink;
        using var iconData = typeof(DeskWindow).Assembly.GetManifestResourceStream("Desk.Brand.Icon.ico")!;
        using var resourceIcon = new Icon(iconData);
        var brandIcon = (Icon)resourceIcon.Clone();
        Icon = brandIcon;
        tray.Icon = brandIcon;
        // "Auto" lets the server pick the best tier the host display, its encoders and the measured path allow.
        quality.Items.AddRange(["自动（最高 4K 60）", "4K 60 FPS", "1440p 60 FPS", "1080p 60 FPS"]);
        quality.SelectedIndex = 0;

        enrollLinkButton = MakeButton("粘贴登记链接", PromptEnrollmentLink);
        enroll = MakeButton("导入登记文件", ImportEnrollment);
        controllerAccountButton = MakeButton("登录 / 注册账号", () => ManageControllerAccount());
        setup = MakeButton("完成 Desk Remote 设置", Initialize);
        copyDiagnostics = MakeButton("复制组网诊断", CopyDiagnostics);
        networkCheck = MakeButton("网络检测", RunNetworkCheck);
        generate = MakeButton("查看 / 修改", ShowPassword);
        assistance = MakeButton("临时协助", ShowAssistance);
        enableUnattendedButton = MakeButton("启用无人值守服务", EnableUnattendedServiceMode);
        copyCode = MakeButton("复制设备码", () =>
        {
            if (ClientPolicy.DeviceCode(ownCode.Text) is { } value)
                SetClipboardText(value, "本机设备码已复制。只向可信的人提供连接密码。");
            return Task.CompletedTask;
        });
        copyPassword = MakeButton("复制密码", () =>
        {
            if (client.Local?.LocalConnectionPassword is { Length: >= 6 } value && !hostRejected)
                SetClipboardText(value, "本机连接密码已复制，请只分享给可信的人。临时协助请使用一次性密码。");
            return Task.CompletedTask;
        });
        bindThisComputer = MakeButton("登录并绑定本机", () => ManageControllerAccount(bindThisDevice: true));
        retryRefresh = MakeButton("重新检查", RetryRefresh);
        connect = MakeButton("连接", () => Connect(null));
        connectAssigned = MakeButton("连接所选设备", () =>
            devices.SelectedItem is Entry selected ? Connect(selected.Device.Id) : Task.CompletedTask);
        disconnect = MakeButton("断开", CancelOutgoing, urgent: true);

        sendFileButton = MakeButton("发送文件…", SendFileToRemoteSession);
        lockNowButton = MakeButton("立即锁屏", LockRemoteNow);
        transferActionButton = new Button
        {
            Text = "继续传输", AutoSize = true, MinimumSize = new Size(0, 30), FlatStyle = FlatStyle.Flat,
            BackColor = Color.White, ForeColor = Accent, UseVisualStyleBackColor = false, Visible = false,
        };
        transferActionButton.FlatAppearance.BorderColor = Line;
        transferActionButton.Click += (_, _) =>
        {
            if (transferring) transferCts?.Cancel();
            else if (pendingUpload is not null) _ = ProcessUploadQueue();
        };
        privacyCheck.CheckedChanged += async (_, _) =>
        {
            if (!updatingControlChecks) await ChangeSessionControls(privacy: privacyCheck.Checked);
        };
        blockInputCheck.CheckedChanged += async (_, _) =>
        {
            if (!updatingControlChecks) await ChangeSessionControls(block: blockInputCheck.Checked);
        };
        lockOnEndCheck.CheckedChanged += async (_, _) =>
        {
            if (!updatingControlChecks) await ChangeSessionControls(lockEnd: lockOnEndCheck.Checked);
        };
        sessionDisplaySelect.SelectedIndexChanged += async (_, _) =>
        {
            if (updatingDisplayCombo || activeOutgoingSession is null || sessionDisplaySelect.SelectedItem is not DisplayInfo selected) return;
            await Execute(async () =>
            {
                await client.SwitchDisplay(activeOutgoingSession.Lease, selected.Index);
                activeOutgoingSession = activeOutgoingSession with { DisplayIndex = selected.Index };
                status.Text = $"已切换远端至 {selected}。";
            });
        };
        var toolsLayout = new TableLayoutPanel
        {
            Dock = DockStyle.Fill, AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, ColumnCount = 1, RowCount = 3,
            Margin = Padding.Empty, Padding = Padding.Empty,
        };
        toolsLayout.Controls.Add(Row(
            new Label { Text = "远控工具：", AutoSize = true, Anchor = AnchorStyles.Left, Font = new Font("Segoe UI", 9.5f, FontStyle.Bold) },
            sessionDisplaySelect, sendFileButton,
            new Label { Text = "仅直连传输 · 剪贴板同步已关闭", AutoSize = true, ForeColor = Muted, Anchor = AnchorStyles.Left }));
        if (ClientPolicy.SessionControlsEnabled) toolsLayout.Controls.Add(Row(
            new Label { Text = "被控端：", AutoSize = true, Anchor = AnchorStyles.Left, Font = new Font("Segoe UI", 9.5f, FontStyle.Bold) },
            privacyCheck, blockInputCheck, lockOnEndCheck, lockNowButton));
        streamInfoLabel.ForeColor = transferLabel.ForeColor = Muted;
        toolsLayout.Controls.Add(Row(streamInfoLabel, transferBar, transferLabel, transferActionButton));
        sessionToolsBar.Controls.Add(toolsLayout);

        updateButton = MakeButton("立即更新", ApplyUpdate);
        StylePrimary(updateButton);
        updateBar.Controls.Add(Row(updateLabel, updateButton));

        approveSessionButton = MakeButton("允许连接", () => DecideIncomingSession(true), urgent: true);
        StylePrimary(approveSessionButton);
        rejectSessionButton = MakeButton("拒绝", () => DecideIncomingSession(false), urgent: true);
        consentBar.Controls.Add(Row(consentLabel, approveSessionButton, rejectSessionButton));

        disconnectHostButton = MakeButton("立即断开连接", DisconnectIncomingSession, urgent: true);
        disconnectHostButton.BackColor = Danger;
        disconnectHostButton.ForeColor = Color.White;
        disconnectHostButton.FlatAppearance.BorderColor = Danger;
        sendToControllerButton = MakeButton("发送文件给对方…", SendFileToController);
        activeHostBar.Controls.Add(Row(activeHostLabel, sendToControllerButton, disconnectHostButton));

        var content = new TableLayoutPanel
        {
            Dock = DockStyle.Fill, Padding = new Padding(18), ColumnCount = 1, RowCount = 5, AutoScroll = true,
        };
        content.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        content.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        content.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        content.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        content.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
        content.RowStyles.Add(new RowStyle(SizeType.AutoSize));

        using var markData = typeof(DeskWindow).Assembly.GetManifestResourceStream("Desk.Brand.Mark.png")!;
        using var markResource = Image.FromStream(markData);
        var mark = new Bitmap(markResource);
        var brand = Row(new PictureBox
        {
            Image = mark, SizeMode = PictureBoxSizeMode.Zoom, Size = new Size(34, 34), Margin = new Padding(0, 0, 8, 0),
        }, Heading("Desk Remote", 16));
        brand.Margin = new Padding(0, 0, 0, 10);
        content.Controls.Add(brand);
        var loginSetting = LoginStartup.Read();
        launchOnLogin = new CheckBox
        {
            Text = "用户登录后启动", AutoSize = true, Anchor = AnchorStyles.Left,
            Checked = loginSetting == true, Enabled = loginSetting.HasValue, Visible = WindowsMaintenance.RunningInstalled
        };
        if (!loginSetting.HasValue) launchOnLogin.Text += "（受限）";
        launchOnLogin.Click += (_, _) =>
        {
            try
            {
                LoginStartup.Write(launchOnLogin.Checked);
                MarkLoginStartupDecided();
                status.Text = launchOnLogin.Checked
                    ? "当前用户登录 Windows 后会打开 Desk Remote。接收连接仍遵循原设置。"
                    : "已关闭当前用户登录后启动。已启用的无人值守服务不受影响。";
            }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException or System.Security.SecurityException or InvalidOperationException)
            {
                launchOnLogin.Checked = LoginStartup.Read() == true;
                status.Text = "无法更改当前用户的启动设置，请检查系统策略或启动项。";
            }
        };
        content.Controls.Add(Row(controllerAccountButton, setup, retryRefresh, copyDiagnostics, networkCheck, enrollLinkButton, enroll, launchOnLogin));

        var banners = new TableLayoutPanel
        {
            Dock = DockStyle.Fill, AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink,
            ColumnCount = 1, RowCount = 4, Margin = Padding.Empty
        };
        banners.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        foreach (var bar in new[] { updateBar, consentBar, activeHostBar, sessionToolsBar })
        {
            bar.AutoSizeMode = AutoSizeMode.GrowAndShrink;
            banners.RowStyles.Add(new RowStyle(SizeType.AutoSize));
            banners.Controls.Add(bar);
        }
        content.Controls.Add(banners);

        var workspace = new TableLayoutPanel { Dock = DockStyle.Fill, ColumnCount = 2, RowCount = 1, Margin = Padding.Empty };
        workspace.MinimumSize = new Size(625, 230);
        workspace.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        workspace.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, 356));
        content.Controls.Add(workspace);

        var devicePanel = new TableLayoutPanel
        {
            Dock = DockStyle.Fill, ColumnCount = 1, RowCount = 3, BackColor = Color.White, AutoScroll = true,
            Padding = new Padding(14), Margin = new Padding(0, 0, 12, 0), BorderStyle = BorderStyle.FixedSingle,
        };
        devicePanel.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        devicePanel.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
        devicePanel.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        devicePanel.Controls.Add(Row(Heading("我可控制的设备"), search));
        devices.BorderStyle = BorderStyle.None;
        devices.HorizontalScrollbar = true;
        var results = new Panel { Dock = DockStyle.Fill, Margin = Padding.Empty };
        results.Controls.AddRange([deviceHint, devices]);
        devicePanel.Controls.Add(results);
        devicePanel.Controls.Add(Row(connectAssigned, disconnect));
        workspace.Controls.Add(devicePanel, 0, 0);

        // A scrolling TableLayoutPanel can clip its AutoSize rows without
        // exposing their overflow. Keep the viewport and content independent.
        var sidebarViewport = new Panel { Dock = DockStyle.Fill, Margin = Padding.Empty, AutoScroll = true };
        var sidebar = new TableLayoutPanel
        {
            Dock = DockStyle.Top, AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink,
            ColumnCount = 1, RowCount = 2, Margin = Padding.Empty
        };
        sidebar.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        sidebar.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        sidebar.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        sidebarViewport.Controls.Add(sidebar);
        workspace.Controls.Add(sidebarViewport, 1, 0);
        code.Width = password.Width = 280;
        quality.Width = 155;
        quality.AccessibleName = "串流画质";
        code.Font = new Font("Consolas", 12);
        ownCode.Font = new Font("Consolas", 20, FontStyle.Bold);
        localHealth.ForeColor = Muted;
        localHealth.MaximumSize = new Size(280, 0);
        StylePrimary(connect);
        sidebar.Controls.Add(Card("连接远程电脑", Row(code), Row(password), Row(quality, connect), connectHint), 0, 0);
        sidebar.Controls.Add(Card("本机设备码", Row(ownCode, copyCode), Row(passwordHint, generate, copyPassword),
            Row(localHealth), Row(bindThisComputer, receive, assistance), Row(enableUnattendedButton)), 0, 1);

        status.ForeColor = Muted;
        status.UseMnemonic = false;
        status.MaximumSize = new Size(900, 0);
        controllerAccountButton.AutoEllipsis = true;
        controllerAccountButton.UseMnemonic = false;
        void LayoutLabels()
        {
            status.MaximumSize = new Size(Math.Max(LogicalToDeviceUnits(280), ClientSize.Width - LogicalToDeviceUnits(64)), 0);
            controllerAccountButton.MaximumSize = new Size(LogicalToDeviceUnits(260), 0);
            foreach (var label in new[] { consentLabel, activeHostLabel, updateLabel, streamInfoLabel, transferLabel })
            {
                label.UseMnemonic = false;
                label.MaximumSize = new Size(Math.Max(LogicalToDeviceUnits(220), ClientSize.Width - LogicalToDeviceUnits(405)), 0);
            }
        }
        content.Controls.Add(status);
        Controls.Add(content);

        var trayMenu = new ContextMenuStrip();
        trayMenu.Items.Add("打开 Desk Remote", null, (_, _) => ShowDeskWindow());
        trayDisconnectItem = new ToolStripMenuItem("断开远程连接", null, async (_, _) => await CancelOutgoing()) { Visible = false };
        trayMenu.Items.Add(trayDisconnectItem);
        trayDisconnectHostItem = new ToolStripMenuItem("立即断开被控连接", null, async (_, _) => await ExecuteUrgent(DisconnectIncomingSession))
        {
            Visible = false
        };
        trayMenu.Items.Add(trayDisconnectHostItem);
        trayMenu.Items.Add(new ToolStripSeparator());
        trayMenu.Items.Add("退出", null, (_, _) =>
        {
            exitRequested = true;
            Close();
        });
        tray.ContextMenuStrip = trayMenu;
        tray.DoubleClick += (_, _) => ShowDeskWindow();
        devices.SelectedIndexChanged += (_, _) => RefreshControls();
        devices.MouseDoubleClick += (_, e) =>
        {
            if (e.Button == MouseButtons.Left && devices.IndexFromPoint(e.Location) >= 0) connectAssigned.PerformClick();
        };
        devices.KeyDown += (_, e) =>
        {
            if (e.KeyCode == Keys.Enter) { e.SuppressKeyPress = true; connectAssigned.PerformClick(); }
        };
        search.TextChanged += (_, _) => UpdateDeviceFilter();
        code.TextChanged += (_, _) =>
        {
            RefreshControls();
        };
        code.KeyDown += (_, args) =>
        {
            if (args.KeyCode != Keys.Enter) return;
            args.SuppressKeyPress = true;
            if (ClientPolicy.DeviceCode(code.Text) is not null && password.Enabled) password.Focus();
            else connect.PerformClick();
        };
        password.TextChanged += (_, _) => RefreshControls();
        password.KeyDown += (_, args) =>
        {
            if (args.KeyCode != Keys.Enter) return;
            args.SuppressKeyPress = true;
            connect.PerformClick();
        };
        receive.Checked = !File.Exists(PauseMarker);
        receive.CheckedChanged += async (_, _) => await ChangeReceiving();
        timer.Tick += async (_, _) => await Poll();
        Shown += async (_, _) =>
        {
            Installation.EnsureProtocolRegistered();
            tray.Visible = true;
            _ = ListenForForwardedLinks(ipcCts.Token);
            _ = RunHostEventLoop(ipcCts.Token);
            _ = HostAuthorization.Reconcile(async budget =>
            {
                if (closing || !Installation.Ready || !client.Registered) return;
                await RefreshLocalDeviceState(budget);
                if (receive.Checked && TrayHosts &&
                    activeHostSession is not null && localAddress is not null)
                    await streaming.PollPairing(SessionGuard.Log, budget);
            }, RevokeLocalHost, SessionGuard.Log, ipcCts.Token, signals: client.HostAccess);
            await Execute(Initialize);
            if (!closing && Installation.Ready && !string.IsNullOrWhiteSpace(initialLaunchUri))
            {
                await Execute(() => EnrollFromLink(initialLaunchUri, external: true));
            }
            if (!closing)
            {
                timer.Start();
                await Poll();
            }
        };
        FormClosing += (_, args) =>
        {
            if (closing)
            {
                args.Cancel = stopStream is not null || releasingHost;
                return;
            }
            if (args.CloseReason == CloseReason.UserClosing && !exitRequested &&
                Installation.Ready && (client.Registered && receive.Checked || stopStream is not null))
            {
                args.Cancel = true;
                Hide();
                if (!trayHintShown)
                {
                    trayHintShown = true;
                    tray.ShowBalloonTip(5000, "Desk Remote 仍在运行",
                        "关闭窗口只会隐藏到系统托盘。右键托盘图标可断开连接或退出。", ToolTipIcon.Info);
                }
                return;
            }
            if (!updateHandover && args.CloseReason == CloseReason.UserClosing &&
                (stopStream is not null || activeHostSession is not null || pendingHostSession is not null ||
                    serviceRole == ServiceRole.HostsThisDevice))
            {
                string message = serviceRole == ServiceRole.HostsThisDevice
                    ? "退出将断开你发起的连接。无人值守服务仍会运行，其他人仍可按已有授权连接这台电脑。继续退出吗？"
                    : "退出将取消连接请求、断开本机远程会话并停止文件传输。继续退出吗？";
                if (MessageBox.Show(this, message, "退出 Desk Remote", MessageBoxButtons.YesNo,
                    MessageBoxIcon.Warning, MessageBoxDefaultButton.Button2) != DialogResult.Yes)
                {
                    args.Cancel = true;
                    exitRequested = false;
                    return;
                }
            }
            closing = true;
            // WM_QUERYENDSESSION (sign-out, or the installer asking the client to exit before replacing files) only
            // asks; nothing closes the form afterwards unless the session really ends. Finish closing here.
            if (args.CloseReason == CloseReason.WindowsShutDown)
                BeginInvoke(() => { if (!IsDisposed) Close(); });
            ipcCts.Cancel();
            timer.Stop();
            streaming.StopHost();
            peerFiles.Stop();
            string? incoming = TrayHosts ? activeHostSession?.Lease ?? pendingHostSession?.Lease : null;
            if (stopStream is not null || incoming is not null)
            {
                args.Cancel = true;
                closeAfterRelease = true;
                status.Text = "正在断开远程连接并退出…";
                if (incoming is not null)
                {
                    releasingHost = true;
                    _ = ReleaseHostBeforeExit(incoming);
                }
                stopStream?.Cancel();
            }
        };
        FormClosed += (_, _) =>
        {
            // Exiting during an incoming session ends it for this PC: honour lock-on-end, always drop overlay/hooks.
            sessionGuard.Dispose(honourLockOnEnd: true);
            peerFiles.Dispose();
            ipcCts.Dispose();
            tray.Visible = false;
            trayMenu.Dispose();
            tray.Dispose();
            mark.Dispose();
            brandIcon.Dispose();
            timer.Dispose();
        };
        EnableFileDrop(this);
        RefreshControls();
        ResumeLayout(true);
        Load += (_, _) =>
        {
            FitWorkspace(true);
            LayoutLabels();
            ClientSizeChanged += (_, _) => LayoutLabels();
        };
        DpiChanged += (_, _) => BeginInvoke(() =>
        {
            if (closing || IsDisposed) return;
            FitWorkspace(false);
            LayoutLabels();
        });
    }

    private void FitWorkspace(bool initial)
    {
        var area = Screen.FromControl(this).WorkingArea;
        var bounds = ClientPolicy.WindowBounds(area.Width, area.Height, DeviceDpi);
        MinimumSize = new Size(bounds.MinWidth, bounds.MinHeight);
        if (WindowState != FormWindowState.Normal) return;
        Size = initial ? new Size(bounds.Width, bounds.Height)
            : new Size(Math.Min(Width, area.Width), Math.Min(Height, area.Height));
        Location = initial ? new Point(area.Left + (area.Width - Width) / 2, area.Top + (area.Height - Height) / 2)
            : new Point(Math.Clamp(Left, area.Left, Math.Max(area.Left, area.Right - Width)),
                Math.Clamp(Top, area.Top, Math.Max(area.Top, area.Bottom - Height)));
    }

    private DialogResult ShowAdaptive(Form dialog)
    {
        dialog.SuspendLayout();
        dialog.AutoScaleMode = AutoScaleMode.Dpi;
        dialog.AutoScaleDimensions = new SizeF(96, 96);
        foreach (var panel in dialog.Controls.OfType<FlowLayoutPanel>())
        {
            panel.WrapContents = false;
            panel.AutoScroll = true;
        }
        dialog.ResumeLayout(true);
        dialog.MaximumSize = Screen.FromControl(this).WorkingArea.Size;
        dialog.SizeChanged += (_, _) =>
        {
            if (!dialog.Visible) return;
            var area = Screen.FromControl(dialog).WorkingArea;
            dialog.Location = new Point(Math.Clamp(dialog.Left, area.Left, Math.Max(area.Left, area.Right - dialog.Width)),
                Math.Clamp(dialog.Top, area.Top, Math.Max(area.Top, area.Bottom - dialog.Height)));
        };
        return dialog.ShowDialog(this);
    }

    private async Task ReleaseHostBeforeExit(string lease)
    {
        await Task.Yield(); // Never call Close() recursively from the original FormClosing callback.
        await StreamLifecycle.Release(token => client.DisconnectHostSession(lease, token), TransientSessionError);
        releasingHost = false;
        if (stopStream is null && !IsDisposed) Close();
    }

    private Task CancelOutgoing()
    {
        if (stopStream is not { IsCancellationRequested: false } stop) return Task.CompletedTask;
        manualDisconnect = true;
        status.Text = Showing ? "正在断开远程连接…" : "正在取消连接请求…";
        transferCts?.Cancel();
        adaptCts?.Cancel();
        stop.Cancel();
        RefreshControls();
        return Task.CompletedTask;
    }

    private async Task ChangeReceiving()
    {
        nextHostTick = default;
        string? lease = activeHostSession?.Lease ?? pendingHostSession?.Lease;
        if (!receive.Checked)
        {
            // Stop immediately, even if the preference cannot be saved or the server is unreachable.
            peerFiles.UpdateSession(null, null);
            peerFiles.Stop();
            streaming.StopHost();
            localAddress = null;
            sessionGuard.Update(null);
            activeHostSession = pendingHostSession = null;
            activeHostBar.Visible = consentBar.Visible = trayDisconnectHostItem.Visible = false;
            tray.Text = "Desk Remote";
            localHealth.Text = "接收连接已关闭";
        }
        else localHealth.Text = "正在检查本机连接状态…";
        RefreshControls();
        try
        {
            if (receive.Checked) File.Delete(PauseMarker);
            else if (!File.Exists(PauseMarker))
            {
                Directory.CreateDirectory(DeskClient.Data);
                using var marker = new FileStream(PauseMarker, FileMode.CreateNew, FileAccess.Write, FileShare.Read);
            }
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            if (receive.Checked) receive.Checked = false;
            if (!closing) status.Text = "已停止接收连接，无法保存偏好。请检查本机数据目录权限。";
        }
        if (receive.Checked || lease is null) return;
        try { await client.DisconnectHostSession(lease); }
        catch (Exception) { if (!closing) status.Text = "已停止本机串流，管理服务尚未确认断开。"; }
    }

    /// <summary>Lets files be dropped anywhere on the window (child controls need their own drop handlers).</summary>
    private void EnableFileDrop(Control control)
    {
        control.AllowDrop = true;
        control.DragEnter += OnFileDragOver;
        control.DragOver += OnFileDragOver;
        control.DragDrop += OnFileDrop;
        control.ControlAdded += (_, e) => { if (e.Control is { } added) EnableFileDrop(added); };
        foreach (Control child in control.Controls) EnableFileDrop(child);
    }

    private bool CanAcceptFileDrop(DragEventArgs e) =>
        e.Data?.GetDataPresent(DataFormats.FileDrop) == true &&
        player is not null && activeOutgoingSession?.Capabilities is not { FileTransfer: false };

    private void OnFileDragOver(object? sender, DragEventArgs e) =>
        e.Effect = CanAcceptFileDrop(e) ? DragDropEffects.Copy : DragDropEffects.None;

    private void OnFileDrop(object? sender, DragEventArgs e)
    {
        if (!CanAcceptFileDrop(e) || e.Data?.GetData(DataFormats.FileDrop) is not string[] files) return;
        EnqueueUploads(files);
    }

    private async Task ListenForForwardedLinks(CancellationToken token)
    {
        while (!token.IsCancellationRequested)
        {
            try
            {
                await using var server = new NamedPipeServerStream(Program.PipeName, PipeDirection.In, 1,
                    PipeTransmissionMode.Byte, PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly);
                await server.WaitForConnectionAsync(token);
                using var reader = new StreamReader(server, Encoding.UTF8);
                string message = (await reader.ReadToEndAsync(token)).Trim();
                if (!IsDisposed)
                {
                    BeginInvoke(async () =>
                    {
                        ShowDeskWindow();
                        if (message.StartsWith("deskremote://", StringComparison.OrdinalIgnoreCase))
                        {
                            await Execute(() => EnrollFromLink(message, external: true));
                        }
                    });
                }
            }
            catch (OperationCanceledException)
            {
                return;
            }
            catch
            {
                await Task.Delay(500, token).ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing);
            }
        }
    }

    private async Task RunHostEventLoop(CancellationToken token)
    {
        int backoffSeconds = 1;
        while (!token.IsCancellationRequested)
        {
            if (!Installation.Ready || !client.Registered)
            {
                hostSseConnected = false;
                await Task.Delay(2000, token).ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing);
                continue;
            }
            var source = client.HostAccess.Epoch;
            try
            {
                await client.WatchHostEvents(
                    onEvent: envelope =>
                    {
                        backoffSeconds = 1;
                        if (closing || token.IsCancellationRequested || !streaming.HostHint(source, envelope))
                            return Task.CompletedTask;
                        if (envelope.LocalDevice.ActiveSession is null && !IsDisposed)
                        {
                            long version = hostSnapshotVersion;
                            long revision = streaming.HostRevision;
                            BeginInvoke(() =>
                            {
                                if (closing || source != client.HostAccess.Epoch || revision != streaming.HostRevision ||
                                    version != hostSnapshotVersion) return;
                                if (envelope.Lease is not null && envelope.Lease != activeHostSession?.Lease) return;
                                if (activeHostSession is not null) nextHostTick = default;
                                activeHostSession = null;
                                activeHostBar.Visible = trayDisconnectHostItem.Visible = false;
                                sessionGuard.Update(null);
                            });
                        }
                        if (envelope.Type == "file-delivered" && envelope.Direction == "host-to-controller" &&
                            envelope.FileId is { } deliveredId && peerFiles.TryGetOffer(deliveredId, out var delivered) &&
                            delivered.Lease == envelope.LocalDevice.ActiveSession?.Lease && !IsDisposed && !closing)
                        {
                            BeginInvoke(() =>
                            {
                                if (source == client.HostAccess.Epoch && delivered.Lease == activeHostSession?.Lease)
                                    status.Text = $"「{delivered.Name}」已直连送达对方。";
                            });
                        }
                        return Task.CompletedTask;
                    },
                    source: source,
                    onStateChanged: connected => hostSseConnected = connected,
                    token: token);
            }
            catch (OperationCanceledException) when (token.IsCancellationRequested)
            {
                return;
            }
            catch (Exception error) when (HostAuthorization.Denied(error))
            {
                if (streaming.StopHost(source) && !closing && !IsDisposed)
                {
                    long version = hostSnapshotVersion;
                    long revision = streaming.HostRevision;
                    BeginInvoke(() =>
                    {
                        if (source == client.HostAccess.Epoch && revision == streaming.HostRevision &&
                            version == hostSnapshotVersion)
                            RevokeLocalHost(stop: false);
                    });
                }
                backoffSeconds = Math.Min(backoffSeconds * 2, 16);
            }
            catch
            {
                backoffSeconds = Math.Min(backoffSeconds * 2, 16);
            }
            hostSseConnected = false;
            await Task.Delay(TimeSpan.FromSeconds(backoffSeconds), token).ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing);
        }
    }

    /// <summary>Where this app saves files received directly in a session.</summary>
    private static string ReceivedFilesDirectory =>
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Downloads", "DeskRemote");

    /// <summary>A verified file arrived over the mesh: report it (audit + sender notice) and tell the user once.</summary>
    private async Task OnPeerFileReceived(PeerReceivedFile file)
    {
        try
        {
            await client.ReportPeerFile(file.Lease, file.FileId, file.Name, file.Size, file.Sha256, "delivered", asHost: true);
        }
        catch (Exception error) when (error is DeskApiException or HttpRequestException or TaskCanceledException
            or InvalidOperationException)
        {
            SessionGuard.Log($"Reporting direct file delivery failed: {error.Message}");
        }
        if (!IsDisposed && !closing)
            BeginInvoke(() => tray.ShowBalloonTip(4000, "已接收远控文件", $"文件已保存至 {file.SavedPath}", ToolTipIcon.Info));
    }

    /// <summary>Host side: send files to the controller of the incoming session (direct offer only).</summary>
    private Task SendFileToController()
    {
        if (activeHostSession is not { } session) return Task.CompletedTask;
        using var dialog = new OpenFileDialog { Title = "选择要发送给控制端的文件", Multiselect = true };
        if (dialog.ShowDialog(this) == DialogResult.OK) _ = SendFilesToController(session, dialog.FileNames);
        return Task.CompletedTask;
    }

    private async Task SendFilesToController(HostSessionInfo session, string[] paths)
    {
        foreach (string path in paths)
        {
            if (closing || activeHostSession?.Lease != session.Lease) break;
            string name = Path.GetFileName(path.TrimEnd('\\', '/'));
            try
            {
                var info = new FileInfo(path);
                if (!info.Exists || info.Length == 0)
                {
                    status.Text = $"「{name}」不是有效文件（暂不支持发送文件夹）。";
                    continue;
                }
                var transfer = activeHostSession?.Transfer;
                if (transfer is { MaxFileTransferMb: > 0 } && info.Length > PeerProtocol.MaxBytes(transfer))
                {
                    status.Text = $"「{name}」超过组织上限 {transfer.MaxFileTransferMb} MB。";
                    continue;
                }
                status.Text = $"正在计算「{name}」的 SHA-256 校验值…";
                string sha = await DeskClient.HashFile(info.FullName, info.Length, null, CancellationToken.None);
                info.Refresh();
                if (session.ControllerAddress is { } address) await Streaming.RequireDirect(address);
                if (peerFiles.CanOffer(session.Lease))
                {
                    var offer = peerFiles.Offer(session.Lease, info.FullName, name, info.Length, sha, info.LastWriteTimeUtc);
                    try
                    {
                        await client.ReportPeerFile(session.Lease, offer.FileId, name, info.Length, sha, "offered", asHost: true);
                        status.Text = $"已通知对方直连接收「{name}」。";
                        continue;
                    }
                    catch
                    {
                        peerFiles.Withdraw(offer.FileId);
                        throw;
                    }
                }
                throw new InvalidOperationException("当前会话无法直接传输文件，没有启用中转。");
            }
            catch (Exception error)
            {
                if (!closing) status.Text = $"「{name}」发送失败：{error.Message}";
            }
        }
    }

    /// <summary>The clipboard can be held open by another app; that must never reach the fatal-error handler.</summary>
    private void SetClipboardText(string text, string? confirmation = null)
    {
        for (int attempt = 0; ; attempt++)
        {
            try
            {
                Clipboard.SetText(text);
                if (confirmation is not null && !closing) status.Text = confirmation;
                return;
            }
            catch (System.Runtime.InteropServices.ExternalException) when (attempt < 3)
            {
                Thread.Sleep(50);
            }
            catch (System.Runtime.InteropServices.ExternalException)
            {
                if (!closing) status.Text = "剪贴板正被其他程序占用，未能写入。";
                return;
            }
        }
    }

    private void ShowDeskWindow()
    {
        Show();
        RefreshControls();
        if (WindowState == FormWindowState.Minimized) WindowState = FormWindowState.Normal;
        Activate();
    }

    private static FlowLayoutPanel Row(params Control[] controls)
    {
        var row = new FlowLayoutPanel { Dock = DockStyle.Fill, AutoSize = true, WrapContents = true, Margin = new Padding(0, 0, 0, 8) };
        row.Controls.AddRange(controls);
        return row;
    }

    private static Label Heading(string text, float size = 12) =>
        new() { Text = text, AutoSize = true, Font = new Font("Segoe UI", size, FontStyle.Bold), Anchor = AnchorStyles.Left };

    private static TableLayoutPanel Card(string name, params Control[] rows)
    {
        var card = new TableLayoutPanel
        {
            ColumnCount = 1, RowCount = rows.Length + 1, Dock = DockStyle.Top,
            AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, BackColor = Color.White,
            BorderStyle = BorderStyle.FixedSingle, Padding = new Padding(14), Margin = new Padding(0, 0, 0, 12),
        };
        card.Controls.Add(Row(Heading(name)));
        foreach (var row in rows) card.Controls.Add(row);
        return card;
    }

    private static void StylePrimary(Button button)
    {
        button.BackColor = Accent;
        button.ForeColor = Color.White;
        button.FlatAppearance.BorderColor = Accent;
        button.EnabledChanged += (_, _) =>
        {
            button.BackColor = button.Enabled ? Accent : Line;
            button.ForeColor = button.Enabled ? Color.White : Muted;
            button.FlatAppearance.BorderColor = button.BackColor;
        };
    }

    private Button MakeButton(string text, Func<Task> action, bool urgent = false)
    {
        var button = new Button
        {
            Text = text, AutoSize = true, MinimumSize = new Size(0, 30), FlatStyle = FlatStyle.Flat,
            BackColor = Color.White, ForeColor = Accent, UseVisualStyleBackColor = false,
        };
        button.FlatAppearance.BorderColor = Line;
        button.Click += async (_, _) => await (urgent ? ExecuteUrgent(action) : Execute(action));
        return button;
    }

    private async Task Execute(Func<Task> action)
    {
        if (busy || closing) return;
        busy = true;
        RefreshControls();
        try { await action(); }
        catch (NetworkServiceException exception)
        {
            repairNeeded = true;
            if (!closing) status.Text = exception.Message;
        }
        catch (DeskApiException exception)
        {
            if (exception.StatusCode == 426) _ = RefreshVersionInfo();
            if (ClientPolicy.ControllerRejected(exception.Code)) controllerRejected = true;
            if (!closing) status.Text = ClientPolicy.ConnectionHint(exception.Code) ?? exception.Message;
            if (DirectFailure.Explains(exception)) await ExplainDirectFailure(status.Text);
        }
        catch (HttpRequestException) { if (!closing) status.Text = "无法连接管理服务。请检查网络与服务器地址后重试。"; }
        catch (OperationCanceledException) { if (!closing) status.Text = "请求已取消或超时，请检查网络后重试。"; }
        catch (Exception exception)
        {
            if (!closing) status.Text = exception.Message;
            if (DirectFailure.Explains(exception)) await ExplainDirectFailure(exception.Message);
        }
        finally
        {
            busy = false;
            if (!closing) RefreshControls();
        }
    }

    /// <summary>
    /// For consent decisions and "disconnect now": these must work while another action (or a modal dialog that
    /// keeps <c>busy</c> set) is in progress, so they only guard against running twice at once.
    /// </summary>
    private async Task ExecuteUrgent(Func<Task> action)
    {
        if (urgentBusy || closing) return;
        urgentBusy = true;
        try { await action(); }
        catch (Exception exception) { if (!closing) status.Text = exception.Message; }
        finally
        {
            urgentBusy = false;
            if (!closing) RefreshControls();
        }
    }

    private ConnectStep CurrentStep => ClientPolicy.NextStep(latestUpdate?.ForceUpdate == true, Installation.Ready,
        repairNeeded, client.HasController && !controllerRejected);

    private bool SessionBusy => stopStream is not null || activeHostSession is not null ||
        pendingHostSession is not null || transferring;

    private void RefreshControls()
    {
        bool ready = Installation.Ready;
        bool serviceHosting = serviceRole == ServiceRole.HostsThisDevice;
        bool idle = !busy && !closing && stopStream is null;
        bool canUseHost = ready && !hostRejected && client.Registered && (TrayHosts || serviceHosting);
        bool haveOwnCode = ClientPolicy.DeviceCode(ownCode.Text) is not null && !hostRejected;
        bool canShare = canUseHost && haveOwnCode && (serviceHosting || receive.Checked);
        bool havePassword = client.Local?.LocalConnectionPassword is { Length: >= 6 };
        bool canLogin = !client.HasController || controllerRejected;
        var next = CurrentStep;
        updateButton.Enabled = !busy && !SessionBusy;
        setup.Visible = !ready || repairNeeded || (!client.Registered && enrollmentRetry);
        setup.Text = repairNeeded ? "修复组网" : !ready ? "完成设置" : "重试登记";
        setup.Enabled = idle && !SessionBusy;
        retryRefresh.Visible = ready && (repairNeeded || hostRejected || devicesUnavailable || client.HasController && !controllerRejected);
        retryRefresh.Text = repairNeeded || devicesUnavailable || hostRejected ? "重新检查" : "刷新设备";
        retryRefresh.Enabled = !busy && stopStream is null;
        copyDiagnostics.Visible = repairNeeded;
        copyDiagnostics.Enabled = !busy;
        networkCheck.Visible = ready && !Rtc.Enabled; // It examines the 1.x virtual network.
        networkCheck.Enabled = !busy && !closing;
        enrollLinkButton.Visible = enroll.Visible = !client.Registered && !serviceHosting;
        enrollLinkButton.Enabled = enroll.Enabled = idle && ready && !client.Registered && !serviceHosting;
        controllerAccountButton.Text = controllerRejected ? "重新登录" : client.HasController
            ? (string.IsNullOrWhiteSpace(client.AccountLabel) ? "账号（已登录）" : $"账号：{client.AccountLabel}")
            : "登录 / 注册账号";
        controllerAccountButton.Enabled = idle;
        bindThisComputer.Visible = !client.Registered && !serviceHosting;
        bindThisComputer.Enabled = idle && ready;
        bindThisComputer.Text = canLogin ? "登录并绑定本机" : "绑定本机";
        if (!client.Registered && !serviceHosting)
        {
            ownCode.Text = "尚未绑定";
            localHealth.Text = !ready ? "完成设置后即可绑定本机。" :
                "绑定后自动获取设备码，其他电脑即可按授权连接本机。";
        }
        passwordHint.Visible = generate.Visible = canUseHost;
        passwordHint.Text = havePassword ? "密码  ••••••••" : "未设置连接密码";
        generate.Text = havePassword ? "查看 / 修改" : "设置密码";
        generate.Enabled = !busy && canUseHost;
        copyPassword.Visible = canUseHost && havePassword;
        copyPassword.Enabled = !busy && canShare;
        assistance.Visible = canUseHost;
        assistance.Enabled = !busy && canShare && activeHostSession is null && pendingHostSession is null;
        receive.Visible = client.Registered && TrayHosts;
        receive.Enabled = canUseHost && !handingOverToService;
        enableUnattendedButton.Visible = canUseHost && !serviceHosting;
        enableUnattendedButton.Enabled = idle && !SessionBusy && canUseHost && !serviceHosting && receive.Checked;
        copyCode.Visible = haveOwnCode;
        copyCode.Enabled = haveOwnCode && !busy;
        bool editable = stopStream is null && !waitingForRemoteConsent;
        code.Enabled = quality.Enabled = editable;
        password.Enabled = editable && next == ConnectStep.Connect;
        connect.Text = next switch
        {
            ConnectStep.Upgrade => updateButton.Text, ConnectStep.Repair => "修复组网",
            ConnectStep.Setup => "完成设置", ConnectStep.SignIn => "登录 / 注册", _ => "连接"
        };
        connectHint.Text = next switch
        {
            ConnectStep.Upgrade => "请先升级到支持的版本，再发起连接。",
            ConnectStep.Repair => "后台组网服务异常，请修复后再连接。",
            ConnectStep.Setup => "需要一次 Windows 授权，无需安装其他应用。",
            ConnectStep.SignIn => "登录后可输入连接密码，设备码会保留。",
            _ when code.Text.Length > 0 && ClientPolicy.DeviceCode(code.Text) is null => "设备码为 9 位数字，可按三位一组粘贴。",
            _ => "只通过直连串流。跨组织请用临时密码。"
        };
        connect.Enabled = idle && (next == ConnectStep.Upgrade ? !SessionBusy :
            next is not (ConnectStep.Repair or ConnectStep.Setup) || !SessionBusy);
        connectAssigned.Enabled = idle && next == ConnectStep.Connect && !devicesUnavailable &&
            devices.SelectedItem is Entry { Device: { Status: "ready", Occupied: false } } selected &&
            !IsSelf(selected.Device);
        bool haveDevices = !canLogin && devices.Items.Count > 0;
        devices.Visible = haveDevices;
        deviceHint.Visible = !haveDevices;
        search.Enabled = !canLogin && current.Length > 0;
        deviceHint.Text = controllerRejected ? "控制端授权已失效或被暂停。\n请重新登录，或联系管理员恢复权限。" :
            !client.HasController ? "登录账号即可查看可连接的设备。\n\n只需接受远程协助时，绑定本机后\n把设备码和临时密码提供给可信的人。" :
            devicesUnavailable ? "暂时无法获取设备列表。\n检查网络后点击「重新检查」。" :
            search.Text.Length > 0 ? "没有匹配的设备，请换个名称或设备码。" :
            "还没有可控制的设备。\n在另一台电脑登录同一账号并绑定，\n或直接输入对方的设备码和密码。";
        disconnect.Enabled = stopStream is { IsCancellationRequested: false };
        disconnect.Text = !Showing && stopStream is not null ? "取消请求" : "断开";
        disconnect.Visible = trayDisconnectItem.Visible = stopStream is not null;
        trayDisconnectItem.Enabled = disconnect.Enabled;
        trayDisconnectItem.Text = !Showing ? "取消连接请求" : "断开远程连接";

        sendToControllerButton.Enabled = !busy && activeHostSession is { } incoming && peerFiles.CanOffer(incoming.Lease);
        bool hasActiveSession = player is not null && activeOutgoingSession is not null;
        sessionToolsBar.Visible = hasActiveSession;
        if (hasActiveSession && activeOutgoingSession is { } active)
        {
            var caps = active.Capabilities ?? new SessionCapabilities();
            sendFileButton.Visible = caps.FileTransfer;
            sendFileButton.Enabled = !busy && caps.FileTransfer;
            sessionDisplaySelect.Enabled = !busy;
            // Turning a control off is always allowed, so keep a checked box usable even if policy changed.
            privacyCheck.Enabled = !controlsRequestInFlight && (caps.PrivacyScreen || privacyCheck.Checked);
            blockInputCheck.Enabled = !controlsRequestInFlight && (caps.PrivacyScreen || blockInputCheck.Checked);
            lockOnEndCheck.Enabled = !controlsRequestInFlight && (caps.RemoteLock || lockOnEndCheck.Checked);
            lockNowButton.Enabled = !busy && caps.RemoteLock;
            transferLabel.Visible = caps.FileTransfer;
            transferActionButton.Visible = caps.FileTransfer && (transferring || pendingUpload is not null);
            transferActionButton.Text = transferring ? "取消传输" : "继续传输";
            transferBar.Visible = caps.FileTransfer && (transferring || pendingUpload is not null);
        }
    }

    private bool IsSelf(Device device) => client.HostOrigin == client.ControllerOrigin &&
        (device.Id == client.Local?.Id || ClientPolicy.DeviceCode(device.Code) is { } remote &&
            remote == ClientPolicy.DeviceCode(ownCode.Text));

    private async Task RetryRefresh()
    {
        status.Text = "正在检查设备状态…";
        nextHostTick = default;
        if (repairNeeded)
        {
            await Streaming.VerifyNetworkComponents();
            repairNeeded = false;
        }
        if (client.Registered) await RefreshLocalDeviceState();
        if (client.HasController) await RefreshControllerDevices();
        if (!closing) status.Text = "设备状态已更新。";
    }

    private async Task EnableUnattendedServiceMode()
    {
        if (serviceRole == ServiceRole.OtherDevice)
            throw new InvalidOperationException("无人值守服务已托管另一个设备，请联系管理员核对登记。");
        if (!client.Registered)
            throw new InvalidOperationException("请先完成本机被控登记。");
        var confirm = MessageBox.Show(this,
            "Desk Remote 将以 Windows 系统服务随开机自动运行。即使你退出客户端或尚未登录 Windows，已获授权的控制端仍可连接本机。\n\n继续启用？",
            "启用无人值守服务", MessageBoxButtons.OKCancel, MessageBoxIcon.Information, MessageBoxDefaultButton.Button2);
        if (confirm != DialogResult.OK) return;

        // Keep Poll from restarting this app's Sunshine while the service takes over the same ports.
        handingOverToService = true;
        try
        {
            streaming.StopHost();
            peerFiles.Stop();
            localAddress = null;
            string exported = client.ExportHostIdentityForElevation();
            try
            {
                await Installation.InstallUnattendedService(exported);
            }
            finally
            {
                try { File.Delete(exported); } catch (IOException) { } catch (UnauthorizedAccessException) { }
            }
            // The service publishes its state after its first cycle; until then keep standing down.
            for (int wait = 0; wait < 15 && serviceRole != ServiceRole.HostsThisDevice; wait++)
            {
                await Task.Delay(2000);
                RefreshServiceRole();
            }
        }
        finally
        {
            handingOverToService = false;
            nextHostTick = default;
        }
        localHealth.Text = serviceRole == ServiceRole.HostsThisDevice ? "无人值守服务运行中" : "等待无人值守服务确认本机登记…";
        status.Text = serviceRole == ServiceRole.HostsThisDevice ? "已启用 Windows 无人值守远控服务。" :
            "暂未确认无人值守服务已接管本机。请保持客户端运行，稍后重新检查。";
        RefreshControls();
    }

    private Task SendFileToRemoteSession()
    {
        if (activeOutgoingSession is null) return Task.CompletedTask;
        using var dialog = new OpenFileDialog { Title = "选择要发送到远端电脑的文件", Multiselect = true };
        if (dialog.ShowDialog(this) == DialogResult.OK) EnqueueUploads(dialog.FileNames);
        return Task.CompletedTask;
    }

    /// <summary>Queues files (from the picker or drag-and-drop) for the active session and starts sending.</summary>
    private void EnqueueUploads(IEnumerable<string> paths)
    {
        if (activeOutgoingSession is not { } session || player is null) return;
        var caps = session.Capabilities ?? new SessionCapabilities();
        if (!caps.FileTransfer)
        {
            status.Text = "组织安全策略已禁止远控文件传输。";
            return;
        }
        long limit = (long)caps.MaxFileTransferMb * 1024 * 1024;
        var skipped = new List<string>();
        int added = 0;
        foreach (string path in paths)
        {
            var info = new FileInfo(path);
            if (!info.Exists || info.Length == 0)
            {
                skipped.Add($"「{Path.GetFileName(path.TrimEnd('\\', '/'))}」不是有效文件（暂不支持发送文件夹）");
                continue;
            }
            if (caps.MaxFileTransferMb > 0 && info.Length > limit)
            {
                skipped.Add($"「{info.Name}」超过组织上限 {caps.MaxFileTransferMb} MB");
                continue;
            }
            uploadQueue.Enqueue(info.FullName);
            added++;
        }
        if (skipped.Count > 0) status.Text = "已跳过：" + string.Join("；", skipped);
        if (added == 0) return;
        if (pendingUpload is not null && !transferring)
        {
            // A paused upload goes first; the new files follow it.
            status.Text = $"已加入 {added} 个文件，将在续传完成后发送。";
        }
        if (!transferring) _ = ProcessUploadQueue();
    }

    private async Task ProcessUploadQueue()
    {
        if (transferring || activeOutgoingSession is not { } session) return;
        if (session.Capabilities is not { FileTransfer: true }) return;
        transferring = true;
        transferCts = new CancellationTokenSource();
        var token = transferCts.Token;
        RefreshControls();
        try
        {
            while (!token.IsCancellationRequested && activeOutgoingSession?.Lease == session.Lease)
            {
                if (pendingUpload is null || pendingUpload.Lease != session.Lease)
                {
                    if (!uploadQueue.TryDequeue(out var next)) break;
                    pendingUpload = new PendingUpload(session.Lease, next);
                }
                var upload = pendingUpload;
                int remaining = uploadQueue.Count;
                string queueNote = remaining > 0 ? $"（队列中还有 {remaining} 个）" : "";
                var meter = new TransferMeter();
                var progress = new Progress<TransferProgress>(p =>
                {
                    if (closing || !transferring) return;
                    ShowTransferProgress(p, meter, $"「{upload.Name}」{queueNote}");
                });
                try
                {
                    var peer = await CurrentPeerEndpoint(session, token);
                    upload.PeerFileId ??= Guid.NewGuid().ToString("D");
                    var sent = await client.UploadSessionFilePeer(upload, peer, upload.PeerFileId, progress, token);
                    pendingUpload = null;
                    status.Text = $"文件「{sent.Name}」已通过 SHA-256 校验并直连发送成功。";
                    transferLabel.Text = $"已发送「{sent.Name}」";
                }
                catch (PeerTransferException interrupted) when (interrupted.StatusCode == 0 && !token.IsCancellationRequested)
                {
                    status.Text = $"直连发送已暂停：{interrupted.Message} 可在本次会话中继续传输。";
                    transferLabel.Text = $"「{upload.Name}」已暂停，可继续传输";
                    break;
                }
                catch (OperationCanceledException) when (token.IsCancellationRequested)
                {
                    pendingUpload = null;
                    uploadQueue.Clear();
                    if (!closing && stopStream is { IsCancellationRequested: false }) status.Text = $"已取消发送「{upload.Name}」。";
                    transferLabel.Text = "已取消传输";
                    break;
                }
                catch (Exception error)
                {
                    pendingUpload = null;
                    if (!closing) status.Text = $"「{upload.Name}」发送失败：{error.Message}";
                    transferLabel.Text = $"「{upload.Name}」发送失败";
                }
                finally
                {
                    transferBar.Style = ProgressBarStyle.Continuous;
                }
            }
        }
        finally
        {
            transferring = false;
            transferCts.Dispose();
            transferCts = null;
            if (!closing) RefreshControls();
        }
    }

    /// <summary>The session's current direct endpoint (the host may have opened or moved its port since the start).</summary>
    private async Task<PeerEndpoint> CurrentPeerEndpoint(StreamLease session, CancellationToken token)
    {
        var current = await client.PollSession(session.Lease);
        token.ThrowIfCancellationRequested();
        if (activeOutgoingSession?.Lease != session.Lease || current.Lease != session.Lease || current.State != "active" ||
            current.Capabilities is not { FileTransfer: true } || current.P2p is not { } peer ||
            peer.Address != session.Address || !DeskClient.TailnetAddress(peer.Address))
            throw new InvalidOperationException("对方尚未开放文件直连或当前会话已结束，未发送文件。");
        await Streaming.RequireDirect(peer.Address, token: token);
        token.ThrowIfCancellationRequested();
        return peer;
    }

    /// <summary>Receive only authenticated peer offers. No file contents are fetched through the coordinator.</summary>
    private async Task WatchSessionEvents(StreamLease session, CancellationToken token)
    {
        int backoff = 1;
        while (!token.IsCancellationRequested && activeOutgoingSession?.Lease == session.Lease)
        {
            try
            {
                await client.WatchControllerSession(session.Lease, update =>
                {
                    backoff = 1;
                    if (!IsDisposed && !closing) BeginInvoke(() => OnSessionFileEvent(session, update, token));
                    return Task.CompletedTask;
                }, token);
            }
            catch (OperationCanceledException) when (token.IsCancellationRequested) { return; }
            catch (DeskApiException error) when (error.StatusCode is 401 or 403 or 404 or 409 or 410)
            {
                if (!token.IsCancellationRequested && activeOutgoingSession?.Lease == session.Lease)
                {
                    if (!closing) status.Text = "远程会话已结束。";
                    stopStream?.Cancel();
                }
                return;
            }
            catch (Exception error) when (error is DeskApiException or HttpRequestException or IOException
                or OperationCanceledException or JsonException)
            {
                backoff = Math.Min(backoff * 2, 16);
            }
            await Task.Delay(TimeSpan.FromSeconds(backoff), token)
                .ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing | ConfigureAwaitOptions.ContinueOnCapturedContext);
        }
    }

    private void OnSessionFileEvent(StreamLease session, ControllerSessionEvent update, CancellationToken token)
    {
        if (closing || token.IsCancellationRequested || activeOutgoingSession?.Lease != session.Lease) return;
        if (session.Capabilities?.FileTransfer == true && update.Type == "file-offered" && update.Direction is null or "host-to-controller" &&
            update.FileId is { } fileId && PeerProtocol.IsSha256Hex(update.Sha256) && update.Size is > 0 &&
            handledOffers.Add(fileId))
        {
            _ = ReceiveOfferedFile(session, fileId, update.Name, update.Size.Value, update.Sha256!.ToLowerInvariant(), token);
        }
    }

    /// <summary>Download an approved peer offer and verify the content against its SHA-256.</summary>
    private async Task ReceiveOfferedFile(StreamLease session, string fileId, string? name, long size, string sha256,
        CancellationToken token)
    {
        string shown = Path.GetFileName(name ?? "") is { Length: > 0 } plain ? plain : "received.bin";
        string target;
        try
        {
            target = DeskClient.AvailableFilePath(Directory.CreateDirectory(ReceivedFilesDirectory).FullName, shown);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            status.Text = $"无法保存「{shown}」：{error.Message}";
            return;
        }
        var meter = new TransferMeter();
        var progress = new Progress<TransferProgress>(p =>
        {
            if (!closing && !transferring) ShowTransferProgress(p, meter, $"「{shown}」");
        });
        try
        {
            await peerDownloads.WaitAsync(token);
            try
            {
                var peer = await CurrentPeerEndpoint(session, token);
                if (!await client.Peer.Ping(peer, token)) throw new PeerTransferException("对方无法直连，未使用中转。");
                await client.Peer.Download(peer, fileId, target, size, sha256, progress, token);
                try { await client.ReportPeerFile(session.Lease, fileId, shown, size, sha256, "delivered", asHost: false, token); }
                catch (Exception error) when (error is DeskApiException or HttpRequestException or TaskCanceledException)
                {
                    SessionGuard.Log($"Reporting direct delivery failed: {error.Message}");
                }
                if (!closing)
                {
                    transferLabel.Text = $"已接收「{shown}」";
                    status.Text = $"已直连接收并校验「{shown}」，保存至 {target}";
                }
            }
            finally { peerDownloads.Release(); }
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
        catch (Exception error)
        {
            if (!closing) status.Text = $"接收「{shown}」失败：{error.Message}";
        }
        finally
        {
            if (!closing && !transferring && pendingUpload is null) transferBar.Visible = false;
        }
    }

    private void ShowTransferProgress(TransferProgress p, TransferMeter meter, string subject)
    {
        transferBar.Visible = true;
        transferBar.Style = ProgressBarStyle.Continuous;
        if (p.Total > 0) transferBar.Value = (int)Math.Clamp(p.Done * 1000 / p.Total, 0, 1000);
        string amount = p.Total > 0 ? $"{FormatBytes(p.Done)} / {FormatBytes(p.Total)}" : FormatBytes(p.Done);
        string percent = p.Total > 0 ? $" {p.Done * 100 / p.Total}%" : "";
        string speed = p.Stage is "正在发送" or "正在接收" or "正在直连发送" or "正在直连接收" && meter.Rate(p.Done) is { } rate and > 0 ? $" · {FormatBytes((long)rate)}/s" : "";
        transferLabel.Text = $"{p.Stage}{subject}{percent} · {amount}{speed}";
    }

    private static string FormatBytes(long bytes) => bytes switch
    {
        >= 1L << 30 => $"{bytes / (double)(1L << 30):0.00} GB",
        >= 1L << 20 => $"{bytes / (double)(1L << 20):0.0} MB",
        >= 1L << 10 => $"{bytes / 1024.0:0} KB",
        _ => $"{bytes} B"
    };

    /// <summary>Smoothed transfer rate over the last few seconds.</summary>
    private sealed class TransferMeter
    {
        private readonly Queue<(long Tick, long Bytes)> samples = new();

        internal double? Rate(long bytes)
        {
            long now = Environment.TickCount64;
            if (samples.Count > 0 && bytes < samples.Last().Bytes) samples.Clear();
            samples.Enqueue((now, bytes));
            while (samples.Count > 2 && now - samples.Peek().Tick > 5000) samples.Dequeue();
            var first = samples.Peek();
            return now - first.Tick < 500 ? null : (bytes - first.Bytes) * 1000.0 / (now - first.Tick);
        }
    }

    private async Task ChangeSessionControls(bool? privacy = null, bool? block = null, bool? lockEnd = null)
    {
        if (!ClientPolicy.SessionControlsEnabled || activeOutgoingSession is not { } session || controlsRequestInFlight) return;
        controlsRequestInFlight = true;
        RefreshControls();
        try
        {
            var controls = await client.SetSessionControls(session.Lease, privacy, block, lockEnd);
            if (activeOutgoingSession?.Lease == session.Lease)
            {
                activeOutgoingSession = activeOutgoingSession with { Controls = controls };
                ShowSessionControls(controls);
            }
            status.Text = privacy is { } p ? (p ? "已开启被控端隐私屏，对方屏幕将显示黑屏。" : "已关闭被控端隐私屏。")
                : block is { } b ? (b ? "已屏蔽被控端本地键盘和鼠标。" : "已恢复被控端本地键鼠。")
                : lockEnd is true ? "会话结束后将自动锁定被控端。" : "会话结束后不再锁定被控端。";
        }
        catch (Exception error)
        {
            if (activeOutgoingSession?.Lease == session.Lease) ShowSessionControls(activeOutgoingSession.Controls ?? new SessionControls());
            if (!closing) status.Text = error.Message;
        }
        finally
        {
            controlsRequestInFlight = false;
            if (!closing) RefreshControls();
        }
    }

    private void ShowSessionControls(SessionControls controls)
    {
        updatingControlChecks = true;
        try
        {
            privacyCheck.Checked = controls.PrivacyScreen;
            blockInputCheck.Checked = controls.BlockInput;
            lockOnEndCheck.Checked = controls.LockOnEnd;
        }
        finally { updatingControlChecks = false; }
    }

    private async Task LockRemoteNow()
    {
        if (activeOutgoingSession is not { } session) return;
        if (!ClientPolicy.SessionControlsEnabled) return;
        await client.LockHost(session.Lease);
        status.Text = "已发送锁屏指令，被控端将立即锁定。";
    }

    private async Task RefreshVersionInfo()
    {
        int generation = ++updateGeneration;
        try
        {
            var result = await client.CheckVersion();
            if (closing || generation != updateGeneration) return;
            latestUpdate = result;
            if (latestUpdate is { } info && (info.UpdateAvailable || info.ForceUpdate))
            {
                updateLabel.Text = info.ForceUpdate
                    ? $"需要升级客户端（最低要求 v{info.MinVersion}，最新 v{info.LatestVersion}）"
                    : $"发现新版本 Desk Remote v{info.LatestVersion}";
                bool downloadable = !string.IsNullOrWhiteSpace(info.DownloadUrl);
                if (!downloadable && info.ForceUpdate)
                    updateLabel.Text += $"。请联系管理员提供 Windows {(WindowsMaintenance.IsManagedMsi ? "MSI" : "EXE")} 安装包。";
                updateButton.Text = downloadable ? "立即更新" : "重新检查";
                updateButton.Visible = downloadable || info.ForceUpdate;
                updateBar.Visible = true;
            }
            else
            {
                updateBar.Visible = false;
            }
            RefreshControls();
        }
        catch
        {
            // Ignore transient version check errors.
        }
    }

    private async Task ApplyUpdate()
    {
        if (latestUpdate is not { DownloadUrl: { } url } update || string.IsNullOrWhiteSpace(url))
        {
            status.Text = "正在重新检查更新…";
            await RefreshVersionInfo();
            if (!closing) status.Text = latestUpdate?.ForceUpdate == true && string.IsNullOrWhiteSpace(latestUpdate.DownloadUrl)
                ? "尚未获取升级地址，请联系管理员提供对应安装包，或稍后重新检查。"
                : "已重新检查更新。";
            return;
        }
        void RequireIdle()
        {
            if (closing || SessionBusy)
                throw new InvalidOperationException("请先结束远程会话和文件传输，再更新客户端。");
        }
        RequireIdle();
        if (MessageBox.Show(this, $"将下载并验证 Desk Remote v{update.LatestVersion}。安装程序就绪后，本客户端将退出。继续更新吗？",
            "更新 Desk Remote", MessageBoxButtons.OKCancel, MessageBoxIcon.Information,
            MessageBoxDefaultButton.Button2) != DialogResult.OK) return;
        RequireIdle();
        status.Text = "正在下载更新并验证发布者签名…";
        await DeskClient.DownloadAndLaunchUpdate(url, update.LatestVersion, RequireIdle, ipcCts.Token);
        if (closing) return;
        RequireIdle();
        updateHandover = exitRequested = true;
        Close();
    }

    private async Task PromptEnrollmentLink()
    {
        using var dialog = new Form
        {
            Text = "粘贴设备登记链接", ClientSize = new Size(540, 140),
            StartPosition = FormStartPosition.CenterParent, FormBorderStyle = FormBorderStyle.FixedDialog,
            MaximizeBox = false, MinimizeBox = false
        };
        var input = new TextBox { PlaceholderText = "按 Ctrl+V 粘贴 deskremote:// 登记链接", Width = 500, UseSystemPasswordChar = true };
        var ok = new Button { Text = "立即登记", DialogResult = DialogResult.OK, AutoSize = true };
        StylePrimary(ok);
        var cancel = new Button { Text = "取消", DialogResult = DialogResult.Cancel, AutoSize = true };
        var panel = new FlowLayoutPanel { Dock = DockStyle.Fill, Padding = new Padding(14), FlowDirection = FlowDirection.TopDown };
        panel.Controls.Add(new Label { Text = "从管理后台复制一键登记链接并粘贴到下方：", AutoSize = true });
        panel.Controls.Add(input);
        panel.Controls.Add(Row(ok, cancel));
        dialog.Controls.Add(panel);
        dialog.AcceptButton = ok;
        dialog.CancelButton = cancel;
        if (ShowAdaptive(dialog) == DialogResult.OK && !string.IsNullOrWhiteSpace(input.Text))
        {
            await EnrollFromLink(input.Text, external: true);
        }
    }

    private bool ConfirmExternalEnrollment(Enrollment profile)
    {
        var server = DeskClient.SecureServer(profile.Server);
        string current = profile.Mode == "controller" ? client.ControllerOrigin ?? "" : client.HostOrigin ?? "";
        bool switching = current.Length > 0 &&
            !string.Equals(DeskClient.SecureServer(current).GetLeftPart(UriPartial.Authority),
                server.GetLeftPart(UriPartial.Authority), StringComparison.OrdinalIgnoreCase);
        string mode = profile.Mode switch
        {
            "controller" => "登记为控制端（可用该服务的账号远程控制其他设备）",
            "deploy" => "部署为被控设备（该服务的管理员可以远程控制这台电脑）",
            _ => "登记为被控设备（该服务的管理员可以远程控制这台电脑）"
        };
        string message = $"请核对登记信息。\n\n管理服务：{server.Host}{(server.IsDefaultPort ? "" : ":" + server.Port)}\n登记方式：{mode}\n\n" +
            (switching
                ? $"警告：这台电脑当前由 {current} 管理，继续将改为由上述服务管理。如果不是你主动打开的链接，请点击“取消”。"
                : "只有在你信任该服务并主动发起登记时才继续。");
        return MessageBox.Show(this, message, switching ? "警告：将更换管理服务" : "确认登记",
            MessageBoxButtons.OKCancel, switching ? MessageBoxIcon.Warning : MessageBoxIcon.Question,
            MessageBoxDefaultButton.Button2) == DialogResult.OK;
    }

    private string SelectedQuality => quality.SelectedIndex switch
    {
        1 => "2160p60",
        2 => "1440p60",
        3 => "1080p60",
        _ => "auto"
    };

    /// <summary>
    /// Links opened from a browser or another app (<paramref name="external"/>) are never acted on silently: any web
    /// page can fire deskremote://enroll, so the user must see and approve the server first.
    /// </summary>
    private async Task EnrollFromLink(string rawLink, bool external = false)
    {
        if (SessionBusy) throw new InvalidOperationException("请先断开当前远程会话，再更换登记信息。");
        var profile = EnrollmentLink.Parse(rawLink);
        if (external && !ConfirmExternalEnrollment(profile)) return;
        if (!Installation.Ready) await Initialize();
        if (!Installation.Ready) return;
        await client.Enroll(profile);
        if (profile.Mode == "controller" && client.HasController)
        {
            controllerRejected = false;
            await RefreshControllerDevices();
            status.Text = "已完成控制端登记。";
        }
        else if (client.Registered)
        {
            await RefreshLocalDeviceState();
            status.Text = "已完成本机被控登记。";
        }
        await RefreshVersionInfo();
        nextHostTick = default;
    }

    private async Task ManageControllerAccount(bool bindThisDevice = false)
    {
        if (client.HasController && !bindThisDevice && !controllerRejected)
        {
            string who = string.IsNullOrWhiteSpace(client.AccountLabel) ? "已绑定控制端" : client.AccountLabel;
            var choice = MessageBox.Show(this,
                $"当前登录账号：{who}\n服务节点：{client.ControllerOrigin}\n\n退出账号只会移除本机控制端登录。已登记的本机仍可按授权接受连接。继续退出吗？",
                "账号与连接设置", MessageBoxButtons.YesNo, MessageBoxIcon.Question, MessageBoxDefaultButton.Button2);
            if (choice == DialogResult.Yes)
            {
                client.SignOutController();
                password.Clear();
                search.Clear();
                UpdateDevices([]);
                RefreshControls();
                status.Text = "已退出当前账号。";
            }
            return;
        }

        DirectAuthOutcome? completedOutcome = null;
        bool requestedBindHost = false;

        using (var dialog = new Form
        {
            Text = "登录或注册 Desk Remote",
            ClientSize = new Size(495, 360),
            AutoSize = true,
            AutoSizeMode = AutoSizeMode.GrowAndShrink,
            StartPosition = FormStartPosition.CenterParent,
            FormBorderStyle = FormBorderStyle.FixedDialog,
            MaximizeBox = false,
            MinimizeBox = false,
            Font = new Font("Segoe UI", 10),
            BackColor = Color.White
        })
        {
            var loginRadio = new RadioButton { Text = "账号登录", Checked = true, AutoSize = true, Font = new Font("Segoe UI", 10, FontStyle.Bold) };
            var registerRadio = new RadioButton { Text = "免费注册", AutoSize = true, Font = new Font("Segoe UI", 10, FontStyle.Bold) };
            var accountBox = new TextBox { PlaceholderText = "手机号或邮箱", Width = 445, Text = client.AccountLabel ?? "" };
            var passwordBox = new TextBox { PlaceholderText = "登录密码", UseSystemPasswordChar = true, Width = 445 };
            var nameBox = new TextBox { PlaceholderText = "昵称（选填）", Width = 445, Visible = false };
            var totpBox = new TextBox { PlaceholderText = "两步验证码（6 位数字）", Width = 445, Visible = false };
            var orgBox = new TextBox { PlaceholderText = "企业组织标识（多组织重名账号必填）", Width = 445, Visible = false };
            bool allowBind = !client.Registered && serviceRole != ServiceRole.HostsThisDevice;
            var bindHostCheck = new CheckBox { Text = "绑定本机并允许已授权的设备连接", Checked = allowBind, Visible = allowBind, AutoSize = true };
            var errorLabel = new Label { ForeColor = Danger, AutoSize = true, MaximumSize = new Size(445, 0), Visible = false };

            var submitBtn = new Button { Text = "立即登录", AutoSize = true };
            StylePrimary(submitBtn);
            var cancelBtn = new Button { Text = "取消", DialogResult = DialogResult.Cancel, AutoSize = true };
            var advancedToggle = new Button { Text = "自定义服务器…", AutoSize = true };

            var advancedPanel = new FlowLayoutPanel
            {
                AutoSize = true,
                FlowDirection = FlowDirection.TopDown,
                WrapContents = false,
                Margin = new Padding(0, 6, 0, 0),
                Visible = false
            };
            var serverBox = new TextBox
            {
                PlaceholderText = DeskClient.OfficialServer,
                Width = 445,
                Text = (client.ControllerOrigin ?? client.AnyOrigin ?? DeskClient.OfficialServer).TrimEnd('/')
            };
            var resetServerBtn = new Button { Text = "恢复默认服务器", AutoSize = true };
            resetServerBtn.Click += (_, _) => serverBox.Text = DeskClient.OfficialServer;
            advancedPanel.Controls.Add(new Label { Text = "服务器地址（私有部署选填，默认无需修改）：", AutoSize = true, ForeColor = Muted });
            advancedPanel.Controls.Add(serverBox);
            advancedPanel.Controls.Add(Row(resetServerBtn));

            var verifyCodeBox = new TextBox { PlaceholderText = "6 位验证码", Width = 200, Visible = false };
            var sendCodeBtn = new Button { Text = "获取验证码", AutoSize = true, Visible = false };
            bool verifyByEmail = false;
            bool submitting = false;
            dialog.FormClosing += (_, args) =>
            {
                if (submitting && args.CloseReason == CloseReason.UserClosing) args.Cancel = true;
            };
            AuthOptionsInfo? options = null;
            int optionsGeneration = 0;
            bool challengeRequired = false;

            void UpdateVerification()
            {
                bool register = registerRadio.Checked;
                bool byEmail = ClientPolicy.UseEmailCode(register, accountBox.Text);
                bool required = challengeRequired || (register && options?.RequiresCode(accountBox.Text) == true);
                verifyByEmail = byEmail;
                bool visible = required || (register && options?.RequiresCode(accountBox.Text) is null && byEmail);
                verifyCodeBox.Visible = sendCodeBtn.Visible = visible;
                sendCodeBtn.Text = byEmail ? "获取邮箱验证码" : "获取短信验证码";
                verifyCodeBox.PlaceholderText = required ? "请输入 6 位验证码" : "验证码（按需填写）";
            }

            async Task LoadOptions()
            {
                int generation = ++optionsGeneration;
                options = null;
                UpdateVerification();
                if (!registerRadio.Checked) return;
                string server = string.IsNullOrWhiteSpace(serverBox.Text) ? DeskClient.OfficialServer : serverBox.Text.Trim();
                try
                {
                    await Task.Delay(300);
                    if (dialog.IsDisposed || generation != optionsGeneration) return;
                    var response = await client.FetchAuthOptions(server);
                    if (dialog.IsDisposed || generation != optionsGeneration) return;
                    options = response;
                    UpdateVerification();
                    if (!options.AllowSelfSignup)
                    {
                        errorLabel.Text = "此服务器未开放自助注册，请登录已有账号或联系管理员。";
                        errorLabel.Visible = true;
                    }
                }
                catch (Exception error) when (error is DeskApiException or HttpRequestException or OperationCanceledException
                    or InvalidOperationException or JsonException or ArgumentException or FormatException or InvalidDataException)
                {
                    // Older servers challenge on submission. Keep the verification challenge available.
                }
            }

            accountBox.TextChanged += (_, _) =>
            {
                challengeRequired = false;
                verifyCodeBox.Clear();
                totpBox.Clear();
                orgBox.Clear();
                totpBox.Visible = orgBox.Visible = false;
                UpdateVerification();
            };
            serverBox.TextChanged += (_, _) =>
            {
                challengeRequired = false;
                verifyCodeBox.Clear();
                passwordBox.Clear();
                totpBox.Clear();
                orgBox.Clear();
                _ = LoadOptions();
            };
            sendCodeBtn.Click += async (_, _) =>
            {
                string server = string.IsNullOrWhiteSpace(serverBox.Text) ? DeskClient.OfficialServer : serverBox.Text.Trim();
                sendCodeBtn.Enabled = false;
                try
                {
                    if (verifyByEmail) await client.SendEmailCode(server, accountBox.Text);
                    else await client.SendSmsCode(server, accountBox.Text, registerRadio.Checked ? "register" : "login");
                    if (!dialog.IsDisposed)
                    {
                        errorLabel.ForeColor = Accent;
                        errorLabel.Text = "验证码已发送，请查收后填写。";
                    }
                }
                catch (Exception ex)
                {
                    if (!dialog.IsDisposed)
                    {
                        errorLabel.ForeColor = Danger;
                        errorLabel.Text = ex.Message;
                    }
                }
                finally
                {
                    if (!dialog.IsDisposed) errorLabel.Visible = true;
                    if (!sendCodeBtn.IsDisposed) sendCodeBtn.Enabled = true;
                }
            };

            void UpdateModeUi()
            {
                bool isRegister = registerRadio.Checked;
                passwordBox.PlaceholderText = isRegister ? "设置登录密码（至少 8 位）" : "登录密码";
                nameBox.Visible = isRegister;
                if (isRegister)
                {
                    totpBox.Visible = false;
                    orgBox.Visible = false;
                }
                submitBtn.Text = isRegister ? "注册并登录" : "立即登录";
                errorLabel.Visible = false;
                challengeRequired = false;
                verifyCodeBox.Clear();
                _ = LoadOptions();
            }

            loginRadio.CheckedChanged += (_, _) => UpdateModeUi();
            registerRadio.CheckedChanged += (_, _) => UpdateModeUi();
            advancedToggle.Click += (_, _) => advancedPanel.Visible = !advancedPanel.Visible;

            var switchModeBtn = new Button { AutoSize = true, Visible = false };
            switchModeBtn.Click += (_, _) =>
            {
                if (loginRadio.Checked) registerRadio.Checked = true;
                else loginRadio.Checked = true;
                switchModeBtn.Visible = false;
            };

            submitBtn.Click += async (_, _) =>
            {
                if (submitting || !sendCodeBtn.Enabled) return;
                errorLabel.Visible = false;
                errorLabel.ForeColor = Danger;
                switchModeBtn.Visible = false;
                string rawServer = string.IsNullOrWhiteSpace(serverBox.Text) ? DeskClient.OfficialServer : serverBox.Text.Trim();
                string rawAccount = accountBox.Text.Trim();
                string rawPassword = passwordBox.Text;
                bool isRegister = registerRadio.Checked;

                if (isRegister && options?.AllowSelfSignup == false)
                {
                    errorLabel.Text = "此服务器未开放自助注册，请登录已有账号或联系管理员。";
                    errorLabel.Visible = true;
                    return;
                }
                if (string.IsNullOrEmpty(rawAccount))
                {
                    errorLabel.Text = "请输入手机号或邮箱地址。";
                    errorLabel.Visible = true;
                    return;
                }
                if (isRegister && rawPassword.Length < 8)
                {
                    errorLabel.Text = "注册密码至少需要 8 位字符。";
                    errorLabel.Visible = true;
                    return;
                }
                if (!isRegister && string.IsNullOrEmpty(rawPassword))
                {
                    errorLabel.Text = "请输入登录密码。";
                    errorLabel.Visible = true;
                    return;
                }

                if (verifyCodeBox.Visible && (challengeRequired || options?.RequiresCode(rawAccount) == true ||
                    verifyCodeBox.Text.Trim().Length != 0) && !ClientPolicy.ValidCode(verifyCodeBox.Text.Trim()))
                {
                    errorLabel.Text = verifyByEmail ? "请获取并填写 6 位邮箱验证码。" : "请获取并填写 6 位短信验证码。";
                    errorLabel.Visible = true;
                    verifyCodeBox.Focus();
                    return;
                }
                submitting = true;
                submitBtn.Text = isRegister ? "正在注册…" : "正在登录…";
                dialog.Controls[0].Enabled = false;
                try
                {
                    requestedBindHost = bindHostCheck.Checked && allowBind;
                    completedOutcome = await client.DirectAuthenticate(
                        register: isRegister,
                        serverInput: rawServer,
                        account: rawAccount,
                        password: rawPassword,
                        name: nameBox.Text,
                        smsCode: verifyCodeBox.Visible && !verifyByEmail ? verifyCodeBox.Text : null,
                        totp: totpBox.Visible ? totpBox.Text : null,
                        organization: orgBox.Visible ? orgBox.Text : null,
                        bindHost: requestedBindHost,
                        emailCode: verifyCodeBox.Visible && verifyByEmail ? verifyCodeBox.Text : null
                    );
                    submitting = false;
                    dialog.DialogResult = DialogResult.OK;
                    dialog.Close();
                }
                catch (DeskApiException apiEx)
                {
                    if (apiEx.Code == "HOST_BIND_FORBIDDEN")
                    {
                        bindHostCheck.Checked = false;
                        errorLabel.Text = "此账号不能登记被控设备。已取消绑定，请再次登录以仅使用控制端。";
                        errorLabel.Visible = true;
                        return;
                    }
                    if (apiEx.Code == "TOTP_REQUIRED") totpBox.Visible = true;
                    if (apiEx.Code == "MULTIPLE_ORGANIZATIONS") orgBox.Visible = true;
                    if (apiEx.Code is "SMS_CODE_REQUIRED" or "EMAIL_CODE_REQUIRED")
                    {
                        // Sign-up must prove the phone or email once the server has a channel to send codes on.
                        challengeRequired = true;
                        UpdateVerification();
                        verifyCodeBox.Focus();
                    }
                    if (apiEx.Code == "ACCOUNT_NOT_FOUND")
                    {
                        switchModeBtn.Text = "去免费注册";
                        switchModeBtn.Visible = true;
                    }
                    else if (apiEx.Code == "ACCOUNT_EXISTS")
                    {
                        switchModeBtn.Text = "去账号登录";
                        switchModeBtn.Visible = true;
                    }
                    errorLabel.Text = apiEx.Message;
                    errorLabel.Visible = true;
                }
                catch (Exception ex)
                {
                    errorLabel.Text = ex.Message;
                    errorLabel.Visible = true;
                }
                finally
                {
                    submitting = false;
                    if (!dialog.IsDisposed)
                    {
                        dialog.Controls[0].Enabled = true;
                        submitBtn.Text = registerRadio.Checked ? "注册并登录" : "立即登录";
                    }
                }
            };

            var root = new FlowLayoutPanel
            {
                Dock = DockStyle.Fill,
                AutoSize = true,
                Padding = new Padding(18),
                FlowDirection = FlowDirection.TopDown,
                WrapContents = false
            };
            root.Controls.Add(Row(loginRadio, registerRadio));
            root.Controls.Add(new Label { Text = bindThisDevice && client.HasController
                ? "请验证账号后绑定本机。使用其他账号将切换控制端登录。"
                : "使用手机号或邮箱登录，同步你可以连接的设备。", AutoSize = true, MaximumSize = new Size(445, 0), ForeColor = Muted });
            root.Controls.Add(accountBox);
            root.Controls.Add(passwordBox);
            root.Controls.Add(nameBox);
            root.Controls.Add(totpBox);
            root.Controls.Add(orgBox);
            root.Controls.Add(Row(verifyCodeBox, sendCodeBtn));
            root.Controls.Add(bindHostCheck);
            root.Controls.Add(errorLabel);
            root.Controls.Add(switchModeBtn);
            root.Controls.Add(Row(submitBtn, advancedToggle, cancelBtn));
            root.Controls.Add(advancedPanel);

            dialog.Controls.Add(root);
            dialog.AcceptButton = submitBtn;
            dialog.CancelButton = cancelBtn;

            var modalResult = ShowAdaptive(dialog);
            if (modalResult == DialogResult.OK && completedOutcome is not null)
            {
                controllerRejected = false;
                UpdateDevices([]);
                search.Clear();
                password.Clear();
                if (completedOutcome.HostWarning is { } warning)
                {
                    MessageBox.Show(this, $"账号已登录，但未完成本机绑定。\n{warning}",
                        "本机绑定未完成", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                }
                if (!Installation.Ready)
                {
                    status.Text = "账号已登录。点击「完成设置」后即可使用远程连接。";
                    return;
                }
                if (client.Registered)
                {
                    await RefreshLocalDeviceState();
                }
                await RefreshControllerDevices();
                await RefreshVersionInfo();
                RefreshControls();
                nextHostTick = default;
                status.Text = completedOutcome.HostWarning is not null
                    ? "账号已登录，本机绑定未完成。请点击「绑定本机」重试。"
                    : $"已登录 {completedOutcome.User.DisplayAccount}，设备列表已同步。";
            }
        }
    }

    private async Task DecideIncomingSession(bool approve)
    {
        if (pendingHostSession is not { } pending) return;
        if (approve && (!receive.Checked && serviceRole != ServiceRole.HostsThisDevice || hostRejected))
            throw new InvalidOperationException("本机已停止接收连接。");
        await client.DecideHostSession(pending.Lease, approve);
        await RefreshLocalDeviceState();
        status.Text = approve ? $"已允许 {pending.DisplayCaller} 的远程连接。" : $"已拒绝 {pending.DisplayCaller} 的连接请求。";
    }

    private async Task DisconnectIncomingSession()
    {
        string? lease = activeHostSession?.Lease ?? pendingHostSession?.Lease;
        if (lease is null) return;
        // Stop this tray's process immediately even if the coordinator is unavailable.
        streaming.BlockHostLease(lease);
        await client.DisconnectHostSession(lease);
        await RefreshLocalDeviceState();
        status.Text = "已断开远端对本机的控制。";
    }

    private void RevokeLocalHost() => RevokeLocalHost(stop: true);

    private void RevokeLocalHost(bool stop)
    {
        if (closing) return;
        ++hostSnapshotVersion;
        hostRejected = true;
        ownCode.Text = "登记不可用";
        if (stop) streaming.StopHost();
        localAddress = null;
        activeHostSession = pendingHostSession = null;
        sessionGuard.Update(null);
        activeHostBar.Visible = consentBar.Visible = trayDisconnectHostItem.Visible = false;
        tray.Text = "Desk Remote";
        localHealth.Text = "本机被控身份已失效或被暂停，请检查管理后台。";
        RefreshControls();
    }

    private async Task RefreshLocalDeviceState(CancellationToken token = default)
    {
        if (!client.Registered) return;
        long version = hostSnapshotVersion;
        long revision = streaming.HostRevision;
        var source = client.HostAccess.Epoch;
        LocalDeviceInfo info;
        try { info = await client.LocalDeviceStatus(token); }
        catch (Exception error) when (HostAuthorization.Denied(error))
        {
            if (source != client.HostAccess.Epoch) return;
            if (!token.CanBeCanceled) RevokeLocalHost();
            throw;
        }
        token.ThrowIfCancellationRequested();
        if (version != hostSnapshotVersion || revision != streaming.HostRevision || source != client.HostAccess.Epoch) return;
        ApplyLocalDeviceSnapshot(info, revision);
        if (info.ActiveSession is { } active && !closing && receive.Checked && TrayHosts)
            await streaming.SwitchHostDisplay(active.DisplayIndex, active.Lease);
    }

    private void ApplyLocalDeviceSnapshot(LocalDeviceInfo info, long revision)
    {
        if (closing) return;
        ++hostSnapshotVersion;
        if (activeHostSession is not null && info.ActiveSession?.Lease != activeHostSession.Lease)
            nextHostTick = default;
        hostRejected = false;
        ownCode.Text = ClientPolicy.DisplayCode(info.Code);
        bool accepting = serviceRole == ServiceRole.HostsThisDevice || TrayHosts && receive.Checked;
        pendingHostSession = accepting ? info.PendingSession : null;
        activeHostSession = accepting ? info.ActiveSession : null;
        sessionGuard.Update(activeHostSession);
        if (TrayHosts && receive.Checked)
            streaming.ObserveHost(info.ActiveSession, peerFiles, message =>
            {
                if (!closing) status.Text = message;
            }, revision);
        else
            peerFiles.UpdateSession(null, null);

        if (pendingHostSession is { } pending)
        {
            string tag = pending.External ? "【跨组织临时协助】" : "";
            consentLabel.Text = $"{tag}收到远程连接请求：{pending.DisplayCaller}";
            consentBar.Visible = true;
            if (lastAlertedLease != pending.Lease)
            {
                lastAlertedLease = pending.Lease;
                ShowDeskWindow();
                tray.ShowBalloonTip(5000, "Desk Remote 连接请求", $"{pending.DisplayCaller} 请求远程连接此电脑。", ToolTipIcon.Info);
            }
        }
        else
        {
            consentBar.Visible = false;
            lastAlertedLease = null;
        }

        if (activeHostSession is { } active)
        {
            activeHostLabel.Text = sessionGuard.Status is { } guardStatus
                ? $"此电脑正在被远程控制：{active.DisplayCaller}\n{guardStatus}"
                : $"此电脑正在被远程控制：{active.DisplayCaller}";
            activeHostBar.Visible = true;
            trayDisconnectHostItem.Visible = true;
            string tip = $"Desk Remote · 正在被 {active.DisplayCaller} 远控";
            tray.Text = tip.Length > 63 ? tip[..63] : tip;
        }
        else
        {
            activeHostBar.Visible = false;
            trayDisconnectHostItem.Visible = false;
            tray.Text = "Desk Remote";
        }
        RefreshControls();
    }

    private static string LoginStartupMarker => Path.Combine(DeskClient.Data, "login-startup-decided");

    private static void MarkLoginStartupDecided()
    {
        try
        {
            Directory.CreateDirectory(DeskClient.Data);
            File.WriteAllText(LoginStartupMarker, DateTimeOffset.UtcNow.ToString("O"));
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            SessionGuard.Log($"Recording the start-at-login choice failed: {error.Message}");
        }
    }

    /// <summary>
    /// The installed single-file EXE has no service unless unattended access was enabled. Once this PC is bound as a
    /// host, turn on start-at-login one time so the device is still reachable after a reboot. Later choices win.
    /// </summary>
    private void ApplyDefaultLoginStartup()
    {
        loginStartupSettled = true;
        bool decided = File.Exists(LoginStartupMarker);
        bool? current = LoginStartup.Read();
        bool applied = false;
        if (ClientPolicy.EnableLoginStartupByDefault(WindowsMaintenance.RunningInstalled, WindowsMaintenance.IsManagedMsi,
                client.Registered, current, decided))
        {
            try
            {
                LoginStartup.Write(true);
                applied = true;
                launchOnLogin.Checked = true;
                if (!busy && stopStream is null)
                    status.Text = "已开启「用户登录后启动」，重启电脑后本机仍可被连接。可随时取消勾选。";
            }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException or
                System.Security.SecurityException or InvalidOperationException)
            {
                SessionGuard.Log($"Enabling start at login failed: {error.Message}");
                return;
            }
        }
        if (!decided && ClientPolicy.LoginStartupDecided(decided, current, applied)) MarkLoginStartupDecided();
    }

    private async Task RunNetworkCheck()
    {
        status.Text = "正在检测本机网络（约 10 秒）…";
        var diagnosis = await Streaming.CheckNetwork();
        if (closing) return;
        status.Text = diagnosis.LocalLooksGood ? "网络检测完成：本机网络适合直连。" : "网络检测完成，发现可能影响直连的问题。";
        MessageBox.Show(this, diagnosis.Report(), "网络检测", MessageBoxButtons.OK,
            diagnosis.LocalLooksGood ? MessageBoxIcon.Information : MessageBoxIcon.Warning);
    }

    /// <summary>
    /// Desk Remote never relays. When no direct path could be set up, check this side's network and say what to
    /// change, instead of a bare error.
    /// </summary>
    private async Task ExplainDirectFailure(string headline)
    {
        if (closing || diagnosingDirectFailure) return;
        diagnosingDirectFailure = true;
        try
        {
            status.Text = $"{headline} 正在检测本机网络…";
            var diagnosis = await Streaming.CheckNetwork();
            if (closing) return;
            status.Text = headline;
            MessageBox.Show(this, diagnosis.Report(headline), "无法直连", MessageBoxButtons.OK,
                MessageBoxIcon.Warning);
        }
        catch (Exception error)
        {
            SessionGuard.Log($"Direct-path diagnosis failed: {error.Message}");
        }
        finally { diagnosingDirectFailure = false; }
    }

    private async Task CopyDiagnostics()
    {
        string serviceState;
        try
        {
            var service = await DeskClient.Run(Path.Combine(Environment.SystemDirectory, "sc.exe"), ["query", "DeskRemoteNetwork"], 4);
            serviceState = (string.IsNullOrWhiteSpace(service.Output) ? service.Error : service.Output).Trim();
        }
        catch (TimeoutException exception) { serviceState = exception.Message; }
        string startupLog;
        try
        {
            var lines = await Installation.ReadStartupLog();
            startupLog = lines.Length > 0 ? ClientPolicy.StartupSummary(lines) : "后台启动日志为空";
        }
        catch (FileNotFoundException) { startupLog = "暂无后台启动日志"; }
        catch (IOException exception) { startupLog = $"无法读取后台启动日志（0x{exception.HResult:X8}）"; }
        catch (UnauthorizedAccessException) { startupLog = "Windows 拒绝访问后台启动日志"; }
        string networkState = await Streaming.NetworkDiagnostic();
        // Timing lines hold phase durations, a hashed session tag and fixed notes only: no address or account.
        var timing = TimingLog.Tail(Path.Combine(DeskClient.Data, "connect-timing.log"), 5)
            .Concat(TimingLog.Tail(HostServiceState.TimingPath, 5));
        SetClipboardText(string.Join(Environment.NewLine,
            [$"Desk Remote {Installation.Revision}", serviceState, networkState, startupLog, .. timing]), "组网诊断已复制。");
    }

    private async Task ImportEnrollment()
    {
        using var chooser = new OpenFileDialog { Filter = "Desk Remote 登记配置 (*.json)|*.json" };
        if (chooser.ShowDialog(this) == DialogResult.OK) await EnrollFromFile(chooser.FileName);
    }

    private async Task EnrollFromFile(string file)
    {
        if (new FileInfo(file).Length > 4096) throw new InvalidDataException("登记配置文件太大。");
        var profile = JsonSerializer.Deserialize<Enrollment>(await File.ReadAllBytesAsync(file), DeskClient.Json)
            ?? throw new InvalidDataException("无法读取登记配置。");
        if (SessionBusy || !ConfirmExternalEnrollment(profile)) return;
        await client.Enroll(profile);
        if (client.Registered) await RefreshLocalDeviceState();
        if (client.HasController) await RefreshControllerDevices();
        await RefreshVersionInfo();
        status.Text = "已登记。";
        nextHostTick = default;
    }

    private async Task Initialize()
    {
        if (SessionBusy) throw new InvalidOperationException("请先结束远程会话再进行设置或修复。");
        status.Text = "正在准备 Desk Remote…";
        await Installation.PrepareComponents();
        if (closing) return;
        if (!Installation.Ready || repairNeeded)
        {
            const string message = "Desk Remote 需要一次 Windows 管理员授权来完成设置，无需另装其他软件。";
            if (MessageBox.Show(this, message, "Desk Remote", MessageBoxButtons.OKCancel, MessageBoxIcon.Information) != DialogResult.OK)
            {
                status.Text = repairNeeded ? "已取消修复。可点击「修复组网」重新授权。" : "已取消设置。点击「完成设置」即可继续。";
                return;
            }
            await Installation.Configure();
        }
        if (closing) return;
        var lifetime = ipcCts.Token;
        try { if (!Rtc.Enabled) await Streaming.VerifyNetworkComponents(lifetime); }
        catch (NetworkServiceException) when (!closing && !repairNeeded)
        {
            status.Text = "正在等待本机组网服务就绪…";
            await Task.Delay(1200, lifetime);
            await Streaming.VerifyNetworkComponents(lifetime);
        }
        if (closing) return;
        repairNeeded = false;
        RefreshServiceRole();
        // With the unattended service installed, the managed ticket is the service's to use: enrolling here as well
        // would register this PC twice (deployment tickets are multi-use) under two different device identities.
        if (!client.Registered && serviceRole == ServiceRole.None && await Installation.Profile() is Enrollment profile)
        {
            enrollmentRetry = true;
            await client.Enroll(profile);
            enrollmentRetry = false;
        }
        // A new user may need to sign in to a different server. Don't hold the
        // sign-in and enrollment buttons behind the default server's HTTP timeout.
        var versionCheck = RefreshVersionInfo();
        if (client.Registered) await RefreshLocalDeviceState();
        if (client.HasController)
        {
            await RefreshControllerDevices();
            await versionCheck;
        }
        status.Text = client.Registered || serviceRole == ServiceRole.HostsThisDevice
            ? "本机已登记。请只把设备码和密码提供给可信的人。"
            : (client.HasController ? "已登录。可选择设备或输入对方设备码进行连接。" : "用手机号或邮箱登录，勾选绑定本机即可自动获取设备码。");
        nextHostTick = default;
    }

    private async Task ShowPassword()
    {
        if (client.Local?.LocalConnectionPassword is not { Length: >= 6 } &&
            MessageBox.Show(this, "本机没有已保存的连接密码。生成新密码会替换原密码，并断开用旧密码建立的连接。继续吗？",
                "设置连接密码", MessageBoxButtons.OKCancel, MessageBoxIcon.Warning, MessageBoxDefaultButton.Button2) != DialogResult.OK) return;
        string value = await client.GetOrCreateConnectionPassword();
        using var dialog = new Form
        {
            Text = "设置本机连接密码",
            ClientSize = new Size(465, 250),
            AutoSize = true,
            AutoSizeMode = AutoSizeMode.GrowAndShrink,
            StartPosition = FormStartPosition.CenterParent,
            FormBorderStyle = FormBorderStyle.FixedDialog,
            MaximizeBox = false,
            MinimizeBox = false,
            Font = new Font("Segoe UI", 10),
            BackColor = Color.White
        };

        var field = new TextBox
        {
            ReadOnly = true,
            Width = 195,
            Text = value,
            UseSystemPasswordChar = true,
            Font = new Font("Consolas", 11, FontStyle.Bold)
        };
        var revealBtn = new Button { Text = "显示", AutoSize = true };
        revealBtn.Click += (_, _) =>
        {
            field.UseSystemPasswordChar = !field.UseSystemPasswordChar;
            revealBtn.Text = field.UseSystemPasswordChar ? "显示" : "隐藏";
        };
        var copyBtn = new Button { Text = "复制密码", AutoSize = true };
        var randomBtn = new Button { Text = "本机随机刷新", AutoSize = true };

        var customBox = new TextBox
        {
            PlaceholderText = "输入自定义连接密码（6～32 位）",
            UseSystemPasswordChar = true,
            Width = 285
        };
        var saveCustomBtn = new Button { Text = "保存自定义密码", AutoSize = true };
        StylePrimary(saveCustomBtn);
        var feedbackLabel = new Label { AutoSize = true, MaximumSize = new Size(425, 0), ForeColor = Muted };
        var closeBtn = new Button { Text = "完成", DialogResult = DialogResult.OK, AutoSize = true };
        copyBtn.Click += (_, _) => SetClipboardText(field.Text, "已复制本机连接密码。");
        dialog.Deactivate += (_, _) =>
        {
            field.UseSystemPasswordChar = true;
            revealBtn.Text = "显示";
        };
        dialog.FormClosing += (_, args) =>
        {
            if (!randomBtn.Enabled && args.CloseReason == CloseReason.UserClosing) args.Cancel = true;
        };
        bool ConfirmChange() => MessageBox.Show(dialog,
            "更换密码后，旧密码将立即失效，使用旧密码的连接会断开。继续更换吗？", "更换连接密码",
            MessageBoxButtons.OKCancel, MessageBoxIcon.Warning, MessageBoxDefaultButton.Button2) == DialogResult.OK;

        randomBtn.Click += async (_, _) =>
        {
            if (!ConfirmChange()) return;
            randomBtn.Enabled = false;
            copyBtn.Enabled = false;
            saveCustomBtn.Enabled = false;
            try
            {
                string rotated = await client.RotateLocalConnectionPassword();
                field.Text = rotated;
                feedbackLabel.ForeColor = Accent;
                feedbackLabel.Text = client.PasswordPolicyPending
                    ? "密码已保存，网络策略正在同步。请稍候再连接。" : "已在本机重新生成随机连接密码。";
            }
            catch (Exception ex)
            {
                feedbackLabel.ForeColor = Danger;
                feedbackLabel.Text = ex.Message;
            }
            finally
            {
                randomBtn.Enabled = true;
                copyBtn.Enabled = true;
                saveCustomBtn.Enabled = true;
            }
        };

        saveCustomBtn.Click += async (_, _) =>
        {
            string trimmed = customBox.Text.Trim();
            if (trimmed.Length is < 6 or > 32)
            {
                feedbackLabel.ForeColor = Danger;
                feedbackLabel.Text = "自定义连接密码长度需在 6～32 位之间。";
                return;
            }
            if (!ConfirmChange()) return;
            randomBtn.Enabled = false;
            copyBtn.Enabled = false;
            saveCustomBtn.Enabled = false;
            try
            {
                string saved = await client.SetConnectionPassword(trimmed);
                field.Text = saved;
                customBox.Clear();
                feedbackLabel.ForeColor = Accent;
                feedbackLabel.Text = client.PasswordPolicyPending
                    ? "密码已保存，网络策略正在同步。请稍候再连接。" : "自定义连接密码已生效。";
            }
            catch (Exception ex)
            {
                feedbackLabel.ForeColor = Danger;
                feedbackLabel.Text = ex.Message;
            }
            finally
            {
                randomBtn.Enabled = true;
                copyBtn.Enabled = true;
                saveCustomBtn.Enabled = true;
            }
        };

        var root = new FlowLayoutPanel
        {
            Dock = DockStyle.Fill,
            AutoSize = true,
            Padding = new Padding(16),
            FlowDirection = FlowDirection.TopDown,
            WrapContents = false
        };
        root.Controls.Add(new Label
        {
            Text = $"本机设备码 {ownCode.Text}。连接密码可用于同一组织内的设备。跨组织或一次性连接请使用「临时协助」。",
            AutoSize = true,
            MaximumSize = new Size(425, 0),
            ForeColor = Muted
        });
        root.Controls.Add(new Label { Text = "当前本机连接密码：", AutoSize = true, Font = new Font("Segoe UI", 9.5f, FontStyle.Bold), Margin = new Padding(0, 8, 0, 2) });
        root.Controls.Add(Row(field, revealBtn, copyBtn, randomBtn));
        root.Controls.Add(new Label { Text = "自定义连接密码：", AutoSize = true, Font = new Font("Segoe UI", 9.5f, FontStyle.Bold), Margin = new Padding(0, 6, 0, 2) });
        root.Controls.Add(Row(customBox, saveCustomBtn));
        root.Controls.Add(feedbackLabel);
        root.Controls.Add(Row(closeBtn));

        dialog.Controls.Add(root);
        dialog.CancelButton = closeBtn;
        ShowAdaptive(dialog);
    }

    private async Task ShowAssistance()
    {
        var offer = await client.GenerateAssistance();
        string expiry = DateTimeOffset.FromUnixTimeMilliseconds(offer.Expires).ToLocalTime().ToString("HH:mm");
        using var dialog = new Form { Text = "临时协助", ClientSize = new Size(500, 180), StartPosition = FormStartPosition.CenterParent,
            Font = Font, FormBorderStyle = FormBorderStyle.FixedDialog, MaximizeBox = false, MinimizeBox = false };
        var field = new TextBox { ReadOnly = true, Width = 180, Text = offer.Password };
        var copy = new Button { Text = "复制设备码和临时密码", AutoSize = true };
        copy.Click += (_, _) =>
            SetClipboardText($"Desk Remote\r\n设备码 {offer.Code}\r\n临时密码 {offer.Password}\r\n有效至 {expiry}");
        var close = new Button { Text = "完成", DialogResult = DialogResult.OK, AutoSize = true };
        var root = new FlowLayoutPanel { Dock = DockStyle.Fill, FlowDirection = FlowDirection.TopDown, Padding = new Padding(14), AutoScroll = true, WrapContents = false };
        root.Controls.Add(Heading($"本机设备码  {ClientPolicy.DisplayCode(offer.Code)}"));
        root.Controls.Add(Row(new Label { Text = "临时密码", AutoSize = true, Anchor = AnchorStyles.Left }, field));
        root.Controls.Add(new Label { Text = $"仅可连接一次，有效至 {expiry}。请只分享给可信的人。", AutoSize = true, ForeColor = Muted });
        root.Controls.Add(Row(copy, close));
        dialog.Controls.Add(root);
        dialog.CancelButton = close;
        ShowAdaptive(dialog);
    }

    /// <summary>
    /// The service only stands in for this tray app when it is running and publishes that it hosts the same device.
    /// A running but unenrolled service (e.g. MSI installed without a ticket, then the user signed in here) must not
    /// silence this app's heartbeat, or the device would never come online.
    /// </summary>
    private void RefreshServiceRole()
    {
        var previous = serviceRole;
        uint serviceStatus = HostService.ServiceStatus(HostService.ServiceName);
        var state = serviceStatus == 4 ? HostServiceState.Read() : null;
        serviceRole = ClientPolicy.CanHostInTray(serviceStatus, state?.Registered)
            ? state is null ? ServiceRole.None : ServiceRole.Unregistered
            : state is not { Registered: true } ? ServiceRole.Verifying
            : !client.Registered || (string.Equals(state.Id, client.Local?.Id, StringComparison.OrdinalIgnoreCase) &&
                string.Equals(state.Server, client.HostOrigin, StringComparison.OrdinalIgnoreCase)) ? ServiceRole.HostsThisDevice
            : ServiceRole.OtherDevice;
        if (previous != serviceRole)
        {
            nextHostTick = default;
            if (!TrayHosts)
            {
                streaming.StopHost();
                peerFiles.Stop();
                localAddress = null;
            }
        }
        if (serviceRole == ServiceRole.Verifying)
            localHealth.Text = "正在确认无人值守服务状态，客户端暂不接收连接。";
        if (!client.Registered && serviceRole == ServiceRole.HostsThisDevice && state?.Code is { Length: 9 } serviceCode)
        {
            ownCode.Text = ClientPolicy.DisplayCode(serviceCode);
            localHealth.Text = "无人值守服务运行中。退出客户端后仍可按授权连接。";
        }
    }

    private async Task Poll()
    {
        // Not skipped while a modal dialog keeps `busy` set (password, account, assistance dialogs): the heartbeat
        // and session watch must continue, or the device drops offline while the user reads out its password.
        if (polling || closing || !Installation.Ready) return;
        polling = true;
        try
        {
            var previousHost = client.HostAccess.Epoch;
            client.ReloadIdentity();
            if (previousHost != client.HostAccess.Epoch)
            {
                RevokeLocalHost(stop: false);
                nextHostTick = default;
            }
            if (!loginStartupSettled && client.Registered) ApplyDefaultLoginStartup();
            var previousRole = serviceRole;
            RefreshServiceRole();
            if (previousRole != serviceRole || !client.Registered && serviceRole == ServiceRole.HostsThisDevice) RefreshControls();
            if (!client.Registered && !client.HasController) return;
            var now = DateTimeOffset.UtcNow;
            if (now >= nextHostTick || (TrayHosts && receive.Checked && observedHostGeneration != streaming.HostGeneration))
            {
                observedHostGeneration = streaming.HostGeneration;
                nextHostTick = now.AddSeconds(14);
                // An expired controller login must not suppress the independent host heartbeat.
                if (client.Registered)
                {
                    try { await UpdateHostHealth(serviceRole); }
                    catch (Exception error) when (HostAuthorization.Denied(error)) { RevokeLocalHost(); }
                }
                if (client.HasController) await RefreshControllerDevices();
            }
        }
        catch (Exception exception)
        {
            if (!busy && !closing && stopStream is null)
                status.Text = exception is DeskApiException api ? ClientPolicy.ConnectionHint(api.Code) ?? api.Message :
                    "设备状态暂时无法更新，将自动重试。请检查网络或点击「重新检查」。";
        }
        finally { polling = false; }
    }

    private async Task UpdateHostHealth(ServiceRole role)
    {
        if (handingOverToService || hostRejected) return;
        if (role == ServiceRole.Verifying) return;
        if (role is ServiceRole.HostsThisDevice or ServiceRole.OtherDevice)
        {
            streaming.StopHost();
            peerFiles.Stop();
            localAddress = null;
            localHealth.Text = role == ServiceRole.HostsThisDevice
                ? "无人值守服务运行中。退出客户端后仍可按授权连接。"
                : "无人值守服务正在托管另一份设备登记，已保留原身份。请联系管理员核对服务和设备。";
            RefreshControls();
            return;
        }
        if (Rtc.Enabled)
        {
            // The media process starts with each session, so being ready needs nothing beyond the person's consent.
            localHealth.Text = receive.Checked ? "本机可接收连接" : "接收连接已关闭";
            if (!receive.Checked) streaming.StopHost();
            RefreshControls();
            await client.Heartbeat(receive.Checked ? null : "receive-disabled", null, displays: DeskClient.ScreenInventory());
            return;
        }
        string? issue = "receive-disabled";
        string? address = null;
        string? failure = null;
        if (receive.Checked)
        {
            try
            {
                address = await streaming.Join(forController: false);
                if (!closing && receive.Checked && TrayHosts)
                {
                    await streaming.StartHost(address);
                    issue = await streaming.HostIssue(address);
                }
            }
            catch (Exception exception) when (HostAuthorization.Denied(exception)) { throw; }
            catch (Exception exception) when (HostAuthorization.Transient(exception) &&
                activeHostSession is not null && localAddress is not null)
            {
                // The independent expiry timer and direct path watcher still bound this session.
                localHealth.Text = "协调服务暂时不可达，正在复核会话。";
                return;
            }
            catch (Exception exception)
            {
                if (exception is NetworkServiceException) repairNeeded = true;
                issue = address is null ? "network" : "stream";
                failure = exception.Message;
            }
        }
        if (!TrayHosts) return;
        if (closing || !receive.Checked || address is null)
        {
            streaming.StopHost();
            address = null;
        }
        if (closing || hostRejected) return;
        if (!receive.Checked) issue = "receive-disabled";
        localAddress = address;
        localHealth.Text = issue switch
        {
            null => "本机可接收连接",
            "receive-disabled" => "接收连接已关闭",
            "network" => "等待组网",
            "starting" => "正在启动串流服务",
            "capture" => "画面采集或编码未就绪",
            _ => "串流服务未就绪"
        };
        if (issue is "starting" or "stream")
        {
            if (recoveryChecks < (issue == "starting" ? 23 : 6)) { recoveryChecks++; nextHostTick = default; }
        }
        else recoveryChecks = 0;
        if (failure != null) localHealth.Text += " · " + failure;
        RefreshControls();
        bool p2pFiles = streaming.EnsureHostFiles(peerFiles, address);
        await client.Heartbeat(issue, address, unattended: false, displays: DeskClient.ScreenInventory(), encoders: streaming.Encoders,
            p2pFiles: p2pFiles);
        if (issue == "starting" && address is { } starting)
        {
            // Same as the service: report a finished encoder probe at once instead of on a later timer tick.
            string? settled = await HostReadiness.AwaitStart(issue, () => streaming.StartingIssue(starting), CancellationToken.None);
            if (settled != issue && !closing && receive.Checked && TrayHosts && !hostRejected && localAddress == address)
            {
                localHealth.Text = settled is null ? "本机可接收连接" : localHealth.Text;
                await client.Heartbeat(settled, address, unattended: false, displays: DeskClient.ScreenInventory(),
                    encoders: streaming.Encoders, p2pFiles: streaming.EnsureHostFiles(peerFiles, address));
            }
        }
    }

    private async Task RefreshControllerDevices()
    {
        // Polling can finish after logout, or while a different account is signing in.
        string? key = client.Local?.ControllerKey;
        string? origin = client.ControllerOrigin;
        if (key is null || origin is null) return;
        try
        {
            var latest = await client.Devices();
            if (closing || client.Local?.ControllerKey != key || client.ControllerOrigin != origin) return;
            bool recovered = controllerRejected || devicesUnavailable;
            controllerRejected = devicesUnavailable = false;
            UpdateDevices(latest);
            if (recovered) RefreshControls();
        }
        catch (Exception error)
        {
            if (closing || client.Local?.ControllerKey != key || client.ControllerOrigin != origin) return;
            devicesUnavailable = true;
            if (error is DeskApiException api && ClientPolicy.ControllerRejected(api.Code))
            {
                controllerRejected = true;
                password.Clear();
                UpdateDevices([]);
            }
            RefreshControls();
            throw;
        }
    }

    private void UpdateDevices(Device[] latest)
    {
        if (current.SequenceEqual(latest)) return;
        if (closing) return;
        current = latest;
        UpdateDeviceFilter();
    }

    private void UpdateDeviceFilter()
    {
        string query = search.Text.Trim();
        string codeQuery = string.Concat(query.Where(c => !char.IsWhiteSpace(c)));
        bool searchCode = codeQuery.Length > 0 && codeQuery.All(char.IsAsciiDigit);
        var matches = current.Where(device => device.Name.Contains(query, StringComparison.CurrentCultureIgnoreCase) ||
            (searchCode && device.Code?.Contains(codeQuery, StringComparison.Ordinal) == true)).ToArray();
        string? selected = (devices.SelectedItem as Entry)?.Device.Id;
        int first = devices.TopIndex;
        var firstVisible = first >= 0 && first < devices.Items.Count ? (devices.Items[first] as Entry)?.Device.Id : null;
        devices.BeginUpdate();
        try
        {
            if (devices.Items.Cast<Entry>().Select(entry => entry.Device.Id).SequenceEqual(matches.Select(device => device.Id)))
            {
                for (int index = 0; index < matches.Length; index++)
                {
                    if (((Entry)devices.Items[index]).Device != matches[index])
                        devices.Items[index] = new Entry(matches[index]);
                }
            }
            else
            {
                devices.Items.Clear();
                devices.Items.AddRange(matches.Select(device => new Entry(device)).ToArray());
            }
            if (selected is not null) devices.SelectedIndex = Array.FindIndex(matches, device => device.Id == selected);
            int top = Array.FindIndex(matches, device => device.Id == firstVisible);
            if (top >= 0) devices.TopIndex = top;
        }
        finally { devices.EndUpdate(); }
        RefreshControls();
    }

    private void ConfigureActiveSessionToolbar(StreamLease session)
    {
        activeOutgoingSession = session;
        ShowSessionControls(session.Controls ?? new SessionControls());
        transferLabel.Text = "可拖入文件直连发送，对方发来的文件会自动接收";
        transferBar.Value = 0;
        updatingDisplayCombo = true;
        try
        {
            sessionDisplaySelect.Items.Clear();
            if (session.Displays is { Length: > 1 } list)
            {
                foreach (var d in list) sessionDisplaySelect.Items.Add(d);
                int idx = Array.FindIndex(list, d => d.Index == session.DisplayIndex);
                sessionDisplaySelect.SelectedIndex = idx >= 0 ? idx : 0;
                sessionDisplaySelect.Visible = true;
            }
            else
            {
                sessionDisplaySelect.Visible = false;
            }
        }
        finally
        {
            updatingDisplayCombo = false;
        }
    }

    private async Task Connect(string? deviceID)
    {
        if (stopStream is not null) throw new InvalidOperationException("请等待上一次远程连接结束。");
        switch (CurrentStep)
        {
            case ConnectStep.Upgrade: await ApplyUpdate(); return;
            case ConnectStep.Repair:
            case ConnectStep.Setup: await Initialize(); return;
            case ConnectStep.SignIn:
                await ManageControllerAccount();
                if (CurrentStep == ConnectStep.Connect && ClientPolicy.DeviceCode(code.Text) is not null)
                    password.Focus();
                return;
        }
        string remoteCode = ClientPolicy.DeviceCode(code.Text) ?? "";
        string remotePassword = deviceID is null ? password.Text.Trim() : "";
        if (deviceID is null)
        {
            string? own = client.HostOrigin == client.ControllerOrigin ? ownCode.Text : null;
            if (ClientPolicy.TargetIssue(remoteCode, own, remotePassword) is { } issue)
            {
                status.Text = issue;
                if (remoteCode.Length == 0 || remoteCode == ClientPolicy.DeviceCode(own)) code.Focus();
                else password.Focus();
                return;
            }
        }
        else if (current.FirstOrDefault(d => d.Id == deviceID) is not { Status: "ready", Occupied: false } target ||
            devicesUnavailable || IsSelf(target))
            throw new InvalidOperationException("所选设备不可连接，请选择其他在线设备。");
#if DESK_RTC2
        if (!RtcViewer.Available)
        {
            // Continue in the browser. The page asks for the password itself; it is never put into a link.
            var page = new Uri(DeskClient.SecureServer(client.ControllerOrigin!), "mobile" + (remoteCode.Length > 0 ? "#code=" + remoteCode : ""));
            Process.Start(new ProcessStartInfo(page.AbsoluteUri) { UseShellExecute = true })?.Dispose();
            status.Text = "本机缺少 WebView2 组件，已在浏览器中打开网页远控。";
            return;
        }
#endif
        password.Clear();
        sessionQuality = SelectedQuality;
        manualDisconnect = false;
        var stop = stopStream = new CancellationTokenSource();
        StreamLease? session = null;
        string? startupFailure = null;
        bool monitoring = false;
        // Measured from the click. The summary is written once, by whichever of the player or a failure ends it.
        var timeline = new ConnectTimeline("controller", "windows");
        timeline.Completed += RecordTiming;
        try
        {
            RefreshControls();
            status.Text = "正在建立直连通道…";
            var delay = reconnectAfter - Environment.TickCount64;
            if (delay > 0)
            {
                status.Text = "正在等待上一轮串流释放…";
                await Task.Delay(TimeSpan.FromMilliseconds(delay), stop.Token);
            }
            var origin = client.ControllerOrigin;
            var controller = client.Local?.ControllerKey;
            session = await StreamLifecycle.Acquire(
                async token =>
                {
                    if (!Rtc.Enabled) await streaming.Join(forController: true, token: token);
                    timeline.Mark("network");
                },
                () =>
                {
                    status.Text = "正在验证设备访问权限…";
                    if (origin != client.ControllerOrigin || controller != client.Local?.ControllerKey)
                        throw new InvalidOperationException("连接账号已变更，请重新连接。");
                    return client.Acquire(deviceID, remoteCode, remotePassword, quality: sessionQuality);
                },
                grant => session = grant, stop.Token,
                seconds => status.Text = $"正在等待远端串流服务就绪（已等候 {seconds} 秒）");
            stop.Token.ThrowIfCancellationRequested();
            if (session.State == "pending")
            {
                waitingForRemoteConsent = true;
                status.Text = "等待对方在电脑上确认连接…";
                RefreshControls();
                try
                {
                    using var deadline = CancellationTokenSource.CreateLinkedTokenSource(stop.Token);
                    deadline.CancelAfter(TimeSpan.FromSeconds(75));
                    StreamLease approved;
                    try { approved = await client.WaitForConsent(session.Lease, deadline.Token); }
                    catch (OperationCanceledException) when (!stop.IsCancellationRequested && deadline.IsCancellationRequested)
                    {
                        throw new TimeoutException("等待远端确认超时，请重新连接。");
                    }
                    stop.Token.ThrowIfCancellationRequested();
                    if (approved.Lease != session.Lease) throw new InvalidDataException("远端确认与本次连接不匹配。");
                    session = approved;
                }
                finally
                {
                    waitingForRemoteConsent = false;
                    RefreshControls();
                }
            }
            timeline.Bind(session.Lease);
            timeline.Mark("lease");
            _ = StreamLifecycle.KeepAlive(
                token => client.Renew(session.Lease, token),
                TransientSessionError,
                error =>
                {
                    if (stopStream != stop || stop.IsCancellationRequested) return;
                    startupFailure = $"会话已断开：{error.Message}";
                    if (!closing) status.Text = startupFailure;
                    stop.Cancel();
                }, stop.Token);
#if DESK_RTC2
            monitoring = true;
            _ = ShowRemoteDesktop(session, RemoteName(deviceID, remoteCode), stop, timeline, () => startupFailure);
            return;
#else
            player = await streaming.OpenStream(session, sessionQuality, stage => status.Text = stage, stop.Token, timeline);
            stop.Token.ThrowIfCancellationRequested();
            ConfigureActiveSessionToolbar(session);
            adaptCts = CancellationTokenSource.CreateLinkedTokenSource(stop.Token);
            var token = adaptCts.Token;
            ShowStreamInfo();
            status.Text = "播放器已打开，等待确认远程画面。";
            _ = WatchDirectPath(session, token);
            _ = ReportStreamPath(session, token);
            _ = WatchSessionEvents(session, token);
            // A player can exit synchronously (including when an unsupported option was supplied).
            // Hand over ownership last: MonitorStream may already have disposed the session on return.
            monitoring = true;
            _ = MonitorStream(player, session, stop);
#endif
        }
        catch (Exception) when (stop.IsCancellationRequested)
        {
            if (!closing) status.Text = startupFailure ?? "已取消远程连接请求。";
        }
        finally
        {
            if (!monitoring)
            {
                timeline.Finish(stop.IsCancellationRequested && startupFailure is null ? "cancelled" : "failed");
                stop.Cancel();
                adaptCts?.Dispose();
                adaptCts = null;
                if (player is { } failed) KillQuietly(failed);
                player = null;
                activeOutgoingSession = null;
                await ReleaseOutgoing(session?.Lease, stop);
            }
        }
    }

#if DESK_RTC2
    private string RemoteName(string? deviceID, string remoteCode) =>
        current.FirstOrDefault(d => d.Id == deviceID)?.Name ?? $"设备 {ClientPolicy.DisplayCode(remoteCode)}";

    /// <summary>Shows the approved session until either side ends it, then gives the device back.</summary>
    private async Task ShowRemoteDesktop(StreamLease session, string name, CancellationTokenSource stop,
        ConnectTimeline timeline, Func<string?> failure)
    {
        string? outcome = null;
        try
        {
            activeOutgoingSession = session;
            var view = new RtcView(Guid.Parse(session.Lease).ToString("D"), name, session.Stun ?? [], session.RtcFileMB ?? 0);
            viewer = new RtcViewer(view, (sent, after, messages, token) =>
                client.ExchangeSignals(false, session.Lease, sent, after, messages, token));
            viewer.Icon = Icon;
            viewer.Pictured += () =>
            {
                timeline.Mark("frame");
                timeline.Finish("frame");
                if (!closing) status.Text = $"正在远程控制 {name}。";
            };
            using var ending = stop.Token.Register(() => viewer?.End(), useSynchronizationContext: true);
            RefreshControls();
            status.Text = $"正在连接 {name}…";
            viewer.Show();
            await viewer.Open(Path.Combine(DeskClient.Data, "WebView"));
            timeline.Mark("player");
            outcome = await viewer.Ended;
        }
        catch (Exception) when (stop.IsCancellationRequested) { }
        catch (Exception error) { outcome = $"无法显示远程画面：{error.Message}"; }
        finally
        {
            timeline.Finish(outcome is null ? "ended" : "failed");
            var closed = viewer;
            viewer = null;
            if (closed is { IsDisposed: false }) closed.Dispose();
            if (!closing) status.Text = failure() ?? outcome ?? "已断开远程连接。";
            stop.Cancel();
            activeOutgoingSession = null;
            await ReleaseOutgoing(session.Lease, stop);
        }
    }
#endif

    /// <summary>One line per connection, for "复制组网诊断" and scripts/interop/connect-timing.py.</summary>
    private static void RecordTiming(string line)
    {
        SessionGuard.Log(line);
        try { TimingLog.Append(Path.Combine(DeskClient.Data, "connect-timing.log"), line); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            SessionGuard.Log($"Recording connection timing failed: {error.Message}");
        }
    }

    private async Task MonitorStream(StreamPlayer process, StreamLease session, CancellationTokenSource stop)
    {
        StreamPlayer current = process;
        var adaptation = new StreamAdaptation(sessionQuality, session.Stream);
        VideoEvidence signal = VideoEvidence.Unknown;
        try
        {
            while (true)
            {
                signal = await current.Observe(observed =>
                {
                    if (closing || player != current || stop.IsCancellationRequested) return;
                    status.Text = observed == VideoEvidence.Rendering
                        ? "播放器已报告渲染过视频帧。"
                        : "已收到视频流，尚未确认渲染画面。";
                }, stop.Token, switchProfile: () => streaming.LastProfile is { } profile &&
                    adaptation.Next(profile, current.Downshift()) is not null);
                stop.Token.ThrowIfCancellationRequested();
                if (closing || activeOutgoingSession?.Lease != session.Lease || player != current) return;
                var cause = current.Downshift();
                if (cause != DownshiftCause.None && streaming.LastProfile is { } selected &&
                    adaptation.Next(selected, cause) is not null)
                {
                    var next = await streaming.Downshift(adaptation, session, current, cause,
                        message => status.Text = message, stop.Token);
                    if (next is not null)
                    {
                        if (closing || stop.IsCancellationRequested || stopStream != stop ||
                            activeOutgoingSession?.Lease != session.Lease)
                        {
                            KillQuietly(next);
                            return;
                        }
                        current.Dispose();
                        current = player = next;
                        ShowStreamInfo();
                        status.Text = "已自动降低一档，正在等待确认远程画面。";
                        continue;
                    }
                }
                // Loss may have cleared between the sample and the preflight.
                if (!current.HasExited && StreamPlayer.Failure(signal) is null) continue;
                break;
            }
            if (!closing && !stop.IsCancellationRequested)
                status.Text = StreamPlayer.Failure(signal) ?? StreamPlayer.ExitMessage(signal, current.ExitCode);
        }
        catch (OperationCanceledException) when (stop.IsCancellationRequested) { }
        catch (Exception exception) { if (!closing) status.Text = $"会话已断开：{exception.Message}"; }
        finally
        {
            stop.Cancel();
            adaptCts?.Cancel();
            adaptCts?.Dispose();
            adaptCts = null;
            transferCts?.Cancel();
            uploadQueue.Clear();
            pendingUpload = null;
            handledOffers.Clear();
            KillQuietly(current);
            if (player is { } other && other != current) KillQuietly(other);
            player = null;
            streamInfoLabel.Text = "";
            activeOutgoingSession = null;
            await ReleaseOutgoing(session.Lease, stop);
        }
    }

    private static bool TransientSessionError(Exception error) =>
        error is HttpRequestException or TaskCanceledException or DeskApiException { StatusCode: >= 500 or 408 or 429 };

    private async Task ReleaseOutgoing(string? lease, CancellationTokenSource stop)
    {
        if (!closing) RefreshControls();
        bool released = lease is null || await StreamLifecycle.Release(token => client.Release(lease, token), TransientSessionError);
        if (lease is not null) reconnectAfter = Environment.TickCount64 + (released ? 1000 : 3000);
        stopStream = null;
        stop.Dispose();
        if (closeAfterRelease && !releasingHost) Close();
        else if (!closing)
        {
            if (manualDisconnect) status.Text = "本机已断开远程连接。";
            if (!released) status.Text += " 未确认远端已释放会话，若设备仍被占用请稍后重试。";
            RefreshControls();
        }
    }

    private static void KillQuietly(StreamPlayer process)
    {
        try { if (!process.HasExited) process.Kill(); }
        catch (InvalidOperationException) { }
        catch (System.ComponentModel.Win32Exception) { }
        process.Dispose();
    }

    private void ShowStreamInfo()
    {
        streamInfoLabel.Text = streaming.LastProfile is { } profile && streaming.LastPath is { } path
            ? $"线路：{StreamProfiles.Describe(profile, path)} · {profile.BitrateKbps / 1000.0:0.#} Mbps"
            : "";
    }

    // Probe independently from stream tuning. A slow server response must never postpone a path check.
    private async Task WatchDirectPath(StreamLease session, CancellationToken token)
    {
        try
        {
            while (!token.IsCancellationRequested)
            {
                await Task.Delay(TimeSpan.FromSeconds(3), token);
                var path = await Streaming.RequireDirect(session.Address!, token: token);
                token.ThrowIfCancellationRequested();
                if (activeOutgoingSession?.Lease != session.Lease) return;
                streaming.RecordPath(path);
                ShowStreamInfo();
            }
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
        catch (Exception error)
        {
            if (token.IsCancellationRequested || activeOutgoingSession?.Lease != session.Lease) return;
            if (error is NetworkServiceException) repairNeeded = true;
            if (!closing) status.Text = $"会话已断开：{error.Message}";
            // Renew may still be in flight. Stop video and both transfer directions before waiting for release.
            transferCts?.Cancel();
            adaptCts?.Cancel();
            stopStream?.Cancel();
            try { if (player is { HasExited: false } running) running.Kill(); }
            catch (Exception stopError) when (stopError is InvalidOperationException or System.ComponentModel.Win32Exception)
            {
                SessionGuard.Log($"Stopping the player failed: {stopError.Message}");
            }
            if (DirectFailure.Explains(error)) await ExplainDirectFailure($"会话已断开：{error.Message}");
        }
    }

    // The path endpoint records the actual tier; it is not player feedback.
    // A normal direct-path response must never undo a local downshift.
    private async Task ReportStreamPath(StreamLease session, CancellationToken token)
    {
        while (!token.IsCancellationRequested && streaming.LastPath is { Direct: true } path)
        {
            try
            {
                await client.ReportStreamPath(session.Lease, "direct", streaming.LastProfile?.Tier,
                    path.LatencyMs, sessionQuality, token);
            }
            catch (OperationCanceledException) when (token.IsCancellationRequested) { return; }
            catch (DeskApiException error) when (error.Code == "DIRECT_REQUIRED" ||
                error.StatusCode is 401 or 403 or 404 or 409 or 410)
            {
                if (!token.IsCancellationRequested && activeOutgoingSession?.Lease == session.Lease)
                {
                    if (!closing) status.Text = error.Code == "DIRECT_REQUIRED"
                        ? "未能保持直连，会话已结束。请检查两端网络后重试。" : "远程会话已结束。";
                    stopStream?.Cancel();
                    if (error.Code == "DIRECT_REQUIRED") await ExplainDirectFailure(status.Text);
                }
                return;
            }
            catch (Exception error) { SessionGuard.Log($"Stream path report failed: {error.Message}"); }
            await Task.Delay(TimeSpan.FromSeconds(15), token)
                .ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing | ConfigureAwaitOptions.ContinueOnCapturedContext);
        }
    }

    private sealed record Entry(Device Device)
    {
        public override string ToString()
        {
            string availability = Device.Occupied && Device.Status == "ready"
                ? "正在使用"
                : Device.StatusDetail ?? (Device.Status == "ready" ? "可连接" : "不可用");
            string unattendedBadge = Device.Unattended ? " [无人值守]" : "";
            string screensBadge = Device.Displays is { Length: > 1 } list ? $" [{list.Length}屏]" : "";
            return $"{Device.Name}{unattendedBadge}{screensBadge}    {Device.Code}    {availability}";
        }
    }
}
