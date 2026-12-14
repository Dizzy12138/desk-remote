using System.Collections.Concurrent;
using System.Globalization;
using System.Net;
using System.Net.Http.Headers;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace DeskWindows;

// Peer-to-peer file transfer only. The coordination service never carries file bodies.
// This file has no Windows dependencies so the protocol code can be unit tested on any platform.

/// <summary>Progress of a file transfer: bytes done of total and the current stage text.</summary>
internal readonly record struct TransferProgress(long Done, long Total, string Stage);

/// <summary>The host's mesh file port as the controller gets it with the session (<c>p2p</c>); null = no transfer.</summary>
internal sealed record PeerEndpoint(string Address, int Port, string Token);

/// <summary>Host snapshot <c>activeSession.transfer</c>: the per-session token and the organization's size limit.</summary>
internal sealed record SessionTransfer(string Token, int MaxFileTransferMb);

/// <summary>A file the host received over the mesh, verified and saved.</summary>
internal sealed record PeerReceivedFile(string Lease, string FileId, string Name, long Size, string Sha256, string SavedPath);

/// <summary>A file the host offered to the controller; served from its original location until the session ends.</summary>
internal sealed record PeerOffer(string Lease, string FileId, string Path, string Name, long Size, string Sha256, DateTime LastWriteUtc);

/// <summary>
/// The direct path failed for good (not reachable, retries exhausted, or the peer refused the request): the caller
/// reports the failure without uploading any bytes to the server.
/// </summary>
internal sealed class PeerTransferException(string message, int statusCode = 0, Exception? inner = null)
    : InvalidOperationException(message, inner)
{
    internal int StatusCode { get; } = statusCode;
}

/// <summary>Pure protocol helpers shared by the host listener and the controller client.</summary>
internal static class PeerProtocol
{
    internal const int Port = 47900;
    internal const int MaxHeaderBytes = 16 * 1024;
    internal const int MaxHeaderCount = 64;
    internal const string PingPath = "/v1/p2p/ping";
    internal const string FilesPrefix = "/v1/p2p/files/";

    /// <summary>Constant-time token check. Both sides are hashed first so the time does not depend on their lengths.</summary>
    internal static bool TokenMatches(string? presented, string? expected)
    {
        if (string.IsNullOrEmpty(presented) || string.IsNullOrEmpty(expected)) return false;
        Span<byte> left = stackalloc byte[32];
        Span<byte> right = stackalloc byte[32];
        SHA256.HashData(Encoding.UTF8.GetBytes(presented), left);
        SHA256.HashData(Encoding.UTF8.GetBytes(expected), right);
        return CryptographicOperations.FixedTimeEquals(left, right);
    }

    internal static string? BearerToken(string? authorization)
    {
        const string scheme = "Bearer ";
        if (authorization is null || !authorization.StartsWith(scheme, StringComparison.OrdinalIgnoreCase)) return null;
        string token = authorization[scheme.Length..].Trim();
        return token.Length == 0 ? null : token;
    }

    /// <summary>Tailscale/WireGuard mesh ranges: 100.64.0.0/10 and fd7a:115c:a1e0::/48.</summary>
    internal static bool IsMeshAddress(IPAddress address)
    {
        if (address.IsIPv4MappedToIPv6) address = address.MapToIPv4();
        byte[] b = address.GetAddressBytes();
        return address.AddressFamily switch
        {
            AddressFamily.InterNetwork => b[0] == 100 && (b[1] & 0xC0) == 64,
            AddressFamily.InterNetworkV6 => b[0] == 0xfd && b[1] == 0x7a && b[2] == 0x11 && b[3] == 0x5c && b[4] == 0xa1 && b[5] == 0xe0,
            _ => false
        };
    }

    /// <summary>
    /// Base URI for a peer endpoint. The address comes from the server, so it is only accepted inside the mesh and on
    /// the one port the protocol defines: a compromised or confused server cannot point the controller elsewhere.
    /// </summary>
    internal static Uri BaseUri(PeerEndpoint endpoint, bool allowAnyAddress = false)
    {
        if (!IPAddress.TryParse(endpoint.Address, out var ip) ||
            (!allowAnyAddress && (!IsMeshAddress(ip) || endpoint.Port != Port)) ||
            endpoint.Port is <= 0 or > 65535 || string.IsNullOrEmpty(endpoint.Token))
            throw new PeerTransferException("被控端直连地址无效。");
        string host = ip.AddressFamily == AddressFamily.InterNetworkV6 ? $"[{ip}]" : ip.ToString();
        return new Uri($"http://{host}:{endpoint.Port.ToString(CultureInfo.InvariantCulture)}/");
    }

    internal sealed record Request(string Method, string Path, IReadOnlyDictionary<string, string> Headers)
    {
        internal string? Header(string name) => Headers.TryGetValue(name, out var value) ? value : null;
    }

    /// <summary>Parses an HTTP/1.x request head (request line and headers, without the final blank line).</summary>
    internal static Request? ParseRequestHead(string head)
    {
        string[] lines = head.Split("\r\n");
        string[] requestLine = lines[0].Split(' ');
        if (requestLine.Length != 3 || !requestLine[2].StartsWith("HTTP/1.", StringComparison.Ordinal)) return null;
        string method = requestLine[0];
        if (method.Length is 0 or > 16 || !method.All(char.IsAsciiLetterUpper)) return null;
        string target = requestLine[1];
        if (!target.StartsWith('/')) return null;
        int query = target.IndexOf('?');
        if (query >= 0) target = target[..query];

        var headers = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        int count = 0;
        foreach (string line in lines.Skip(1))
        {
            if (line.Length == 0) continue;
            int colon = line.IndexOf(':');
            if (colon <= 0 || ++count > MaxHeaderCount) return null;
            string name = line[..colon];
            if (name.Any(ch => ch <= ' ' || ch >= 0x7f)) return null;
            string value = line[(colon + 1)..].Trim();
            headers[name] = headers.TryGetValue(name, out var existing) ? $"{existing}, {value}" : value;
        }
        return new Request(method, target, headers);
    }

    /// <summary><c>/v1/p2p/files/:fileId</c> with a UUID; the id comes back in canonical lower-case form.</summary>
    internal static bool TryParseFileRoute(string path, out string fileId)
    {
        fileId = "";
        if (!path.StartsWith(FilesPrefix, StringComparison.Ordinal)) return false;
        string rest = path[FilesPrefix.Length..];
        if (rest.Length != 36 || !Guid.TryParseExact(rest, "D", out var id)) return false;
        fileId = id.ToString("D");
        return true;
    }

    internal enum RangeKind { None, Satisfiable, Unsatisfiable }

    /// <summary>
    /// A single <c>bytes=start-</c> or <c>bytes=start-end</c> range. Anything else (multiple ranges, suffix ranges,
    /// garbage) is ignored as RFC 9110 allows, and the whole file is sent.
    /// </summary>
    internal static RangeKind ParseRange(string? header, long size, out long start, out long end)
    {
        start = 0;
        end = size - 1;
        if (string.IsNullOrWhiteSpace(header)) return RangeKind.None;
        string value = header.Trim();
        if (!value.StartsWith("bytes=", StringComparison.OrdinalIgnoreCase)) return RangeKind.None;
        string spec = value[6..].Trim();
        if (spec.Contains(',')) return RangeKind.None;
        int dash = spec.IndexOf('-');
        if (dash <= 0) return RangeKind.None;
        if (!long.TryParse(spec[..dash], NumberStyles.None, CultureInfo.InvariantCulture, out long first)) return RangeKind.None;
        long last = size - 1;
        string tail = spec[(dash + 1)..];
        if (tail.Length > 0 && (!long.TryParse(tail, NumberStyles.None, CultureInfo.InvariantCulture, out last) || last < first))
            return RangeKind.None;
        if (first >= size) return RangeKind.Unsatisfiable;
        start = first;
        end = Math.Min(last, size - 1);
        return RangeKind.Satisfiable;
    }

    /// <summary><c>X-Desk-File-Name</c>: UTF-8 percent-encoded; only the last path segment is kept.</summary>
    internal static string? DecodeFileName(string? header)
    {
        if (string.IsNullOrWhiteSpace(header)) return null;
        string decoded = Uri.UnescapeDataString(header.Trim());
        string name = decoded.Replace('\\', '/').Split('/')[^1].Trim();
        if (name.Length == 0 || name is "." or ".." || name.Any(char.IsControl)) return null;
        return name.Length > 255 ? name[..255] : name;
    }

    internal static bool IsSha256Hex(string? value) => value is { Length: 64 } && value.All(Uri.IsHexDigit);

    internal enum PutCheck { Accept, TooLarge, OffsetMismatch }

    /// <summary>Order of the checks matters: an oversized file is refused even when the offset is wrong.</summary>
    internal static PutCheck CheckPut(long offset, long received, long size, long maxBytes) =>
        maxBytes > 0 && size > maxBytes ? PutCheck.TooLarge
        : offset != received ? PutCheck.OffsetMismatch
        : PutCheck.Accept;

    internal static string ContentDisposition(string name) => $"attachment; filename*=UTF-8''{Uri.EscapeDataString(name)}";

    internal static long MaxBytes(SessionTransfer transfer) =>
        transfer.MaxFileTransferMb > 0 ? transfer.MaxFileTransferMb * 1024L * 1024L : 0;

    /// <summary>Reads a request head up to the blank line; null when the peer closed before sending anything.</summary>
    internal static async Task<string?> ReadHeadAsync(Stream stream, CancellationToken token)
    {
        byte[] buffer = new byte[MaxHeaderBytes];
        int length = 0;
        while (true)
        {
            int read = await stream.ReadAsync(buffer.AsMemory(length, 1), token);
            if (read == 0)
            {
                if (length == 0) return null;
                throw new IOException("请求头不完整。");
            }
            length++;
            if (length >= 4 && buffer[length - 4] == '\r' && buffer[length - 3] == '\n' && buffer[length - 2] == '\r' &&
                buffer[length - 1] == '\n')
                return Encoding.Latin1.GetString(buffer, 0, length - 4);
            if (length == buffer.Length) throw new InvalidDataException("请求头过大。");
        }
    }

    internal static async Task<string> ReadLineAsync(Stream stream, CancellationToken token)
    {
        var line = new StringBuilder();
        byte[] one = new byte[1];
        while (true)
        {
            if (await stream.ReadAsync(one, token) == 0) throw new IOException("连接提前关闭。");
            if (one[0] == '\n') return line.ToString().TrimEnd('\r');
            if (line.Length >= 4096) throw new InvalidDataException("分块头过长。");
            line.Append((char)one[0]);
        }
    }

    internal static async Task<string> HashFileAsync(string path, CancellationToken token)
    {
        await using var input = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 16, useAsync: true);
        return Convert.ToHexString(await SHA256.HashDataAsync(input, token)).ToLowerInvariant();
    }
}

/// <summary>
/// Request body reader for <c>Content-Length</c> and <c>Transfer-Encoding: chunked</c> bodies. A connection that
/// closes early ends the body with <see cref="Truncated"/> set instead of throwing, so partial bytes are kept.
/// </summary>
internal sealed class HttpBodyStream : Stream
{
    private readonly Stream inner;
    private readonly bool chunked;
    private long remaining;
    private bool done;
    private bool firstChunk = true;

    internal HttpBodyStream(Stream inner, long? contentLength, bool chunked)
    {
        this.inner = inner;
        this.chunked = chunked;
        remaining = chunked ? 0 : contentLength ?? 0;
        done = !chunked && remaining == 0;
    }

    internal bool Truncated { get; private set; }

    public override async ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken cancellationToken = default)
    {
        if (done || buffer.Length == 0) return 0;
        if (chunked && remaining == 0)
        {
            if (!firstChunk && (await PeerProtocol.ReadLineAsync(inner, cancellationToken)).Length != 0)
                throw new InvalidDataException("分块格式错误。");
            firstChunk = false;
            string sizeLine = await PeerProtocol.ReadLineAsync(inner, cancellationToken);
            int extension = sizeLine.IndexOf(';');
            if (extension >= 0) sizeLine = sizeLine[..extension];
            if (!long.TryParse(sizeLine.Trim(), NumberStyles.AllowHexSpecifier, CultureInfo.InvariantCulture, out long size) || size < 0)
                throw new InvalidDataException("分块大小无效。");
            if (size == 0)
            {
                while ((await PeerProtocol.ReadLineAsync(inner, cancellationToken)).Length != 0) { }
                done = true;
                return 0;
            }
            remaining = size;
        }
        int read = await inner.ReadAsync(buffer[..(int)Math.Min(buffer.Length, remaining)], cancellationToken);
        if (read == 0)
        {
            Truncated = true;
            done = true;
            return 0;
        }
        remaining -= read;
        if (!chunked && remaining == 0) done = true;
        return read;
    }

    public override Task<int> ReadAsync(byte[] buffer, int offset, int count, CancellationToken cancellationToken) =>
        ReadAsync(buffer.AsMemory(offset, count), cancellationToken).AsTask();

    public override int Read(byte[] buffer, int offset, int count) =>
        ReadAsync(buffer.AsMemory(offset, count)).AsTask().GetAwaiter().GetResult();

    public override bool CanRead => true;
    public override bool CanSeek => false;
    public override bool CanWrite => false;
    public override long Length => throw new NotSupportedException();
    public override long Position { get => throw new NotSupportedException(); set => throw new NotSupportedException(); }
    public override void Flush() { }
    public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();
    public override void SetLength(long value) => throw new NotSupportedException();
    public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();
}

/// <summary>
/// Host side: a minimal HTTP/1.1 server on the mesh address, TCP port 47900 (raw <see cref="TcpListener"/>, so it needs
/// no HTTP.sys URL reservation and runs the same under LocalSystem and in the signed-in user's tray app). One request
/// per connection. Uploads land in <c>&lt;receive dir&gt;\.desk-partial\&lt;lease&gt;.&lt;fileId&gt;.part</c> so an
/// interrupted transfer can resume (also across a restart of this process) and are moved to the final destination once
/// their SHA-256 matches.
/// </summary>
internal sealed class PeerFileServer : IDisposable
{
    private sealed record SessionState(string Lease, SessionTransfer? Transfer, string? Address);

    private sealed class Incoming(string lease, long size, string sha256)
    {
        internal string Lease { get; } = lease;
        internal long Size { get; set; } = size;
        internal string Sha256 { get; set; } = sha256;
        internal SemaphoreSlim Gate { get; } = new(1, 1);
        internal CancellationTokenSource? Active { get; set; }
    }

    private const int MaxConnections = 16;
    private static readonly TimeSpan HeaderTimeout = TimeSpan.FromSeconds(15);
    private static readonly TimeSpan IdleTimeout = TimeSpan.FromSeconds(60);

    private readonly Func<string> receiveDirectory;
    private readonly Func<string, string?, string> targetPath;
    private readonly Action<string> log;
    private readonly Func<PeerReceivedFile, Task> onReceived;
    private readonly int port;
    private readonly bool meshOnly;
    private readonly Func<string, Task<bool>>? directPath;
    private readonly object gate = new();
    private readonly SemaphoreSlim connections = new(MaxConnections, MaxConnections);
    private readonly ConcurrentDictionary<string, PeerOffer> offers = new(StringComparer.Ordinal);
    private readonly ConcurrentDictionary<string, Incoming> incoming = new(StringComparer.Ordinal);
    // Uploads finished in this session: a retry whose response was lost gets "complete" instead of a second copy.
    private readonly ConcurrentDictionary<string, (string Lease, long Size, string Sha256)> completed = new(StringComparer.Ordinal);
    private readonly object sessionGate = new();
    // Includes the idle period. A socket accepted before approval cannot be
    // promoted to a later lease by finishing its HTTP headers after approval.
    private CancellationTokenSource sessionLifetime = new();
    private bool sessionSeen;
    private TcpListener? listener;
    private CancellationTokenSource? acceptCts;
    private string? boundAddress;
    private string? lastBindError;
    private volatile SessionState? session;
    private volatile bool disposed;

    /// <param name="receiveDirectory">Where received files are saved; created by the caller.</param>
    /// <param name="targetPath">Picks a free file name in a directory (<c>DeskClient.AvailableFilePath</c>).</param>
    /// <param name="onReceived">Called after a verified file was saved, to report <c>delivered</c> and notify the user.</param>
    /// <param name="port">Listening port; tests pass 0 for an ephemeral one.</param>
    /// <param name="meshOnly">Refuse connections from outside the mesh ranges; tests on loopback turn it off.</param>
    internal PeerFileServer(Func<string> receiveDirectory, Func<string, string?, string> targetPath, Action<string> log,
        Func<PeerReceivedFile, Task> onReceived, int port = PeerProtocol.Port, bool meshOnly = true,
        Func<string, Task<bool>>? directPath = null)
    {
        this.receiveDirectory = receiveDirectory;
        this.targetPath = targetPath;
        this.log = log;
        this.onReceived = onReceived;
        this.port = port;
        this.meshOnly = meshOnly;
        this.directPath = directPath;
    }

    internal bool Listening
    {
        get { lock (gate) return listener is not null; }
    }

    internal int LocalPort
    {
        get { lock (gate) return (listener?.LocalEndpoint as IPEndPoint)?.Port ?? 0; }
    }

    /// <summary>
    /// Listens on <paramref name="address"/> (the mesh address the heartbeat reports), rebinding when it changed.
    /// Returns whether the port is open; the heartbeat reports <c>p2pFilePort</c> only then. Null stops listening.
    /// </summary>
    internal bool Ensure(string? address)
    {
        lock (gate)
        {
            if (disposed) return false;
            if (address is null || !IPAddress.TryParse(address, out var ip) || (meshOnly && !PeerProtocol.IsMeshAddress(ip)))
            {
                StopCore();
                return false;
            }
            if (listener is not null && boundAddress == address) return true;
            StopCore();
            var candidate = new TcpListener(ip, port);
            try
            {
                // No other process may bind the same port with address reuse and steal connections.
                if (OperatingSystem.IsWindows()) candidate.ExclusiveAddressUse = true;
                candidate.Start(32);
            }
            catch (SocketException error)
            {
                candidate.Dispose();
                string message = $"P2P file port {address}:{port} unavailable: {error.SocketErrorCode} {error.Message}";
                if (message != lastBindError) log(message);
                lastBindError = message;
                return false;
            }
            lastBindError = null;
            listener = candidate;
            boundAddress = address;
            acceptCts = new CancellationTokenSource();
            _ = AcceptLoop(candidate, acceptCts.Token);
            log($"P2P file port listening on {address}:{LocalPortCore(candidate)}");
            return true;
        }
    }

    private static int LocalPortCore(TcpListener l) => (l.LocalEndpoint as IPEndPoint)?.Port ?? 0;

    internal void Stop()
    {
        lock (gate) StopCore();
    }

    private void StopCore()
    {
        if (listener is null) return;
        try { acceptCts?.Cancel(); } catch (ObjectDisposedException) { }
        acceptCts?.Dispose();
        acceptCts = null;
        listener.Stop();
        listener.Dispose();
        listener = null;
        boundAddress = null;
    }

    /// <summary>
    /// Current session from the host snapshot. When the session ends or changes, offers are withdrawn, uploads in
    /// progress are cancelled and unfinished <c>.part</c> files of other sessions are deleted.
    /// </summary>
    internal void UpdateSession(string? lease, SessionTransfer? transfer, string? controllerAddress = null)
    {
        lock (sessionGate)
        {
            if (disposed) return;
            var previous = session;
            if (lease is null) controllerAddress = null;
            // A mesh session with no verified source address must never authorize file bodies.
            if (lease is null || (meshOnly && (!IPAddress.TryParse(controllerAddress, out var address) ||
                !PeerProtocol.IsMeshAddress(address)))) transfer = null;
            if (sessionSeen && previous?.Lease == lease && previous?.Transfer == transfer &&
                previous?.Address == controllerAddress) return;
            session = lease is null ? null : new SessionState(lease, transfer, controllerAddress);
            // Any policy change or address/token rotation cancels both GET and PUT requests already in flight.
            CancelQuietly(sessionLifetime);
            sessionLifetime.Dispose();
            sessionLifetime = new CancellationTokenSource();
            sessionSeen = true;
            Cleanup(previous?.Lease == lease ? null : lease);
        }
    }

    internal string? ActiveLease => session?.Lease;
    internal int ActiveConnections { get { lock (sessionGate) return MaxConnections - connections.CurrentCount; } }

    /// <summary>True when the current session allows direct transfer and the port is open (the host may offer files).</summary>
    internal bool CanOffer(string lease) => Listening && session is { Transfer: not null } current && current.Lease == lease;

    internal PeerOffer Offer(string lease, string path, string name, long size, string sha256, DateTime lastWriteUtc)
    {
        lock (sessionGate)
        {
            if (disposed || session is not { Transfer: not null } current || current.Lease != lease)
                throw new InvalidOperationException("会话已结束或不允许文件传输。");
            var offer = new PeerOffer(lease, Guid.NewGuid().ToString("D"), path, name, size, sha256.ToLowerInvariant(), lastWriteUtc);
            offers[offer.FileId] = offer;
            return offer;
        }
    }

    internal void Withdraw(string fileId) => offers.TryRemove(fileId, out _);

    internal bool TryGetOffer(string fileId, out PeerOffer offer)
    {
        if (Guid.TryParse(fileId, out var id) && offers.TryGetValue(id.ToString("D"), out var found))
        {
            offer = found;
            return true;
        }
        offer = null!;
        return false;
    }

    private string? StagingDirectory()
    {
        try
        {
            string staging = Path.Combine(receiveDirectory(), ".desk-partial");
            if (!Directory.Exists(staging))
            {
                var info = Directory.CreateDirectory(staging);
                if (OperatingSystem.IsWindows()) info.Attributes |= FileAttributes.Hidden;
            }
            return staging;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or ArgumentException)
        {
            log($"P2P staging folder unavailable: {error.Message}");
            return null;
        }
    }

    private static string LeaseKey(string lease) => Guid.TryParse(lease, out var id) ? id.ToString("N") : "session";

    private string? PartPath(string lease, string fileId) =>
        StagingDirectory() is { } staging ? Path.Combine(staging, $"{LeaseKey(lease)}.{fileId}.part") : null;

    private void Cleanup(string? keepLease)
    {
        foreach (var offer in offers.Values.Where(offer => offer.Lease != keepLease)) offers.TryRemove(offer.FileId, out _);
        foreach (var (fileId, state) in incoming.Where(pair => pair.Value.Lease != keepLease).ToArray())
        {
            CancelQuietly(state.Active);
            incoming.TryRemove(fileId, out _);
        }
        foreach (var (fileId, _) in completed.Where(pair => pair.Value.Lease != keepLease).ToArray()) completed.TryRemove(fileId, out _);
        string? staging = StagingDirectory();
        if (staging is null) return;
        string? keep = keepLease is null ? null : LeaseKey(keepLease) + ".";
        try
        {
            foreach (string file in Directory.EnumerateFiles(staging, "*.part"))
            {
                if (keep is not null && Path.GetFileName(file).StartsWith(keep, StringComparison.Ordinal)) continue;
                try { File.Delete(file); }
                catch (Exception error) when (error is IOException or UnauthorizedAccessException) { log($"P2P cleanup: {error.Message}"); }
            }
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { log($"P2P cleanup: {error.Message}"); }
    }

    private static void CancelQuietly(CancellationTokenSource? source)
    {
        try { source?.Cancel(); }
        catch (ObjectDisposedException) { }
    }

    private async Task AcceptLoop(TcpListener server, CancellationToken token)
    {
        while (!token.IsCancellationRequested)
        {
            TcpClient connection;
            try
            {
                connection = await server.AcceptTcpClientAsync(token);
            }
            catch (OperationCanceledException) { return; }
            catch (ObjectDisposedException) { return; }
            catch (InvalidOperationException) { return; }
            catch (SocketException error)
            {
                if (token.IsCancellationRequested) return;
                log($"P2P accept failed: {error.SocketErrorCode}");
                try { await Task.Delay(500, token); } catch (OperationCanceledException) { return; }
                continue;
            }
            CancellationTokenSource lifetime;
            SessionState? accepted;
            lock (sessionGate)
            {
                if (disposed || token.IsCancellationRequested)
                {
                    connection.Dispose();
                    return;
                }
                if (!connections.Wait(0))
                {
                    connection.Dispose();
                    continue;
                }
                accepted = session;
                lifetime = CancellationTokenSource.CreateLinkedTokenSource(token, sessionLifetime.Token);
            }
            var socket = connection.Client;
            // Discard queued response bytes as well as cancelling pending reads.
            // A normal FIN can keep sending data when the route becomes reachable again.
            void Abort()
            {
                try { socket.LingerState = new LingerOption(true, 0); }
                catch (Exception ex) when (ex is SocketException or ObjectDisposedException) { }
                try { socket.Close(0); }
                catch (Exception ex) when (ex is SocketException or ObjectDisposedException) { }
            }
            var abort = lifetime.Token.Register(Abort);
            _ = Task.Run(async () =>
            {
                try { await HandleConnection(connection, accepted, lifetime.Token); }
                catch (Exception error) when (error is IOException or SocketException or OperationCanceledException
                    or ObjectDisposedException or InvalidDataException) { }
                catch (Exception error) { log($"P2P request failed: {error.GetType().Name}: {error.Message}"); }
                finally
                {
                    // WriteAsync may complete cancellation before the abort callback is dispatched.
                    // Even if Dispose unregisters it, never fall back to a graceful FIN on revocation.
                    abort.Dispose();
                    if (lifetime.IsCancellationRequested) Abort();
                    lifetime.Dispose();
                    connection.Dispose();
                    connections.Release();
                }
            }, CancellationToken.None);
        }
    }

    private async Task HandleConnection(TcpClient connection, SessionState? accepted, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        if (connection.Client.RemoteEndPoint is not IPEndPoint remote || (meshOnly && !PeerProtocol.IsMeshAddress(remote.Address)))
            return;
        connection.NoDelay = true;
        // TcpClient.GetStream owns its socket. A cancelled write must not dispose it
        // gracefully before the session owner has had a chance to discard the send queue.
        await using var network = new NetworkStream(connection.Client, ownsSocket: false);
        // Reads go through the buffer; responses are written to the socket stream directly (a BufferedStream cannot
        // switch to writing while unread request bytes sit in its buffer).
        await using var reader = new BufferedStream(network, 1 << 16);
        string? head;
        using (var budget = CancellationTokenSource.CreateLinkedTokenSource(token))
        {
            budget.CancelAfter(HeaderTimeout);
            head = await PeerProtocol.ReadHeadAsync(reader, budget.Token);
        }
        if (head is null) return;
        var request = PeerProtocol.ParseRequestHead(head);
        var exchange = new Exchange(connection, network, reader);
        if (request is not null)
            exchange.RequestHasBody = request.Header("Transfer-Encoding") is not null ||
                (request.Header("Content-Length") is { } length && length.Trim() != "0");
        if (request is null)
        {
            await exchange.Json(400, new { code = "BAD_REQUEST" }, token);
            return;
        }
        token.ThrowIfCancellationRequested();
        if (!ReferenceEquals(session, accepted)) return;
        await Dispatch(request, exchange, remote.Address.ToString(), accepted, token);
    }

    private async Task Dispatch(PeerProtocol.Request request, Exchange exchange, string address, SessionState? current,
        CancellationToken token)
    {
        if (current?.Transfer is not { } transfer)
        {
            await exchange.Json(403, new { code = "P2P_UNAVAILABLE", message = "当前没有允许直连传输的会话" }, token);
            return;
        }
        if (!PeerProtocol.TokenMatches(PeerProtocol.BearerToken(request.Header("Authorization")), transfer.Token))
        {
            await exchange.Json(401, new { code = "P2P_TOKEN_INVALID", message = "直连凭据无效" }, token);
            return;
        }
        // Authenticate before probing. Revocation during the probe must invalidate the request.
        if ((current.Address is not null && current.Address != address) ||
            (meshOnly && directPath is null) || (directPath is not null && !await directPath(address)) ||
            !ReferenceEquals(session, current))
        {
            await exchange.Json(403, new { code = "DIRECT_REQUIRED", message = "无法确认直连或会话已变更" }, token);
            return;
        }
        token.ThrowIfCancellationRequested();
        if (request.Path == PeerProtocol.PingPath)
        {
            if (request.Method is "GET" or "HEAD") await exchange.Json(200, new { ok = true }, token, headOnly: request.Method == "HEAD");
            else await exchange.Json(405, new { code = "METHOD_NOT_ALLOWED" }, token, extra: [("Allow", "GET, HEAD")]);
            return;
        }
        if (!PeerProtocol.TryParseFileRoute(request.Path, out string fileId))
        {
            await exchange.Json(404, new { code = "NOT_FOUND" }, token);
            return;
        }
        switch (request.Method)
        {
            case "HEAD":
                long have = completed.TryGetValue(fileId, out var done) && done.Lease == current.Lease ? done.Size
                    : PartPath(current.Lease, fileId) is { } part && File.Exists(part) ? new FileInfo(part).Length : 0;
                await exchange.Head(200, [("X-Desk-Offset", have.ToString(CultureInfo.InvariantCulture))], 0, token);
                break;
            case "PUT":
                await ReceiveUpload(request, exchange, current.Lease, transfer, fileId, token);
                break;
            case "GET":
                await ServeOffer(request, exchange, current.Lease, fileId, token);
                break;
            default:
                await exchange.Json(405, new { code = "METHOD_NOT_ALLOWED" }, token, extra: [("Allow", "GET, HEAD, PUT")]);
                break;
        }
    }

    private async Task ReceiveUpload(PeerProtocol.Request request, Exchange exchange, string lease, SessionTransfer transfer,
        string fileId, CancellationToken token)
    {
        string? name = PeerProtocol.DecodeFileName(request.Header("X-Desk-File-Name"));
        string? sha = request.Header("X-Desk-File-Sha256")?.Trim().ToLowerInvariant();
        bool chunked = request.Header("Transfer-Encoding")?.Contains("chunked", StringComparison.OrdinalIgnoreCase) == true;
        long? contentLength = null;
        if (request.Header("Content-Length") is { } lengthHeader)
        {
            if (!long.TryParse(lengthHeader, NumberStyles.None, CultureInfo.InvariantCulture, out long parsed))
            {
                await exchange.Json(400, new { code = "BAD_REQUEST", message = "Content-Length 无效" }, token);
                return;
            }
            contentLength = parsed;
        }
        if (name is null || !PeerProtocol.IsSha256Hex(sha) ||
            !long.TryParse(request.Header("X-Desk-File-Size"), NumberStyles.None, CultureInfo.InvariantCulture, out long size) || size <= 0 ||
            !long.TryParse(request.Header("X-Desk-Offset"), NumberStyles.None, CultureInfo.InvariantCulture, out long offset))
        {
            await exchange.Json(400, new { code = "BAD_REQUEST", message = "缺少有效的文件名、大小、SHA-256 或偏移" }, token);
            return;
        }
        if (!chunked && contentLength is null)
        {
            await exchange.Json(411, new { code = "LENGTH_REQUIRED" }, token);
            return;
        }
        long maxBytes = PeerProtocol.MaxBytes(transfer);
        if (PeerProtocol.CheckPut(0, 0, size, maxBytes) == PeerProtocol.PutCheck.TooLarge)
        {
            await exchange.Json(413, new { code = "FILE_TOO_LARGE", message = $"文件大小超过组织策略上限（{transfer.MaxFileTransferMb} MB）" }, token);
            return;
        }
        if (completed.TryGetValue(fileId, out var done) && done.Lease == lease && done.Size == size && done.Sha256 == sha)
        {
            if (offset == size) await exchange.Json(200, new { complete = true, sha256 = done.Sha256 }, token);
            else await exchange.Json(409, new { code = "UPLOAD_OFFSET_MISMATCH", offset = size }, token);
            return;
        }
        string? part = PartPath(lease, fileId);
        if (part is null)
        {
            await exchange.Json(500, new { code = "STORAGE_UNAVAILABLE" }, token);
            return;
        }

        Incoming state;
        lock (sessionGate)
        {
            token.ThrowIfCancellationRequested();
            state = incoming.AddOrUpdate(fileId, _ => new Incoming(lease, size, sha!),
                (_, existing) => existing.Lease == lease ? existing : new Incoming(lease, size, sha!));
        }
        // A retry after a dropped connection can arrive while the old handler still waits for bytes: take over.
        CancelQuietly(state.Active);
        if (!await state.Gate.WaitAsync(TimeSpan.FromSeconds(10), token))
        {
            long held = File.Exists(part) ? new FileInfo(part).Length : 0;
            await exchange.Json(409, new { code = "UPLOAD_OFFSET_MISMATCH", offset = held }, token);
            return;
        }
        using var transferCts = CancellationTokenSource.CreateLinkedTokenSource(token);
        try
        {
            if (state.Size != size || state.Sha256 != sha)
            {
                // The sender changed the file: bytes received for the old one are worthless.
                TryDelete(part);
                state.Size = size;
                state.Sha256 = sha!;
            }
            long received = File.Exists(part) ? new FileInfo(part).Length : 0;
            if (received > size)
            {
                TryDelete(part);
                received = 0;
            }
            if (PeerProtocol.CheckPut(offset, received, size, maxBytes) == PeerProtocol.PutCheck.OffsetMismatch)
            {
                await exchange.Json(409, new { code = "UPLOAD_OFFSET_MISMATCH", offset = received }, token);
                return;
            }
            if (!chunked && contentLength != size - offset)
            {
                await exchange.Json(400, new { code = "BAD_REQUEST", message = "请求体长度与偏移不符" }, token);
                return;
            }
            if (request.Header("Expect")?.Contains("100-continue", StringComparison.OrdinalIgnoreCase) == true)
                await exchange.Continue(token);

            state.Active = transferCts;
            var body = new HttpBodyStream(exchange.Reader, chunked ? null : contentLength, chunked);
            bool overflow = false;
            byte[] buffer = new byte[1 << 16];
            try
            {
                FileStream staging;
                lock (sessionGate)
                {
                    transferCts.Token.ThrowIfCancellationRequested();
                    staging = new FileStream(part, FileMode.OpenOrCreate, FileAccess.Write,
                        FileShare.Read | FileShare.Delete, 1 << 16, useAsync: true);
                }
                await using var output = staging;
                output.Position = received;
                output.SetLength(received);
                while (true)
                {
                    using var idle = CancellationTokenSource.CreateLinkedTokenSource(transferCts.Token);
                    idle.CancelAfter(IdleTimeout);
                    int read = await body.ReadAsync(buffer, idle.Token);
                    if (read == 0) break;
                    if (received + read > size)
                    {
                        overflow = true;
                        break;
                    }
                    await output.WriteAsync(buffer.AsMemory(0, read), transferCts.Token);
                    received += read;
                }
            }
            catch (Exception error) when (error is IOException or OperationCanceledException or SocketException or InvalidDataException)
            {
                // Connection dropped, stalled or was taken over: the .part file keeps what arrived for HEAD and resume.
                return;
            }
            if (overflow)
            {
                TryDelete(part);
                await exchange.Json(400, new { code = "BAD_REQUEST", message = "请求体超出文件大小" }, token);
                return;
            }
            if (received < size)
            {
                if (body.Truncated) return;
                exchange.BodyFinished = true;
                await exchange.Json(200, new { complete = false, offset = received }, token);
                return;
            }
            exchange.BodyFinished = true;

            string actual = await PeerProtocol.HashFileAsync(part, transferCts.Token);
            string saved;
            lock (sessionGate)
            {
                // Never publish a file or remove another session's state after revocation.
                transferCts.Token.ThrowIfCancellationRequested();
                if (actual != sha)
                {
                    TryDelete(part);
                    saved = string.Empty;
                }
                else
                {
                    saved = MoveIntoPlace(part, name);
                    completed[fileId] = (lease, size, actual);
                }
                incoming.TryRemove(fileId, out _);
            }
            if (actual != sha)
            {
                await exchange.Json(422, new { code = "SHA256_MISMATCH", message = "文件 SHA-256 校验不一致" }, token);
                return;
            }
            await exchange.Json(200, new { complete = true, sha256 = actual }, token);
            _ = NotifyReceived(new PeerReceivedFile(lease, fileId, Path.GetFileName(saved), size, actual, saved));
        }
        finally
        {
            if (ReferenceEquals(state.Active, transferCts)) state.Active = null;
            state.Gate.Release();
        }
    }

    private string MoveIntoPlace(string part, string name)
    {
        string directory = receiveDirectory();
        for (int attempt = 0; ; attempt++)
        {
            string target = targetPath(directory, name);
            try
            {
                File.Move(part, target, overwrite: false);
                return target;
            }
            catch (IOException) when (attempt < 5 && File.Exists(target))
            {
                // Another transfer took the same free name in the meantime: pick the next one.
            }
        }
    }

    private async Task NotifyReceived(PeerReceivedFile file)
    {
        try { await onReceived(file); }
        catch (Exception error) { log($"P2P delivered notification failed: {error.Message}"); }
    }

    private async Task ServeOffer(PeerProtocol.Request request, Exchange exchange, string lease, string fileId, CancellationToken token)
    {
        if (!offers.TryGetValue(fileId, out var offer) || offer.Lease != lease)
        {
            await exchange.Json(404, new { code = "FILE_NOT_FOUND" }, token);
            return;
        }
        FileStream input;
        try
        {
            input = new FileStream(offer.Path, FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete, 1 << 16, useAsync: true);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            await exchange.Json(404, new { code = "FILE_NOT_FOUND", message = "文件已不存在" }, token);
            return;
        }
        await using (input)
        {
            if (input.Length != offer.Size || File.GetLastWriteTimeUtc(offer.Path) != offer.LastWriteUtc)
            {
                await exchange.Json(409, new { code = "FILE_CHANGED", message = "文件在提供后被修改" }, token);
                return;
            }
            var kind = PeerProtocol.ParseRange(request.Header("Range"), offer.Size, out long start, out long end);
            if (kind == PeerProtocol.RangeKind.Unsatisfiable)
            {
                await exchange.Json(416, new { code = "RANGE_NOT_SATISFIABLE" }, token,
                    extra: [("Content-Range", $"bytes */{offer.Size.ToString(CultureInfo.InvariantCulture)}")]);
                return;
            }
            var headers = new List<(string, string)>
            {
                ("Content-Type", "application/octet-stream"),
                ("Accept-Ranges", "bytes"),
                ("X-Desk-SHA256", offer.Sha256),
                ("Content-Disposition", PeerProtocol.ContentDisposition(offer.Name)),
            };
            if (kind == PeerProtocol.RangeKind.Satisfiable)
                headers.Add(("Content-Range", string.Create(CultureInfo.InvariantCulture, $"bytes {start}-{end}/{offer.Size}")));
            long length = end - start + 1;
            await exchange.Head(kind == PeerProtocol.RangeKind.Satisfiable ? 206 : 200, headers, length, token);
            input.Position = start;
            byte[] buffer = new byte[1 << 16];
            long left = length;
            while (left > 0)
            {
                int read = await input.ReadAsync(buffer.AsMemory(0, (int)Math.Min(buffer.Length, left)), token);
                if (read == 0) throw new IOException("文件读取提前结束。");
                using var idle = CancellationTokenSource.CreateLinkedTokenSource(token);
                idle.CancelAfter(IdleTimeout);
                await exchange.Network.WriteAsync(buffer.AsMemory(0, read), idle.Token);
                left -= read;
            }
            await exchange.Network.FlushAsync(token);
        }
    }

    private void TryDelete(string path)
    {
        try { File.Delete(path); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { log($"P2P delete failed: {error.Message}"); }
    }

    public void Dispose()
    {
        lock (gate)
        {
            if (disposed) return;
            disposed = true;
            StopCore();
        }
        lock (sessionGate)
        {
            CancelQuietly(sessionLifetime);
            sessionLifetime.Dispose();
            session = null;
        }
        foreach (var state in incoming.Values) CancelQuietly(state.Active);
    }

    /// <summary>One request/response on a connection (always <c>Connection: close</c>).</summary>
    private sealed class Exchange(TcpClient connection, NetworkStream network, Stream reader)
    {
        internal NetworkStream Network { get; } = network;
        internal Stream Reader { get; } = reader;
        internal bool RequestHasBody { get; set; }
        internal bool BodyFinished { get; set; }

        private static string Reason(int status) => status switch
        {
            100 => "Continue",
            200 => "OK",
            206 => "Partial Content",
            400 => "Bad Request",
            401 => "Unauthorized",
            403 => "Forbidden",
            404 => "Not Found",
            405 => "Method Not Allowed",
            409 => "Conflict",
            411 => "Length Required",
            413 => "Content Too Large",
            416 => "Range Not Satisfiable",
            422 => "Unprocessable Content",
            _ => "Internal Server Error"
        };

        internal async Task Continue(CancellationToken token)
        {
            await Network.WriteAsync(Encoding.ASCII.GetBytes("HTTP/1.1 100 Continue\r\n\r\n"), token);
            await Network.FlushAsync(token);
        }

        internal async Task Head(int status, IEnumerable<(string Name, string Value)> headers, long contentLength, CancellationToken token)
        {
            var text = new StringBuilder();
            text.Append(CultureInfo.InvariantCulture, $"HTTP/1.1 {status} {Reason(status)}\r\n");
            foreach (var (name, value) in headers) text.Append(name).Append(": ").Append(value).Append("\r\n");
            text.Append(CultureInfo.InvariantCulture, $"Content-Length: {contentLength}\r\n");
            text.Append("Cache-Control: no-store\r\nConnection: close\r\n\r\n");
            await Network.WriteAsync(Encoding.ASCII.GetBytes(text.ToString()), token);
        }

        internal async Task Json(int status, object body, CancellationToken token, IEnumerable<(string, string)>? extra = null,
            bool headOnly = false)
        {
            byte[] payload = JsonSerializer.SerializeToUtf8Bytes(body);
            var headers = new List<(string, string)> { ("Content-Type", "application/json; charset=utf-8") };
            if (extra is not null) headers.AddRange(extra);
            await Head(status, headers, payload.Length, token);
            if (!headOnly) await Network.WriteAsync(payload, token);
            await Network.FlushAsync(token);
            if (status >= 400 && RequestHasBody && !BodyFinished) await DrainUnreadBody(token);
        }

        /// <summary>
        /// The request body was not read (early rejection): closing now would reset the connection and the client
        /// could lose the response. Half-close, then discard what is still in flight for a moment.
        /// </summary>
        private async Task DrainUnreadBody(CancellationToken token)
        {
            try
            {
                connection.Client.Shutdown(SocketShutdown.Send);
                using var budget = CancellationTokenSource.CreateLinkedTokenSource(token);
                budget.CancelAfter(TimeSpan.FromSeconds(2));
                byte[] sink = new byte[1 << 16];
                long drained = 0;
                while (drained < 8L << 20)
                {
                    int read = await Reader.ReadAsync(sink, budget.Token);
                    if (read == 0) break;
                    drained += read;
                }
            }
            catch (Exception error) when (error is IOException or SocketException or OperationCanceledException or ObjectDisposedException) { }
        }
    }
}

/// <summary>
/// Controller side of the direct path: probe, resumable upload (HEAD for the offset, PUT from there) and resumable
/// download (Range into a <c>.part</c> file, SHA-256 verified before the rename). Anything that cannot be finished
/// within the retry budget throws <see cref="PeerTransferException"/> so the caller can offer a manual retry.
/// </summary>
internal sealed class PeerTransferClient
{
    private static readonly HttpClient SharedHttp = new(new SocketsHttpHandler
    {
        // Mesh addresses are reached through the WireGuard interface, never through a system or PAC proxy.
        UseProxy = false,
        AllowAutoRedirect = false,
        ConnectTimeout = TimeSpan.FromSeconds(5),
        PooledConnectionLifetime = TimeSpan.FromMinutes(2),
    })
    { Timeout = Timeout.InfiniteTimeSpan };

    private static readonly TimeSpan IdleTimeout = TimeSpan.FromSeconds(60);
    private readonly HttpClient http;
    private readonly bool allowAnyAddress;

    /// <summary>Waits before the 1st and 2nd retry (spec: 1 s, 3 s).</summary>
    internal TimeSpan[] RetryDelays { get; init; } = [TimeSpan.FromSeconds(1), TimeSpan.FromSeconds(3)];
    internal TimeSpan PingTimeout { get; init; } = TimeSpan.FromSeconds(2);

    internal PeerTransferClient(HttpClient? http = null, bool allowAnyAddress = false)
    {
        this.http = http ?? SharedHttp;
        this.allowAnyAddress = allowAnyAddress;
    }

    private HttpRequestMessage NewRequest(HttpMethod method, PeerEndpoint endpoint, string route)
    {
        var request = new HttpRequestMessage(method, new Uri(PeerProtocol.BaseUri(endpoint, allowAnyAddress), route));
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", endpoint.Token);
        request.Headers.ConnectionClose = true;
        return request;
    }

    private static bool Transient(Exception error, CancellationToken token) =>
        !token.IsCancellationRequested && error is HttpRequestException or IOException or TimeoutException
            or OperationCanceledException or SocketException;

    /// <summary><c>GET /v1/p2p/ping</c> with a 2 s budget; false means the transfer must stop.</summary>
    internal async Task<bool> Ping(PeerEndpoint endpoint, CancellationToken token)
    {
        try
        {
            using var budget = CancellationTokenSource.CreateLinkedTokenSource(token);
            budget.CancelAfter(PingTimeout);
            using var request = NewRequest(HttpMethod.Get, endpoint, PeerProtocol.PingPath.TrimStart('/'));
            using var response = await http.SendAsync(request, budget.Token);
            if (!response.IsSuccessStatusCode) return false;
            using var doc = JsonDocument.Parse(await response.Content.ReadAsStringAsync(budget.Token));
            return doc.RootElement.ValueKind == JsonValueKind.Object && doc.RootElement.TryGetProperty("ok", out var ok) &&
                ok.ValueKind == JsonValueKind.True;
        }
        catch (Exception error) when (Transient(error, token) || error is PeerTransferException or JsonException) { return false; }
    }

    /// <summary><c>HEAD /v1/p2p/files/:id</c>: bytes of this upload the host already holds.</summary>
    internal async Task<long> QueryOffset(PeerEndpoint endpoint, string fileId, CancellationToken token)
    {
        using var budget = CancellationTokenSource.CreateLinkedTokenSource(token);
        budget.CancelAfter(TimeSpan.FromSeconds(15));
        using var request = NewRequest(HttpMethod.Head, endpoint, FileRoute(fileId));
        using var response = await http.SendAsync(request, budget.Token);
        if (!response.IsSuccessStatusCode)
            throw new PeerTransferException($"被控端拒绝直连（HTTP {(int)response.StatusCode}）。", (int)response.StatusCode);
        return response.Headers.TryGetValues("X-Desk-Offset", out var values) &&
            long.TryParse(values.FirstOrDefault(), NumberStyles.None, CultureInfo.InvariantCulture, out long offset) ? offset : 0;
    }

    private static string FileRoute(string fileId) => $"v1/p2p/files/{Guid.Parse(fileId):D}";

    /// <summary>
    /// Sends the file to the host: HEAD for the offset, then PUT the rest. After a broken connection the offset is
    /// queried again and the upload resumes, at most twice (1 s, 3 s). A 409 resumes from the offset the host returns.
    /// Returns the SHA-256 the host confirmed.
    /// </summary>
    internal async Task<string> Upload(PeerEndpoint endpoint, string fileId, string path, string name, long size, string sha256,
        IProgress<TransferProgress>? progress, CancellationToken token)
    {
        int failures = 0;
        int mismatches = 0;
        long? known = null;
        while (true)
        {
            token.ThrowIfCancellationRequested();
            long offset = 0;
            try
            {
                offset = known ?? await QueryOffset(endpoint, fileId, token);
                known = null;
                if (offset < 0 || offset > size) throw new PeerTransferException("被控端返回的续传偏移无效。");
                using var request = NewRequest(HttpMethod.Put, endpoint, FileRoute(fileId));
                request.Headers.TryAddWithoutValidation("X-Desk-File-Name", Uri.EscapeDataString(Path.GetFileName(name)));
                request.Headers.TryAddWithoutValidation("X-Desk-File-Size", size.ToString(CultureInfo.InvariantCulture));
                request.Headers.TryAddWithoutValidation("X-Desk-File-Sha256", sha256);
                request.Headers.TryAddWithoutValidation("X-Desk-Offset", offset.ToString(CultureInfo.InvariantCulture));
                using var budget = CancellationTokenSource.CreateLinkedTokenSource(token);
                long start = offset;
                var content = new FileRangeContent(path, start, size, IdleTimeout,
                    sent => progress?.Report(new TransferProgress(start + sent, size, "正在直连发送")),
                    // The host hashes the whole file before it answers: allow for that once the body is out.
                    () => budget.CancelAfter(TimeSpan.FromMinutes(2) + TimeSpan.FromSeconds(size / (100L << 20))));
                request.Content = content;
                using var response = await http.SendAsync(request, budget.Token);
                string text = await response.Content.ReadAsStringAsync(budget.Token);
                JsonElement payload = default;
                try { if (!string.IsNullOrWhiteSpace(text)) payload = JsonSerializer.Deserialize<JsonElement>(text); }
                catch (JsonException) { }
                int status = (int)response.StatusCode;
                if (status == 409 && payload.ValueKind == JsonValueKind.Object && payload.TryGetProperty("offset", out var at) &&
                    at.TryGetInt64(out long resumeAt))
                {
                    if (++mismatches > 3) throw new PeerTransferException("被控端续传偏移反复不一致。", 409);
                    known = resumeAt;
                    continue;
                }
                if (status >= 500) throw new HttpRequestException($"被控端直连服务异常（HTTP {status}）。");
                if (!response.IsSuccessStatusCode)
                    throw new PeerTransferException(status switch
                    {
                        401 => "直连凭据无效。",
                        403 => "被控端当前不接受直连传输。",
                        413 => "文件超过组织上限。",
                        422 => "直连传输后 SHA-256 校验不一致。",
                        _ => $"被控端拒绝直连上传（HTTP {status}）。"
                    }, status);
                if (payload.ValueKind == JsonValueKind.Object && payload.TryGetProperty("complete", out var complete) &&
                    complete.ValueKind == JsonValueKind.True)
                {
                    string confirmed = payload.TryGetProperty("sha256", out var s) ? s.GetString() ?? "" : "";
                    if (!string.Equals(confirmed, sha256, StringComparison.OrdinalIgnoreCase))
                        throw new PeerTransferException("被控端确认的 SHA-256 与本机不一致。", 422);
                    progress?.Report(new TransferProgress(size, size, "已完成"));
                    return confirmed.ToLowerInvariant();
                }
                // Body accepted but the file is not complete yet (should not happen with a full-length body).
                throw new IOException("直连上传未完成。");
            }
            catch (Exception error) when (error is not PeerTransferException && Transient(error, token))
            {
                if (failures >= RetryDelays.Length) throw new PeerTransferException("直连传输多次中断。", 0, error);
                progress?.Report(new TransferProgress(offset, size, $"直连中断，正在续传（{failures + 1}/{RetryDelays.Length}）"));
                await Task.Delay(RetryDelays[failures++], token);
            }
        }
    }

    /// <summary>
    /// Downloads an offered file into <c>&lt;target&gt;.part</c> with Range resume (at most two retries, 1 s and 3 s),
    /// checks the SHA-256 from the offer and renames it into place.
    /// </summary>
    internal async Task Download(PeerEndpoint endpoint, string fileId, string targetPath, long size, string sha256,
        IProgress<TransferProgress>? progress, CancellationToken token)
    {
        string expected = sha256.ToLowerInvariant();
        string part = targetPath + ".part";
        int failures = 0;
        bool restarted = false;
        byte[] buffer = new byte[1 << 16];
        while (true)
        {
            token.ThrowIfCancellationRequested();
            long have = File.Exists(part) ? new FileInfo(part).Length : 0;
            if (have > size)
            {
                File.Delete(part);
                have = 0;
            }
            long received = 0;
            try
            {
                if (have < size)
                {
                    using var request = NewRequest(HttpMethod.Get, endpoint, FileRoute(fileId));
                    if (have > 0) request.Headers.Range = new RangeHeaderValue(have, null);
                    using var headers = CancellationTokenSource.CreateLinkedTokenSource(token);
                    headers.CancelAfter(TimeSpan.FromSeconds(15));
                    using var response = await http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, headers.Token);
                    int status = (int)response.StatusCode;
                    if (status == 416)
                    {
                        File.Delete(part);
                        if (restarted) throw new PeerTransferException("无法续传直连下载。", 416);
                        restarted = true;
                        continue;
                    }
                    if (status >= 500) throw new HttpRequestException($"被控端直连服务异常（HTTP {status}）。");
                    if (!response.IsSuccessStatusCode)
                        throw new PeerTransferException($"被控端拒绝直连下载（HTTP {status}）。", status);
                    if (response.Headers.TryGetValues("X-Desk-SHA256", out var shaValues) &&
                        shaValues.FirstOrDefault()?.Trim().ToLowerInvariant() is { Length: > 0 } announced && announced != expected)
                        throw new PeerTransferException("被控端提供的文件与通知中的 SHA-256 不一致。", 422);
                    bool append = response.StatusCode == HttpStatusCode.PartialContent && have > 0;
                    if (append && response.Content.Headers.ContentRange?.From != have)
                    {
                        File.Delete(part);
                        if (restarted) throw new PeerTransferException("直连下载的续传位置不一致。");
                        restarted = true;
                        continue;
                    }
                    if (!append) have = 0;
                    await using (var output = new FileStream(part, append ? FileMode.Append : FileMode.Create, FileAccess.Write,
                        FileShare.None, 1 << 16, useAsync: true))
                    await using (var input = await response.Content.ReadAsStreamAsync(token))
                    {
                        long lastReport = 0;
                        while (true)
                        {
                            using var idle = CancellationTokenSource.CreateLinkedTokenSource(token);
                            idle.CancelAfter(IdleTimeout);
                            int read = await input.ReadAsync(buffer, idle.Token);
                            if (read == 0) break;
                            if (have + received + read > size) throw new PeerTransferException("直连下载的数据超出文件大小。");
                            await output.WriteAsync(buffer.AsMemory(0, read), token);
                            received += read;
                            if (Environment.TickCount64 - lastReport > 250)
                            {
                                lastReport = Environment.TickCount64;
                                progress?.Report(new TransferProgress(have + received, size, "正在直连接收"));
                            }
                        }
                    }
                    if (have + received < size) throw new IOException("直连下载提前中断。");
                }
            }
            catch (Exception error) when (error is not PeerTransferException && Transient(error, token))
            {
                if (failures >= RetryDelays.Length) throw new PeerTransferException("直连下载多次中断。", 0, error);
                progress?.Report(new TransferProgress(have + received, size, $"直连中断，正在续传（{failures + 1}/{RetryDelays.Length}）"));
                await Task.Delay(RetryDelays[failures++], token);
                continue;
            }
            progress?.Report(new TransferProgress(size, size, "正在校验 SHA-256"));
            string actual = await PeerProtocol.HashFileAsync(part, token);
            if (actual != expected)
            {
                File.Delete(part);
                // A stale .part from an earlier file of the same name can poison the resume once; retry clean.
                if (have > 0 && !restarted)
                {
                    restarted = true;
                    continue;
                }
                throw new PeerTransferException("直连下载的文件 SHA-256 校验不一致。", 422);
            }
            File.Move(part, targetPath, overwrite: true);
            progress?.Report(new TransferProgress(size, size, "已完成"));
            return;
        }
    }
}

/// <summary>Streams a file from an offset to its end, reporting progress and failing a stalled write.</summary>
internal sealed class FileRangeContent : HttpContent
{
    private readonly string path;
    private readonly long offset;
    private readonly long size;
    private readonly TimeSpan idle;
    private readonly Action<long> onProgress;
    private readonly Action onBodySent;

    internal FileRangeContent(string path, long offset, long size, TimeSpan idle, Action<long> onProgress, Action onBodySent)
    {
        this.path = path;
        this.offset = offset;
        this.size = size;
        this.idle = idle;
        this.onProgress = onProgress;
        this.onBodySent = onBodySent;
        Headers.ContentType = new MediaTypeHeaderValue("application/octet-stream");
    }

    protected override Task SerializeToStreamAsync(Stream stream, TransportContext? context) =>
        SerializeToStreamAsync(stream, context, CancellationToken.None);

    protected override async Task SerializeToStreamAsync(Stream stream, TransportContext? context, CancellationToken cancellationToken)
    {
        await using var input = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 16, useAsync: true);
        if (input.Length != size) throw new InvalidDataException("文件在发送过程中被修改，请重新发送。");
        input.Position = offset;
        byte[] buffer = new byte[1 << 16];
        long sent = 0;
        long lastReport = 0;
        long total = size - offset;
        while (sent < total)
        {
            int read = await input.ReadAsync(buffer.AsMemory(0, (int)Math.Min(buffer.Length, total - sent)), cancellationToken);
            if (read == 0) throw new InvalidDataException("文件在发送过程中被修改，请重新发送。");
            using (var budget = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken))
            {
                budget.CancelAfter(idle);
                await stream.WriteAsync(buffer.AsMemory(0, read), budget.Token);
            }
            sent += read;
            if (Environment.TickCount64 - lastReport > 250 || sent == total)
            {
                lastReport = Environment.TickCount64;
                onProgress(sent);
            }
        }
        await stream.FlushAsync(cancellationToken);
        onBodySent();
    }

    protected override bool TryComputeLength(out long length)
    {
        length = size - offset;
        return true;
    }
}
