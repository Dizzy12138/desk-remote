namespace DeskWindows;

// Shared by GUI, --report and the offline fixture runner. No registry, UI or
// native signature calls are needed to test a complete installation inventory.
internal static class InstallationReport
{
    // Use the installed manifest's hashes (signed release binaries may differ
    // from the test build). Also require every packaged component to be listed.
    internal static (int Code, string Message) VerifyInstall(string root, IEnumerable<string> components)
    {
        try
        {
            if (!SunshineCheck.Present(InstallationFiles.FileAt(root, InstallationFiles.Main)))
                return (4, "[INSTALL] ABSENT · 未找到已安装的主程序。");
            if (!SunshineCheck.Present(InstallationFiles.FileAt(root, InstallationFiles.Manifest)))
                return (5, "[INSTALL] NO_MANIFEST · 未找到 EXE 安装清单。");
            var files = InstallationFiles.Read(root);
            if (files == null || !components.All(files.Digests.ContainsKey) || !files.Matches(root))
                return (6, "[INSTALL] MISMATCH · 清单不完整、文件缺失或摘要不一致。");
            return (0, $"[INSTALL] PASS · {files.Digests.Count} 个文件与安装清单一致。");
        }
        catch (Exception error)
        {
            return (1, $"[INSTALL] ERROR · {SunshineCheck.Describe(error)}");
        }
    }

    internal static IReadOnlyList<string> Inspect(string root, IReadOnlyDictionary<string, string> expected,
        bool managedMsi, Func<string, int> trust)
    {
        InstallationFiles.NoLink(root);
        if (!SunshineCheck.Present(root))
            return [managedMsi ? "[ABSENT] 未找到企业 MSI 安装目录，请核实安装状态。" :
                "[ABSENT] Program Files 下未安装 Desk Remote。",
                "未安装 Sunshine。可在独立临时目录验证官方副本，完成后清理。"];
        if ((File.GetAttributes(root) & FileAttributes.Directory) == 0)
            throw new InvalidDataException("安装目录类型异常。");

        var app = InstallationFiles.FileAt(root, InstallationFiles.Main);
        bool hasApp = SunshineCheck.Present(app);
        var inventory = InstallationFiles.Read(root);
        bool sunshine = SunshineCheck.Installed(root);
        string network = Path.Combine(root, "Network");
        InstallationFiles.NoLink(network);
        bool networkOnly = !hasApp && inventory == null && !managedMsi && !sunshine &&
            !SunshineCheck.Present(InstallationFiles.FileAt(root, "Moonlight/Moonlight.exe")) &&
            SunshineCheck.Present(network) && (File.GetAttributes(network) & FileAttributes.Directory) != 0;
        List<string> lines = [networkOnly ? "[PREINSTALL] 仅检测到组网目录，尚未发现完整桌面安装。" :
            "[INVENTORY] Program Files · Desk Remote 目录已存在"];
        foreach (string part in new[] { "Sunshine", "Moonlight", "Network" })
        {
            int ok = 0, count = 0, present = 0;
            foreach (var pair in expected.Where(p => p.Key.StartsWith(part + "/", StringComparison.Ordinal)))
            {
                count++;
                string file = InstallationFiles.FileAt(root, pair.Key);
                if (!SunshineCheck.Present(file)) continue;
                present++;
                using var stream = File.OpenRead(file);
                if (SunshineCheck.Matches(stream, pair.Value)) ok++;
            }
            if (networkOnly && present == 0 && part != "Network") lines.Add($"{part} · 尚未安装");
            else lines.Add($"{part} · {ok}/{count} 匹配，缺少 {count - present}，摘要不同 {present - ok}");
        }
        if (!networkOnly)
        {
            lines.Add(hasApp ? $"主程序 · 离线验签 0x{trust(app):X8}" : "缺少主程序");
            lines.Add(inventory != null ? inventory.Matches(root) ? "安装清单与本机文件一致" : "安装清单不匹配"
                : managedMsi ? "企业 MSI 安装无独立 EXE 清单。" : "未找到独立安装清单，请核实安装类型。");
        }
        lines.Add(sunshine ? "仅在主程序和依赖与官方原件一致时验证已安装的 Sunshine。"
            : "未安装 Sunshine。可在独立临时目录验证官方副本，完成后清理。");
        return lines;
    }
}
