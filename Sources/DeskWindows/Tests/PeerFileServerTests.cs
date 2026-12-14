using System.Collections.Concurrent;
using System.Globalization;
using System.Net;
using System.Net.Http.Headers;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using Xunit;

namespace DeskWindows.Tests;

/// <summary>End-to-end tests of the host listener and the controller client over loopback.</summary>
public sealed class PeerFileServerTests : IDisposable
{
    private const string Lease = "7c9e6679-7425-40de-944b-e07fc1f90ae7";
    private const string Token = "session-token-0123456789abcdef";
    private readonly string root = Path.Combine(Path.GetTempPath(), "desk-p2p-tests-" + Guid.NewGuid().ToString("N"));
    private readonly string receive;
    private readonly ConcurrentQueue<PeerReceivedFile> received = new();
    private readonly PeerFileServer server;
    private readonly HttpClient http = new(new SocketsHttpHandler { UseProxy = false }) { Timeout = TimeSpan.FromSeconds(30) };
    private readonly PeerTransferClient client;

    public PeerFileServerTests()
    {
        receive = Directory.CreateDirectory(Path.Combine(root, "received")).FullName;
        server = new PeerFileServer(() => receive, Pick, _ => { }, file =>
        {
            received.Enqueue(file);
            return Task.CompletedTask;
        }, port: 0, meshOnly: false);
        Assert.True(server.Ensure("127.0.0.1"));
        client = new PeerTransferClient(http, allowAnyAddress: true) { RetryDelays = [TimeSpan.FromMilliseconds(10), TimeSpan.FromMilliseconds(30)] };
    }

    public void Dispose()
    {
        server.Dispose();
        http.Dispose();
        try { Directory.Delete(root, recursive: true); } catch (IOException) { }
    }

    private static string Pick(string directory, string? name)
    {
        string candidate = Path.Combine(directory, name ?? "received.bin");
        for (int i = 1; File.Exists(candidate); i++)
            candidate = Path.Combine(directory, $"{Path.GetFileNameWithoutExtension(name)} ({i}){Path.GetExtension(name)}");
        return candidate;
    }

    private PeerEndpoint Endpoint(string token = Token) => new("127.0.0.1", server.LocalPort, token);

    private Uri Url(string route) => new($"http://127.0.0.1:{server.LocalPort}/{route}");

    private void StartSession(int maxMb = 10) => server.UpdateSession(Lease, new SessionTransfer(Token, maxMb));

    private string WriteFile(string name, int size, out string sha)
    {
        byte[] data = new byte[size];
        new Random(size).NextBytes(data);
        string path = Path.Combine(root, name);
        File.WriteAllBytes(path, data);
        sha = Convert.ToHexString(SHA256.HashData(data)).ToLowerInvariant();
        return path;
    }

    private HttpRequestMessage Request(HttpMethod method, string route, string token = Token)
    {
        var request = new HttpRequestMessage(method, Url(route));
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
        return request;
    }

    private string PartialFolder => Path.Combine(receive, ".desk-partial");

    private static async Task AssertClosed(NetworkStream stream)
    {
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(3));
        try { Assert.Equal(0, await stream.ReadAsync(new byte[1], timeout.Token)); }
        catch (IOException) when (!timeout.IsCancellationRequested) { } // abortive socket close
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task HeadersCannotBeCompletedUnderAnotherGrant(bool initiallyActive)
    {
        if (initiallyActive) StartSession();
        using var raw = new TcpClient();
        await raw.ConnectAsync(IPAddress.Loopback, server.LocalPort);
        var stream = raw.GetStream();
        await stream.WriteAsync("GET /v1/p2p/ping HTTP/1.1\r\nHost: x\r\n"u8.ToArray());
        await WaitFor(() => server.ActiveConnections == 1);
        server.UpdateSession(Guid.NewGuid().ToString("D"), new SessionTransfer("new-token", 10));
        await AssertClosed(stream);
        await WaitFor(() => server.ActiveConnections == 0);
        Assert.True(await client.Ping(Endpoint("new-token"), CancellationToken.None));
    }

    [Theory]
    [InlineData("new-lease")]
    [InlineData("rotated-key")]
    [InlineData("disabled")]
    [InlineData("revoked")]
    [InlineData("stopped")]
    public async Task RevocationClosesPartialBodyBeforeAnotherGrant(string action)
    {
        StartSession();
        using var raw = new TcpClient();
        await raw.ConnectAsync(IPAddress.Loopback, server.LocalPort);
        var stream = raw.GetStream();
        string file = Guid.NewGuid().ToString("D");
        string headers = $"PUT /v1/p2p/files/{file} HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer {Token}\r\n" +
            $"X-Desk-File-Name: pending.bin\r\nX-Desk-File-Size: 200000\r\nX-Desk-File-Sha256: {new string('a', 64)}\r\n" +
            "X-Desk-Offset: 0\r\nContent-Length: 200000\r\n\r\n";
        await stream.WriteAsync(Encoding.ASCII.GetBytes(headers));
        await stream.WriteAsync(new byte[70000]);
        await WaitFor(() => Directory.Exists(PartialFolder) && Directory.EnumerateFiles(PartialFolder, "*.part").Any());
        StartSession(); // identical heartbeat must preserve the live connection
        Assert.Equal(1, server.ActiveConnections);
        switch (action)
        {
            case "new-lease": server.UpdateSession(Guid.NewGuid().ToString("D"), new SessionTransfer(Token, 10)); break;
            case "rotated-key": server.UpdateSession(Lease, new SessionTransfer("different", 10)); break;
            case "disabled": server.UpdateSession(Lease, null); break;
            case "revoked": server.UpdateSession(null, null); break;
            case "stopped": server.Stop(); break;
        }
        await AssertClosed(stream);
        await WaitFor(() => server.ActiveConnections == 0);
        server.UpdateSession(null, null);
        Assert.Empty(received);
        Assert.False(File.Exists(Path.Combine(receive, "pending.bin")));
        Assert.Empty(Directory.EnumerateFiles(PartialFolder, "*.part"));
        Assert.Throws<InvalidOperationException>(() =>
            server.Offer(Lease, "old", "old", 1, new string('a', 64), DateTime.UtcNow));
    }

    [Fact]
    public async Task NewGrantCannotResumeAnOldDownloadOnTheSameSocket()
    {
        StartSession();
        const int size = 8 * 1024 * 1024;
        string source = WriteFile("queued.bin", size, out var sha);
        var offer = server.Offer(Lease, source, "queued.bin", size, sha, File.GetLastWriteTimeUtc(source));
        using var raw = new TcpClient { ReceiveBufferSize = 4096 };
        await raw.ConnectAsync(IPAddress.Loopback, server.LocalPort);
        var stream = raw.GetStream();
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(5));
        var request = $"GET /v1/p2p/files/{offer.FileId} HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer {Token}\r\n\r\n";
        await stream.WriteAsync(Encoding.ASCII.GetBytes(request), timeout.Token);
        var header = await PeerProtocol.ReadHeadAsync(stream, timeout.Token);
        Assert.StartsWith("HTTP/1.1 200", header);
        Assert.Equal(1, server.ActiveConnections);
        server.UpdateSession(Guid.NewGuid().ToString("D"), new SessionTransfer("replacement", 10));
        await WaitFor(() => server.ActiveConnections == 0);
        Assert.False(server.TryGetOffer(offer.FileId, out _));
        // Keep the grant-revocation deadline independent from draining the kernel's receive queue.
        // The tiny receive window above deliberately created backpressure before revocation.
        timeout.Token.ThrowIfCancellationRequested();
        using var drainDeadline = new CancellationTokenSource(TimeSpan.FromSeconds(5));
        // An abortive close can lose its first RST against a full TCP receive window.
        // After draining queued data, actively retry the old request on this exact socket.
        // Require EOF/reset within the deadline even when the first RST was not delivered.
        using var retry = CancellationTokenSource.CreateLinkedTokenSource(drainDeadline.Token);
        async Task AttemptReuse()
        {
            try
            {
                await Task.Delay(300, retry.Token);
                await stream.WriteAsync(Encoding.ASCII.GetBytes(request), retry.Token);
            }
            catch (OperationCanceledException) when (retry.IsCancellationRequested) { }
            catch (IOException) when (!drainDeadline.IsCancellationRequested) { }
        }
        var reuse = AttemptReuse();
        int drained = 0;
        var buffer = new byte[65536];
        // Bytes already delivered to the receiver's kernel cannot be recalled.
        try
        {
            int count;
            while ((count = await stream.ReadAsync(buffer, drainDeadline.Token)) > 0) drained += count;
        }
        catch (IOException) when (!drainDeadline.IsCancellationRequested) { }
        finally { retry.Cancel(); await reuse; }
        Assert.InRange(drained, 0, size - 1);
        using var ping = new CancellationTokenSource(TimeSpan.FromSeconds(5));
        Assert.False(await client.Ping(Endpoint(), ping.Token));
        Assert.True(await client.Ping(Endpoint("replacement"), ping.Token));
    }

    [Fact]
    public async Task RefusesWithoutSessionOrWithAWrongToken()
    {
        using (var response = await http.SendAsync(Request(HttpMethod.Get, "v1/p2p/ping")))
            Assert.Equal(HttpStatusCode.Forbidden, response.StatusCode);
        server.UpdateSession(Lease, null);
        using (var response = await http.SendAsync(Request(HttpMethod.Get, "v1/p2p/ping")))
            Assert.Equal(HttpStatusCode.Forbidden, response.StatusCode);
        StartSession();
        using (var response = await http.SendAsync(Request(HttpMethod.Get, "v1/p2p/ping", "wrong")))
            Assert.Equal(HttpStatusCode.Unauthorized, response.StatusCode);
        using (var response = await http.GetAsync(Url("v1/p2p/ping")))
            Assert.Equal(HttpStatusCode.Unauthorized, response.StatusCode);
        Assert.True(await client.Ping(Endpoint(), CancellationToken.None));
        Assert.False(await client.Ping(Endpoint("wrong"), CancellationToken.None));
        using (var response = await http.SendAsync(Request(HttpMethod.Get, "v1/p2p/nothing")))
            Assert.Equal(HttpStatusCode.NotFound, response.StatusCode);
    }

    [Fact]
    public async Task UploadsVerifiesAndSavesOnce()
    {
        StartSession();
        string path = WriteFile("report.bin", 300_000, out string sha);
        string fileId = Guid.NewGuid().ToString("D");
        string confirmed = await client.Upload(Endpoint(), fileId, path, "报告 1.bin", 300_000, sha, null, CancellationToken.None);
        Assert.Equal(sha, confirmed);
        string saved = Path.Combine(receive, "报告 1.bin");
        Assert.Equal(File.ReadAllBytes(path), File.ReadAllBytes(saved));
        await WaitFor(() => !received.IsEmpty);
        Assert.True(received.TryDequeue(out var file));
        Assert.Equal((Lease, fileId, 300_000L, sha, saved), (file.Lease, file.FileId, file.Size, file.Sha256, file.SavedPath));

        // A retry whose response was lost: HEAD reports the whole file and the upload completes without a second copy.
        Assert.Equal(300_000, await client.QueryOffset(Endpoint(), fileId, CancellationToken.None));
        Assert.Equal(sha, await client.Upload(Endpoint(), fileId, path, "报告 1.bin", 300_000, sha, null, CancellationToken.None));
        Assert.Single(Directory.GetFiles(receive));
        Assert.True(received.IsEmpty);
    }

    [Fact]
    public async Task OffsetMismatchReturnsTheReceivedOffset()
    {
        StartSession();
        string fileId = Guid.NewGuid().ToString("D");
        using var request = Request(HttpMethod.Put, $"v1/p2p/files/{fileId}");
        AddUploadHeaders(request, "a.bin", 10, new string('a', 64), offset: 4);
        request.Content = new ByteArrayContent(new byte[6]);
        using var response = await http.SendAsync(request);
        Assert.Equal(HttpStatusCode.Conflict, response.StatusCode);
        string body = await response.Content.ReadAsStringAsync();
        Assert.Contains("\"UPLOAD_OFFSET_MISMATCH\"", body);
        Assert.Contains("\"offset\":0", body);
    }

    [Fact]
    public async Task ResumesAfterADroppedConnection()
    {
        StartSession();
        string path = WriteFile("big.bin", 200_000, out string sha);
        byte[] data = File.ReadAllBytes(path);
        string fileId = Guid.NewGuid().ToString("D");

        // Send the head and the first 70 000 bytes, then drop the connection.
        using (var raw = new TcpClient())
        {
            await raw.ConnectAsync(IPAddress.Loopback, server.LocalPort);
            var stream = raw.GetStream();
            string head = $"PUT /v1/p2p/files/{fileId} HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer {Token}\r\n" +
                $"X-Desk-File-Name: big.bin\r\nX-Desk-File-Size: 200000\r\nX-Desk-File-Sha256: {sha}\r\nX-Desk-Offset: 0\r\n" +
                "Content-Length: 200000\r\n\r\n";
            await stream.WriteAsync(Encoding.ASCII.GetBytes(head));
            await stream.WriteAsync(data.AsMemory(0, 70_000));
            await stream.FlushAsync();
        }
        await WaitFor(async () => await client.QueryOffset(Endpoint(), fileId, CancellationToken.None) == 70_000);
        Assert.Single(Directory.GetFiles(PartialFolder, "*.part"));

        var stages = new List<TransferProgress>();
        await client.Upload(Endpoint(), fileId, path, "big.bin", 200_000, sha, new SyncProgress(stages.Add), CancellationToken.None);
        Assert.Equal(data, File.ReadAllBytes(Path.Combine(receive, "big.bin")));
        Assert.True(stages.All(stage => stage.Done >= 70_000), "upload should resume at the host's offset, not restart");
        Assert.Empty(Directory.GetFiles(PartialFolder));
    }

    [Fact]
    public async Task RejectsOversizedFiles()
    {
        StartSession(maxMb: 1);
        string path = WriteFile("huge.bin", 1024 * 1024 + 1, out string sha);
        var error = await Assert.ThrowsAsync<PeerTransferException>(() =>
            client.Upload(Endpoint(), Guid.NewGuid().ToString("D"), path, "huge.bin", 1024 * 1024 + 1, sha, null, CancellationToken.None));
        Assert.Equal(413, error.StatusCode);
        Assert.Empty(Directory.GetFiles(receive));
    }

    [Fact]
    public async Task ChecksumMismatchIsRejectedAndDiscarded()
    {
        StartSession();
        string path = WriteFile("x.bin", 5000, out _);
        var error = await Assert.ThrowsAsync<PeerTransferException>(() =>
            client.Upload(Endpoint(), Guid.NewGuid().ToString("D"), path, "x.bin", 5000, new string('0', 64), null, CancellationToken.None));
        Assert.Equal(422, error.StatusCode);
        Assert.Empty(Directory.GetFiles(receive));
        Assert.Empty(Directory.GetFiles(PartialFolder));
    }

    [Fact]
    public async Task AcceptsChunkedUploadsWithExpectContinue()
    {
        StartSession();
        byte[] data = Encoding.UTF8.GetBytes("chunked body for the host");
        string sha = Convert.ToHexString(SHA256.HashData(data)).ToLowerInvariant();
        using var request = Request(HttpMethod.Put, $"v1/p2p/files/{Guid.NewGuid():D}");
        AddUploadHeaders(request, "c.txt", data.Length, sha, offset: 0);
        request.Headers.TransferEncodingChunked = true;
        request.Headers.ExpectContinue = true;
        request.Content = new StreamContent(new MemoryStream(data));
        using var response = await http.SendAsync(request);
        Assert.Equal(HttpStatusCode.OK, response.StatusCode);
        Assert.Contains("\"complete\":true", await response.Content.ReadAsStringAsync());
        Assert.Equal(data, File.ReadAllBytes(Path.Combine(receive, "c.txt")));
    }

    [Fact]
    public async Task ServesOffersWithRangeAndResumesDownloads()
    {
        StartSession();
        string path = WriteFile("offer.bin", 150_000, out string sha);
        var info = new FileInfo(path);
        var offer = server.Offer(Lease, path, "offer.bin", info.Length, sha, info.LastWriteTimeUtc);

        using (var request = Request(HttpMethod.Get, $"v1/p2p/files/{offer.FileId}"))
        {
            request.Headers.Range = new RangeHeaderValue(100_000, null);
            using var response = await http.SendAsync(request);
            Assert.Equal(HttpStatusCode.PartialContent, response.StatusCode);
            Assert.Equal(100_000, response.Content.Headers.ContentRange?.From);
            Assert.Equal(150_000, response.Content.Headers.ContentRange?.Length);
            Assert.Equal(sha, response.Headers.GetValues("X-Desk-SHA256").Single());
            Assert.Equal(50_000, (await response.Content.ReadAsByteArrayAsync()).Length);
        }
        using (var request = Request(HttpMethod.Get, $"v1/p2p/files/{offer.FileId}"))
        {
            request.Headers.Range = new RangeHeaderValue(150_000, null);
            using var response = await http.SendAsync(request);
            Assert.Equal(HttpStatusCode.RequestedRangeNotSatisfiable, response.StatusCode);
        }
        using (var response = await http.SendAsync(Request(HttpMethod.Get, $"v1/p2p/files/{Guid.NewGuid():D}")))
            Assert.Equal(HttpStatusCode.NotFound, response.StatusCode);

        // The controller already holds the first 60 000 bytes in its .part file.
        string target = Path.Combine(root, "downloaded.bin");
        File.WriteAllBytes(target + ".part", File.ReadAllBytes(path).AsSpan(0, 60_000).ToArray());
        await client.Download(Endpoint(), offer.FileId, target, info.Length, sha, null, CancellationToken.None);
        Assert.Equal(File.ReadAllBytes(path), File.ReadAllBytes(target));
        Assert.False(File.Exists(target + ".part"));

        await Assert.ThrowsAsync<PeerTransferException>(() =>
            client.Download(Endpoint(), offer.FileId, Path.Combine(root, "bad.bin"), info.Length, new string('1', 64), null, CancellationToken.None));
    }

    [Fact]
    public async Task SessionEndWithdrawsOffersAndDeletesPartials()
    {
        StartSession();
        string path = WriteFile("o.bin", 1000, out string sha);
        var info = new FileInfo(path);
        var offer = server.Offer(Lease, path, "o.bin", info.Length, sha, info.LastWriteTimeUtc);
        Directory.CreateDirectory(PartialFolder);
        string stale = Path.Combine(PartialFolder, $"{Guid.Parse(Lease):N}.{Guid.NewGuid():D}.part");
        File.WriteAllBytes(stale, new byte[10]);

        server.UpdateSession(Lease, new SessionTransfer(Token, 10));
        Assert.True(File.Exists(stale));
        server.UpdateSession(null, null);
        Assert.False(File.Exists(stale));
        Assert.False(server.TryGetOffer(offer.FileId, out _));

        server.UpdateSession("11111111-2222-3333-4444-555555555555", new SessionTransfer("other", 10));
        using var response = await http.SendAsync(Request(HttpMethod.Get, "v1/p2p/ping"));
        Assert.Equal(HttpStatusCode.Unauthorized, response.StatusCode);
    }

    [Fact]
    public void ListenerRebindsAndStops()
    {
        Assert.True(server.Listening);
        Assert.True(server.Ensure("127.0.0.1"));
        Assert.False(server.Ensure(null));
        Assert.False(server.Listening);
        Assert.True(server.Ensure("127.0.0.1"));
        using var meshOnly = new PeerFileServer(() => receive, Pick, _ => { }, _ => Task.CompletedTask, port: 0);
        Assert.False(meshOnly.Ensure("127.0.0.1"));
    }

    [Fact]
    public async Task UploadFailsOverWhenTheHostIsGone()
    {
        StartSession();
        string path = WriteFile("gone.bin", 1000, out string sha);
        var endpoint = Endpoint();
        server.Stop();
        Assert.False(await client.Ping(endpoint, CancellationToken.None));
        await Assert.ThrowsAsync<PeerTransferException>(() =>
            client.Upload(endpoint, Guid.NewGuid().ToString("D"), path, "gone.bin", 1000, sha, null, CancellationToken.None));
    }

    private static void AddUploadHeaders(HttpRequestMessage request, string name, long size, string sha, long offset)
    {
        request.Headers.TryAddWithoutValidation("X-Desk-File-Name", Uri.EscapeDataString(name));
        request.Headers.TryAddWithoutValidation("X-Desk-File-Size", size.ToString(CultureInfo.InvariantCulture));
        request.Headers.TryAddWithoutValidation("X-Desk-File-Sha256", sha);
        request.Headers.TryAddWithoutValidation("X-Desk-Offset", offset.ToString(CultureInfo.InvariantCulture));
    }

    private static async Task WaitFor(Func<bool> condition) => await WaitFor(() => Task.FromResult(condition()));

    private static async Task WaitFor(Func<Task<bool>> condition)
    {
        for (int i = 0; i < 100; i++)
        {
            if (await condition()) return;
            await Task.Delay(50);
        }
        Assert.Fail("condition not met in time");
    }

    private sealed class SyncProgress(Action<TransferProgress> report) : IProgress<TransferProgress>
    {
        public void Report(TransferProgress value) => report(value);
    }
}
