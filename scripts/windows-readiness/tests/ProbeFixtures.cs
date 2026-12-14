using System.ComponentModel;
using System.Diagnostics;
using System.IO.Compression;
using System.Security.Cryptography;
using DeskWindows;

// Fake archive bytes, injected trust and Process.Start substitutes. Never run
// a child process, inspect an installation or consult the Windows trust store.
static string Hash(byte[] value) => Convert.ToHexString(SHA256.HashData(value));

var input = new Dictionary<string, byte[]> {
    ["Sunshine/sunshine.exe"] = "not executable"u8.ToArray(),
    ["Sunshine/zlib1.dll"] = "fake library"u8.ToArray(),
};
var expected = input.ToDictionary(kv => kv.Key, kv => Hash(kv.Value));
using var archive = new MemoryStream();
using (var zip = new ZipArchive(archive, ZipArchiveMode.Create, true))
{
    foreach (var pair in input)
    {
        using var member = zip.CreateEntry(pair.Key).Open();
        member.Write(pair.Value);
    }
}
byte[] bytes = archive.ToArray();
var directory = Directory.CreateTempSubdirectory("desk-check-test-");
var checkedCount = 0;
int startCalls = 0;
int trustCalls = 0;
const string secret = "must-never-be-logged";
SunshineCheck.Result Simulate(bool launch = true, bool cleanupIssue = false, bool denied = false, bool wrongZip = false)
{
    int Trust(string _)
    {
        trustCalls++;
        return denied ? unchecked((int)0x80070005) : unchecked((int)0x800B0100);
    }
    Process? Denied(ProcessStartInfo info)
    {
        if (info.ArgumentList is not ["--help"] || info.UseShellExecute) throw new InvalidOperationException();
        startCalls++;
        throw new Win32Exception(5, secret);
    }
    void Clean(string path)
    {
        File.Delete(path);
        if (cleanupIssue && path.EndsWith(".exe")) throw new UnauthorizedAccessException(secret);
    }
    return new SunshineCheck(directory.FullName, () => new MemoryStream(bytes),
        wrongZip ? "untrusted" : Hash(bytes), expected, Trust, Denied, Clean).Run(launch);
}

void Check(SunshineCheck.Result result, int exit, params string[] markers)
{
    if (result.Code != exit || result.Summary.Contains(secret) || result.Summary.Contains(directory.FullName) ||
        !markers.All(result.Summary.Contains)) throw new Exception($"Unexpected diagnostic {result.Code}: {result.Summary}");
    checkedCount++;
}

try
{
    Check(Simulate(launch: false), 0, "[EXTRACT] OK", "[HASH]", "[WINTRUST] 0x800B0100", "[HELP] SKIP", "[CLEANUP] OK");
    Check(Simulate(launch: false, cleanupIssue: true), 3, "[HELP] SKIP", "[CLEANUP sunshine.exe] FAIL", "0x80070005");
    Check(Simulate(wrongZip: true), 1, "[ZIP_HASH] FAIL", "[HELP] SKIP");
    Check(Simulate(denied: true), 1, "[WINTRUST] FAIL", "0x80070005", "[HELP] SKIP", "[CLEANUP] OK");
    if (startCalls != 0 || trustCalls != 3) throw new Exception("An unverified or prepare-only copy attempted to start");
    Check(Simulate(), 2, "[START] FAIL", "Win32=5", "[CLEANUP] OK");
    Check(Simulate(cleanupIssue: true), 2, "[START] FAIL", "Win32=5", "[CLEANUP sunshine.exe] FAIL", "0x80070005");
    string installed = Path.Combine(directory.FullName, "Sunshine");
    Directory.CreateDirectory(installed);
    string app = Path.Combine(installed, "sunshine.exe");
    string library = Path.Combine(installed, "zlib1.dll");
    File.WriteAllText(app, "unknown");
    Check(Simulate(), 1, "[SOURCE] 已安装", "[HASH sunshine.exe] FAIL", "[HELP] SKIP");
    File.WriteAllBytes(app, input["Sunshine/sunshine.exe"]);
    Check(Simulate(), 1, "[READ zlib1.dll] FAIL", "[HELP] SKIP");
    File.WriteAllBytes(library, input["Sunshine/zlib1.dll"]);
    File.WriteAllText(Path.Combine(installed, "unknown.dll"), "untrusted");
    Check(Simulate(), 1, "[DLL_CHECK] FAIL", "[HELP] SKIP");
    if (startCalls != 2 || trustCalls != 5) throw new Exception("Untrusted components attempted to start");
    List<string> lines = ["[HELP] PASS"];
    var cleanup = new Stack<(string, Action)>();
    cleanup.Push(("TEMP", () => throw new UnauthorizedAccessException(secret)));
    if (SunshineCheck.Clean(cleanup, lines) || lines.First() != "[HELP] PASS" ||
        !lines[1].Contains("[CLEANUP TEMP] FAIL") || lines.Any(l => l.Contains(secret)))
        throw new Exception("Cleanup suppressed the launch result or exposed raw details");
    int inventory = InventoryFixtures.Run(directory.FullName);
    Console.WriteLine($"{checkedCount + 1} launch and {inventory} installation checks passed");
}
finally { directory.Delete(recursive: true); }
