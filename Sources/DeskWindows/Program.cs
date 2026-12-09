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
        string? launchUri = args.FirstOrDefault(arg => arg.StartsWith("deskremote://", StringComparison.OrdinalIgnoreCase));
        using var mutex = new Mutex(true, "Local\\DeskRemote.User." + Environment.UserName, out bool first);
        if (!first)
        {
            ForwardToRunningInstance(launchUri ?? "ACTIVATE");
            return;
        }
        try { Application.Run(new DeskWindow(launchUri)); }
        catch (Exception exception) { MessageBox.Show(exception.Message, "Desk Remote", MessageBoxButtons.OK, MessageBoxIcon.Error); }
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

    private readonly Panel sessionToolsBar = new() { Dock = DockStyle.Top, AutoSize = true, BackColor = PendingBg, Padding = new Padding(12, 8, 12, 8), Visible = false };
    private readonly ComboBox sessionDisplaySelect = new() { DropDownStyle = ComboBoxStyle.DropDownList, Width = 190, Visible = false };
    private readonly Button pushClipboardButton;
    private readonly Button pullClipboardButton;
    private readonly Button sendFileButton;
    private readonly Button receiveFileButton;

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
    private bool waitingForRemoteConsent;
    private bool closing;
    private bool closeAfterRelease;
    private bool exitRequested;
    private volatile bool hostSseConnected;
    private DateTimeOffset nextHostTick;
    private DateTimeOffset nextSessionWatchTick;
    private string? localAddress;
    private Process? player;
    private CancellationTokenSource? stopStream;

    internal DeskWindow(string? launchUri = null)
    {
        initialLaunchUri = launchUri;
        streaming = new(client);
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
        sessionToolsBar.Controls.Add(Row(
            new Label { Text = "远控工具：", AutoSize = true, Anchor = AnchorStyles.Left, Font = new Font("Segoe UI", 9.5f, FontStyle.Bold) },
            sessionDisplaySelect, pushClipboardButton, pullClipboardButton, sendFileButton, receiveFileButton));

        updateButton = MakeButton("立即更新", ApplyUpdate);
        StylePrimary(updateButton);
        updateBar.Controls.Add(Row(updateLabel, updateButton));

        approveSessionButton = MakeButton("允许连接", () => DecideIncomingSession(true));
        StylePrimary(approveSessionButton);
        rejectSessionButton = MakeButton("拒绝", () => DecideIncomingSession(false));
        consentBar.Controls.Add(Row(consentLabel, approveSessionButton, rejectSessionButton));

        disconnectHostButton = MakeButton("立即断开连接", DisconnectIncomingSession);
        disconnectHostButton.BackColor = Danger;
        disconnectHostButton.ForeColor = Color.White;
        disconnectHostButton.FlatAppearance.BorderColor = Danger;
        activeHostBar.Controls.Add(Row(activeHostLabel, disconnectHostButton));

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
        trayDisconnectHostItem = new ToolStripMenuItem("立即断开被控连接", null, async (_, _) => await Execute(DisconnectIncomingSession))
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
            if ((player is { HasExited: false } || waitingForRemoteConsent) && !closeAfterRelease)
            {
                args.Cancel = true;
                closeAfterRelease = true;
                stopStream?.Cancel();
            }
        };
        FormClosed += (_, _) =>
        {
            ipcCts.Dispose();
            tray.Visible = false;
            trayMenu.Dispose();
            tray.Dispose();
            mark.Dispose();
            brandIcon.Dispose();
            timer.Dispose();
        };
        RefreshControls();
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
                            BeginInvoke(() => ApplyLocalDeviceSnapshot(envelope.LocalDevice));
                        }
                        bool serviceActive = HostService.IsRunning();
                        if (!serviceActive)
                        {
                            if ((envelope.DisplayIndex ?? envelope.LocalDevice.ActiveSession?.DisplayIndex) is int targetDisplay &&
                                receive.Checked && localAddress is not null)
                            {
                                try { await streaming.SwitchHostDisplay(targetDisplay); } catch { }
                            }
                            if (envelope.PairingJob is { } job && receive.Checked && localAddress is not null)
                            {
                                try { await streaming.AcceptPairing(job); } catch { }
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
                                        BeginInvoke(() => Clipboard.SetText(clip.Text));
                                    }
                                }
                                catch { }
                            }
                            else if (envelope.Type == "file-transferred" &&
                                     envelope.Direction == "controller-to-host" &&
                                     envelope.FileId is { } fileId)
                            {
                                try
                                {
                                    string safeName = Path.GetFileName(envelope.Name ?? "received.bin");
                                    if (string.IsNullOrWhiteSpace(safeName)) safeName = "received.bin";
                                    string downloads = Path.Combine(
                                        Environment.GetFolderPath(Environment.SpecialFolder.UserProfile),
                                        "Downloads", "DeskRemote");
                                    string target = Path.Combine(downloads, safeName);
                                    await client.DownloadSessionFile(activeLease, fileId, target, asHost: true);
                                    if (!IsDisposed && !closing)
                                    {
                                        BeginInvoke(() => tray.ShowBalloonTip(
                                            4000, "已接收远控文件", $"文件已保存至 {target}", ToolTipIcon.Info));
                                    }
                                }
                                catch { }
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

    private Button MakeButton(string text, Func<Task> action)
    {
        var button = new Button
        {
            Text = text, AutoSize = true, MinimumSize = new Size(0, 30), FlatStyle = FlatStyle.Flat,
            BackColor = Color.White, ForeColor = Accent, UseVisualStyleBackColor = false,
        };
        button.FlatAppearance.BorderColor = Line;
        button.Click += async (_, _) => await Execute(action);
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

    private void RefreshControls()
    {
        bool ready = Installation.Ready;
        bool forceUpgrade = latestUpdate?.ForceUpdate == true;
        bool serviceActive = HostService.IsRunning();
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
        receive.Visible = !serviceActive;
        enableUnattendedButton.Visible = client.Registered && !serviceActive;
        enableUnattendedButton.Enabled = !busy && ready && client.Registered && !serviceActive;
        copyCode.Enabled = ownCode.Text.Length == 9;
        bool canConnect = !busy && !forceUpgrade && ready && client.HasController && player is null && !waitingForRemoteConsent;
        connect.Enabled = canConnect && code.Text.Length == 9 && !string.IsNullOrWhiteSpace(password.Text);
        connectAssigned.Enabled = canConnect && devices.SelectedItem is Entry { Device: { Status: "ready", Occupied: false } };
        disconnect.Enabled = (player is not null && !busy) || waitingForRemoteConsent;
        disconnect.Text = waitingForRemoteConsent ? "取消请求" : "断开";

        bool hasActiveSession = player is not null && activeOutgoingSession is not null;
        sessionToolsBar.Visible = hasActiveSession;
        if (hasActiveSession && activeOutgoingSession is { } active)
        {
            var caps = active.Capabilities ?? new SessionCapabilities();
            pushClipboardButton.Visible = pullClipboardButton.Visible = caps.Clipboard;
            sendFileButton.Visible = receiveFileButton.Visible = caps.FileTransfer;
            pushClipboardButton.Enabled = pullClipboardButton.Enabled = !busy && caps.Clipboard;
            sendFileButton.Enabled = receiveFileButton.Enabled = !busy && caps.FileTransfer;
            sessionDisplaySelect.Enabled = !busy;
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

        streaming.StopHost();
        string exported = client.ExportHostIdentityForElevation();
        try
        {
            await Installation.InstallUnattendedService(exported);
        }
        finally
        {
            try { File.Delete(exported); } catch (IOException) { } catch (UnauthorizedAccessException) { }
        }
        localHealth.Text = "无人值守服务运行中（支持锁屏与 UAC）";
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

    private async Task SendFileToRemoteSession()
    {
        if (activeOutgoingSession is null) return;
        using var dialog = new OpenFileDialog { Title = "选择要发送到远端电脑的文件" };
        if (dialog.ShowDialog(this) != DialogResult.OK) return;
        status.Text = $"正在发送并校验文件「{Path.GetFileName(dialog.FileName)}」…";
        var sent = await client.UploadSessionFile(activeOutgoingSession.Lease, dialog.FileName);
        status.Text = $"文件「{sent.Name}」已通过 SHA-256 校验并发送成功。";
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
        await client.DownloadSessionFile(activeOutgoingSession.Lease, remote.Id, save.FileName);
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

        string? ssoServerToLaunch = null;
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
            var advancedToggle = new Button { Text = "自定义服务器 / 企业 SSO…", AutoSize = true };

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
            var ssoBtn = new Button { Text = "网页 SSO 授权登录", AutoSize = true };
            advancedPanel.Controls.Add(new Label { Text = "服务器地址（默认无需修改）：", AutoSize = true, ForeColor = Muted });
            advancedPanel.Controls.Add(serverBox);
            advancedPanel.Controls.Add(Row(ssoBtn, resetServerBtn));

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
            }

            loginRadio.CheckedChanged += (_, _) => UpdateModeUi();
            registerRadio.CheckedChanged += (_, _) => UpdateModeUi();
            advancedToggle.Click += (_, _) => advancedPanel.Visible = !advancedPanel.Visible;

            ssoBtn.Click += (_, _) =>
            {
                if (string.IsNullOrWhiteSpace(serverBox.Text)) return;
                ssoServerToLaunch = serverBox.Text.Trim();
                dialog.DialogResult = DialogResult.Retry;
                dialog.Close();
            };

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
                        smsCode: null,
                        totp: totpBox.Visible ? totpBox.Text : null,
                        organization: orgBox.Visible ? orgBox.Text : null,
                        bindHost: requestedBindHost
                    );
                    dialog.DialogResult = DialogResult.OK;
                    dialog.Close();
                }
                catch (DeskApiException apiEx)
                {
                    if (apiEx.Code == "TOTP_REQUIRED") totpBox.Visible = true;
                    if (apiEx.Code == "MULTIPLE_ORGANIZATIONS") orgBox.Visible = true;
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
                return;
            }
            if (modalResult != DialogResult.Retry || string.IsNullOrWhiteSpace(ssoServerToLaunch))
            {
                return;
            }
        }

        var draft = await client.BeginControllerSignIn(ssoServerToLaunch);
        Process.Start(new ProcessStartInfo(draft.ApprovalUrl.AbsoluteUri) { UseShellExecute = true });

        using var waitCts = new CancellationTokenSource();
        using var waitDialog = new Form
        {
            Text = "等待浏览器确认绑定", ClientSize = new Size(440, 165),
            StartPosition = FormStartPosition.CenterParent, FormBorderStyle = FormBorderStyle.FixedDialog,
            MaximizeBox = false, MinimizeBox = false
        };
        var codeLabel = new Label { Text = $"审批码：{draft.Code}", Font = new Font("Consolas", 16, FontStyle.Bold), AutoSize = true };
        var hintLabel = new Label { Text = "请在打开的网页中登录并点击「添加为我的个人控制端」…", AutoSize = true, MaximumSize = new Size(405, 0) };
        var reopenBtn = new Button { Text = "重新打开网页", AutoSize = true };
        reopenBtn.Click += (_, _) => Process.Start(new ProcessStartInfo(draft.ApprovalUrl.AbsoluteUri) { UseShellExecute = true });
        var abortBtn = new Button { Text = "取消", DialogResult = DialogResult.Cancel, AutoSize = true };
        waitDialog.FormClosed += (_, _) => waitCts.Cancel();
        var waitPanel = new FlowLayoutPanel { Dock = DockStyle.Fill, Padding = new Padding(14), FlowDirection = FlowDirection.TopDown };
        waitPanel.Controls.AddRange([codeLabel, hintLabel, Row(reopenBtn, abortBtn)]);
        waitDialog.Controls.Add(waitPanel);

        _ = Task.Run(async () =>
        {
            while (!waitCts.IsCancellationRequested)
            {
                try
                {
                    await Task.Delay(2000, waitCts.Token);
                    if (await client.CompleteControllerSignInIfApproved(draft))
                    {
                        if (!waitDialog.IsDisposed)
                            waitDialog.BeginInvoke(() => { waitDialog.DialogResult = DialogResult.OK; waitDialog.Close(); });
                        return;
                    }
                }
                catch (OperationCanceledException) { return; }
                catch (DeskApiException ex) when (ex.StatusCode is 403 or 410)
                {
                    if (!waitDialog.IsDisposed)
                        waitDialog.BeginInvoke(() => { waitDialog.Close(); });
                    return;
                }
                catch { }
            }
        }, waitCts.Token);

        if (waitDialog.ShowDialog(this) == DialogResult.OK)
        {
            UpdateDevices(await client.Devices());
            await RefreshVersionInfo();
            RefreshControls();
            status.Text = "控制端账号已绑定，可访问授权给你的设备。";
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

    private void ApplyLocalDeviceSnapshot(LocalDeviceInfo info)
    {
        if (closing) return;
        ownCode.Text = info.Code;
        pendingHostSession = info.PendingSession;
        activeHostSession = info.ActiveSession;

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
            activeHostLabel.Text = $"此电脑正在被远程控制：{active.DisplayCaller}";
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
        if (!client.Registered && await Installation.Profile() is Enrollment profile)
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
        if (MessageBox.Show(this, "长期连接密码仅对同一组织内的控制端有效。生成新密码会替换旧密码，继续？", "Desk Remote", MessageBoxButtons.OKCancel) != DialogResult.OK) return;
        string value = await client.Password();
        using var dialog = new Form { Text = "本机连接密码", ClientSize = new Size(420, 95), StartPosition = FormStartPosition.CenterParent };
        var field = new TextBox { ReadOnly = true, Width = 220, Text = value };
        var copy = new Button { Text = "复制密码", AutoSize = true };
        copy.Click += (_, _) => Clipboard.SetText(value);
        var row = Row(field, copy);
        row.Padding = new Padding(12);
        dialog.Controls.Add(row);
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
            Clipboard.SetText($"Desk Remote\r\n设备码 {offer.Code}\r\n临时密码 {offer.Password}\r\n有效至 {expiry}");
        var row = Row(new Label { Text = $"有效至 {expiry}，仅限一次连接", AutoSize = true, Anchor = AnchorStyles.Left }, field, copy);
        row.Padding = new Padding(12);
        dialog.Controls.Add(row);
        dialog.ShowDialog(this);
    }

    private async Task Poll()
    {
        if (polling || busy || closing || !Installation.Ready) return;
        client.ReloadIdentity();
        if (!client.Registered && !client.HasController) return;
        polling = true;
        try
        {
            var now = DateTimeOffset.UtcNow;
            bool serviceActive = HostService.IsRunning();
            if (client.Registered && now >= nextSessionWatchTick)
            {
                nextSessionWatchTick = now.AddSeconds(hostSseConnected ? 30 : 2);
                if (!hostSseConnected) await RefreshLocalDeviceState();
            }
            if (now >= nextHostTick)
            {
                nextHostTick = now.AddSeconds(14);
                if (client.HasController) UpdateDevices(await client.Devices());
                if (client.Registered) await UpdateHostHealth(serviceActive);
            }
            if (!serviceActive && client.Registered && receive.Checked && localAddress is not null && !hostSseConnected)
            {
                await streaming.AcceptPairing();
            }
        }
        catch (Exception exception) { if (!busy && !closing) status.Text = exception.Message; }
        finally { polling = false; }
    }

    private async Task UpdateHostHealth(bool serviceActive = false)
    {
        if (serviceActive)
        {
            streaming.StopHost();
            localHealth.Text = "无人值守服务运行中（支持锁屏与 UAC）";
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
        await client.Heartbeat(issue, address, unattended: false, displays: DeskClient.ScreenInventory(), encoders: streaming.Encoders);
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
        var session = await client.Acquire(deviceID, remoteCode, remotePassword, quality: SelectedQuality);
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
            player = await streaming.OpenStream(session, SelectedQuality, stage => status.Text = stage);
            ConfigureActiveSessionToolbar(session);
            _ = MonitorStream(player, session.Lease, stopStream);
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
        try
        {
            var exit = process.WaitForExitAsync(stop.Token);
            while (await Task.WhenAny(exit, Task.Delay(TimeSpan.FromSeconds(12), stop.Token)) != exit)
            {
                stop.Token.ThrowIfCancellationRequested();
                await client.Renew(lease);
            }
            await exit;
            if (!closing && process.ExitCode != 0) status.Text = "串流播放器退出。请检查远端串流状态。";
        }
        catch (OperationCanceledException) when (stop.IsCancellationRequested) { }
        catch (Exception exception) { if (!closing) status.Text = $"会话已断开：{exception.Message}"; }
        finally
        {
            if (!process.HasExited) process.Kill();
            process.Dispose();
            player = null;
            activeOutgoingSession = null;
            stop.Dispose();
            stopStream = null;
            try { await client.Release(lease); } catch { }
            if (closeAfterRelease) Close();
            else if (!closing) RefreshControls();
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
