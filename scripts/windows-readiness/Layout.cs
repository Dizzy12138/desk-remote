namespace DeskWindows;

internal sealed partial class DeskWindow
{
    internal string Measure()
    {
        Text = "Desk Remote · 只读布局检查";
        Enabled = false;
        ShowInTaskbar = false;
        setup.Visible = copyDiagnostics.Visible = retryRefresh.Visible = false;
        disconnect.Visible = copyCode.Visible = generate.Visible = copyPassword.Visible = false;
        receive.Visible = assistance.Visible = enableUnattendedButton.Visible = false;
        connect.Text = "登录 / 注册";
        Show();
        var initial = Size;
        var failures = new HashSet<string>();
        var details = new HashSet<string>();
        int cases = 0;
        foreach (var size in new[] { initial, MinimumSize }.Distinct())
        {
            Size = size;
            if (!Screen.FromControl(this).WorkingArea.Contains(Bounds)) failures.Add("窗口超界");
            foreach (bool connected in new[] { false, true })
            {
                cases++;
                ownCode.Text = connected ? "123 456 789" : "尚未绑定";
                controllerAccountButton.Text = connected ? "账号：layout-probe@example.invalid" : "登录 / 注册账号";
                connect.Text = connected ? "连接" : "登录 / 注册";
                connectHint.Text = connected ? "只通过直连串流。跨组织请用临时密码。" : "登录后可输入连接密码，设备码会保留。";
                passwordHint.Text = "密码  ••••••••";
                passwordHint.Visible = copyCode.Visible = copyPassword.Visible = generate.Visible = connected;
                assistance.Visible = enableUnattendedButton.Visible = receive.Visible = connected;
                bindThisComputer.Visible = enrollLinkButton.Visible = enroll.Visible = !connected;
                activeHostLabel.Text = "对方正在控制本机，点击立即断开可结束连接。";
                activeHostBar.Visible = connected;
                PerformLayout();
                foreach (Control c in new Control[] { code, password, connect, ownCode, controllerAccountButton,
                    connected ? copyCode : bindThisComputer, connected ? disconnectHostButton : enrollLinkButton })
                {
                    // Check the field itself after revealing it. A card can be taller
                    // than the viewport even when every field is individually reachable.
                    if (!c.Visible || c.Width < 2 || c.Height < 2) failures.Add("控件隐藏");
                    for (var p = c.Parent; p is not null; p = p.Parent)
                        if (p is ScrollableControl { AutoScroll: true } sc)
                        {
                            sc.ScrollControlIntoView(c);
                            sc.PerformLayout();
                        }
                    var screen = c.Parent!.RectangleToScreen(c.Bounds);
                    for (var parent = c.Parent; parent is not null; parent = parent.Parent)
                    {
                        Rectangle area = parent.ClientRectangle;
                        area.Inflate(2, 2);
                        var position = parent.RectangleToClient(screen);
                        if (!area.Contains(position))
                        {
                            string control = c == ownCode ? "id" : c == copyCode ? "copy" :
                                c == bindThisComputer ? "bind" : c == enrollLinkButton ? "link" :
                                c == controllerAccountButton ? "account" : c == disconnectHostButton ? "stop" :
                                c == code ? "code" : c == password ? "password" : "connect";
                            details.Add($"[LAYOUT] {Width}x{Height} bound={connected} {control} " +
                                $"({position.Left},{position.Top},{position.Width},{position.Height}) " +
                                $"in {parent.GetType().Name}({parent.ClientSize.Width},{parent.ClientSize.Height}) " +
                                $"content {parent.DisplayRectangle.Width}x{parent.DisplayRectangle.Height}");
                            failures.Add(c == disconnectHostButton ? "断开" : c == ownCode || c == copyCode ? "本机码" :
                                c == controllerAccountButton ? "登录" : c == connect || c == code || c == password ? "连接" :
                                c == bindThisComputer ? "绑定" : "登记链接");
                            break;
                        }
                    }
                }
            }
        }
        Hide();
        return $"布局 {DeviceDpi * 100 / 96}% · {cases} 组 · " +
            (failures.Count == 0 ? "主要控件边界正常" : "请复核 " + string.Join("、", failures)) +
            string.Concat(details.Select(line => Environment.NewLine + line));
    }
}
