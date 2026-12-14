// Local .NET fixture for peer-files.sh.
using DeskWindows;
using System.Security.Cryptography;
using System.Text.Json;
const string loopback = "127.0.0.1";
var root = Directory.GetCurrentDirectory();
var receive = Directory.CreateDirectory(Path.Combine(root, "received")).FullName;
string lease = Guid.NewGuid().ToString("D");
string token = Guid.NewGuid().ToString("N");
using var server = new PeerFileServer(() => receive,
    (folder, name) => Path.Combine(folder, Path.GetFileName(name ?? "missing.bin")),
    Console.Error.WriteLine,
    file => {
        if (file.Lease != lease) throw new InvalidOperationException("Unexpected lease");
        File.WriteAllText("receipt", file.Sha256);
        return Task.CompletedTask;
    },
    port: 0, meshOnly: false, directPath: address => Task.FromResult(address == loopback));
if (!server.Ensure(loopback)) throw new InvalidOperationException("Cannot bind localhost");
server.UpdateSession(lease, new SessionTransfer(token, 4), loopback);
var source = new FileInfo(Path.Combine(root, "host.bin"));
File.WriteAllBytes(source.FullName, RandomNumberGenerator.GetBytes(2_118_813));
var sha256 = await PeerProtocol.HashFileAsync(source.FullName, CancellationToken.None);
var offer = server.Offer(lease, source.FullName, source.Name, source.Length, sha256, source.LastWriteTimeUtc);
File.WriteAllText("settings.tmp", JsonSerializer.Serialize(new {
    port = server.LocalPort, token, offer = offer.FileId, sha256
}));
File.Move("settings.tmp", "settings.json");
using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(75));
while (!File.Exists("done")) await Task.Delay(100, timeout.Token);
server.UpdateSession(null, null);
