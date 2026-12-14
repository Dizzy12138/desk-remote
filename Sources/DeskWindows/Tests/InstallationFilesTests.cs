using Xunit;

namespace DeskWindows.Tests;

public sealed class InstallationFilesTests : IDisposable
{
    private readonly string sandbox = Directory.CreateTempSubdirectory("desk-install-").FullName;
    private string Location(string name) => Path.Combine(sandbox, name);
    public void Dispose() => Directory.Delete(sandbox, true);

    private InstallationFiles Stage(string stage, string revision, params string[] extras)
    {
        foreach (var entry in InstallationFiles.Required.Concat(extras))
        {
            string file = InstallationFiles.FileAt(stage, entry);
            Directory.CreateDirectory(Path.GetDirectoryName(file)!);
            File.WriteAllText(file, revision + entry);
        }
        return InstallationFiles.Inventory(stage, revision);
    }

    [Fact]
    public void SameVersionNeedsCompleteRuntimeAndValidHashes()
    {
        string root = Location("runtime");
        Stage(root, "1.0.1", InstallationFiles.PlayerRuntime.Select(n => "Moonlight/" + n).ToArray());
        Assert.True(InstallationFiles.CanReuse(root));
        string dll = InstallationFiles.FileAt(root, "Moonlight/platforms/qwindows.dll");
        File.WriteAllText(dll, "changed");
        Assert.False(InstallationFiles.CanReuse(root));
        File.WriteAllText(dll, "");
        Assert.False(InstallationFiles.RuntimePresent(root));
        File.Delete(dll);
        Assert.False(InstallationFiles.CanReuse(root));
        Assert.NotNull(InstallationFiles.Read(root));
    }

    [Theory]
    [InlineData("../identity.dpapi")]
    [InlineData("Sunshine/../host-identity.dpapi")]
    [InlineData(@"Sunshine/x\..\service.exe")]
    [InlineData("Moonlight/Desk.exe:extra")]
    [InlineData("Moonlight/.. /file")]
    [InlineData("/Network/tailscale.exe")]
    [InlineData("Network/startup.log")]
    [InlineData("Network/tailscaled.state")]
    [InlineData("identity.dpapi")]
    [InlineData("files/received.txt")]
    public void InventoryCannotOwnUserOrNetworkState(string name) =>
        Assert.Throws<InvalidDataException>(() => InstallationFiles.FileAt(sandbox, name));

    [Fact]
    public void RefuseLinksWithoutFollowingThem()
    {
        if (OperatingSystem.IsWindows()) return; // creating links on Windows may require admin
        string external = Directory.CreateDirectory(Location("external")).FullName;
        string userData = Path.Combine(external, "entry");
        File.WriteAllText(userData, "untouched");
        Directory.CreateSymbolicLink(Location("Sunshine"), external);
        Assert.Throws<InvalidDataException>(() => InstallationFiles.FileAt(sandbox, "Sunshine/entry"));
        Assert.Equal("untouched", File.ReadAllText(userData));
    }

    [Fact]
    public void InitialInstallAndUpgradePreserveUnrelatedFilesAndModifiedObsoleteFiles()
    {
        string root = Location("app");
        string first = Location("v1");
        var old = Stage(first, "1.0.0", "Sunshine/obsolete.dll", "Sunshine/overridden.ini");
        using (var swap = new InstallationSwap(root, Location("backup1")))
        {
            swap.Apply(first, old, null, false);
            swap.Commit();
        }
        Assert.True(InstallationFiles.Read(root)!.Matches(root));
        string custom = Path.Combine(root, "Sunshine", "overridden.ini");
        string state = Path.Combine(root, "Network", "tailscaled.state");
        string data = Path.Combine(root, "received.txt");
        foreach (var path in new[] { custom, state, data }) File.WriteAllText(path, "keep");
        string second = Location("v2");
        var next = Stage(second, "1.0.1", "Moonlight/new.dll");
        using (var swap = new InstallationSwap(root, Location("backup2")))
        {
            swap.Apply(second, next, InstallationFiles.Read(root), true);
            swap.Commit();
        }
        Assert.True(InstallationFiles.Read(root)!.Matches(root));
        Assert.False(File.Exists(Path.Combine(root, "Sunshine", "obsolete.dll")));
        foreach (var path in new[] { custom, state, data }) Assert.Equal("keep", File.ReadAllText(path));
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void FailureDuringCopyOrServiceSetupRestoresPreviousInventory(bool duringCopy)
    {
        string root = Location("app");
        var old = Stage(root, "1.0.0", "Moonlight/previous.dll");
        string stage = Location("stage");
        var next = Stage(stage, "1.0.1", "Sunshine/new.dll");
        if (duringCopy) File.Delete(Path.Combine(stage, InstallationFiles.Manifest));
        Assert.ThrowsAny<IOException>((Action)(() =>
        {
            using var swap = new InstallationSwap(root, Location("rollback"));
            swap.Apply(stage, next, old, true);
            Assert.False(duringCopy);
            throw new IOException("service refused to start");
        }));
        Assert.True(old.Matches(root));
        Assert.Equal(old.Version, InstallationFiles.Read(root)!.Version);
        Assert.False(File.Exists(Path.Combine(root, "Sunshine", "new.dll")));
    }

    [Fact]
    public void CannotDowngradeOrOverwriteAnUnrecognizedExistingFile()
    {
        string root = Location("app");
        var old = Stage(root, "1.0.1");
        string stage = Location("stage");
        var next = Stage(stage, "1.0.2", "Moonlight/new.dll");
        string unknown = Path.Combine(root, "Moonlight", "new.dll");
        File.WriteAllText(unknown, "other");
        using var swap = new InstallationSwap(root, Location("rollback"));
        Assert.Throws<InvalidOperationException>(() => swap.Apply(stage, next with { Version = "1.0.0" }, old, true));
        Assert.Throws<InvalidDataException>(() => swap.Apply(stage, next, old, true));
        Assert.True(old.Matches(root));
        Assert.Equal("other", File.ReadAllText(unknown));
    }

    [Fact]
    public void OnlyUpgradeLegacyNetworkWithVerifiedExistingService()
    {
        string root = Location("app");
        string daemon = InstallationFiles.FileAt(root, "Network/tailscaled.exe");
        Directory.CreateDirectory(Path.GetDirectoryName(daemon)!);
        File.WriteAllText(daemon, "old");
        string stage = Location("stage");
        var next = Stage(stage, "1.0.1");
        using var swap = new InstallationSwap(root, Location("backup"));
        Assert.Throws<InvalidDataException>(() => swap.Apply(stage, next, null, false));
        Assert.Equal("old", File.ReadAllText(daemon));
        swap.Apply(stage, next, null, true);
        swap.Commit();
        Assert.True(next.Matches(root));
    }

    [Fact]
    public void RepairRestoresDamagedOrMissingComponents()
    {
        string root = Location("app");
        var old = Stage(root, "1.0.1");
        File.Delete(InstallationFiles.FileAt(root, "Network/tailscaled.exe"));
        File.WriteAllText(InstallationFiles.FileAt(root, "Moonlight/Moonlight.exe"), "bad");
        Assert.False(old.Matches(root));
        string stage = Location("stage");
        var next = Stage(stage, "1.0.1");
        using var swap = new InstallationSwap(root, Location("backup"));
        swap.Apply(stage, next, old, false);
        swap.Commit();
        Assert.True(old.Matches(root));
    }

    [Fact]
    public void ServicesRequireExactPathsAccountsAndArguments()
    {
        const string exe = @"C:\Program Files\Desk Remote\Desk Remote.exe";
        string cmd = $"\"{exe}\" --host-service";
        Assert.True(InstallationFiles.ServiceOwned(cmd, "LocalSystem", exe, true));
        Assert.True(InstallationFiles.ServiceOwned($"\"{exe}\"", @"NT AUTHORITY\SYSTEM", exe, false));
        Assert.False(InstallationFiles.ServiceOwned(cmd, "LocalService", exe, true));
        Assert.False(InstallationFiles.ServiceOwned(cmd, "LocalSystem", exe, false));
        Assert.False(InstallationFiles.ServiceOwned(cmd + " --extra", "LocalSystem", exe, true));
        Assert.False(InstallationFiles.ServiceOwned(cmd, "LocalSystem", @"C:\Other\Desk Remote.exe", true));
        Assert.False(InstallationFiles.ServiceOwned("C:\\Program Files\\Tailscale\\tailscaled.exe", "LocalSystem", exe, false));
    }

    [Fact]
    public void RefuseSimilarNamedUnrelatedFirewallTargets()
    {
        Assert.True(InstallationFiles.LegacyFirewallTarget("Desk Remote 0.5.8 Windows x64.exe", InstallationFiles.Main));
        Assert.False(InstallationFiles.LegacyFirewallTarget("Desk Remote Other.exe", InstallationFiles.Main));
        Assert.True(InstallationFiles.LegacyFirewallTarget("/DeskRemote/components-0.5.8/Sunshine/sunshine.exe", "sunshine.exe"));
        Assert.False(InstallationFiles.LegacyFirewallTarget("/Sunshine/sunshine.exe", "sunshine.exe"));
    }

    [Fact]
    public void OnlyMigrateExpectedPerUserRegistration()
    {
        const string label = "URL:Desk Remote Enrollment";
        const string old = "\"C:\\Downloads\\Desk Remote 0.5.8 Windows x64.exe\"";
        string cmd = old + " \"%1\"";
        Assert.True(InstallationFiles.LegacyProtocol(label, cmd, old + ",0"));
        Assert.False(InstallationFiles.LegacyProtocol(label, cmd, null));
        Assert.False(InstallationFiles.LegacyProtocol(label, cmd + " --other", old + ",0"));
        Assert.False(InstallationFiles.LegacyProtocol("Other application", cmd, old + ",0"));
        Assert.False(InstallationFiles.LegacyProtocol(label, "\"other.exe\" \"%1\"", "\"other.exe\",0"));
    }

    [Theory]
    [InlineData("https://desk.example:443/", true)]
    [InlineData("https://DESK.example", true)]
    [InlineData("https://desk.example:4430", false)]
    [InlineData("https://desk.example/other", false)]
    [InlineData("https://test@desk.example", false)]
    [InlineData("https://desk.example.invalid", false)]
    [InlineData("http://desk.example", false)]
    [InlineData(null, false)]
    public void NeverRebindDeploymentTicket(string? origin, bool expected) =>
        Assert.Equal(expected, InstallationFiles.SameOrigin("https://desk.example", origin));

    [Theory]
    [InlineData("47998-48000,48002,48010", true)]
    [InlineData("48010,48002,48000,47998,47999", true)]
    [InlineData("47998-48010", false)]
    [InlineData("47998-48000", false)]
    [InlineData("47998,47999,48000,48002,48010,48010", false)]
    [InlineData("*", false)]
    [InlineData(null, false)]
    public void AcceptOnlyExactLegacyFirewallPorts(string? ports, bool matches) =>
        Assert.Equal(matches, InstallationFiles.SamePorts(ports, "47998,47999,48000,48002,48010"));

    [Theory]
    [InlineData(2, true, "delayed-auto")]
    [InlineData(2, false, "auto")]
    [InlineData(3, false, "demand")]
    [InlineData(4, true, "disabled")]
    public void PreserveScmStartupConfiguration(int start, bool delayed, string mode)
    {
        var service = new PreviousService(start, delayed, false);
        Assert.Equal(mode, service.Startup);
        Assert.False(service.WasRunning);
        Assert.Throws<InvalidOperationException>(() => new PreviousService(0, false, false).Startup);
    }

    [Fact]
    public void UninstallOnlyRemovesKnownUnmodifiedFiles()
    {
        string root = Location("app");
        var installed = Stage(root, "1.0.1", "Sunshine/custom.cfg");
        string changed = Path.Combine(root, "Sunshine", "custom.cfg");
        string state = Path.Combine(root, "Network", "tailscaled.state");
        string user = Path.Combine(root, "host-identity.dpapi");
        foreach (var file in new[] { changed, state, user }) File.WriteAllText(file, "fixture");
        string backup = Location("removed");
        using var swap = new InstallationSwap(root, backup);
        string retired = swap.PrepareRemoval(installed);
        Assert.True(File.Exists(retired));
        Assert.False(File.Exists(Path.Combine(root, InstallationFiles.Main)));
        Assert.Null(InstallationFiles.Read(root));
        swap.Commit();
        Assert.False(Directory.Exists(backup));
        foreach (var file in new[] { changed, state, user }) Assert.Equal("fixture", File.ReadAllText(file));
    }

    [Fact]
    public void UninstallFailureRestoresFilesBeforeServicesEvenIfOneStepFails()
    {
        string root = Location("app");
        string backup = Location("removed");
        var installed = Stage(root, "1.0.1");
        var order = new List<string>();
        Assert.Throws<AggregateException>(() =>
        {
            using var changes = new MaintenanceChanges();
            changes.OnFailure(() => order.Add("host"));
            changes.OnFailure(() => order.Add(installed.Matches(root) ? "network" : "missing binaries"));
            var swap = new InstallationSwap(root, backup);
            changes.OnFailure(swap.Dispose);
            string retired = swap.PrepareRemoval(installed);
            Assert.True(File.Exists(retired));
            changes.OnFailure(() => throw new IOException("simulated firewall failure"));
            changes.OnFailure(() => order.Add("undo registration"));
        });
        Assert.Equal(["undo registration", "network", "host"], order);
        Assert.False(Directory.Exists(backup));
        Assert.True(InstallationFiles.Read(root)!.Matches(root));
    }

    [Fact]
    public void LockedImageLeavesOldInstallationIntact()
    {
        string root = Location("app");
        var installed = Stage(root, "1.0.1");
        string blocked = Location("blocked");
        Directory.CreateDirectory(Path.Combine(blocked, InstallationFiles.Main));
        using (var swap = new InstallationSwap(root, blocked))
            Assert.ThrowsAny<IOException>(() => swap.PrepareRemoval(installed));
        Assert.True(InstallationFiles.Read(root)!.Matches(root));
    }

    [Fact]
    public void RollbackNeverOverwritesAFileCreatedByAnotherProcess()
    {
        string root = Location("app");
        string backup = Location("backup");
        var installed = Stage(root, "1.0.1");
        var swap = new InstallationSwap(root, backup);
        string retired = swap.PrepareRemoval(installed);
        string current = Path.Combine(root, InstallationFiles.Main);
        File.WriteAllText(current, "new owner");
        Assert.Throws<IOException>(swap.Dispose);
        Assert.Equal("new owner", File.ReadAllText(current));
        Assert.Equal(installed.Digests[InstallationFiles.Main], InstallationFiles.Digest(retired));
    }

    [Fact]
    public void CompletedMaintenanceDoesNotUndoSuccessfulChanges()
    {
        var actions = new List<string>();
        using (var changes = new MaintenanceChanges())
        {
            changes.OnFailure(() => actions.Add("remove newly created service"));
            changes.Commit();
        }
        Assert.Empty(actions);
    }
}
