using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text.Json;
using Microsoft.Win32;

namespace DeskWindows;

internal static class Probe
{
    private const string Pin = "233008e46f4c0e501a586cbfd6c4fd4a4c0d414a0b5fc7f13c070eb92ec3824b";
    private static readonly string Root = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "Desk Remote");
    private static Stream Resource(string name) => typeof(Probe).Assembly.GetManifestResourceStream("Probe." + name)!;
    private static readonly Dictionary<string, string> Expected = JsonSerializer.Deserialize<Dictionary<string, string>>(Resource("Digests"))!;
    private static SunshineCheck.Result Check(bool launch) =>
        new SunshineCheck(Root, () => Resource("Sunshine"), Pin, Expected, Trust.Check,
            Process.Start, File.Delete).Run(launch);

    [STAThread]
    private static int Main(string[] args)
    {
        if (args is ["--verify-install"])
        {
            var result = InstallationReport.VerifyInstall(Root, Expected.Keys);
            Console.WriteLine(result.Message);
            return result.Code;
        }
        ApplicationConfiguration.Initialize();
        if (args.Length > 0)
        {
            // For automation, redirect stdout. No device, user or path information is printed.
            if (args is not (["--report"] or ["--report", "--launch-help" or "--prepare-only"])) return 64;
            try
            {
                using var layout = new DeskWindow();
                Console.WriteLine(layout.Measure());
            }
            catch (Exception error) { Console.WriteLine($"[LAYOUT] {SunshineCheck.Describe(error)}"); }
            try
            {
                Console.WriteLine(Inspect());
                if (args.Length == 2)
                {
                    var result = Check(args[1] == "--launch-help");
                    Console.WriteLine(result.Summary);
                    return result.Code;
                }
                return 0;
            }
            catch (Exception error) { Console.WriteLine($"[INVENTORY] FAIL · {SunshineCheck.Describe(error)}"); return 1; }
        }
        using var form = new Form { Text = "Desk Remote 1.0.1 · Windows 离线验证", AutoScaleDimensions = new SizeF(96, 96),
            AutoScaleMode = AutoScaleMode.Dpi, ClientSize = new Size(620, 425), StartPosition = FormStartPosition.CenterScreen,
            Font = new Font("Segoe UI", 10), Padding = new Padding(14) };
        var details = new TextBox { Multiline = true, ReadOnly = true, Dock = DockStyle.Fill,
            ScrollBars = ScrollBars.Vertical, BackColor = Color.White, Text = "正在读取本机安装组件…" };
        var test = new Button { Text = "验证 Sunshine 启动（只执行 --help）", Dock = DockStyle.Bottom,
            Height = 44, Enabled = false };
        form.Controls.AddRange([details, test]);
        bool running = false;
        form.FormClosing += (_, e) => e.Cancel = running && e.CloseReason == CloseReason.UserClosing;
        form.Shown += async (_, _) =>
        {
            try
            {
                using var layout = new DeskWindow();
                details.Text = layout.Measure() + Environment.NewLine;
            }
            catch { details.Text = "无法完成布局测量。\r\n"; }
            try
            {
                var result = await Task.Run(Inspect);
                if (form.IsDisposed) return;
                details.AppendText(result);
                test.Enabled = true;
            }
            catch (Exception error) { if (!form.IsDisposed) details.AppendText($"[INVENTORY] FAIL · {SunshineCheck.Describe(error)}"); }
        };
        test.Click += async (_, _) =>
        {
            if (running) return;
            running = true;
            test.Enabled = false;
            try { details.AppendText("\r\n" + (await Task.Run(() => Check(true))).Summary); }
            catch (Exception e) { details.AppendText($"\r\n[CHECK] FAIL · {SunshineCheck.Describe(e)}"); }
            finally { running = false; }
        };
        Application.Run(form);
        return 0;
    }

    private static string ServiceRegistration(string name, string path, bool host)
    {
        using var key = Registry.LocalMachine.OpenSubKey(@"SYSTEM\CurrentControlSet\Services\" + name);
        if (key == null) return "未登记";
        return InstallationFiles.ServiceOwned(key.GetValue("ImagePath") as string,
            key.GetValue("ObjectName") as string, path, host) ? "已登记" : "未识别，暂缓升级";
    }

    private static string Inspect()
    {
        using var source = Resource("Sunshine");
        if (!SunshineCheck.Matches(source, Pin)) throw new InvalidDataException();
        var lines = new List<string> { "官方 Sunshine lite 2026.914.233613 · ZIP SHA-256 匹配",
            "已知上游 PE 证书表越界。本工具不修改签名，不改变 Windows 策略。" };
        InstallationFiles.NoLink(Root);
        string agent = ServiceRegistration("DeskRemoteHost", Path.Combine(Root, InstallationFiles.Main), true);
        string network = ServiceRegistration("DeskRemoteNetwork", Path.Combine(Root, "Network", "tailscaled.exe"), false);
        lines.Add($"服务登记 · 组网 {network} · 无人值守 {agent}");
        using var managed = Registry.LocalMachine.OpenSubKey(@"SOFTWARE\DeskRemote");
        bool managedMsi = managed?.GetValue("InstalledVersion") is string;
        if (managedMsi) lines.Add("已有企业 MSI，请仅通过原渠道升级。");
        lines.AddRange(InstallationReport.Inspect(Root, Expected, managedMsi, Trust.Check));
        return string.Join(Environment.NewLine, lines);
    }
}

// Offline policy query only. Never prompt to install a certificate or change the trust store.
internal static class Trust
{
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct FileData { public uint Size; public string Name; public IntPtr File, Known; }
    [StructLayout(LayoutKind.Sequential)]
    private struct Data
    {
        public uint Size;
        public IntPtr Policy, Callback;
        public uint Ui, Revocation, Type;
        public IntPtr File;
        public uint Action;
        public IntPtr State, Url;
        public uint Flags, Context;
        public IntPtr Settings;
    }
    [DllImport("wintrust.dll", ExactSpelling = true)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    private static extern int WinVerifyTrust(IntPtr window, ref Guid action, ref Data data);
    internal static int Check(string path)
    {
        var file = new FileData { Size = (uint)Marshal.SizeOf<FileData>(), Name = path };
        var data = new Data { Size = (uint)Marshal.SizeOf<Data>(), Ui = 2, Type = 1, Flags = 0x1000,
            File = Marshal.AllocHGlobal((int)file.Size) };
        Guid verify = new("00AAC56B-CD44-11D0-8CC2-00C04FC295EE");
        try
        {
            Marshal.StructureToPtr(file, data.File, false);
            try { return WinVerifyTrust(new IntPtr(-1), ref verify, ref data); }
            finally { Marshal.DestroyStructure<FileData>(data.File); }
        }
        finally { Marshal.FreeHGlobal(data.File); }
    }
}
