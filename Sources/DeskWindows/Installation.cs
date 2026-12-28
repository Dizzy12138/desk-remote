using System.IO.Compression;
using System.Reflection;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using System.Text.Json;
using Microsoft.Win32;

namespace DeskWindows;

internal record ManagedPolicy(string? Server, string? Ticket, string Mode, string? UpdateUrl, bool DisableAutoUpdate)
{
    internal Enrollment? ToEnrollment()
    {
        if (string.IsNullOrWhiteSpace(Server) || string.IsNullOrWhiteSpace(Ticket) || !EnrollmentLink.ValidTicket(Ticket))
            return null;
        return new Enrollment(Server, Ticket, Deployment: Mode == "deploy", HostOnly: true, Mode: Mode);
    }
}

internal static class Installation
{
    internal static readonly string Revision = typeof(Installation).Assembly.GetName().Version!.ToString(3);
    private const string CertificateName = "certificate.pem";
    private static readonly Assembly Bundle = typeof(Installation).Assembly;
    internal static readonly bool Embedded = Bundle.GetManifestResourceNames().Contains("Desk.Install." + (Rtc.Enabled ? Rtc.Helper : "Sunshine.zip"));
    internal static readonly string? DefaultServer = Bundle.GetCustomAttributes<AssemblyMetadataAttribute>()
        .SingleOrDefault(a => a.Key == "DeskDefaultServer")?.Value;
    internal static string Components => WindowsMaintenance.Root;
    internal static readonly string NetworkDirectory = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "Desk Remote", "Network");
    internal static readonly string NetworkCLI = Path.Combine(NetworkDirectory, "tailscale.exe");
    private static volatile bool verified;
    internal static bool Ready => verified && File.Exists(Rtc.Enabled ? RtcProcess.Executable : NetworkCLI);

    internal static object? DesktopPolicy(string name)
    {
        try
        {
            using var key = Registry.LocalMachine.OpenSubKey(@"SOFTWARE\Policies\DeskRemote");
            return key?.GetValue(name, null, RegistryValueOptions.DoNotExpandEnvironmentNames);
        }
        catch (Exception ex) when (ex is UnauthorizedAccessException or IOException or System.Security.SecurityException)
        {
            return null;
        }
    }

    internal static ManagedPolicy ReadManagedPolicy()
    {
        string? server = null, ticket = null, mode = null, updateUrl = null;
        bool disableUpdate = false;

        foreach ((RegistryKey hive, string subKey) in new (RegistryKey, string)[]
        {
            (Registry.CurrentUser, @"SOFTWARE\DeskRemote"),
            (Registry.LocalMachine, @"SOFTWARE\DeskRemote"),
            (Registry.LocalMachine, @"SOFTWARE\Policies\DeskRemote"),
        })
        {
            try
            {
                using var key = hive.OpenSubKey(subKey);
                if (key is null) continue;
                // A ticket and its destination must come from the same source.
                // Never combine an old per-user server with a machine ticket.
                if (key.GetValue("Server") is string s && !string.IsNullOrWhiteSpace(s))
                {
                    server = s.Trim();
                    ticket = (key.GetValue("Ticket") as string)?.Trim();
                    mode = null;
                }
                if (key.GetValue("Mode") is string m && !string.IsNullOrWhiteSpace(m)) mode = m.Trim().ToLowerInvariant();
                // Update source and update switch are machine policy only: HKCU is writable by any process of the user.
                if (hive == Registry.CurrentUser) continue;
                if (key.GetValue("UpdateUrl") is string u && !string.IsNullOrWhiteSpace(u)) updateUrl = u.Trim();
                if (key.GetValue("DisableAutoUpdate") is int d) disableUpdate = d != 0;
                else if (key.GetValue("DisableAutoUpdate") is string ds && bool.TryParse(ds, out bool db)) disableUpdate = db;
            }
            catch
            {
                // Ignore inaccessible registry hives.
            }
        }

        if (string.IsNullOrWhiteSpace(ticket) && ReadSecuredTicket() is { } secured &&
            (server is null || InstallationFiles.SameOrigin(server, secured.Server)))
        {
            server = secured.Server;
            ticket = secured.Ticket;
            mode ??= secured.Mode;
        }
        if (string.IsNullOrWhiteSpace(ticket))
        {
            string programDataProfile = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "DeskRemote", "enrollment.json");
            // Standard users can create files in ProgramData, so only trust a profile placed there by an administrator.
            if (File.Exists(programDataProfile) && MachineSecurity.IsAdminOwnedFile(programDataProfile))
            {
                try
                {
                    var profile = JsonSerializer.Deserialize<Enrollment>(File.ReadAllBytes(programDataProfile), DeskClient.Json);
                    if (profile is not null && !string.IsNullOrWhiteSpace(profile.Invitation) &&
                        (server is null || InstallationFiles.SameOrigin(server, profile.Server)))
                    {
                        server = profile.Server;
                        ticket = profile.Invitation;
                        mode ??= profile.Deployment ? "deploy" : "invite";
                    }
                }
                catch
                {
                    // Ignore malformed file.
                }
            }
        }

        string resolvedMode = mode is "invite" or "deploy" or "controller" ? mode : "deploy";
        return new ManagedPolicy(server, ticket, resolvedMode, updateUrl, disableUpdate);
    }

    /// <summary>
    /// Removes the one-time enrollment ticket the MSI stored under HKLM once it has been used: the key is readable by
    /// every local user, and a deployment ticket could otherwise be reused to enroll other machines.
    /// </summary>
    internal static void ForgetInstallTicket()
    {
        try
        {
            using var key = Registry.LocalMachine.OpenSubKey(@"SOFTWARE\DeskRemote", writable: true);
            key?.DeleteValue("Ticket", throwOnMissingValue: false);
        }
        catch (Exception error) when (error is UnauthorizedAccessException or System.Security.SecurityException or IOException)
        {
            // Best effort; the server also limits and expires deployment tickets.
        }
        try { File.Delete(SecuredTicketFile); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
    }

    private static string SecuredTicketFile => Path.Combine(DeskClient.MachineData, "install-ticket.dpapi");
    private sealed record TicketBinding(string Server, string Ticket, string Mode);

    /// <summary>
    /// Called by the SYSTEM service first thing at start: moves the MSI's enrollment ticket out of
    /// <c>HKLM\SOFTWARE\DeskRemote</c> (readable by every local user) into the SYSTEM/Administrators-only
    /// ProgramData folder, so it stays exposed only between MSI install and service start rather than until a
    /// successful enrollment (which may never come if the server is unreachable).
    /// </summary>
    internal static void SecureInstallTicket()
    {
        if (!MachineSecurity.IsPrivileged || !MachineSecurity.IsPrivateDirectory(DeskClient.MachineData)) return;
        try
        {
            using var key = Registry.LocalMachine.OpenSubKey(@"SOFTWARE\DeskRemote", writable: true);
            if (key?.GetValue("Ticket") is not string raw) return;
            string ticket = raw.Trim();
            if (EnrollmentLink.ValidTicket(ticket) && key.GetValue("Server") is string server)
            {
                var binding = new TicketBinding(DeskClient.SecureServer(server).AbsoluteUri, ticket,
                    (key.GetValue("Mode") as string)?.Trim().ToLowerInvariant() ?? "deploy");
                string temporary = SecuredTicketFile + ".new";
                File.WriteAllBytes(temporary, System.Security.Cryptography.ProtectedData.Protect(
                    JsonSerializer.SerializeToUtf8Bytes(binding), null, System.Security.Cryptography.DataProtectionScope.LocalMachine));
                File.Move(temporary, SecuredTicketFile, overwrite: true);
            }
            key.DeleteValue("Ticket", throwOnMissingValue: false);
        }
        catch (Exception error) when (error is UnauthorizedAccessException or System.Security.SecurityException or IOException
            or System.Security.Cryptography.CryptographicException)
        {
            // Best effort: if the move fails the ticket stays where the MSI put it and is removed after enrollment.
        }
    }

    /// <summary>The ticket moved by <see cref="SecureInstallTicket"/>; only SYSTEM/elevated processes can read it.</summary>
    private static TicketBinding? ReadSecuredTicket()
    {
        try
        {
            if (!File.Exists(SecuredTicketFile) || !MachineSecurity.IsPrivateDirectory(DeskClient.MachineData)) return null;
            var bytes = System.Security.Cryptography.ProtectedData.Unprotect(
                File.ReadAllBytes(SecuredTicketFile), null, System.Security.Cryptography.DataProtectionScope.LocalMachine);
            // Legacy encrypted tickets had no destination. Never send them to
            // an origin supplied later by an unrelated registry update.
            var binding = JsonSerializer.Deserialize<TicketBinding>(bytes);
            return binding is { Ticket: not null, Server: not null } && EnrollmentLink.ValidTicket(binding.Ticket)
                ? binding : null;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or JsonException
            or System.Security.Cryptography.CryptographicException)
        {
            return null;
        }
    }

    internal static void EnsureProtocolRegistered()
    {
        try
        {
            if (!WindowsMaintenance.RunningInstalled) return;
            using var system = Registry.LocalMachine.OpenSubKey(@"SOFTWARE\Classes\deskremote\shell\open\command");
            if (!InstallationFiles.Compare.Equals(system?.GetValue("") as string, WindowsMaintenance.ProtocolCommand))
                return;
            // The old portable build registered HKCU, which shadows HKLM even
            // after installation. Remove only the values from its known template.
            WindowsMaintenance.RemoveProtocol(Registry.CurrentUser, legacy: true);
        }
        catch
        {
            // Non-fatal if user profile restricts HKCU\Software\Classes.
        }
    }

    internal static async Task<string[]> ReadStartupLog()
    {
        string path = Path.Combine(NetworkDirectory, "startup.log");
        await using var file = new FileStream(path, FileMode.Open, FileAccess.Read,
            FileShare.ReadWrite | FileShare.Delete, bufferSize: 4096, useAsync: true);
        using var reader = new StreamReader(file);
        var lines = new Queue<string>(15);
        while (await reader.ReadLineAsync() is { } line)
        {
            if (lines.Count == 15) lines.Dequeue();
            lines.Enqueue(line);
        }
        return lines.ToArray();
    }

    internal static Task PrepareComponents() => Task.Run(() =>
    {
        verified = false;
        if (!WindowsMaintenance.RunningInstalled) return;
        try
        {
            verified = Embedded
                ? InstallationFiles.CanReuse(Components)
                : InstallationFiles.RuntimePresent(Components);
        }
        catch (Exception error) when (error is IOException or JsonException or InvalidDataException)
        {
            // The administrator must explicitly approve a repair.
        }
    });

    internal static void Stage(string destination)
    {
        void Extract(string resource, string path)
        {
            using var source = Required(resource);
            using var archive = new ZipArchive(source, ZipArchiveMode.Read);
            archive.ExtractToDirectory(path, overwriteFiles: false);
        }
        void Copy(string resource, string target)
        {
            using var input = Required(resource);
            using var file = new FileStream(target, FileMode.CreateNew);
            input.CopyTo(file);
        }
        if (Rtc.Enabled)
        {
            Copy(Rtc.Helper, Path.Combine(destination, Rtc.Helper));
            Copy(InstallationFiles.Notices, Path.Combine(destination, InstallationFiles.Notices));
            return;
        }
        Extract("Sunshine.zip", destination);
        Extract("Moonlight.zip", Path.Combine(destination, "Moonlight"));
        using var checks = Required("network-hashes.json");
        var hashes = JsonSerializer.Deserialize<Dictionary<string, string>>(checks)
            ?? throw new InvalidDataException("缺少组网组件校验值。");
        Directory.CreateDirectory(Path.Combine(destination, "Network"));
        foreach (string name in InstallationFiles.Network)
        {
            string installed = Path.Combine(destination, "Network", name);
            Copy(name, installed);
            if (!hashes.TryGetValue(name, out string? expected) ||
                !InstallationFiles.Compare.Equals(InstallationFiles.Digest(installed), expected))
                throw new InvalidDataException($"组网组件校验失败，原安装已保留。文件 {name}");
        }
        Copy(InstallationFiles.Notices, Path.Combine(destination, InstallationFiles.Notices));
    }

    internal static async Task<Enrollment?> Profile()
    {
        if (ReadManagedPolicy().ToEnrollment() is { } managed) return managed;
        using var stream = Bundle.GetManifestResourceStream("Desk.Install.enrollment.json");
        if (stream is null) return null;
        var profile = await JsonSerializer.DeserializeAsync<Enrollment>(stream, DeskClient.Json);
        return profile is not null && !string.IsNullOrWhiteSpace(profile.Invitation) ? profile : null;
    }

    internal static X509Certificate2? PilotCertificate()
    {
        using var stream = Bundle.GetManifestResourceStream("Desk.Install." + CertificateName);
        if (stream is null) return null;
        using var reader = new StreamReader(stream);
        return X509Certificate2.CreateFromPem(reader.ReadToEnd());
    }

    internal static Uri? PilotOrigin()
    {
        if (ReadManagedPolicy().Server is { } managedServer && Uri.TryCreate(managedServer, UriKind.Absolute, out _))
            return DeskClient.SecureServer(managedServer);
        using var stream = Bundle.GetManifestResourceStream("Desk.Install.enrollment.json");
        if (stream is null) return null;
        var profile = JsonSerializer.Deserialize<Enrollment>(stream, DeskClient.Json);
        return profile is null ? null : DeskClient.SecureServer(profile.Server);
    }

    internal static async Task Configure()
    {
        await WindowsMaintenance.MaintainAsync("--desk-repair");
        await PrepareComponents();
        if (!Ready) throw new InvalidOperationException("组件不完整，请重新运行原安装包进行修复。");
    }

    internal static Task InstallUnattendedService(string exportedIdentity) =>
        WindowsMaintenance.MaintainAsync("--desk-enable-host", exportedIdentity);

    private static Stream Required(string name) => Bundle.GetManifestResourceStream("Desk.Install." + name)
        ?? throw new InvalidDataException($"安装程序缺少 {name}。");
}
