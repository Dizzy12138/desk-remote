using System.Security.Cryptography;
using System.Text.Json;

namespace DeskWindows;

// Only entries in the product inventory are candidates for replacement or removal.
// Identity stores, transfers, network state and component runtime data are never inventory entries.
internal sealed record InstallationFiles(string Version, Dictionary<string, string> Digests)
{
    internal const string Manifest = "installed-files.json";
    internal const string Main = "Desk Remote.exe";
    internal const string Notices = "THIRD-PARTY.txt";
    internal static readonly string[] Network = ["tailscale.exe", "tailscaled.exe", "wintun.dll", "LICENSE", "WINTUN-LICENSE.txt"];
    private static readonly string[] MeshFiles = [Main, Notices, "Sunshine/sunshine.exe", "Moonlight/Moonlight.exe",
        .. Network.Select(file => "Network/" + file)];
    private static readonly string[] RtcFiles = [Main, Notices, Rtc.Helper];
    internal static string[] Required => Rtc.Enabled ? RtcFiles : MeshFiles;
    /// <summary>Folders of separate components. 2.0 has none, but still replaces and removes those of 1.x.</summary>
    internal static readonly string[] MeshFolders = ["Network", "Sunshine", "Moonlight"];
    // Keep this separate from historical manifest validation: older inventories
    // must remain readable for rollback and uninstall.
    internal static readonly string[] PlayerRuntime = [
        "platforms/qwindows.dll", "Qt6Core.dll", "Qt6Gui.dll", "Qt6Network.dll", "Qt6Quick.dll",
        "SDL2.dll", "avcodec-63.dll", "avutil-61.dll", "msvcp140.dll", "vcruntime140.dll",
        "vcruntime140_1.dll", "libcrypto-3-x64.dll", "libssl-3-x64.dll"
    ];

    internal static bool RuntimePresent(string root) => Required
        .Concat(Rtc.Enabled ? [] : PlayerRuntime.Select(n => "Moonlight/" + n))
        .All(n => new FileInfo(FileAt(root, n)) is { Exists: true, Length: > 0 });

    internal static bool CanReuse(string root)
    {
        try { return RuntimePresent(root) && Read(root)?.Matches(root) == true; }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or InvalidDataException or JsonException)
        {
            return false;
        }
    }

    internal static readonly StringComparer Compare = StringComparer.OrdinalIgnoreCase;

    internal static string FileAt(string root, string name)
    {
        string[] parts = name.Split('/');
        if (parts.Any(p => p is "" or "." or ".." || p.EndsWith('.') || p.EndsWith(' ') ||
            p.IndexOfAny(['\\', ':', '\0', '\n', '\r']) >= 0) ||
            (name != Manifest && !MeshFiles.Contains(name, Compare) && !RtcFiles.Contains(name, Compare) &&
                !(parts.Length > 1 && parts[0] is "Sunshine" or "Moonlight")))
            throw new InvalidDataException("安装清单包含未知文件路径。");
        var path = root;
        NoLink(root);
        foreach (var part in parts)
        {
            path = Path.Combine(path, part);
            NoLink(path);
        }
        return path;
    }

    internal static void NoLink(string path)
    {
        try
        {
            if ((File.GetAttributes(path) & FileAttributes.ReparsePoint) != 0)
                throw new InvalidDataException("安装路径含重解析点，已保留原目录，请检查目录权限。");
        }
        catch (FileNotFoundException) { }
        catch (DirectoryNotFoundException) { }
    }

    internal static string Digest(string path)
    {
        using var stream = File.OpenRead(path);
        return Convert.ToHexString(SHA256.HashData(stream));
    }

    internal static InstallationFiles Inventory(string stage, string revision)
    {
        // stage is a fresh protected directory under Program Files, never an existing installation.
        var names = Directory.EnumerateFiles(stage, "*", SearchOption.AllDirectories)
            .Select(path => Path.GetRelativePath(stage, path).Replace('\\', '/'));
        var result = new InstallationFiles(revision, names.ToDictionary(n => n, n => Digest(FileAt(stage, n)), Compare));
        result.Validate();
        File.WriteAllBytes(FileAt(stage, Manifest), JsonSerializer.SerializeToUtf8Bytes(result));
        return result;
    }

    internal static InstallationFiles? Read(string directory)
    {
        string path = FileAt(directory, Manifest);
        if (!File.Exists(path)) return null;
        var entry = JsonSerializer.Deserialize<InstallationFiles>(File.ReadAllBytes(path))
            ?? throw new InvalidDataException("安装记录不完整。");
        entry.Validate();
        return entry with { Digests = new(entry.Digests, Compare) };
    }

    private void Validate()
    {
        if (!System.Version.TryParse(Version, out _) || Digests is null || Digests.ContainsKey(Manifest) ||
            // An upgrade reads the inventory of either generation.
            MeshFiles.Any(n => !Digests.Keys.Contains(n, Compare)) && RtcFiles.Any(n => !Digests.Keys.Contains(n, Compare)) ||
            Digests.Values.Any(d => d is not { Length: 64 } || !d.All(char.IsAsciiHexDigit)))
            throw new InvalidDataException("安装清单缺少必要组件或校验值。");
    }

    internal bool Matches(string root) => Digests.All(kv =>
    {
        string path = FileAt(root, kv.Key);
        return File.Exists(path) && Compare.Equals(Digest(path), kv.Value);
    });

    internal static void CheckUpgrade(string? installed, string next)
    {
        if (installed is not null && System.Version.Parse(installed) > System.Version.Parse(next))
            throw new InvalidOperationException("本机已安装更新版本，请使用最新版安装包。");
    }

    internal static bool ServiceOwned(string? image, string? account, string exe, bool host)
    {
        if (!Compare.Equals(account, "LocalSystem") && !Compare.Equals(account, @"NT AUTHORITY\SYSTEM")) return false;
        string command = $"\"{exe}\"" + (host ? " --host-service" : "");
        return Compare.Equals(image?.Trim(), command);
    }

    internal static bool LegacyFirewallTarget(string path, string exe)
    {
        string name = Path.GetFileName(path);
        if (!Compare.Equals(Path.GetFileName(exe), Main))
            return Compare.Equals(name, "sunshine.exe") &&
                path.Replace('\\', '/').Contains("/DeskRemote/components-", StringComparison.OrdinalIgnoreCase);
        return Compare.Equals(name, Main) ||
            name.StartsWith("Desk Remote ", StringComparison.OrdinalIgnoreCase) &&
            (name.EndsWith(" Windows x64.exe", StringComparison.OrdinalIgnoreCase) ||
             name.EndsWith(" Windows x64 TEST.exe", StringComparison.OrdinalIgnoreCase));
    }

    // Windows Firewall can reorder ports and coalesce adjacent numbers into
    // ranges. Only claim an exact match, never a broader or wildcard rule.
    internal static bool SamePorts(string? rule, string expected)
    {
        if (string.IsNullOrWhiteSpace(rule)) return false;
        if (expected == "*") return rule == "*";
        var remaining = expected.Split(',').Select(int.Parse).ToHashSet();
        foreach (var item in rule.Split(','))
        {
            var parts = item.Split('-');
            if (parts.Length > 2 || !ushort.TryParse(parts[0], out ushort first) ||
                !ushort.TryParse(parts[^1], out ushort last) || last < first || last - first >= remaining.Count)
                return false;
            for (int port = first; port <= last; port++)
                if (!remaining.Remove(port)) return false;
        }
        return remaining.Count == 0;
    }

    internal static bool LegacyProtocol(string? label, string? command, string? icon)
    {
        const string end = "\" \"%1\"";
        if (label != "URL:Desk Remote Enrollment" || string.IsNullOrEmpty(command) ||
            !command.StartsWith('"') || command.Length <= end.Length + 1 ||
            !command.EndsWith(end, StringComparison.Ordinal)) return false;
        string target = command[1..^end.Length];
        return !target.Contains('"') && Compare.Equals(icon, $"\"{target}\",0") &&
               LegacyFirewallTarget(target.Replace('\\', '/'), Main);
    }

    internal static bool SameOrigin(string? first, string? second)
    {
        static Uri? Parse(string? source) =>
            Uri.TryCreate(source, UriKind.Absolute, out var uri) && uri.Scheme == "https" && !uri.IsLoopback &&
            uri.AbsolutePath == "/" && uri.UserInfo.Length == 0 && uri.Query.Length == 0 && uri.Fragment.Length == 0
                ? uri : null;
        return Parse(first) is { } origin && origin.Equals(Parse(second));
    }
}

// Undo changes in reverse order, including on partial failure. In particular,
// stopping the replacement services and restoring the files must precede
// restarting the previous services. Never skip the remaining steps on error.
internal sealed class MaintenanceChanges : IDisposable
{
    private readonly Stack<Action> undo = [];
    internal void OnFailure(Action restore) => undo.Push(restore);
    internal void Commit() => undo.Clear();
    public void Dispose()
    {
        var failures = new List<Exception>();
        while (undo.TryPop(out var restore))
        {
            try { restore(); }
            catch (Exception error) { failures.Add(error); }
        }
        if (failures.Count > 0)
            throw new AggregateException("部分设置无法自动恢复，请保留原文件并重新运行安装包进行修复。", failures);
    }
}

internal readonly record struct PreviousService(int Start, bool Delayed, bool WasRunning)
{
    internal string Startup => Start switch
    {
        2 => Delayed ? "delayed-auto" : "auto",
        3 => "demand",
        4 => "disabled",
        _ => throw new InvalidOperationException("无法识别原服务启动设置，已保留。")
    };
}

// Move only inventory entries on the same volume. An interrupted operation
// preserves unrecognized files, including unexpected files in the scratch area.
internal sealed class InstallationSwap(string root, string rollback) : IDisposable
{
    private readonly List<(string Destination, string? Saved, string? Replacement)> moves = [];
    private bool committed;

    internal void Apply(string stage, InstallationFiles next, InstallationFiles? previous, bool existingNetwork)
    {
        InstallationFiles.CheckUpgrade(previous?.Version, next.Version);
        var changes = new List<(string Name, bool Remove)>();
        foreach (string name in next.Digests.Keys.Append(InstallationFiles.Manifest))
        {
            string destination = InstallationFiles.FileAt(root, name);
            if (File.Exists(destination))
            {
                if (name != InstallationFiles.Manifest && previous?.Digests.ContainsKey(name) != true &&
                    !(existingNetwork && name.StartsWith("Network/", StringComparison.Ordinal)))
                    throw new InvalidDataException($"安装目录已有未识别的文件 {name}，已保留。");
                if (name != InstallationFiles.Manifest &&
                    InstallationFiles.Compare.Equals(InstallationFiles.Digest(destination), next.Digests[name])) continue;
            }
            changes.Add((name, false));
        }
        if (previous is not null)
        {
            foreach (var file in previous.Digests.Where(x => !next.Digests.ContainsKey(x.Key)))
            {
                string destination = InstallationFiles.FileAt(root, file.Key);
                if (File.Exists(destination) &&
                    InstallationFiles.Compare.Equals(InstallationFiles.Digest(destination), file.Value))
                    changes.Insert(0, (file.Key, true));
            }
        }
        foreach (var change in changes)
        {
            string destination = InstallationFiles.FileAt(root, change.Name);
            Directory.CreateDirectory(Path.GetDirectoryName(destination)!);
            string? source = change.Remove ? null : InstallationFiles.FileAt(stage, change.Name);
            string? replacement = source is null ? null : change.Name == InstallationFiles.Manifest
                ? InstallationFiles.Digest(source) : next.Digests[change.Name];
            Backup(change.Name, destination, replacement);
            if (source is not null) Move(source, destination);
        }
    }

    private static void Move(string source, string destination)
    {
        // SCM can report STOPPED just before Windows releases the image.
        for (int attempt = 0; ; attempt++)
        {
            try { File.Move(source, destination); return; }
            catch (IOException ex) when (OperatingSystem.IsWindows() && attempt < 5 && (ex.HResult & 0xffff) is 32 or 33)
            { Thread.Sleep(100 << attempt); }
        }
    }

    private void Backup(string name, string destination, string? replacement)
    {
        string? saved = null;
        if (File.Exists(destination))
        {
            saved = InstallationFiles.FileAt(rollback, name);
            Directory.CreateDirectory(Path.GetDirectoryName(saved)!);
            Move(destination, saved);
        }
        moves.Add((destination, saved, replacement));
    }

    // Move the running image first. A Windows sharing violation must not
    // leave the machine without its service registrations or other binaries.
    internal string PrepareRemoval(InstallationFiles installed)
    {
        string image = InstallationFiles.FileAt(root, InstallationFiles.Main);
        if (!InstallationFiles.Compare.Equals(InstallationFiles.Digest(image), installed.Digests[InstallationFiles.Main]))
            throw new InvalidDataException("应用与安装记录不一致，请先修复。");
        Backup(InstallationFiles.Main, image, null);
        foreach (var (name, hash) in installed.Digests)
        {
            if (InstallationFiles.Compare.Equals(name, InstallationFiles.Main)) continue;
            string destination = InstallationFiles.FileAt(root, name);
            if (File.Exists(destination) && InstallationFiles.Compare.Equals(InstallationFiles.Digest(destination), hash))
                Backup(name, destination, null);
        }
        Backup(InstallationFiles.Manifest, InstallationFiles.FileAt(root, InstallationFiles.Manifest), null);
        return InstallationFiles.FileAt(rollback, InstallationFiles.Main);
    }

    internal void Commit()
    {
        committed = true;
        foreach (var (_, saved, _) in moves)
        {
            if (saved is null) continue;
            try { File.Delete(saved); }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
        }
        CleanEmptyDirectories(rollback);
    }

    private void CleanEmptyDirectories(string directory)
    {
        var folders = new HashSet<string>(InstallationFiles.Compare);
        foreach (var (_, path, _) in moves)
            for (string? parent = Path.GetDirectoryName(path); parent != null &&
                 !InstallationFiles.Compare.Equals(parent, directory); parent = Path.GetDirectoryName(parent))
                folders.Add(parent);
        foreach (string folder in folders.OrderByDescending(path => path.Length).Append(directory))
        {
            try { Directory.Delete(folder, recursive: false); }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
        }
    }

    public void Dispose()
    {
        if (committed) return;
        bool failed = false;
        foreach (var (destination, saved, replacement) in Enumerable.Reverse(moves))
        {
            try
            {
                if (File.Exists(destination))
                {
                    if (replacement is null || !InstallationFiles.Compare.Equals(InstallationFiles.Digest(destination), replacement))
                    {
                        failed = true;
                        continue;
                    }
                    File.Delete(destination);
                }
                if (saved is not null) Move(saved, destination);
            }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException) { failed = true; }
        }
        if (failed) throw new IOException($"无法恢复全部旧组件，已保留备份目录 {rollback}。");
        CleanEmptyDirectories(rollback);
    }
}
