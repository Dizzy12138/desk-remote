using System.Net;
using System.Text;
using Xunit;

namespace DeskWindows.Tests;

public class PeerProtocolTests
{
    [Fact]
    public void TokenMatchesOnlyTheExactToken()
    {
        Assert.True(PeerProtocol.TokenMatches("abc123", "abc123"));
        Assert.False(PeerProtocol.TokenMatches("abc124", "abc123"));
        Assert.False(PeerProtocol.TokenMatches("abc1234", "abc123"));
        Assert.False(PeerProtocol.TokenMatches("ABC123", "abc123"));
        Assert.False(PeerProtocol.TokenMatches(null, "abc123"));
        Assert.False(PeerProtocol.TokenMatches("", ""));
        Assert.False(PeerProtocol.TokenMatches("abc123", null));
    }

    [Theory]
    [InlineData("Bearer tok", "tok")]
    [InlineData("bearer  tok ", "tok")]
    [InlineData("Basic tok", null)]
    [InlineData("Bearer ", null)]
    [InlineData(null, null)]
    public void BearerTokenParsesTheScheme(string? header, string? expected) =>
        Assert.Equal(expected, PeerProtocol.BearerToken(header));

    [Theory]
    [InlineData("100.64.0.1", true)]
    [InlineData("100.127.255.254", true)]
    [InlineData("100.128.0.1", false)]
    [InlineData("100.63.255.255", false)]
    [InlineData("10.0.0.1", false)]
    [InlineData("0.0.0.0", false)]
    [InlineData("fd7a:115c:a1e0::1", true)]
    [InlineData("fd7a:115c:a1e1::1", false)]
    [InlineData("::ffff:100.100.1.1", true)]
    public void MeshRanges(string address, bool expected) =>
        Assert.Equal(expected, PeerProtocol.IsMeshAddress(IPAddress.Parse(address)));

    [Fact]
    public void BaseUriOnlyAcceptsMeshAddressesOnTheProtocolPort()
    {
        Assert.Equal("http://100.64.1.2:47900/", PeerProtocol.BaseUri(new PeerEndpoint("100.64.1.2", 47900, "t")).AbsoluteUri);
        Assert.Equal("http://[fd7a:115c:a1e0::5]:47900/",
            PeerProtocol.BaseUri(new PeerEndpoint("fd7a:115c:a1e0::5", 47900, "t")).AbsoluteUri);
        Assert.Throws<PeerTransferException>(() => PeerProtocol.BaseUri(new PeerEndpoint("192.168.1.2", 47900, "t")));
        Assert.Throws<PeerTransferException>(() => PeerProtocol.BaseUri(new PeerEndpoint("100.64.1.2", 80, "t")));
        Assert.Throws<PeerTransferException>(() => PeerProtocol.BaseUri(new PeerEndpoint("example.com", 47900, "t")));
        Assert.Throws<PeerTransferException>(() => PeerProtocol.BaseUri(new PeerEndpoint("100.64.1.2", 47900, "")));
    }

    [Fact]
    public void ParsesARequestHead()
    {
        var request = PeerProtocol.ParseRequestHead(
            "PUT /v1/p2p/files/abc?x=1 HTTP/1.1\r\nHost: 100.64.0.1:47900\r\nX-Desk-Offset: 10\r\nx-desk-offset: 11\r\nContent-Length:  5 ");
        Assert.NotNull(request);
        Assert.Equal("PUT", request.Method);
        Assert.Equal("/v1/p2p/files/abc", request.Path);
        Assert.Equal("10, 11", request.Header("X-DESK-OFFSET"));
        Assert.Equal("5", request.Header("content-length"));
        Assert.Null(request.Header("Range"));
    }

    [Theory]
    [InlineData("GET /x")]
    [InlineData("GET /x HTTP/2")]
    [InlineData("get /x HTTP/1.1")]
    [InlineData("GET x HTTP/1.1")]
    [InlineData("GET /x HTTP/1.1\r\nNoColon")]
    [InlineData("GET /x HTTP/1.1\r\nBad Name: v")]
    [InlineData("GET  /x HTTP/1.1")]
    public void RejectsMalformedRequestHeads(string head) => Assert.Null(PeerProtocol.ParseRequestHead(head));

    [Fact]
    public void RejectsTooManyHeaders()
    {
        string head = "GET / HTTP/1.1\r\n" + string.Join("\r\n", Enumerable.Range(0, PeerProtocol.MaxHeaderCount + 1).Select(i => $"H{i}: v"));
        Assert.Null(PeerProtocol.ParseRequestHead(head));
    }

    [Fact]
    public void FileRouteNeedsACanonicalUuid()
    {
        Assert.True(PeerProtocol.TryParseFileRoute("/v1/p2p/files/0F8FAD5B-D9CB-469F-A165-70867728950E", out string id));
        Assert.Equal("0f8fad5b-d9cb-469f-a165-70867728950e", id);
        Assert.False(PeerProtocol.TryParseFileRoute("/v1/p2p/files/0f8fad5bd9cb469fa16570867728950e", out _));
        Assert.False(PeerProtocol.TryParseFileRoute("/v1/p2p/files/../ping", out _));
        Assert.False(PeerProtocol.TryParseFileRoute("/v1/p2p/files/", out _));
        Assert.False(PeerProtocol.TryParseFileRoute("/v1/p2p/ping", out _));
    }

    [Theory]
    [InlineData(null, "None", 0, 99)]
    [InlineData("bytes=10-", "Satisfiable", 10, 99)]
    [InlineData("bytes=10-19", "Satisfiable", 10, 19)]
    [InlineData("bytes=10-500", "Satisfiable", 10, 99)]
    [InlineData("bytes=100-", "Unsatisfiable", 0, 99)]
    [InlineData("bytes=-10", "None", 0, 99)]
    [InlineData("bytes=1-2,5-6", "None", 0, 99)]
    [InlineData("bytes=20-10", "None", 0, 99)]
    [InlineData("items=1-", "None", 0, 99)]
    public void ParsesRanges(string? header, string kind, long start, long end)
    {
        Assert.Equal(Enum.Parse<PeerProtocol.RangeKind>(kind), PeerProtocol.ParseRange(header, 100, out long s, out long e));
        Assert.Equal(start, s);
        Assert.Equal(end, e);
    }

    [Theory]
    [InlineData("%E6%8A%A5%E5%91%8A.pdf", "报告.pdf")]
    [InlineData("..%2F..%2Fevil.exe", "evil.exe")]
    [InlineData("C%3A%5Cdir%5Cfile.txt", "file.txt")]
    [InlineData("%2E%2E", null)]
    [InlineData("a%0Ab", null)]
    [InlineData("dir%2F", null)]
    [InlineData("  ", null)]
    public void DecodesFileNames(string header, string? expected) => Assert.Equal(expected, PeerProtocol.DecodeFileName(header));

    [Fact]
    public void PutChecksSizeBeforeOffset()
    {
        Assert.Equal(PeerProtocol.PutCheck.TooLarge, PeerProtocol.CheckPut(5, 0, 200, 100));
        Assert.Equal(PeerProtocol.PutCheck.OffsetMismatch, PeerProtocol.CheckPut(5, 0, 50, 100));
        Assert.Equal(PeerProtocol.PutCheck.Accept, PeerProtocol.CheckPut(7, 7, 50, 100));
        Assert.Equal(PeerProtocol.PutCheck.Accept, PeerProtocol.CheckPut(0, 0, 500, 0));
    }

    [Fact]
    public async Task DecodesChunkedBodies()
    {
        var wire = new MemoryStream(Encoding.ASCII.GetBytes("5;ext=1\r\nhello\r\n6\r\n world\r\n0\r\nTrailer: x\r\n\r\nNEXT"));
        var body = new HttpBodyStream(wire, null, chunked: true);
        var output = new MemoryStream();
        await body.CopyToAsync(output);
        Assert.Equal("hello world", Encoding.ASCII.GetString(output.ToArray()));
        Assert.False(body.Truncated);
        Assert.Equal('N', (char)wire.ReadByte());
    }

    [Fact]
    public async Task ContentLengthBodyReportsTruncation()
    {
        var body = new HttpBodyStream(new MemoryStream(Encoding.ASCII.GetBytes("abc")), 10, chunked: false);
        var output = new MemoryStream();
        await body.CopyToAsync(output);
        Assert.Equal(3, output.Length);
        Assert.True(body.Truncated);
    }

    [Fact]
    public async Task ReadsHeadAndLeavesTheBody()
    {
        var wire = new MemoryStream(Encoding.ASCII.GetBytes("GET / HTTP/1.1\r\nA: b\r\n\r\nBODY"));
        Assert.Equal("GET / HTTP/1.1\r\nA: b", await PeerProtocol.ReadHeadAsync(wire, CancellationToken.None));
        Assert.Equal('B', (char)wire.ReadByte());
        Assert.Null(await PeerProtocol.ReadHeadAsync(new MemoryStream(), CancellationToken.None));
        await Assert.ThrowsAsync<InvalidDataException>(() =>
            PeerProtocol.ReadHeadAsync(new MemoryStream(new byte[PeerProtocol.MaxHeaderBytes + 10]), CancellationToken.None));
    }
}
