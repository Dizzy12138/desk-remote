using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Cryptography.X509Certificates;
using System.Security.Principal;

namespace DeskWindows;

/// <summary>
/// Protects machine-wide state (ProgramData\DeskRemote) that the LocalSystem host service trusts, and verifies the
/// publisher of downloaded installers. ProgramData's default ACL lets every local user read and create files, so
/// without this any standard user could read the Sunshine admin password or plant a host identity for SYSTEM.
/// </summary>
internal static class MachineSecurity
{
    private static readonly SecurityIdentifier LocalSystem = new(WellKnownSidType.LocalSystemSid, null);
    private static readonly SecurityIdentifier Administrators = new(WellKnownSidType.BuiltinAdministratorsSid, null);
    private static readonly SecurityIdentifier Interactive = new(WellKnownSidType.InteractiveSid, null);

    /// <summary>True when this process runs as LocalSystem or with an elevated administrator token.</summary>
    internal static bool IsPrivileged
    {
        get
        {
            using var identity = WindowsIdentity.GetCurrent();
            return identity.User == LocalSystem || new WindowsPrincipal(identity).IsInRole(WindowsBuiltInRole.Administrator);
        }
    }

    private static DirectorySecurity PrivateDirectorySecurity(bool interactiveRead)
    {
        var security = new DirectorySecurity();
        security.SetOwner(Administrators);
        security.SetAccessRuleProtection(isProtected: true, preserveInheritance: false);
        const InheritanceFlags inherit = InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit;
        security.AddAccessRule(new FileSystemAccessRule(LocalSystem, FileSystemRights.FullControl, inherit,
            PropagationFlags.None, AccessControlType.Allow));
        security.AddAccessRule(new FileSystemAccessRule(Administrators, FileSystemRights.FullControl, inherit,
            PropagationFlags.None, AccessControlType.Allow));
        if (interactiveRead)
        {
            security.AddAccessRule(new FileSystemAccessRule(Interactive, FileSystemRights.ReadAndExecute, inherit,
                PropagationFlags.None, AccessControlType.Allow));
        }
        return security;
    }

    /// <summary>
    /// Creates <paramref name="path"/> readable and writable only by SYSTEM and Administrators, or repairs an existing
    /// folder (and every file in it) to that state. Must run as SYSTEM or elevated.
    /// <paramref name="interactiveRead"/> additionally lets interactively signed-in users read (used for received files).
    /// </summary>
    internal static void EnsurePrivateDirectory(string path, bool interactiveRead = false)
    {
        var directory = new DirectoryInfo(path);
        var desired = PrivateDirectorySecurity(interactiveRead);
        if (directory.Exists && directory.Attributes.HasFlag(FileAttributes.ReparsePoint))
        {
            // ProgramData lets standard users create folders, so the folder itself may be a planted junction or
            // symlink. Following it would let SYSTEM re-ACL and delete files anywhere on the disk: remove the link
            // (never its target) and create a real folder in its place.
            directory.Delete(recursive: false);
            directory.Refresh();
        }
        if (!directory.Exists)
        {
            directory.Create(desired);
            directory.Refresh();
            if (directory.Attributes.HasFlag(FileAttributes.ReparsePoint) || !IsPrivateDirectory(path, interactiveRead))
                throw new UnauthorizedAccessException($"无法保护目录 {path}。");
            return;
        }
        if (IsPrivateDirectory(path, interactiveRead)) return;
        directory.SetAccessControl(desired);
        // Anything a standard user owns in here was planted (or written by an older, unprivileged build) and cannot
        // be trusted by SYSTEM, so it is deleted. What SYSTEM/Administrators wrote is reset to inherit the new ACL.
        foreach (var entry in EntriesWithoutFollowingLinks(directory).OrderByDescending(item => item.FullName.Length))
        {
            try
            {
                bool trustedOwner = entry is FileInfo ? IsAdminOwnedFile(entry.FullName) : IsAdminOwnedDirectory(entry.FullName);
                bool reparse = entry.Attributes.HasFlag(FileAttributes.ReparsePoint);
                if (reparse || !trustedOwner)
                {
                    // A link is removed without descending into (and deleting) whatever it points at.
                    if (entry is DirectoryInfo planted) planted.Delete(recursive: !reparse);
                    else entry.Delete();
                    continue;
                }
                if (entry is FileInfo file)
                {
                    var security = new FileSecurity();
                    security.SetAccessRuleProtection(isProtected: false, preserveInheritance: false);
                    file.SetAccessControl(security);
                }
                else if (entry is DirectoryInfo child)
                {
                    var security = new DirectorySecurity();
                    security.SetAccessRuleProtection(isProtected: false, preserveInheritance: false);
                    child.SetAccessControl(security);
                }
            }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException)
            {
                // Already removed together with a planted parent folder, or in use; the next start retries.
            }
        }
    }

    /// <summary>Every file and folder below <paramref name="root"/>, never descending into junctions or symlinks.</summary>
    private static List<FileSystemInfo> EntriesWithoutFollowingLinks(DirectoryInfo root)
    {
        var result = new List<FileSystemInfo>();
        var pending = new Stack<DirectoryInfo>();
        pending.Push(root);
        while (pending.Count > 0)
        {
            var folder = pending.Pop();
            IEnumerable<FileSystemInfo> children;
            try { children = folder.EnumerateFileSystemInfos().ToArray(); }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException) { continue; }
            foreach (var child in children)
            {
                result.Add(child);
                if (child is DirectoryInfo sub && !child.Attributes.HasFlag(FileAttributes.ReparsePoint)) pending.Push(sub);
            }
        }
        return result;
    }

    private static bool IsAdminOwnedDirectory(string path)
    {
        try
        {
            var owner = new DirectoryInfo(path).GetAccessControl(AccessControlSections.Owner).GetOwner(typeof(SecurityIdentifier));
            return owner is SecurityIdentifier sid && (sid == LocalSystem || sid == Administrators);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or InvalidOperationException)
        {
            return false;
        }
    }

    /// <summary>
    /// True when the folder is owned by SYSTEM or Administrators, does not inherit, and only SYSTEM/Administrators
    /// (plus, when allowed, read-only INTERACTIVE) have access.
    /// </summary>
    internal static bool IsPrivateDirectory(string path, bool interactiveRead = false)
    {
        try
        {
            var security = new DirectoryInfo(path).GetAccessControl(AccessControlSections.Owner | AccessControlSections.Access);
            if (security.GetOwner(typeof(SecurityIdentifier)) is not SecurityIdentifier owner ||
                (owner != LocalSystem && owner != Administrators) || !security.AreAccessRulesProtected)
                return false;
            foreach (FileSystemAccessRule rule in security.GetAccessRules(true, true, typeof(SecurityIdentifier)))
            {
                if (rule.AccessControlType != AccessControlType.Allow) continue;
                var sid = (SecurityIdentifier)rule.IdentityReference;
                if (sid == LocalSystem || sid == Administrators) continue;
                const FileSystemRights writeLike = FileSystemRights.Write | FileSystemRights.Modify | FileSystemRights.Delete |
                    FileSystemRights.ChangePermissions | FileSystemRights.TakeOwnership | FileSystemRights.CreateFiles |
                    FileSystemRights.AppendData;
                if (interactiveRead && sid == Interactive && (rule.FileSystemRights & writeLike) == 0) continue;
                return false;
            }
            return true;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or InvalidOperationException)
        {
            return false;
        }
    }

    /// <summary>True when a file is owned by SYSTEM or Administrators (i.e. not planted by a standard user).</summary>
    internal static bool IsAdminOwnedFile(string path)
    {
        try
        {
            var owner = new FileInfo(path).GetAccessControl(AccessControlSections.Owner).GetOwner(typeof(SecurityIdentifier));
            return owner is SecurityIdentifier sid && (sid == LocalSystem || sid == Administrators);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or InvalidOperationException)
        {
            return false;
        }
    }

    /// <summary>True when <paramref name="path"/> lives under Program Files, which standard users cannot modify.</summary>
    internal static bool UnderProgramFiles(string path)
    {
        string full = Path.GetFullPath(path);
        foreach (var folder in new[] { Environment.SpecialFolder.ProgramFiles, Environment.SpecialFolder.ProgramFilesX86 })
        {
            string root = Environment.GetFolderPath(folder);
            if (string.IsNullOrEmpty(root)) continue;
            string prefix = Path.TrimEndingDirectorySeparator(Path.GetFullPath(root)) + Path.DirectorySeparatorChar;
            if (full.StartsWith(prefix, StringComparison.OrdinalIgnoreCase)) return true;
        }
        return false;
    }

    /// <summary>
    /// Verifies an Authenticode signature with WinVerifyTrust and returns the signing certificate, or null when the
    /// file is unsigned, tampered with or not trusted.
    /// </summary>
    internal static X509Certificate2? TrustedSigner(string path)
    {
        if (!OperatingSystem.IsWindows() || !File.Exists(path)) return null;
        var fileInfo = new WinTrustFileInfo(path);
        var data = new WinTrustData(fileInfo);
        try
        {
            var action = WinTrustActionGenericVerifyV2;
            if (WinVerifyTrust(IntPtr.Zero, ref action, data) != 0) return null;
        }
        finally
        {
            data.Dispose();
            fileInfo.Dispose();
        }
        try
        {
#pragma warning disable SYSLIB0057 // Reading the embedded Authenticode signer has no replacement API.
            return new X509Certificate2(X509Certificate.CreateFromSignedFile(path));
#pragma warning restore SYSLIB0057
        }
        catch (System.Security.Cryptography.CryptographicException)
        {
            return null;
        }
    }

    /// <summary>
    /// True when <paramref name="installer"/> carries a trusted signature from the same publisher certificate as
    /// the running executable. Unsigned development builds never auto-install anything.
    /// </summary>
    internal static bool SignedBySamePublisher(string installer)
    {
        string? self = Environment.ProcessPath;
        if (self is null) return false;
        using var own = TrustedSigner(self);
        using var other = TrustedSigner(installer);
        if (own is null || other is null) return false;
        return string.Equals(own.Subject, other.Subject, StringComparison.Ordinal) &&
            own.GetPublicKey().AsSpan().SequenceEqual(other.GetPublicKey());
    }

    private static Guid WinTrustActionGenericVerifyV2 = new("00AAC56B-CD44-11d0-8CC2-00C04FC295EE");

    [DllImport("wintrust.dll", ExactSpelling = true, SetLastError = false, CharSet = CharSet.Unicode)]
    private static extern int WinVerifyTrust(IntPtr hwnd, ref Guid action, WinTrustData data);

#pragma warning disable CS0414, CS0169 // Fields exist only for the native struct layout.
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private sealed class WinTrustFileInfo : IDisposable
    {
        private readonly uint cbStruct = (uint)Marshal.SizeOf<WinTrustFileInfo>();
        private IntPtr pcwszFilePath;
        private readonly IntPtr hFile = IntPtr.Zero;
        private readonly IntPtr pgKnownSubject = IntPtr.Zero;

        internal WinTrustFileInfo(string path) => pcwszFilePath = Marshal.StringToCoTaskMemUni(path);

        public void Dispose()
        {
            if (pcwszFilePath == IntPtr.Zero) return;
            Marshal.FreeCoTaskMem(pcwszFilePath);
            pcwszFilePath = IntPtr.Zero;
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    private sealed class WinTrustData : IDisposable
    {
        private readonly uint cbStruct = (uint)Marshal.SizeOf<WinTrustData>();
        private readonly IntPtr pPolicyCallbackData = IntPtr.Zero;
        private readonly IntPtr pSIPClientData = IntPtr.Zero;
        private readonly uint dwUIChoice = 2; // WTD_UI_NONE
        private readonly uint fdwRevocationChecks = 0; // WTD_REVOKE_NONE: offline hosts must still verify
        private readonly uint dwUnionChoice = 1; // WTD_CHOICE_FILE
        private IntPtr pFile;
        private readonly uint dwStateAction = 0; // WTD_STATEACTION_IGNORE
        private readonly IntPtr hWVTStateData = IntPtr.Zero;
        private readonly IntPtr pwszURLReference = IntPtr.Zero;
        private readonly uint dwProvFlags = 0;
        private readonly uint dwUIContext = 0;
        private readonly IntPtr pSignatureSettings = IntPtr.Zero;

        internal WinTrustData(WinTrustFileInfo file)
        {
            pFile = Marshal.AllocCoTaskMem(Marshal.SizeOf<WinTrustFileInfo>());
            Marshal.StructureToPtr(file, pFile, false);
        }

        public void Dispose()
        {
            if (pFile == IntPtr.Zero) return;
            Marshal.FreeCoTaskMem(pFile);
            pFile = IntPtr.Zero;
        }
    }
#pragma warning restore CS0414, CS0169
}
