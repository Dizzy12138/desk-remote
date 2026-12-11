using System.Diagnostics;
using System.IO.Pipes;
using System.Text;
using System.Text.Json;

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
        if (args.Length == 2 && string.Equals(args[0], "--install-machine-identity", StringComparison.OrdinalIgnoreCase))
        {
            // Elevated helper launched by InstallUnattendedService; exit code reports success.
            try
            {
                DeskClient.InstallMachineIdentity(args[1]);
                Environment.ExitCode = 0;
            }
            catch (Exception error)
            {
                Console.Error.WriteLine(error.Message);
                Environment.ExitCode = 1;
            }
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
            ForwardToRunningInstance(launchUri ?? "ACTIVATE");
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
    private readonly Button pushClipboardButton;
    private readonly Button pullClipboardButton;
    private readonly Button sendFileButton;
    private readonly Button receiveFileButton;
    private readonly CheckBox privacyCheck = new() { Text = "隐私屏（被控端黑屏）", AutoSize = true, Anchor = AnchorStyles.Left };
    private readonly CheckBox blockInputCheck = new() { Text = "屏蔽对方键鼠", AutoSize = true, Anchor = AnchorStyles.Left };
    private readonly CheckBox lockOnEndCheck = new() { Text = "断开后锁屏", AutoSize = true, Anchor = AnchorStyles.Left };
    private readonly Button lockNowButton;
    private readonly ProgressBar transferBar = new() { Width = 180, Height = 18, Maximum = 1000, Visible = false, Anchor = AnchorStyles.Left };
    private readonly Button transferActionButton;
    private readonly Label transferLabel = new() { AutoSize = true, Anchor = AnchorStyles.Left, Text = "可将文件拖到此窗口发送给远端" };
    private readonly Label streamInfoLabel = new() { AutoSize = true, Anchor = AnchorStyles.Left };

    private readonly Label ownCode = new() { AutoSize = true, Text = "未登记", Anchor = AnchorStyles.Left };
    private readonly Label localHealth = new() { AutoSize = true, Text = "等待完成设置", Anchor = AnchorStyles.Left };
    private readonly Label status = new() { AutoSize = true, Text = "准备就绪。", Margin = new Padding(3, 8, 3, 8) };
    private readonly TextBox code = new() { PlaceholderText = "9 位设备码", Width = 135, AccessibleName = "远程设备码" };
    private readonly TextBox password = new() { PlaceholderText = "连接密码 / 临时密码", UseSystemPasswordChar = true, Width = 160 };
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
    private readonly Button copyCode;
    private readonly NotifyIcon tray = new() { Text = "Desk Remote" };
    private readonly ToolStripMenuItem trayDisconnectHostItem;

    private Device[] current = [];
    private UpdateInfo? latestUpdate;
    private HostSessionInfo? pendingHostSession;
    private HostSessionInfo? activeHostSession;
    private StreamLease? activeOutgoingSession;
    private int lastClipboardSeq;
    private bool updatingDisplayCombo;
    private string? lastAlertedLease;
    private bool polling;
    private bool enrollmentRetry;
    private bool repairNeeded;
    private bool busy;
    private bool urgentBusy;
    private bool waitingForRemoteConsent;
    private bool closing;
    private bool closeAfterRelease;
    private bool exitRequested;
    private volatile bool hostSseConnected;

    /// <summary>What the unattended SYSTEM service does for this PC, refreshed by <see cref="RefreshServiceRole"/>.</summary>
    private enum ServiceRole { None, Unregistered, HostsThisDevice, OtherDevice }
    private ServiceRole serviceRole;
    private bool handingOverToService;
    private HostServiceState? serviceState;
    private DateTimeOffset nextHostTick;
    private DateTimeOffset nextSessionWatchTick;
    private string? localAddress;
    private Process? player;
    private CancellationTokenSource? stopStream;

    // Host side: applies privacy screen / input blocking / lock-on-end pushed by the controller.
    private readonly SessionGuard sessionGuard;
    // Host side: direct (mesh) file port 47900, open only while this app (not the service) hosts and reports it.
    private readonly PeerFileServer peerFiles;
    private readonly HashSet<string> relayedOffers = new(StringComparer.Ordinal);

    // Controller side: offered files handed to the relay after the direct download failed, by SHA-256; the relay's
    // file-transferred event finishes them into the same target (resuming the partial file).
    private sealed record PendingRelay(string Lease, string Name, long Size, string Target);
    private readonly Dictionary<string, PendingRelay> relayRequested = new(StringComparer.Ordinal);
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
    private Task<Process?>? playerRestart;
    private DateTimeOffset lastPlayerRestart;

    internal DeskWindow(string? launchUri = null)
    {
        initialLaunchUri = launchUri;
        streaming = new(client);
        peerFiles = new PeerFileServer(
            receiveDirectory: () => Directory.CreateDirectory(ReceivedFilesDirectory).FullName,
            targetPath: DeskClient.AvailableFilePath,
            log: SessionGuard.Log,
            onReceived: OnPeerFileReceived);
        sessionGuard = new SessionGuard(() => hostSseConnected, message =>
        {
            if (closing) return;
            status.Text = message;
            tray.ShowBalloonTip(5000, "Desk Remote", message, ToolTipIcon.Info);
        });
        Text = $"Desk Remote v{Installation.Revision}";
        StartPosition = FormStartPosition.CenterScreen;
        ClientSize = new Size(970, 665);
        MinimumSize = new Size(820, 585);
        AutoScaleMode = AutoScaleMode.Dpi;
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
        controllerAccountButton = MakeButton("登录 / 注册账号", ManageControllerAccount);
        setup = MakeButton("完成 Desk Remote 设置", Initialize);
        copyDiagnostics = MakeButton("复制组网诊断", CopyDiagnostics);
        generate = MakeButton("连接密码", ShowPassword);
        assistance = MakeButton("临时协助", ShowAssistance);
        enableUnattendedButton = MakeButton("启用无人值守服务", EnableUnattendedServiceMode);
        copyCode = MakeButton("复制设备码", () => { Clipboard.SetText(ownCode.Text); return Task.CompletedTask; });
        connect = MakeButton("连接", () => Connect(null));
        connectAssigned = MakeButton("连接所选设备", () => Connect((devices.SelectedItem as Entry)?.Device.Id));
        disconnect = MakeButton("断开", () => { stopStream?.Cancel(); return Task.CompletedTask; });

        pushClipboardButton = MakeButton("发送剪贴板", PushLocalClipboardToRemote);
        pullClipboardButton = MakeButton("拉取剪贴板", PullRemoteClipboardToLocal);
        sendFileButton = MakeButton("发送文件…", SendFileToRemoteSession);
        receiveFileButton = MakeButton("接收远端文件", ReceiveLatestFileFromRemoteSession);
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
            sessionDisplaySelect, pushClipboardButton, pullClipboardButton, sendFileButton, receiveFileButton));
        toolsLayout.Controls.Add(Row(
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
            Dock = DockStyle.Fill, Padding = new Padding(18), ColumnCount = 1, RowCount = 5,
        };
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
        content.Controls.Add(Row(setup, enrollLinkButton, enroll, controllerAccountButton, copyDiagnostics));

        var banners = new FlowLayoutPanel
        {
            Dock = DockStyle.Fill, AutoSize = true, FlowDirection = FlowDirection.TopDown, WrapContents = false, Margin = Padding.Empty
        };
        banners.Controls.AddRange([updateBar, consentBar, activeHostBar, sessionToolsBar]);
        content.Controls.Add(banners);

        var workspace = new TableLayoutPanel { Dock = DockStyle.Fill, ColumnCount = 2, RowCount = 1, Margin = Padding.Empty };
        workspace.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        workspace.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, 340));
        content.Controls.Add(workspace);

        var devicePanel = new TableLayoutPanel
        {
            Dock = DockStyle.Fill, ColumnCount = 1, RowCount = 3, BackColor = Color.White,
            Padding = new Padding(14), Margin = new Padding(0, 0, 12, 0), BorderStyle = BorderStyle.FixedSingle,
        };
        devicePanel.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        devicePanel.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
        devicePanel.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        devicePanel.Controls.Add(Row(Heading("我可控制的设备"), search));
        devices.BorderStyle = BorderStyle.None;
        devicePanel.Controls.Add(devices);
        devicePanel.Controls.Add(Row(connectAssigned, disconnect));
        workspace.Controls.Add(devicePanel, 0, 0);

        var sidebar = new TableLayoutPanel { Dock = DockStyle.Fill, ColumnCount = 1, RowCount = 3, Margin = Padding.Empty };
        sidebar.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        sidebar.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        sidebar.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
        workspace.Controls.Add(sidebar, 1, 0);
        code.Width = password.Width = 280;
        code.Font = new Font("Consolas", 12);
        ownCode.Font = new Font("Consolas", 20, FontStyle.Bold);
        localHealth.ForeColor = Muted;
        localHealth.MaximumSize = new Size(280, 0);
        StylePrimary(connect);
        sidebar.Controls.Add(Card("按设备码连接", Row(code), Row(password), Row(quality, connect)));
        sidebar.Controls.Add(Card("本机被控", Row(ownCode, copyCode), Row(localHealth), Row(receive), Row(assistance, generate), Row(enableUnattendedButton)));

        status.ForeColor = Muted;
        content.Controls.Add(status);
        Controls.Add(content);

        var trayMenu = new ContextMenuStrip();
        trayMenu.Items.Add("打开 Desk Remote", null, (_, _) => ShowDeskWindow());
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
        devices.DoubleClick += (_, _) => connectAssigned.PerformClick();
        search.TextChanged += (_, _) => UpdateDeviceFilter();
        code.TextChanged += (_, _) =>
        {
            string digits = string.Concat(code.Text.Where(char.IsAsciiDigit).Take(9));
            if (code.Text != digits)
            {
                code.Text = digits;
                code.SelectionStart = digits.Length;
            }
            RefreshControls();
        };
        password.TextChanged += (_, _) => RefreshControls();
        password.KeyDown += (_, args) =>
        {
            if (args.KeyCode != Keys.Enter) return;
            args.SuppressKeyPress = true;
            connect.PerformClick();
        };
        receive.CheckedChanged += (_, _) => { nextHostTick = default; };
        timer.Tick += async (_, _) => await Poll();
        Shown += async (_, _) =>
        {
            Installation.EnsureProtocolRegistered();
            tray.Visible = true;
            _ = ListenForForwardedLinks(ipcCts.Token);
            _ = RunHostEventLoop(ipcCts.Token);
            await Execute(Initialize);
            if (!string.IsNullOrWhiteSpace(initialLaunchUri))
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
            if (args.CloseReason == CloseReason.UserClosing && !exitRequested &&
                Installation.Ready && client.Registered && receive.Checked)
            {
                args.Cancel = true;
                Hide();
                return;
            }
            closing = true;
            ipcCts.Cancel();
            timer.Stop();
            streaming.StopHost();
            peerFiles.Stop();
            if ((player is { HasExited: false } || waitingForRemoteConsent) && !closeAfterRelease)
            {
                args.Cancel = true;
                closeAfterRelease = true;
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
            try
            {
                await client.WatchHostEvents(
                    onEvent: async envelope =>
                    {
                        backoffSeconds = 1;
                        if (!IsDisposed && !closing)
                        {
                            // Controls are owned by this tray app in both normal and unattended (service) mode.
                            var pushedControls = envelope.Type == "controls-changed" &&
                                envelope.Lease == envelope.LocalDevice.ActiveSession?.Lease ? envelope.Controls : null;
                            bool lockRequested = envelope.Type == "lock-requested";
                            BeginInvoke(() =>
                            {
                                ApplyLocalDeviceSnapshot(envelope.LocalDevice, pushedControls);
                                if (lockRequested) sessionGuard.LockNow(envelope.Lease);
                            });
                        }
                        if (serviceRole != ServiceRole.HostsThisDevice)
                        {
                            if ((envelope.DisplayIndex ?? envelope.LocalDevice.ActiveSession?.DisplayIndex) is int targetDisplay &&
                                receive.Checked && localAddress is not null)
                            {
                                try { await streaming.SwitchHostDisplay(targetDisplay); }
                                catch (Exception error) { SessionGuard.Log($"Display switch failed: {error.Message}"); }
                            }
                            if (envelope.PairingJob is { } job && receive.Checked && localAddress is not null)
                            {
                                try { await streaming.AcceptPairing(job); }
                                catch (Exception error) { SessionGuard.Log($"Pairing failed: {error.Message}"); }
                            }
                        }
                        if ((envelope.Lease ?? envelope.LocalDevice.ActiveSession?.Lease) is { } activeLease)
                        {
                            if (envelope.Type == "clipboard-updated" && envelope.Direction == "controller-to-host")
                            {
                                try
                                {
                                    var clip = await client.PullClipboard(activeLease, asHost: true);
                                    if (!string.IsNullOrEmpty(clip.Text) && !IsDisposed && !closing)
                                    {
                                        BeginInvoke(() => SetClipboardText(clip.Text));
                                    }
                                }
                                catch (Exception error) when (error is not OperationCanceledException || !token.IsCancellationRequested)
                                {
                                    SessionGuard.Log($"Clipboard pull failed: {error.Message}");
                                }
                            }
                            else if (envelope.Type == "file-transferred" &&
                                     envelope.Direction == "controller-to-host" &&
                                     envelope.FileId is { } fileId)
                            {
                                // Runs beside the event stream: a large download must not hold back consent
                                // requests, session controls or disconnects until it finishes.
                                _ = ReceiveIncomingFile(activeLease, fileId, envelope.Name, token);
                            }
                            else if (envelope.Type == "file-relay-requested" && envelope.FileId is { } relayId &&
                                     peerFiles.TryGetOffer(relayId, out var offer) && offer.Lease == activeLease)
                            {
                                // The controller could not pull an offered file directly: send it through the relay.
                                bool first;
                                lock (relayedOffers) first = relayedOffers.Add(offer.FileId);
                                if (first) _ = RelayOfferedFile(offer, token);
                            }
                            else if (envelope.Type == "file-delivered" && envelope.Direction == "host-to-controller" &&
                                     envelope.FileId is { } deliveredId && peerFiles.TryGetOffer(deliveredId, out var delivered) &&
                                     !IsDisposed && !closing)
                            {
                                BeginInvoke(() => status.Text = $"「{delivered.Name}」已直连送达对方。");
                            }
                        }
                    },
                    onStateChanged: connected => hostSseConnected = connected,
                    token: token);
            }
            catch (OperationCanceledException) when (token.IsCancellationRequested)
            {
                return;
            }
            catch
            {
                backoffSeconds = Math.Min(backoffSeconds * 2, 16);
            }
            hostSseConnected = false;
            await Task.Delay(TimeSpan.FromSeconds(backoffSeconds), token).ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing);
        }
    }

    /// <summary>Where this app saves files received in a session (relayed and direct alike).</summary>
    private static string ReceivedFilesDirectory =>
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Downloads", "DeskRemote");

    private async Task ReceiveIncomingFile(string lease, string fileId, string? name, CancellationToken token)
    {
        string shown = Path.GetFileName(name ?? "") is { Length: > 0 } plain ? plain : "received.bin";
        try
        {
            string downloads = ReceivedFilesDirectory;
            Directory.CreateDirectory(downloads);
            string target = DeskClient.AvailableFilePath(downloads, name);
            await client.DownloadSessionFile(lease, fileId, target, asHost: true, token: token);
            if (!IsDisposed && !closing)
                BeginInvoke(() => tray.ShowBalloonTip(4000, "已接收远控文件", $"文件已保存至 {target}", ToolTipIcon.Info));
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
        catch (Exception error)
        {
            SessionGuard.Log($"Receiving file failed: {error.Message}");
            if (!IsDisposed && !closing)
                BeginInvoke(() => tray.ShowBalloonTip(5000, "远控文件接收失败", $"「{shown}」：{error.Message}", ToolTipIcon.Warning));
        }
    }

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

    /// <summary>Host side: send files to the controller of the incoming session (direct offer, else the relay).</summary>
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
                if (peerFiles.CanOffer(session.Lease))
                {
                    var offer = peerFiles.Offer(session.Lease, info.FullName, name, info.Length, sha, info.LastWriteTimeUtc);
                    try
                    {
                        await client.ReportPeerFile(session.Lease, offer.FileId, name, info.Length, sha, "offered", asHost: true);
                        status.Text = $"已通知对方直连接收「{name}」。";
                        continue;
                    }
                    catch (DeskApiException error) when (error.StatusCode is 403 or 413)
                    {
                        // Policy refusal: the relay would be refused the same way.
                        peerFiles.Withdraw(offer.FileId);
                        throw;
                    }
                    catch (Exception error) when (error is DeskApiException or HttpRequestException or TaskCanceledException)
                    {
                        peerFiles.Withdraw(offer.FileId);
                        SessionGuard.Log($"Direct file offer failed, using the relay: {error.Message}");
                    }
                }
                await RelayToController(session.Lease, info, sha, CancellationToken.None);
            }
            catch (Exception error)
            {
                if (!closing) status.Text = $"「{name}」发送失败：{error.Message}";
            }
        }
    }

    /// <summary>Uploads a file for the controller through the server relay (resumable).</summary>
    private async Task RelayToController(string lease, FileInfo info, string? sha256, CancellationToken token)
    {
        var upload = new PendingUpload(lease, info.FullName) { Sha256 = sha256, Size = info.Length, LastWriteUtc = info.LastWriteTimeUtc };
        var progress = new Progress<TransferProgress>(p =>
        {
            if (p.Total > 0) PostStatus($"{p.Stage}「{upload.Name}」{p.Done * 100 / p.Total}%");
        });
        try
        {
            await client.UploadSessionFileResumable(upload, progress, token, asHost: true);
        }
        catch (DeskApiException error) when (error.StatusCode == 404 && upload.UploadId is null)
        {
            // Server without resumable uploads.
            await client.UploadSessionFile(lease, info.FullName, asHost: true);
        }
        PostStatus($"「{upload.Name}」已通过服务端中转发送给对方。");
    }

    /// <summary>Status text from any thread (relays can be started from the host event stream).</summary>
    private void PostStatus(string text)
    {
        if (IsDisposed || closing) return;
        if (InvokeRequired) BeginInvoke(() => { if (!closing) status.Text = text; });
        else status.Text = text;
    }

    private async Task RelayOfferedFile(PeerOffer offer, CancellationToken token)
    {
        try
        {
            var info = new FileInfo(offer.Path);
            if (!info.Exists || info.Length != offer.Size || info.LastWriteTimeUtc != offer.LastWriteUtc)
                throw new InvalidDataException("文件在提供后已被修改或删除，请重新发送。");
            PostStatus($"对方无法直连接收「{offer.Name}」，改由服务端中转发送…");
            await RelayToController(offer.Lease, info, offer.Sha256, token);
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
        catch (Exception error)
        {
            SessionGuard.Log($"Relaying offered file failed: {error.Message}");
            PostStatus($"「{offer.Name}」中转发送失败：{error.Message}");
        }
    }

    /// <summary>The clipboard can be held open by another app; that must never reach the fatal-error handler.</summary>
    private void SetClipboardText(string text)
    {
        for (int attempt = 0; ; attempt++)
        {
            try
            {
                Clipboard.SetText(text);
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
            if (!closing) status.Text = exception.Message;
        }
        catch (Exception exception) { if (!closing) status.Text = exception.Message; }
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

    private void RefreshControls()
    {
        bool ready = Installation.Ready;
        bool forceUpgrade = latestUpdate?.ForceUpdate == true;
        bool serviceHosting = serviceRole == ServiceRole.HostsThisDevice;
        setup.Visible = !ready || repairNeeded || (!client.Registered && enrollmentRetry);
        setup.Text = repairNeeded ? "修复组网" : "完成 Desk Remote 设置";
        setup.Enabled = !busy;
        copyDiagnostics.Visible = repairNeeded;
        copyDiagnostics.Enabled = !busy;
        enrollLinkButton.Visible = !client.Registered;
        enrollLinkButton.Enabled = !busy && ready && !client.Registered;
        enroll.Visible = !client.Registered;
        enroll.Enabled = !busy && ready && !client.Registered;
        controllerAccountButton.Text = client.HasController
            ? (string.IsNullOrWhiteSpace(client.AccountLabel) ? "账号（已登录）" : $"账号：{client.AccountLabel}")
            : "登录 / 注册账号";
        controllerAccountButton.Enabled = !busy;
        generate.Enabled = !busy && ready && client.Registered;
        assistance.Enabled = generate.Enabled;
        receive.Visible = !serviceHosting;
        enableUnattendedButton.Visible = client.Registered && !serviceHosting;
        enableUnattendedButton.Text = serviceRole == ServiceRole.OtherDevice ? "交给无人值守服务" : "启用无人值守服务";
        enableUnattendedButton.Enabled = !busy && ready && client.Registered && !serviceHosting;
        copyCode.Enabled = ownCode.Text.Length == 9;
        bool canConnect = !busy && !forceUpgrade && ready && client.HasController && player is null && !waitingForRemoteConsent;
        connect.Enabled = canConnect && code.Text.Length == 9 && !string.IsNullOrWhiteSpace(password.Text);
        connectAssigned.Enabled = canConnect && devices.SelectedItem is Entry { Device: { Status: "ready", Occupied: false } };
        disconnect.Enabled = (player is not null && !busy) || waitingForRemoteConsent;
        disconnect.Text = waitingForRemoteConsent ? "取消请求" : "断开";

        sendToControllerButton.Enabled = !busy && activeHostSession is not null;
        bool hasActiveSession = player is not null && activeOutgoingSession is not null;
        sessionToolsBar.Visible = hasActiveSession;
        if (hasActiveSession && activeOutgoingSession is { } active)
        {
            var caps = active.Capabilities ?? new SessionCapabilities();
            pushClipboardButton.Visible = pullClipboardButton.Visible = caps.Clipboard;
            sendFileButton.Visible = receiveFileButton.Visible = caps.FileTransfer;
            pushClipboardButton.Enabled = pullClipboardButton.Enabled = !busy && caps.Clipboard;
            sendFileButton.Enabled = !busy && caps.FileTransfer;
            receiveFileButton.Enabled = !busy && caps.FileTransfer;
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

    private async Task EnableUnattendedServiceMode()
    {
        if (!client.Registered)
            throw new InvalidOperationException("请先完成本机被控登记。");
        var confirm = MessageBox.Show(this,
            "启用无人值守系统服务后，Desk Remote 将以 Windows 系统服务（LocalSystem）随开机自动运行，支持在未登录界面、锁屏界面及 UAC 权限提示下远程控制此电脑。\n\n继续启用？",
            "启用无人值守服务", MessageBoxButtons.OKCancel, MessageBoxIcon.Information);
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
        localHealth.Text = serviceRole == ServiceRole.HostsThisDevice ? "无人值守服务运行中（支持锁屏与 UAC）" : "无人值守服务正在启动…";
        status.Text = "已启用 Windows 无人值守远控服务。";
        RefreshControls();
    }

    private async Task PushLocalClipboardToRemote()
    {
        if (activeOutgoingSession is null) return;
        if (!Clipboard.ContainsText())
        {
            status.Text = "本机剪贴板暂无可发送的文本。";
            return;
        }
        string text = Clipboard.GetText();
        if (string.IsNullOrEmpty(text)) return;
        lastClipboardSeq = await client.PushClipboard(activeOutgoingSession.Lease, text);
        status.Text = "已同步本机剪贴板到远端电脑。";
    }

    private async Task PullRemoteClipboardToLocal()
    {
        if (activeOutgoingSession is null) return;
        var state = await client.PullClipboard(activeOutgoingSession.Lease, lastClipboardSeq);
        if (state.Unchanged || string.IsNullOrEmpty(state.Text))
        {
            status.Text = "远端剪贴板暂无新内容。";
            return;
        }
        lastClipboardSeq = state.Sequence;
        Clipboard.SetText(state.Text);
        status.Text = "已将远端剪贴板复制到本机。";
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
        var caps = session.Capabilities ?? new SessionCapabilities();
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
                    TransferredFile? sent = null;
                    // Direct over the mesh first; a resumed relay upload (UploadId set) stays on the relay.
                    if (!upload.PeerFailed && upload.UploadId is null && await CurrentPeerEndpoint(session) is { } peer)
                    {
                        try
                        {
                            upload.PeerFileId ??= Guid.NewGuid().ToString("D");
                            sent = await client.UploadSessionFilePeer(upload, peer, upload.PeerFileId, progress, token);
                        }
                        catch (PeerTransferException direct)
                        {
                            // Offsets are not shared between the two paths: the relay starts from zero.
                            upload.PeerFailed = true;
                            SessionGuard.Log($"Direct upload of {upload.Name} failed ({direct.StatusCode}): {direct.Message}");
                            if (!closing) status.Text = $"直连发送「{upload.Name}」未成功（{direct.Message}），改走服务端中转。";
                        }
                    }
                    bool viaRelay = sent is null;
                    if (sent is null && caps.ResumableUpload)
                    {
                        sent = await client.UploadSessionFileResumable(upload, progress, token);
                    }
                    else if (sent is null)
                    {
                        transferBar.Style = ProgressBarStyle.Marquee;
                        transferLabel.Text = $"正在发送并校验「{upload.Name}」{queueNote}…";
                        sent = await client.UploadSessionFile(upload.Lease, upload.FilePath);
                    }
                    pendingUpload = null;
                    status.Text = viaRelay
                        ? $"文件「{sent.Name}」已通过 SHA-256 校验并发送成功。"
                        : $"文件「{sent.Name}」已通过 SHA-256 校验并直连发送成功。";
                    transferLabel.Text = $"已发送「{sent.Name}」";
                }
                catch (TransferInterruptedException interrupted)
                {
                    // Keep pendingUpload: 继续传输 resumes from the server's offset.
                    status.Text = interrupted.Message;
                    transferLabel.Text = $"「{upload.Name}」已暂停，可继续传输";
                    break;
                }
                catch (OperationCanceledException) when (token.IsCancellationRequested)
                {
                    pendingUpload = null;
                    uploadQueue.Clear();
                    if (!closing) status.Text = $"已取消发送「{upload.Name}」。";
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
    private async Task<PeerEndpoint?> CurrentPeerEndpoint(StreamLease session)
    {
        try
        {
            return (await client.PollSession(session.Lease)).P2p;
        }
        catch (Exception error) when (error is DeskApiException { StatusCode: >= 500 or 408 or 429 } or HttpRequestException
            or TaskCanceledException or InvalidDataException or JsonException)
        {
            return activeOutgoingSession?.Lease == session.Lease ? activeOutgoingSession.P2p ?? session.P2p : session.P2p;
        }
    }

    /// <summary>
    /// Controller event stream during the session: pulls files the host offers over the mesh and finishes offered
    /// files that had to be relayed. <c>file-delivered</c> is not shown again: the upload already reported success.
    /// </summary>
    private async Task WatchSessionFiles(StreamLease session, CancellationToken token)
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
            catch (DeskApiException error) when (error.StatusCode is 401 or 403 or 404 or 409 or 410) { return; }
            catch (Exception error) when (error is DeskApiException or HttpRequestException or IOException
                or OperationCanceledException or JsonException)
            {
                backoff = Math.Min(backoff * 2, 16);
            }
            await Task.Delay(TimeSpan.FromSeconds(backoff), token).ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing);
        }
    }

    private void OnSessionFileEvent(StreamLease session, ControllerSessionEvent update, CancellationToken token)
    {
        if (closing || token.IsCancellationRequested || activeOutgoingSession?.Lease != session.Lease) return;
        if (update.Type == "file-offered" && update.Direction is null or "host-to-controller" &&
            update.FileId is { } fileId && PeerProtocol.IsSha256Hex(update.Sha256) && update.Size is > 0 &&
            handledOffers.Add(fileId))
        {
            _ = ReceiveOfferedFile(session, fileId, update.Name, update.Size.Value, update.Sha256!.ToLowerInvariant(), token);
        }
        else if (update.Type == "file-transferred" && update.Direction == "host-to-controller" && update.FileId is { } relayedId &&
                 update.Sha256?.ToLowerInvariant() is { } relayedSha && relayRequested.Remove(relayedSha, out var pending) &&
                 pending.Lease == session.Lease)
        {
            _ = FinishRelayedOffer(session, relayedId, pending, token);
        }
    }

    /// <summary>
    /// Pulls a file the host offered: probe, then a resumable direct download verified against the offer's SHA-256.
    /// On failure the host is asked to relay it, and the relay's <c>file-transferred</c> event completes it.
    /// </summary>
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
                bool done = false;
                if (await CurrentPeerEndpoint(session) is { } peer && await client.Peer.Ping(peer, token))
                {
                    try
                    {
                        await client.Peer.Download(peer, fileId, target, size, sha256, progress, token);
                        done = true;
                    }
                    catch (PeerTransferException error)
                    {
                        SessionGuard.Log($"Direct download of {shown} failed ({error.StatusCode}): {error.Message}");
                    }
                }
                if (done)
                {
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
                    return;
                }
                // Registered before asking, so the relay's file-transferred event cannot arrive first.
                relayRequested[sha256] = new PendingRelay(session.Lease, shown, size, target);
                try
                {
                    await client.RequestPeerRelay(session.Lease, fileId, token);
                }
                catch
                {
                    relayRequested.Remove(sha256);
                    throw;
                }
                if (!closing) status.Text = $"无法直连接收「{shown}」，已请求对方改由服务端中转…";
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

    /// <summary>Downloads a relayed copy of an offered file into the target chosen for it (resuming its .part).</summary>
    private async Task FinishRelayedOffer(StreamLease session, string fileId, PendingRelay pending, CancellationToken token)
    {
        var meter = new TransferMeter();
        var progress = new Progress<TransferProgress>(p =>
        {
            if (!closing && !transferring) ShowTransferProgress(p, meter, $"「{pending.Name}」");
        });
        try
        {
            await peerDownloads.WaitAsync(token);
            try
            {
                await client.DownloadSessionFile(session.Lease, fileId, pending.Target, progress: progress, token: token);
            }
            finally { peerDownloads.Release(); }
            if (!closing)
            {
                transferLabel.Text = $"已接收「{pending.Name}」";
                status.Text = $"已通过服务端中转接收并校验「{pending.Name}」，保存至 {pending.Target}";
            }
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
        catch (Exception error)
        {
            if (!closing) status.Text = $"接收「{pending.Name}」失败：{error.Message}";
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
        if (activeOutgoingSession is not { } session || controlsRequestInFlight) return;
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
        await client.LockHost(session.Lease);
        status.Text = "已发送锁屏指令，被控端将立即锁定。";
    }

    private async Task ReceiveLatestFileFromRemoteSession()
    {
        if (activeOutgoingSession is null) return;
        var files = await client.ListSessionFiles(activeOutgoingSession.Lease);
        var remote = files.FirstOrDefault(f => f.Direction == "host-to-controller") ?? files.FirstOrDefault();
        if (remote is null)
        {
            status.Text = "当前远控会话暂无可下载的文件。";
            return;
        }
        using var save = new SaveFileDialog
        {
            Title = "保存远端文件",
            FileName = remote.Name,
        };
        if (save.ShowDialog(this) != DialogResult.OK) return;
        status.Text = $"正在下载并校验「{remote.Name}」…";
        var meter = new TransferMeter();
        var progress = new Progress<TransferProgress>(p =>
        {
            if (!closing) ShowTransferProgress(p, meter, $"「{remote.Name}」");
        });
        transferBar.Visible = true;
        try
        {
            await client.DownloadSessionFile(activeOutgoingSession.Lease, remote.Id, save.FileName, progress: progress,
                token: adaptCts?.Token ?? default);
        }
        finally
        {
            if (!transferring && pendingUpload is null) transferBar.Visible = false;
        }
        transferLabel.Text = $"已接收「{remote.Name}」";
        status.Text = $"已保存并校验远端文件：{save.FileName}";
    }

    private async Task RefreshVersionInfo()
    {
        try
        {
            latestUpdate = await client.CheckVersion();
            if (closing) return;
            if (latestUpdate is { } info && (info.UpdateAvailable || info.ForceUpdate))
            {
                updateLabel.Text = info.ForceUpdate
                    ? $"需要升级客户端（最低要求 v{info.MinVersion}，最新 v{info.LatestVersion}）"
                    : $"发现新版本 Desk Remote v{info.LatestVersion}";
                updateButton.Visible = !string.IsNullOrWhiteSpace(info.DownloadUrl);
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
        if (latestUpdate?.DownloadUrl is not { } url || string.IsNullOrWhiteSpace(url)) return;
        status.Text = "正在下载更新包…";
        await DeskClient.DownloadAndLaunchUpdate(url);
        status.Text = "已启动安装程序，请按提示完成更新。";
    }

    private async Task PromptEnrollmentLink()
    {
        using var dialog = new Form
        {
            Text = "粘贴设备登记链接", ClientSize = new Size(540, 140),
            StartPosition = FormStartPosition.CenterParent, FormBorderStyle = FormBorderStyle.FixedDialog,
            MaximizeBox = false, MinimizeBox = false
        };
        var input = new TextBox { PlaceholderText = "deskremote://enroll?server=https://...", Width = 500 };
        if (Clipboard.ContainsText())
        {
            string clip = Clipboard.GetText().Trim();
            if (clip.StartsWith("deskremote://", StringComparison.OrdinalIgnoreCase)) input.Text = clip;
        }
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
        if (dialog.ShowDialog(this) == DialogResult.OK && !string.IsNullOrWhiteSpace(input.Text))
        {
            await EnrollFromLink(input.Text);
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
        string message = $"一个外部链接请求登记这台电脑。\n\n管理服务：{server.Host}{(server.IsDefaultPort ? "" : ":" + server.Port)}\n登记方式：{mode}\n\n" +
            (switching
                ? $"警告：这台电脑当前由 {current} 管理，继续将改为由上述服务管理。如果不是你主动打开的链接，请点击“取消”。"
                : "只有在你信任该服务并主动打开此链接时才继续。");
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
        var profile = EnrollmentLink.Parse(rawLink);
        if (external && !ConfirmExternalEnrollment(profile)) return;
        if (!Installation.Ready) await Initialize();
        if (!Installation.Ready) return;
        await client.Enroll(profile);
        if (client.Registered)
        {
            await RefreshLocalDeviceState();
            status.Text = "已完成本机被控登记。";
        }
        else if (client.HasController)
        {
            UpdateDevices(await client.Devices());
            status.Text = "已完成控制端登记。";
        }
        await RefreshVersionInfo();
        nextHostTick = default;
    }

    private async Task ManageControllerAccount()
    {
        if (client.HasController)
        {
            string who = string.IsNullOrWhiteSpace(client.AccountLabel) ? "已绑定控制端" : client.AccountLabel;
            var choice = MessageBox.Show(this,
                $"当前登录账号：{who}\n服务节点：{client.ControllerOrigin}\n\n是否退出当前账号？",
                "账号与连接设置", MessageBoxButtons.YesNo, MessageBoxIcon.Question);
            if (choice == DialogResult.Yes)
            {
                client.SignOutController();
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
            var accountBox = new TextBox { PlaceholderText = "手机号或邮箱", Width = 445 };
            var passwordBox = new TextBox { PlaceholderText = "登录密码", UseSystemPasswordChar = true, Width = 445 };
            var nameBox = new TextBox { PlaceholderText = "昵称（选填）", Width = 445, Visible = false };
            var totpBox = new TextBox { PlaceholderText = "两步验证码（6 位数字）", Width = 445, Visible = false };
            var orgBox = new TextBox { PlaceholderText = "企业组织标识（多组织重名账号必填）", Width = 445, Visible = false };
            var bindHostCheck = new CheckBox { Text = "同时将此电脑绑定到我的设备列表", Checked = true, AutoSize = true };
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
                Text = (client.AnyOrigin ?? DeskClient.OfficialServer).TrimEnd('/')
            };
            var resetServerBtn = new Button { Text = "恢复官方服务器", AutoSize = true };
            resetServerBtn.Click += (_, _) => serverBox.Text = DeskClient.OfficialServer;
            advancedPanel.Controls.Add(new Label { Text = "服务器地址（私有部署选填，默认无需修改）：", AutoSize = true, ForeColor = Muted });
            advancedPanel.Controls.Add(serverBox);
            advancedPanel.Controls.Add(Row(resetServerBtn));

            var verifyCodeBox = new TextBox { PlaceholderText = "6 位验证码", Width = 200, Visible = false };
            var sendCodeBtn = new Button { Text = "获取验证码", AutoSize = true, Visible = false };
            bool verifyByEmail = false;
            sendCodeBtn.Click += async (_, _) =>
            {
                string server = string.IsNullOrWhiteSpace(serverBox.Text) ? DeskClient.OfficialServer : serverBox.Text.Trim();
                sendCodeBtn.Enabled = false;
                try
                {
                    if (verifyByEmail) await client.SendEmailCode(server, accountBox.Text);
                    else await client.SendSmsCode(server, accountBox.Text, registerRadio.Checked ? "register" : "login");
                    errorLabel.Text = "验证码已发送，请查收后填写。";
                }
                catch (Exception ex) { errorLabel.Text = ex.Message; }
                finally
                {
                    errorLabel.Visible = true;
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
                verifyCodeBox.Visible = sendCodeBtn.Visible = false;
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
                errorLabel.Visible = false;
                switchModeBtn.Visible = false;
                string rawServer = string.IsNullOrWhiteSpace(serverBox.Text) ? DeskClient.OfficialServer : serverBox.Text.Trim();
                string rawAccount = accountBox.Text.Trim();
                string rawPassword = passwordBox.Text;
                bool isRegister = registerRadio.Checked;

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

                submitBtn.Enabled = false;
                submitBtn.Text = "正在登录…";
                try
                {
                    requestedBindHost = bindHostCheck.Checked;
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
                    dialog.DialogResult = DialogResult.OK;
                    dialog.Close();
                }
                catch (DeskApiException apiEx)
                {
                    if (apiEx.Code == "TOTP_REQUIRED") totpBox.Visible = true;
                    if (apiEx.Code == "MULTIPLE_ORGANIZATIONS") orgBox.Visible = true;
                    if (apiEx.Code is "SMS_CODE_REQUIRED" or "EMAIL_CODE_REQUIRED")
                    {
                        // Sign-up must prove the phone or email once the server has a channel to send codes on.
                        verifyByEmail = apiEx.Code == "EMAIL_CODE_REQUIRED";
                        verifyCodeBox.Visible = sendCodeBtn.Visible = true;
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
                    if (!dialog.IsDisposed)
                    {
                        submitBtn.Enabled = true;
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
            root.Controls.Add(new Label { Text = "支持手机号或邮箱直接登录/注册，自动同步你的设备：", AutoSize = true, ForeColor = Muted });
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

            var modalResult = dialog.ShowDialog(this);
            if (modalResult == DialogResult.OK && completedOutcome is not null)
            {
                if (requestedBindHost && !Installation.Ready)
                {
                    await Initialize();
                }
                if (client.Registered)
                {
                    await RefreshLocalDeviceState();
                }
                UpdateDevices(await client.Devices());
                await RefreshVersionInfo();
                RefreshControls();
                nextHostTick = default;
                status.Text = $"已登录 {completedOutcome.User.DisplayAccount}，设备列表已同步。";
            }
        }
    }

    private async Task DecideIncomingSession(bool approve)
    {
        if (pendingHostSession is not { } pending) return;
        await client.DecideHostSession(pending.Lease, approve);
        await RefreshLocalDeviceState();
        status.Text = approve ? $"已允许 {pending.DisplayCaller} 的远程连接。" : $"已拒绝 {pending.DisplayCaller} 的连接请求。";
    }

    private async Task DisconnectIncomingSession()
    {
        string? lease = activeHostSession?.Lease ?? pendingHostSession?.Lease;
        if (lease is null) return;
        await client.DisconnectHostSession(lease);
        await streaming.RestartHostIfRunning();
        await RefreshLocalDeviceState();
        status.Text = "已断开远端对本机的控制。";
    }

    private async Task RefreshLocalDeviceState()
    {
        if (!client.Registered) return;
        var info = await client.LocalDeviceStatus();
        ApplyLocalDeviceSnapshot(info);
    }

    private void ApplyLocalDeviceSnapshot(LocalDeviceInfo info, SessionControls? pushedControls = null)
    {
        if (closing) return;
        ownCode.Text = info.Code;
        pendingHostSession = info.PendingSession;
        if (activeHostSession?.Lease != info.ActiveSession?.Lease) lock (relayedOffers) relayedOffers.Clear();
        activeHostSession = info.ActiveSession;
        sessionGuard.Update(info.ActiveSession, pushedControls);
        peerFiles.UpdateSession(info.ActiveSession?.Lease, info.ActiveSession?.Transfer);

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
            startupLog = lines.Length > 0 ? string.Join(Environment.NewLine, lines) : "后台启动日志为空";
        }
        catch (FileNotFoundException) { startupLog = "暂无后台启动日志"; }
        catch (IOException exception) { startupLog = $"无法读取后台启动日志（0x{exception.HResult:X8}）"; }
        catch (UnauthorizedAccessException) { startupLog = "Windows 拒绝访问后台启动日志"; }
        string networkState = await Streaming.NetworkDiagnostic();
        Clipboard.SetText(string.Join(Environment.NewLine,
            $"Desk Remote {Installation.Revision}", serviceState, networkState, startupLog));
        status.Text = "组网诊断已复制。";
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
        await client.Enroll(profile);
        await RefreshLocalDeviceState();
        await RefreshVersionInfo();
        status.Text = "已登记。";
        nextHostTick = default;
    }

    private async Task Initialize()
    {
        status.Text = "正在准备 Desk Remote…";
        await Installation.PrepareComponents();
        if (!Installation.Ready || repairNeeded)
        {
            const string message = "Desk Remote 需要 Windows 管理员授权来启动后台组网服务，并配置仅组网地址可访问的串流端口。";
            if (MessageBox.Show(this, message, "Desk Remote", MessageBoxButtons.OKCancel, MessageBoxIcon.Information) != DialogResult.OK)
            {
                status.Text = "等待完成 Desk Remote 设置。";
                return;
            }
            await Installation.Configure();
            repairNeeded = false;
        }
        RefreshServiceRole();
        // With the unattended service installed, the managed ticket is the service's to use: enrolling here as well
        // would register this PC twice (deployment tickets are multi-use) under two different device identities.
        if (!client.Registered && !HostService.IsRunning() && await Installation.Profile() is Enrollment profile)
        {
            enrollmentRetry = true;
            await client.Enroll(profile);
            enrollmentRetry = false;
        }
        if (client.Registered) await RefreshLocalDeviceState();
        if (client.HasController) UpdateDevices(await client.Devices());
        await RefreshVersionInfo();
        status.Text = client.Registered
            ? "本机已登记。"
            : (client.HasController ? "已登录控制端。" : "点击登记链接或导入配置登记本机，或登录控制端账号。");
        nextHostTick = default;
    }

    private async Task ShowPassword()
    {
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
        copyBtn.Click += (_, _) => SetClipboardText(field.Text);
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

        randomBtn.Click += async (_, _) =>
        {
            randomBtn.Enabled = false;
            saveCustomBtn.Enabled = false;
            try
            {
                string rotated = await client.RotateLocalConnectionPassword();
                field.Text = rotated;
                feedbackLabel.ForeColor = Accent;
                feedbackLabel.Text = "已在本机重新生成随机连接密码。";
            }
            catch (Exception ex)
            {
                feedbackLabel.ForeColor = Danger;
                feedbackLabel.Text = ex.Message;
            }
            finally
            {
                randomBtn.Enabled = true;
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
            randomBtn.Enabled = false;
            saveCustomBtn.Enabled = false;
            try
            {
                string saved = await client.SetConnectionPassword(trimmed);
                field.Text = saved;
                customBox.Clear();
                feedbackLabel.ForeColor = Accent;
                feedbackLabel.Text = "自定义连接密码已生效。";
            }
            catch (Exception ex)
            {
                feedbackLabel.ForeColor = Danger;
                feedbackLabel.Text = ex.Message;
            }
            finally
            {
                randomBtn.Enabled = true;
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
            Text = "连接密码仅保存在本机客户端，服务端仅存储不可逆哈希，后台无法查看或生成。",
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
        dialog.ShowDialog(this);
    }

    private async Task ShowAssistance()
    {
        var offer = await client.GenerateAssistance();
        string expiry = DateTimeOffset.FromUnixTimeMilliseconds(offer.Expires).ToLocalTime().ToString("HH:mm");
        using var dialog = new Form { Text = "临时协助", ClientSize = new Size(570, 105), StartPosition = FormStartPosition.CenterParent };
        var field = new TextBox { ReadOnly = true, Width = 180, Text = offer.Password };
        var copy = new Button { Text = "复制设备码和临时密码", AutoSize = true };
        copy.Click += (_, _) =>
            SetClipboardText($"Desk Remote\r\n设备码 {offer.Code}\r\n临时密码 {offer.Password}\r\n有效至 {expiry}");
        var row = Row(new Label { Text = $"有效至 {expiry}，仅限一次连接", AutoSize = true, Anchor = AnchorStyles.Left }, field, copy);
        row.Padding = new Padding(12);
        dialog.Controls.Add(row);
        dialog.ShowDialog(this);
    }

    /// <summary>
    /// The service only stands in for this tray app when it is running and publishes that it hosts the same device.
    /// A running but unenrolled service (e.g. MSI installed without a ticket, then the user signed in here) must not
    /// silence this app's heartbeat, or the device would never come online.
    /// </summary>
    private void RefreshServiceRole()
    {
        bool running = HostService.IsRunning();
        var state = running ? HostServiceState.Read() : null;
        serviceState = state;
        serviceRole = !running ? ServiceRole.None
            : state is not { Registered: true } ? ServiceRole.Unregistered
            : !client.Registered || string.Equals(state.Id, client.Local?.Id, StringComparison.OrdinalIgnoreCase) ? ServiceRole.HostsThisDevice
            : ServiceRole.OtherDevice;
        if (!client.Registered && serviceRole == ServiceRole.HostsThisDevice && state?.Code is { Length: 9 } serviceCode)
        {
            ownCode.Text = serviceCode;
            localHealth.Text = "无人值守服务运行中（支持锁屏与 UAC）";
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
            client.ReloadIdentity();
            var previousRole = serviceRole;
            RefreshServiceRole();
            if (previousRole != serviceRole) RefreshControls();
            if (!client.Registered && !client.HasController) return;
            var now = DateTimeOffset.UtcNow;
            bool serviceHosting = serviceRole == ServiceRole.HostsThisDevice;
            if (client.Registered && now >= nextSessionWatchTick)
            {
                nextSessionWatchTick = now.AddSeconds(hostSseConnected ? 30 : 2);
                if (!hostSseConnected) await RefreshLocalDeviceState();
            }
            if (now >= nextHostTick)
            {
                nextHostTick = now.AddSeconds(14);
                if (client.HasController) UpdateDevices(await client.Devices());
                if (client.Registered) await UpdateHostHealth(serviceRole);
            }
            if (!serviceHosting && client.Registered && receive.Checked && localAddress is not null && !hostSseConnected)
            {
                await streaming.AcceptPairing();
            }
        }
        catch (Exception exception) { if (!busy && !closing) status.Text = exception.Message; }
        finally { polling = false; }
    }

    private async Task UpdateHostHealth(ServiceRole role)
    {
        if (handingOverToService) return;
        if (role is ServiceRole.HostsThisDevice or ServiceRole.OtherDevice)
        {
            streaming.StopHost();
            peerFiles.Stop();
            localAddress = null;
            localHealth.Text = role == ServiceRole.HostsThisDevice
                ? "无人值守服务运行中（支持锁屏与 UAC）"
                : $"无人值守服务正托管另一个设备登记{(serviceState?.Code is { } other ? $"（设备码 {other}）" : "")}，本机当前登记暂不可被连接。可点「交给无人值守服务」改用当前登记。";
            RefreshControls();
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
                if (!closing && receive.Checked)
                {
                    repairNeeded = false;
                    await streaming.StartHost(address);
                    issue = await streaming.HostIssue(address);
                }
            }
            catch (Exception exception)
            {
                repairNeeded = exception is NetworkServiceException;
                issue = address is null ? "network" : "stream";
                failure = exception.Message;
            }
        }
        if (closing || !receive.Checked || address is null)
        {
            streaming.StopHost();
            address = null;
        }
        if (closing) return;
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
        if (failure != null) localHealth.Text += " · " + failure;
        RefreshControls();
        bool p2pFiles = peerFiles.Ensure(address);
        await client.Heartbeat(issue, address, unattended: false, displays: DeskClient.ScreenInventory(), encoders: streaming.Encoders,
            p2pFiles: p2pFiles);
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
        var firstVisible = devices.Items.Count > 0 ? (devices.Items[devices.TopIndex] as Entry)?.Device.Id : null;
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
        lastClipboardSeq = 0;
        ShowSessionControls(session.Controls ?? new SessionControls());
        transferLabel.Text = "可将文件拖到此窗口发送给远端";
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
        if (!client.HasController)
            throw new InvalidOperationException("请先点「登录 / 注册账号」使用手机号或邮箱登录。");
        string remoteCode = code.Text.Trim();
        string remotePassword = password.Text.Trim();
        if (deviceID is null && (remoteCode.Length != 9 || !remoteCode.All(char.IsAsciiDigit) || remotePassword.Length == 0))
            throw new InvalidOperationException("请输入 9 位设备码和连接密码。");
        password.Clear();
        status.Text = "建立组网通道";
        await streaming.Join(forController: true);
        status.Text = "验证设备访问权限";
        sessionQuality = SelectedQuality;
        var session = await client.Acquire(deviceID, remoteCode, remotePassword, quality: sessionQuality);
        stopStream = new CancellationTokenSource();
        try
        {
            if (session.State == "pending")
            {
                waitingForRemoteConsent = true;
                busy = false;
                status.Text = "等待对方在电脑上确认连接…";
                RefreshControls();
                try
                {
                    session = await client.WaitForConsent(session.Lease, stopStream.Token);
                    stopStream.Token.ThrowIfCancellationRequested();
                }
                finally
                {
                    waitingForRemoteConsent = false;
                    busy = true;
                    RefreshControls();
                }
            }
            player = await streaming.OpenStream(session, sessionQuality, stage => status.Text = stage);
            ConfigureActiveSessionToolbar(session);
            adaptCts = new CancellationTokenSource();
            _ = MonitorStream(player, session.Lease, stopStream);
            _ = AdaptStream(session, adaptCts.Token);
            if (session.Capabilities is not { FileTransfer: false }) _ = WatchSessionFiles(session, adaptCts.Token);
            ShowStreamInfo();
            status.Text = streaming.LastProfile is { } profile && streaming.LastPath is { } path
                ? $"远控会话已启动 · {StreamProfiles.Describe(profile, path)}"
                : "远控会话已启动";
        }
        catch (OperationCanceledException)
        {
            activeOutgoingSession = null;
            stopStream?.Dispose();
            stopStream = null;
            try { await client.Release(session.Lease); } catch { }
            status.Text = "已取消远程连接请求。";
            if (closeAfterRelease) Close();
        }
        catch
        {
            activeOutgoingSession = null;
            stopStream?.Dispose();
            stopStream = null;
            try { await client.Release(session.Lease); } catch { }
            throw;
        }
    }

    private async Task MonitorStream(Process process, string lease, CancellationTokenSource stop)
    {
        Process current = process;
        long lastRenewed = Environment.TickCount64;
        try
        {
            while (true)
            {
                var exit = current.WaitForExitAsync(stop.Token);
                while (await Task.WhenAny(exit, Task.Delay(TimeSpan.FromSeconds(12), stop.Token)) != exit)
                {
                    stop.Token.ThrowIfCancellationRequested();
                    try
                    {
                        await client.Renew(lease);
                        lastRenewed = Environment.TickCount64;
                    }
                    catch (Exception error) when (error is HttpRequestException or TaskCanceledException ||
                        error is DeskApiException { StatusCode: >= 500 or 408 or 429 })
                    {
                        // The lease lasts 45 s and is renewed every 12 s: ride out a short network or server blip
                        // instead of tearing down a working stream; give up once the lease must have lapsed.
                        stop.Token.ThrowIfCancellationRequested();
                        if (Environment.TickCount64 - lastRenewed > 40_000) throw;
                        if (!closing) status.Text = "与管理服务的连接不稳定，正在重试…";
                    }
                }
                await exit;
                // A mid-session profile switch stopped this player on purpose: follow the replacement.
                if (playerRestart is { } restart)
                {
                    playerRestart = null;
                    if (await restart is { } replacement && !stop.IsCancellationRequested)
                    {
                        current.Dispose();
                        current = replacement;
                        continue;
                    }
                }
                break;
            }
            if (!closing && current.ExitCode != 0) status.Text = "串流播放器退出。请检查远端串流状态。";
        }
        catch (OperationCanceledException) when (stop.IsCancellationRequested) { }
        catch (Exception exception) { if (!closing) status.Text = $"会话已断开：{exception.Message}"; }
        finally
        {
            adaptCts?.Cancel();
            adaptCts?.Dispose();
            adaptCts = null;
            transferCts?.Cancel();
            uploadQueue.Clear();
            pendingUpload = null;
            relayRequested.Clear();
            handledOffers.Clear();
            KillQuietly(current);
            if (player is { } other && other != current) KillQuietly(other);
            player = null;
            playerRestart = null;
            streamInfoLabel.Text = "";
            activeOutgoingSession = null;
            stop.Dispose();
            stopStream = null;
            try { await client.Release(lease); } catch { }
            if (closeAfterRelease) Close();
            else if (!closing) RefreshControls();
        }
    }

    private static void KillQuietly(Process process)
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

    /// <summary>
    /// Mid-session adaptation: every 15 s probe the mesh path off the UI thread; when the path class (direct/relay)
    /// differs from the running one on two consecutive probes, report it and, if the server recommends a different
    /// profile, restart Moonlight with it. The initial path is reported once right after launch.
    /// </summary>
    private async Task AdaptStream(StreamLease session, CancellationToken token)
    {
        string address = session.Address!;
        string? running = streaming.LastPath?.Kind;
        string? candidate = null;
        int streak = 0;
        try
        {
            if (running is not null) await ReportPath(session, streaming.LastPath!, token);
            while (!token.IsCancellationRequested)
            {
                await Task.Delay(TimeSpan.FromSeconds(15), token);
                var path = await Task.Run(() => Streaming.ProbePath(address), token);
                token.ThrowIfCancellationRequested();
                if (path.Kind is not { } kind)
                {
                    // No pong at all: inconclusive, never switch on it.
                    candidate = null;
                    streak = 0;
                    continue;
                }
                if (running is null)
                {
                    running = kind;
                    await ReportPath(session, path, token);
                    continue;
                }
                if (kind == running)
                {
                    candidate = null;
                    streak = 0;
                    if (streaming.LastProfile is not null && player is not null) UpdateRunningPath(path);
                    continue;
                }
                streak = kind == candidate ? streak + 1 : 1;
                candidate = kind;
                if (streak < 2) continue;
                candidate = null;
                streak = 0;
                running = kind;
                var recommended = await ReportPath(session, path, token);
                if (recommended is null || streaming.LastProfile is not { } current) continue;
                if (!StreamProfiles.Differs(current, recommended))
                {
                    UpdateRunningPath(path);
                    status.Text = $"网络线路已切换为{(path.Direct ? "直连" : "中继")}，画质保持不变。";
                    continue;
                }
                // A fixed quality chosen by the user caps the stream: never restart to go above it.
                if (sessionQuality != "auto" && StreamProfiles.TierHeight(sessionQuality) is { } cap && recommended.Height > cap &&
                    current.Height <= cap)
                {
                    UpdateRunningPath(path);
                    continue;
                }
                if (DateTimeOffset.UtcNow - lastPlayerRestart < TimeSpan.FromSeconds(45)) continue;
                await RestartPlayer(session, recommended, path, token);
            }
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
        catch (ObjectDisposedException) { }
    }

    private void UpdateRunningPath(NetworkPath path)
    {
        if (streaming.LastProfile is { } profile)
        {
            streamInfoLabel.Text = $"线路：{StreamProfiles.Describe(profile, path)} · {profile.BitrateKbps / 1000.0:0.#} Mbps";
        }
    }

    /// <summary>Reports the path; returns the recommended profile (local fallback for servers without the endpoint).</summary>
    private async Task<StreamProfile?> ReportPath(StreamLease session, NetworkPath path, CancellationToken token)
    {
        try
        {
            var profile = await client.ReportStreamPath(session.Lease, path.Kind ?? "relay", streaming.LastProfile?.Tier,
                path.LatencyMs, sessionQuality);
            token.ThrowIfCancellationRequested();
            return profile ?? StreamProfiles.Choose(session.Stream, sessionQuality, path.Direct);
        }
        catch (DeskApiException error) when (error.StatusCode == 404)
        {
            return StreamProfiles.Choose(session.Stream, sessionQuality, path.Direct);
        }
        catch (Exception error) when (error is DeskApiException or HttpRequestException or TaskCanceledException
            && !token.IsCancellationRequested)
        {
            // Transient: try again on the next probe.
            return null;
        }
    }

    private async Task RestartPlayer(StreamLease session, StreamProfile profile, NetworkPath path, CancellationToken token)
    {
        if (player is not { HasExited: false } old || playerRestart is not null) return;
        var done = new TaskCompletionSource<Process?>(TaskCreationOptions.RunContinuationsAsynchronously);
        playerRestart = done.Task;
        lastPlayerRestart = DateTimeOffset.UtcNow;
        Process? next = null;
        try
        {
            status.Text = $"网络线路变化，正在按 {StreamProfiles.Describe(profile, path)} 重新打开远程画面…";
            try { old.Kill(); } catch (InvalidOperationException) { } catch (System.ComponentModel.Win32Exception) { }
            next = await streaming.Relaunch(session.Address!, profile, path);
            if (token.IsCancellationRequested || activeOutgoingSession?.Lease != session.Lease)
            {
                // The session ended (disconnect, exit) while the new player was starting: nothing monitors it any
                // more, so it must not become the current player.
                KillQuietly(next);
                next = null;
                return;
            }
            player = next;
            ShowStreamInfo();
            status.Text = $"已自适应切换画质 · {StreamProfiles.Describe(profile, path)}";
        }
        catch (Exception error)
        {
            if (!closing) status.Text = $"切换画质失败：{error.Message}";
        }
        finally
        {
            done.SetResult(next);
            if (!closing) RefreshControls();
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
