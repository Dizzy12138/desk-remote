using System.ComponentModel;
using System.Diagnostics;
using System.IO.Compression;
using System.Security.Cryptography;

namespace DeskWindows;

// Closed inputs from the embedded, digest-pinned archive in Probe. The constructor
// accepts inert substitutes for the offline fixture tests, never CLI filenames.
internal sealed class SunshineCheck(
    string root, Func<Stream> resource, string pin, IReadOnlyDictionary<string, string> expected,
    Func<string, int> trust, Func<ProcessStartInfo, Process?> start, Action<string> removeFile)
{
    internal sealed record Result(int Code, string Summary);
    private static readonly string[] Names = ["sunshine.exe", "zlib1.dll"];

    internal static bool Matches(Stream input, string digest) =>
        Convert.ToHexString(SHA256.HashData(input)).Equals(digest, StringComparison.OrdinalIgnoreCase);

    // File.Exists also returns false on ACCESS_DENIED. Never mistake a denial
    // for an absent installation and try running a different copy instead.
    internal static bool Present(string path)
    {
        try { _ = File.GetAttributes(path); return true; }
        catch (FileNotFoundException) { return false; }
        catch (DirectoryNotFoundException) { return false; }
    }

    internal static bool Installed(string directory) =>
        Names.Any(name => Present(InstallationFiles.FileAt(directory, "Sunshine/" + name)));

    internal static string Describe(Exception error)
    {
        string code = error is Win32Exception native ? $"Win32={native.NativeErrorCode} " : "";
        if (error is UnauthorizedAccessException or Win32Exception { NativeErrorCode: 5 } ||
            error.HResult == unchecked((int)0x80070005)) code += "拒绝访问 ";
        return $"{code}{error.GetType().Name} HRESULT=0x{error.HResult:X8}";
    }

    internal Result Run(bool launch)
    {
        List<string> lines = [];
        Stack<(string Name, Action Remove)> cleanup = [];
        string stage = "PATH";
        int code = 1;
        try
        {
            InstallationFiles.NoLink(root);
            string directory = root;
            if (Installed(root)) lines.Add("[SOURCE] 已安装副本");
            else
            {
                lines.Add("[SOURCE] 临时副本");
                stage = "ZIP_HASH";
                using var stream = resource();
                if (!Matches(stream, pin)) throw new InvalidDataException();
                stage = "ZIP_OPEN";
                stream.Position = 0;
                using var zip = new ZipArchive(stream, ZipArchiveMode.Read);
                stage = "TEMP_CREATE";
                directory = Directory.CreateTempSubdirectory("DeskRemote-check-").FullName;
                cleanup.Push(("TEMP", () => Directory.Delete(directory)));
                string folder = Path.Combine(directory, "Sunshine");
                stage = "FOLDER_CREATE";
                Directory.CreateDirectory(folder);
                cleanup.Push(("FOLDER", () => Directory.Delete(folder)));
                foreach (var name in Names)
                {
                    stage = "EXTRACT " + name;
                    string destination = InstallationFiles.FileAt(directory, "Sunshine/" + name);
                    var entry = zip.GetEntry("Sunshine/" + name) ?? throw new InvalidDataException();
                    using var input = entry.Open();
                    stage = "CREATE " + name;
                    using var output = new FileStream(destination, FileMode.CreateNew, FileAccess.Write, FileShare.None);
                    cleanup.Push((name, () => removeFile(InstallationFiles.FileAt(directory, "Sunshine/" + name))));
                    stage = "WRITE " + name;
                    input.CopyTo(output);
                }
                lines.Add("[EXTRACT] OK");
            }

            stage = "CHECK_PATH";
            string exe = InstallationFiles.FileAt(directory, "Sunshine/sunshine.exe");
            string dll = InstallationFiles.FileAt(directory, "Sunshine/zlib1.dll");
            string appFolder = Path.GetDirectoryName(exe)!;
            stage = "READ sunshine.exe";
            using var main = File.OpenRead(exe);
            stage = "HASH sunshine.exe";
            if (!Matches(main, expected["Sunshine/sunshine.exe"])) throw new InvalidDataException();
            stage = "READ zlib1.dll";
            using var library = File.OpenRead(dll);
            stage = "HASH zlib1.dll";
            if (!Matches(library, expected["Sunshine/zlib1.dll"])) throw new InvalidDataException();
            stage = "DLL_CHECK";
            if (Directory.EnumerateFiles(appFolder, "*.dll").Any(path => !InstallationFiles.Compare.Equals(path, dll)))
                throw new InvalidDataException();
            lines.Add("[HASH] sunshine.exe + zlib1.dll SHA-256 匹配");
            stage = "WINTRUST";
            int trustCode = trust(exe);
            lines.Add($"[WINTRUST] 0x{trustCode:X8} · " + (trustCode == 0 ? "离线验签通过" : "离线验签未通过"));
            if (trustCode == unchecked((int)0x80070005)) throw new UnauthorizedAccessException();
            if (launch)
            {
                code = 2;
                stage = "START";
                var options = new ProcessStartInfo(exe) { UseShellExecute = false, WorkingDirectory = appFolder,
                    RedirectStandardOutput = true, RedirectStandardError = true, CreateNoWindow = true };
                options.Environment["PATH"] = Environment.SystemDirectory;
                options.ArgumentList.Add("--help");
                using var process = start(options) ?? throw new IOException();
                lines.Add("[START] Windows 已创建进程");
                stage = "WAIT";
                var stdout = process.StandardOutput.ReadToEndAsync();
                _ = process.StandardError.ReadToEndAsync();
                if (!process.WaitForExit(8000))
                {
                    stage = "TIMEOUT";
                    process.Kill();
                    process.WaitForExit(2000);
                    throw new TimeoutException();
                }
                stage = "HELP";
                lines.Add($"[EXIT] 0x{process.ExitCode:X8}");
                if (process.ExitCode == 0 && stdout.Wait(1000) && stdout.Result.Contains("Usage: ") &&
                    stdout.Result.Contains("--version"))
                {
                    lines.Add("[HELP] PASS · 启动通过。未测试采集、串流或驱动。");
                    code = 0;
                }
                else lines.Add("[HELP] FAIL · 帮助命令未正常完成。");
            }
            else
            {
                lines.Add("[HELP] SKIP · 准备检查完成，未启动 Sunshine。");
                code = 0;
            }
        }
        catch (Exception error)
        {
            lines.Add($"[{stage}] FAIL · {Describe(error)}");
            if (code == 1) lines.Add("[HELP] SKIP · 未启动 Sunshine。");
        }
        finally
        {
            // Cleanup must never discard a process result or obscure a denial
            // during preparation. No attribute, ACL or system policy changes.
            if (cleanup.Count != 0 && !Clean(cleanup, lines) && code == 0) code = 3;
        }
        return new Result(code, string.Join(Environment.NewLine, lines));
    }

    internal static bool Clean(Stack<(string Name, Action Remove)> cleanup, List<string> lines)
    {
        List<string> failed = [];
        while (cleanup.TryPop(out var item))
        {
            try { item.Remove(); }
            catch (Exception error) { failed.Add($"[CLEANUP {item.Name}] FAIL · {Describe(error)}"); }
        }
        if (failed.Count == 0) lines.Add("[CLEANUP] OK");
        else
        {
            lines.AddRange(failed);
            lines.Add("临时目录未清理完，以上启动和验签结果不变。");
        }
        return failed.Count == 0;
    }
}
