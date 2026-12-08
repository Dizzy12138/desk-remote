using System.Diagnostics;
using System.Text.Json;

namespace DeskWindows;

internal static class Program
{
    [STAThread]
    private static void Main()
    {
        ApplicationConfiguration.Initialize();
        using var mutex = new Mutex(true, "Local\\DeskRemote.User." + Environment.UserName, out bool first);
        if (!first) return;
        try { Application.Run(new DeskWindow()); }
        catch (Exception exception) { MessageBox.Show(exception.Message, "Desk Remote", MessageBoxButtons.OK, MessageBoxIcon.Error); }
    }
}

internal sealed class DeskWindow : Form
{
    private static readonly Color Accent = Color.FromArgb(35, 87, 222);
    private static readonly Color Canvas = Color.FromArgb(243, 245, 250);
    private static readonly Color Line = Color.FromArgb(219, 227, 242);
    private static readonly Color Ink = Color.FromArgb(21, 33, 61);
    private static readonly Color Muted = Color.FromArgb(81, 96, 121);

    private readonly DeskClient client = new();
    private readonly Streaming streaming;
    private readonly System.Windows.Forms.Timer timer = new() { Interval = 2000 };
    private readonly Label ownCode = new() { AutoSize = true, Text = "未登记", Anchor = AnchorStyles.Left };
    private readonly Label localHealth = new() { AutoSize = true, Text = "等待完成设置", Anchor = AnchorStyles.Left };
    private readonly Label status = new() { AutoSize = true, Text = "请选择登记配置。", Margin = new Padding(3, 8, 3, 8) };
    private readonly TextBox code = new() { PlaceholderText = "9 位设备码", Width = 135, AccessibleName = "远程设备码" };
    private readonly TextBox password = new() { PlaceholderText = "连接密码", UseSystemPasswordChar = true, Width = 160 };
    private readonly TextBox search = new() { PlaceholderText = "按名称或设备码搜索", Width = 215, AccessibleName = "搜索我的设备" };
    private readonly ComboBox quality = new() { DropDownStyle = ComboBoxStyle.DropDownList, Width = 115 };
    private readonly ListBox devices = new() { Dock = DockStyle.Fill, IntegralHeight = false, AccessibleName = "已分配远程设备" };
    private readonly CheckBox receive = new() { Text = "允许连接此电脑", AutoSize = true, Checked = true, Anchor = AnchorStyles.Left };
    private readonly Button enroll;
    private readonly Button connect;
    private readonly Button connectAssigned;
    private readonly Button disconnect;
    private readonly Button generate;
    private readonly Button assistance;
    private readonly Button setup;
    private readonly Button copyDiagnostics;
    private readonly Button copyCode;
    private readonly NotifyIcon tray = new() { Text = "Desk Remote" };
    private Device[] current = [];
    private bool polling;
    private bool enrollmentRetry;
    private bool repairNeeded;
    private bool busy;
    private bool closing;
    private bool closeAfterRelease;
    private bool exitRequested;
    private DateTimeOffset nextHostTick;
    private string? localAddress;
    private Process? player;
    private CancellationTokenSource? stopStream;

    internal DeskWindow()
    {
        streaming = new(client);
        Text = "Desk Remote";
        StartPosition = FormStartPosition.CenterScreen;
        ClientSize = new Size(950, 640);
        MinimumSize = new Size(805, 570);
        AutoScaleMode = AutoScaleMode.Dpi;
        Font = new Font("Segoe UI", 10);
        BackColor = Canvas;
        ForeColor = Ink;
        using var iconData = typeof(DeskWindow).Assembly.GetManifestResourceStream("Desk.Brand.Icon.ico")!;
        using var resourceIcon = new Icon(iconData);
        var brandIcon = (Icon)resourceIcon.Clone();
        Icon = brandIcon;
        tray.Icon = brandIcon;
        quality.Items.AddRange(["1080p 60 FPS", "4K 60 FPS"]);
        quality.SelectedIndex = 0;

        enroll = MakeButton("导入登记配置", ImportEnrollment);
        setup = MakeButton("完成 Desk Remote 设置", Initialize);
        copyDiagnostics = MakeButton("复制组网诊断", CopyDiagnostics);
        generate = MakeButton("生成连接密码", ShowPassword);
        assistance = MakeButton("临时协助", ShowAssistance);
        copyCode = MakeButton("复制设备码", () => { Clipboard.SetText(ownCode.Text); return Task.CompletedTask; });
        connect = MakeButton("连接", () => Connect(null));
        connectAssigned = MakeButton("连接所选设备", () => Connect((devices.SelectedItem as Entry)?.Device.Id));
        disconnect = MakeButton("断开", () => { stopStream?.Cancel(); return Task.CompletedTask; });

        var content = new TableLayoutPanel
        {
            Dock = DockStyle.Fill, Padding = new Padding(18), ColumnCount = 1, RowCount = 4,
        };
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
        brand.Margin = new Padding(0, 0, 0, 12);
        content.Controls.Add(brand);
        content.Controls.Add(Row(setup, enroll, copyDiagnostics));

        var workspace = new TableLayoutPanel { Dock = DockStyle.Fill, ColumnCount = 2, RowCount = 1, Margin = Padding.Empty };
        workspace.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        workspace.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, 336));
        content.Controls.Add(workspace);

        var devicePanel = new TableLayoutPanel
        {
            Dock = DockStyle.Fill, ColumnCount = 1, RowCount = 3, BackColor = Color.White,
            Padding = new Padding(14), Margin = new Padding(0, 0, 12, 0), BorderStyle = BorderStyle.FixedSingle,
        };
        devicePanel.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        devicePanel.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
        devicePanel.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        devicePanel.Controls.Add(Row(Heading("我的设备"), search));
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
        localHealth.MaximumSize = new Size(275, 0);
        StylePrimary(connect);
        sidebar.Controls.Add(Card("连接远程", Row(code), Row(password), Row(quality, connect)));
        sidebar.Controls.Add(Card("本机", Row(ownCode, copyCode), Row(localHealth), Row(receive), Row(assistance, generate)));

        status.ForeColor = Muted;
        content.Controls.Add(status);
        Controls.Add(content);
        var trayMenu = new ContextMenuStrip();
        trayMenu.Items.Add("打开 Desk Remote", null, (_, _) => ShowDeskWindow());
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
            tray.Visible = true;
            await Execute(Initialize);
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
            timer.Stop();
            streaming.StopHost();
            if (player is { HasExited: false } && !closeAfterRelease)
            {
                args.Cancel = true;
                closeAfterRelease = true;
                stopStream?.Cancel();
            }
        };
        FormClosed += (_, _) =>
        {
            tray.Visible = false;
            trayMenu.Dispose();
            tray.Dispose();
            mark.Dispose();
            brandIcon.Dispose();
            timer.Dispose();
        };
        RefreshControls();
    }

    private void ShowDeskWindow()
    {
        Show();
        if (WindowState == FormWindowState.Minimized) WindowState = FormWindowState.Normal;
        Activate();
    }

    private static FlowLayoutPanel Row(params Control[] controls)
    {
        var row = new FlowLayoutPanel { Dock = DockStyle.Fill, AutoSize = true, WrapContents = false, Margin = new Padding(0, 0, 0, 8) };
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
        setup.Visible = !ready || repairNeeded || (!client.Registered && enrollmentRetry);
        setup.Text = repairNeeded ? "修复组网" : "完成 Desk Remote 设置";
        setup.Enabled = !busy;
        copyDiagnostics.Visible = repairNeeded;
        copyDiagnostics.Enabled = !busy;
        enroll.Enabled = !busy && ready && !client.Registered;
        generate.Enabled = !busy && ready && client.Registered;
        assistance.Enabled = generate.Enabled;
        copyCode.Enabled = ownCode.Text.Length == 9;
        bool canConnect = !busy && ready && client.Registered && player is null;
        connect.Enabled = canConnect && code.Text.Length == 9 && !string.IsNullOrWhiteSpace(password.Text);
        connectAssigned.Enabled = canConnect && devices.SelectedItem is Entry { Device: { Status: "ready", Occupied: false } };
        disconnect.Enabled = player is not null && !busy;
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
        ownCode.Text = await client.Code();
        status.Text = "已登记。";
        nextHostTick = default;
    }

    private async Task Initialize()
    {
        status.Text = "正在准备 Desk Remote…";
        await Installation.PrepareComponents();
        if (!Installation.Ready || repairNeeded)
        {
            const string message = "Desk Remote 需要 Windows 管理员授权来启动自己的后台组网服务，并配置仅组网地址可访问的串流端口。";
            if (MessageBox.Show(this, message, Text, MessageBoxButtons.OKCancel, MessageBoxIcon.Information) != DialogResult.OK)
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
        if (client.Registered) ownCode.Text = await client.Code();
        status.Text = client.Registered ? "已登记。" : "请选择登记配置。";
        nextHostTick = default;
    }

    private async Task ShowPassword()
    {
        if (MessageBox.Show(this, "生成新密码会替换旧密码。继续？", Text, MessageBoxButtons.OKCancel) != DialogResult.OK) return;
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
        if (polling || busy || closing || !Installation.Ready || !client.Registered) return;
        polling = true;
        try
        {
            if (DateTimeOffset.UtcNow >= nextHostTick)
            {
                nextHostTick = DateTimeOffset.UtcNow.AddSeconds(14);
                if (ownCode.Text == "未登记") ownCode.Text = await client.Code();
                UpdateDevices(await client.Devices());
                await UpdateHostHealth();
            }
            if (receive.Checked && localAddress is not null) await streaming.AcceptPairing();
        }
        catch (Exception exception) { if (!busy && !closing) status.Text = exception.Message; }
        finally { polling = false; }
    }

    private async Task UpdateHostHealth()
    {
        string? issue = "receive-disabled";
        string? address = null;
        string? failure = null;
        if (receive.Checked)
        {
            try
            {
                address = await streaming.Join();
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
        await client.Heartbeat(issue, address);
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

    private async Task Connect(string? deviceID)
    {
        string remoteCode = code.Text.Trim();
        string remotePassword = password.Text.Trim();
        if (deviceID is null && (remoteCode.Length != 9 || !remoteCode.All(char.IsAsciiDigit) || remotePassword.Length == 0))
            throw new InvalidOperationException("请输入 9 位设备码和连接密码。");
        password.Clear();
        status.Text = "建立组网通道";
        await streaming.Join();
        status.Text = "验证设备访问权限";
        var session = await client.Acquire(deviceID, remoteCode, remotePassword);
        try
        {
            player = await streaming.OpenStream(session, quality.SelectedIndex == 1, stage => status.Text = stage);
            stopStream = new CancellationTokenSource();
            _ = MonitorStream(player, session.Lease, stopStream);
            status.Text = "远控会话已启动";
        }
        catch
        {
            try { await client.Release(session.Lease); } catch (Exception) { }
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
        catch (Exception exception) { if (!closing) status.Text = $"会话已断开。{exception.Message}"; }
        finally
        {
            if (!process.HasExited) process.Kill();
            process.Dispose();
            player = null;
            stop.Dispose();
            stopStream = null;
            try { await client.Release(lease); } catch (Exception) { }
            if (closeAfterRelease) Close();
            else if (!closing) RefreshControls();
        }
    }

    private sealed record Entry(Device Device)
    {
        public override string ToString() =>
            $"{Device.Name}    {Device.Code}    {(Device.Occupied && Device.Status == "ready" ? "正在使用" : Device.StatusDetail ?? (Device.Status == "ready" ? "可连接" : "不可用"))}";
    }
}
