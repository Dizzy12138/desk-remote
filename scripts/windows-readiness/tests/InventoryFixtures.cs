using System.Security.Cryptography;
using System.Text;
using DeskWindows;

internal static class InventoryFixtures
{
    internal static int Run(string scratch)
    {
        string root = Path.Combine(scratch, "Desk Remote");
        var files = InstallationFiles.Required.Append("Sunshine/zlib1.dll").ToDictionary(
            name => name, name => Encoding.UTF8.GetBytes($"inert fixture: {name}"));
        var expected = files.Where(p => p.Key.Contains('/')).ToDictionary(
            p => p.Key, p => Convert.ToHexString(SHA256.HashData(p.Value)));
        int checks = 0;
        void VerifyInstall(int code, string marker)
        {
            var result = InstallationReport.VerifyInstall(root, expected.Keys);
            if (result.Code != code || !result.Message.Contains(marker) || result.Message.Contains(root))
                throw new Exception($"Unexpected install check {result.Code}: {result.Message}");
            checks++;
        }
        void AssertReport(bool managed, bool verifyApp, string[] required, params string[] forbidden)
        {
            int calls = 0;
            int Verify(string path)
            {
                if (path != Path.Combine(root, InstallationFiles.Main)) throw new Exception("Unexpected trust input");
                calls++;
                return unchecked((int)0x800B0100);
            }
            var report = string.Join("\n", InstallationReport.Inspect(root, expected, managed, Verify));
            if (calls != (verifyApp ? 1 : 0) || !required.All(report.Contains) ||
                forbidden.Any(report.Contains) || report.Contains(root)) throw new Exception("Unexpected report: " + report);
            checks++;
        }

        AssertReport(false, false, ["[ABSENT]", "未安装 Desk Remote"], "[INVENTORY]", "主程序", "匹配");
        VerifyInstall(4, "ABSENT");
        if (Directory.Exists(root)) throw new Exception("Inspection created a missing installation");
        Directory.CreateDirectory(root);
        AssertReport(false, false, ["[INVENTORY]", "缺少主程序", "Network · 0/5"], "[PREINSTALL]", "[ABSENT]");
        Directory.CreateDirectory(Path.Combine(root, "Network"));
        foreach (string name in InstallationFiles.Network.Take(3))
            File.WriteAllBytes(Path.Combine(root, "Network", name), files["Network/" + name]);
        AssertReport(false, false, ["[PREINSTALL]", "Sunshine · 尚未安装", "Moonlight · 尚未安装",
            "Network · 3/5 匹配，缺少 2，摘要不同 0"], "缺少主程序", "[ABSENT]");
        VerifyInstall(4, "ABSENT");
        foreach (var pair in files)
        {
            string path = Path.Combine(root, pair.Key);
            Directory.CreateDirectory(Path.GetDirectoryName(path)!);
            File.WriteAllBytes(path, pair.Value);
        }
        AssertReport(true, true, ["[INVENTORY]", "企业 MSI", "主程序 · 离线验签 0x800B0100"], "[PREINSTALL]", "[ABSENT]");
        VerifyInstall(5, "NO_MANIFEST");
        var inventory = InstallationFiles.Inventory(root, "1.0.1");
        var manifest = Path.Combine(root, InstallationFiles.Manifest);
        File.WriteAllText(Path.Combine(root, "Network", "startup.log"), "runtime only");
        VerifyInstall(0, $"PASS · {inventory.Digests.Count}");
        var original = File.ReadAllBytes(manifest);
        File.WriteAllText(manifest, "{");
        VerifyInstall(1, "ERROR");
        inventory.Digests.Remove("Sunshine/zlib1.dll");
        File.WriteAllBytes(manifest, System.Text.Json.JsonSerializer.SerializeToUtf8Bytes(inventory));
        VerifyInstall(6, "MISMATCH");
        File.WriteAllBytes(manifest, original);
        AssertReport(false, true, ["[INVENTORY]", "Sunshine · 2/2", "Moonlight · 1/1", "Network · 5/5",
            "主程序 · 离线验签 0x800B0100", "安装清单与本机文件一致"], "[ABSENT]", "[PREINSTALL]", "暂缓升级");
        File.WriteAllText(Path.Combine(root, "Moonlight", "Moonlight.exe"), "changed");
        VerifyInstall(6, "MISMATCH");
        File.Delete(Path.Combine(root, "Sunshine", "zlib1.dll"));
        AssertReport(false, true, ["Sunshine · 1/2 匹配，缺少 1，摘要不同 0",
            "Moonlight · 0/1 匹配，缺少 0，摘要不同 1", "安装清单不匹配"], "[PREINSTALL]", "安装清单与本机文件一致");
        File.WriteAllBytes(Path.Combine(root, "Moonlight", "Moonlight.exe"), files["Moonlight/Moonlight.exe"]);
        VerifyInstall(6, "MISMATCH");
        return checks;
    }
}
