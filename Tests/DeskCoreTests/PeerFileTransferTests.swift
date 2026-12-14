import DeskCore
import Foundation
import Testing

@Test func decodesPeerEndpointAndHostTransfer() throws {
    let lease = """
    { "lease": "6f1c2a8e-58b4-4a52-9a52-0b0f0f6f1c2a", "state": "active", "address": "100.64.0.9",
      "p2p": { "address": "100.64.0.9", "port": 47900, "token": "abc_DEF-123" } }
    """
    let decoded = try JSONDecoder().decode(DeskLease.self, from: Data(lease.utf8))
    #expect(decoded.p2p == DeskPeerEndpoint(address: "100.64.0.9", port: 47900, token: "abc_DEF-123"))

    let relayOnly = """
    { "lease": "6f1c2a8e-58b4-4a52-9a52-0b0f0f6f1c2a", "state": "active", "p2p": null }
    """
    #expect(try JSONDecoder().decode(DeskLease.self, from: Data(relayOnly.utf8)).p2p == nil)

    let snapshot = """
    { "code": "123456789", "activeSession": {
        "lease": "6f1c2a8e-58b4-4a52-9a52-0b0f0f6f1c2a", "controllerName": "iPhone", "controllerOrgName": "",
        "external": false, "method": "assigned", "transfer": { "token": "tok", "maxFileTransferMb": 2 } } }
    """
    let device = try JSONDecoder().decode(DeskLocalDevice.self, from: Data(snapshot.utf8))
    #expect(device.activeSession?.transfer == DeskHostTransfer(token: "tok", maxFileTransferMb: 2))
    #expect(device.activeSession?.transfer?.maxBytes == 2 * 1024 * 1024)

    let legacy = """
    { "lease": "6f1c2a8e-58b4-4a52-9a52-0b0f0f6f1c2a", "controllerName": "Mac", "controllerOrgName": "",
      "external": false, "method": "password" }
    """
    #expect(try JSONDecoder().decode(DeskHostSession.self, from: Data(legacy.utf8)).transfer == nil)
}

@Test func recognizesMeshAddressesOnly() {
    #expect(DeskPeerTransferPlan.isMeshAddress("100.64.0.1"))
    #expect(DeskPeerTransferPlan.isMeshAddress("100.127.255.254"))
    #expect(!DeskPeerTransferPlan.isMeshAddress("100.128.0.1"))
    #expect(!DeskPeerTransferPlan.isMeshAddress("100.63.0.1"))
    #expect(!DeskPeerTransferPlan.isMeshAddress("192.168.1.2"))
    #expect(!DeskPeerTransferPlan.isMeshAddress("0.0.0.0"))
    #expect(!DeskPeerTransferPlan.isMeshAddress("100.064.0.1"))
    #expect(DeskPeerTransferPlan.isMeshAddress("fd7a:115c:a1e0::5"))
    #expect(DeskPeerTransferPlan.isMeshAddress("FD7A:115C:A1E0:ab12:4843:cd96:6258:b240"))
    #expect(!DeskPeerTransferPlan.isMeshAddress("fd7a:115c:a1e1::5"))
    #expect(!DeskPeerTransferPlan.isMeshAddress("::1"))
    #expect(!DeskPeerTransferPlan.isMeshAddress("example.com"))

    #expect(DeskPeerTransferPlan.baseURL(address: "100.64.0.5", port: 47900)?.absoluteString == "http://100.64.0.5:47900")
    #expect(DeskPeerTransferPlan.baseURL(address: "fd7a:115c:a1e0::5", port: 47900)?.absoluteString
        == "http://[fd7a:115c:a1e0::5]:47900")
    #expect(DeskPeerTransferPlan.baseURL(address: "10.0.0.1", port: 47900) == nil)

    #expect(DeskPeerTransferPlan.isUsable(DeskPeerEndpoint(address: "100.64.0.5", port: 47900, token: "t")))
    #expect(!DeskPeerTransferPlan.isUsable(DeskPeerEndpoint(address: "100.64.0.5", port: 8080, token: "t")))
    #expect(!DeskPeerTransferPlan.isUsable(DeskPeerEndpoint(address: "100.64.0.5", port: 47900, token: "")))
    #expect(!DeskPeerTransferPlan.isUsable(DeskPeerEndpoint(address: "203.0.113.4", port: 47900, token: "t")))
    #expect(!DeskPeerTransferPlan.isUsable(nil))
    let refused = DeskPeerClient(endpoint: DeskPeerEndpoint(address: "203.0.113.4", port: 47900, token: "t")) == nil
    #expect(refused)
}

@Test func checksBearerTokensInConstantTime() {
    #expect(DeskPeerTransferPlan.bearerToken(fromAuthorization: "Bearer abc") == "abc")
    #expect(DeskPeerTransferPlan.bearerToken(fromAuthorization: "bearer   abc ") == "abc")
    #expect(DeskPeerTransferPlan.bearerToken(fromAuthorization: "Basic abc") == nil)
    #expect(DeskPeerTransferPlan.bearerToken(fromAuthorization: "Bearer ") == nil)
    #expect(DeskPeerTransferPlan.bearerToken(fromAuthorization: nil) == nil)

    #expect(DeskPeerTransferPlan.constantTimeEquals("secret-token", "secret-token"))
    #expect(!DeskPeerTransferPlan.constantTimeEquals("secret-token", "secret-tokem"))
    #expect(!DeskPeerTransferPlan.constantTimeEquals("secret-token", "secret-token2"))
    #expect(!DeskPeerTransferPlan.constantTimeEquals("secret", ""))
    #expect(!DeskPeerTransferPlan.constantTimeEquals("", ""))
}

@Test func parsesHeaderNumbersNamesAndDigests() {
    #expect(DeskPeerTransferPlan.parseNonNegative("0") == 0)
    #expect(DeskPeerTransferPlan.parseNonNegative(" 8388608 ") == 8_388_608)
    #expect(DeskPeerTransferPlan.parseNonNegative("-1") == nil)
    #expect(DeskPeerTransferPlan.parseNonNegative("12a") == nil)
    #expect(DeskPeerTransferPlan.parseNonNegative("") == nil)
    #expect(DeskPeerTransferPlan.parseNonNegative(nil) == nil)

    let encoded = DeskPeerTransferPlan.percentEncode("季度 报告/v2.pdf")
    #expect(!encoded.contains(" ") && !encoded.contains("/"))
    #expect(DeskPeerTransferPlan.decodedFileName(encoded) == "v2.pdf")
    #expect(DeskPeerTransferPlan.decodedFileName(DeskPeerTransferPlan.percentEncode("季度 报告.pdf")) == "季度 报告.pdf")
    #expect(DeskPeerTransferPlan.decodedFileName("..%2F..%2Fetc%2Fpasswd") == "passwd")
    #expect(DeskPeerTransferPlan.decodedFileName("..") == nil)
    #expect(DeskPeerTransferPlan.decodedFileName("%2F") == nil)
    #expect(DeskPeerTransferPlan.contentDisposition(fileName: "a b.txt") == "attachment; filename*=UTF-8''a%20b.txt")

    #expect(DeskPeerTransferPlan.isSHA256Hex(String(repeating: "a1", count: 32)))
    #expect(!DeskPeerTransferPlan.isSHA256Hex(String(repeating: "A1", count: 32)))
    #expect(!DeskPeerTransferPlan.isSHA256Hex("abc"))
    #expect(DeskPeerTransferPlan.normalizedFileID("6F1C2A8E-58B4-4A52-9A52-0B0F0F6F1C2A") == "6f1c2a8e-58b4-4a52-9a52-0b0f0f6f1c2a")
    #expect(DeskPeerTransferPlan.normalizedFileID("../x") == nil)
}

@Test func decidesHostUploadOffsets() {
    let mib = 1024 * 1024
    #expect(DeskPeerTransferPlan.uploadDecision(size: 10, offset: 0, bodyLength: 10, received: 0, maxBytes: mib) == .accept)
    #expect(DeskPeerTransferPlan.uploadDecision(size: 10, offset: 4, bodyLength: 6, received: 4, maxBytes: mib) == .accept)
    #expect(DeskPeerTransferPlan.uploadDecision(size: 10, offset: 0, bodyLength: 10, received: 4, maxBytes: mib)
        == .offsetMismatch(current: 4))
    #expect(DeskPeerTransferPlan.uploadDecision(size: 2 * mib, offset: 0, bodyLength: nil, received: 0, maxBytes: mib)
        == .tooLarge)
    #expect(DeskPeerTransferPlan.uploadDecision(size: 10, offset: 4, bodyLength: 7, received: 4, maxBytes: mib) == .invalid)
    #expect(DeskPeerTransferPlan.uploadDecision(size: 0, offset: 0, bodyLength: 0, received: 0, maxBytes: mib) == .invalid)
    #expect(DeskPeerTransferPlan.uploadDecision(size: 10, offset: 10, bodyLength: 0, received: 10, maxBytes: mib) == .accept)
    // Chunked bodies have no declared length.
    #expect(DeskPeerTransferPlan.uploadDecision(size: 10, offset: 0, bodyLength: nil, received: 0, maxBytes: mib) == .accept)
}

@Test func parsesDownloadRanges() {
    #expect(DeskPeerTransferPlan.parseRange(nil, size: 100) == .full)
    #expect(DeskPeerTransferPlan.parseRange("bytes=40-", size: 100) == .partial(start: 40, end: 99))
    #expect(DeskPeerTransferPlan.parseRange("bytes=0-9", size: 100) == .partial(start: 0, end: 9))
    #expect(DeskPeerTransferPlan.parseRange("bytes=90-500", size: 100) == .partial(start: 90, end: 99))
    #expect(DeskPeerTransferPlan.parseRange("bytes=-10", size: 100) == .partial(start: 90, end: 99))
    #expect(DeskPeerTransferPlan.parseRange("bytes=100-", size: 100) == .unsatisfiable)
    #expect(DeskPeerTransferPlan.parseRange("bytes=0-1,5-6", size: 100) == .full)
    #expect(DeskPeerTransferPlan.parseRange("items=0-1", size: 100) == .full)
    #expect(DeskPeerTransferPlan.parseRange("bytes=9-3", size: 100) == .full)
}

@Test func routesPeerRequests() {
    let id = "6f1c2a8e-58b4-4a52-9a52-0b0f0f6f1c2a"
    #expect(DeskPeerTransferPlan.route(method: "GET", target: "/v1/p2p/ping") == .ping)
    #expect(DeskPeerTransferPlan.route(method: "POST", target: "/v1/p2p/ping") == .methodNotAllowed)
    #expect(DeskPeerTransferPlan.route(method: "HEAD", target: "/v1/p2p/files/\(id.uppercased())") == .uploadStatus(fileId: id))
    #expect(DeskPeerTransferPlan.route(method: "PUT", target: "/v1/p2p/files/\(id)") == .upload(fileId: id))
    #expect(DeskPeerTransferPlan.route(method: "GET", target: "/v1/p2p/files/\(id)?x=1") == .download(fileId: id))
    #expect(DeskPeerTransferPlan.route(method: "DELETE", target: "/v1/p2p/files/\(id)") == .methodNotAllowed)
    #expect(DeskPeerTransferPlan.route(method: "GET", target: "/v1/p2p/files/..%2Fsecret") == .notFound)
    #expect(DeskPeerTransferPlan.route(method: "GET", target: "/") == .notFound)
}

@Test func parsesRequestHeads() throws {
    let raw = "PUT /v1/p2p/files/abc HTTP/1.1\r\nHost: 100.64.0.5:47900\r\nContent-Length: 12\r\n"
        + "X-Desk-Offset: 4\r\nAuthorization: Bearer t\r\n\r\nbody"
    let data = Data(raw.utf8)
    let end = try #require(DeskHTTPRequestHead.headTerminator(in: data))
    let head = try #require(DeskHTTPRequestHead.parse(Data(data[data.startIndex..<end.lowerBound])))
    #expect(head.method == "PUT")
    #expect(head.target == "/v1/p2p/files/abc")
    #expect(head.contentLength == 12)
    #expect(!head.isChunked)
    #expect(head.header("x-desk-offset") == "4")
    #expect(head.header("AUTHORIZATION") == "Bearer t")
    #expect(String(decoding: data[end.upperBound...], as: UTF8.self) == "body")

    let chunked = DeskHTTPRequestHead.parse(Data("PUT / HTTP/1.1\r\nTransfer-Encoding: chunked".utf8))
    #expect(chunked?.isChunked == true)
    #expect(chunked?.contentLength == nil)
    #expect(DeskHTTPRequestHead.parse(Data("PUT / HTTP/1.1\r\nTransfer-Encoding: chunked\r\nContent-Length: 3".utf8)) == nil)
    #expect(DeskHTTPRequestHead.parse(Data("GET / HTTP/2\r\n".utf8)) == nil)
    #expect(DeskHTTPRequestHead.parse(Data("GET /\r\n".utf8)) == nil)
    #expect(DeskHTTPRequestHead.parse(Data("GET / HTTP/1.1\r\nBroken header".utf8)) == nil)
    #expect(DeskHTTPRequestHead.parse(Data("GET / HTTP/1.1\r\nA: 1\r\n folded".utf8)) == nil)
    #expect(DeskHTTPRequestHead.parse(Data("GET / HTTP/1.1\r\nContent-Length: -4".utf8)) == nil)

    let response = String(decoding: DeskHTTPResponse.head(status: 409, headers: [("X-Evil", "a\r\nInjected: 1")]),
                          as: UTF8.self)
    #expect(response.hasPrefix("HTTP/1.1 409 Conflict\r\n"))
    #expect(response.contains("X-Evil: aInjected: 1\r\n"))
    #expect(response.hasSuffix("Connection: close\r\n\r\n"))
}

@Test func decodesChunkedBodiesAcrossArbitrarySplits() throws {
    let encoded = Data("4\r\nWiki\r\n6;ext=1\r\npedia \r\nE\r\nin \r\n\r\nchunks.\r\n0\r\nTrailer: x\r\n\r\nGARBAGE".utf8)
    var whole = DeskChunkedDecoder()
    #expect(String(decoding: try whole.feed(encoded), as: UTF8.self) == "Wikipedia in \r\n\r\nchunks.")
    #expect(whole.isComplete)

    var bytewise = DeskChunkedDecoder()
    var output = Data()
    for byte in encoded { output.append(try bytewise.feed(Data([byte]))) }
    #expect(String(decoding: output, as: UTF8.self) == "Wikipedia in \r\n\r\nchunks.")
    #expect(bytewise.isComplete)

    var broken = DeskChunkedDecoder()
    #expect(throws: DeskChunkedDecoder.DecodeError.self) { try broken.feed(Data("zz\r\n".utf8)) }
    var missingCRLF = DeskChunkedDecoder()
    #expect(throws: DeskChunkedDecoder.DecodeError.self) { try missingCRLF.feed(Data("2\r\nabX\r\n".utf8)) }
}

@Test func plansRetriesAndFallback() {
    #expect(DeskPeerTransferPlan.retryDelay(afterFailure: 1) == .seconds(1))
    #expect(DeskPeerTransferPlan.retryDelay(afterFailure: 2) == .seconds(3))
    #expect(DeskPeerTransferPlan.retryDelay(afterFailure: 3) == nil)
    #expect(DeskPeerTransferPlan.retryDelay(afterFailure: 0) == nil)

    #expect(DeskPeerTransferPlan.isRetryable(URLError(.networkConnectionLost)))
    #expect(!DeskPeerTransferPlan.isRetryable(URLError(.cancelled)))
    #expect(DeskPeerTransferPlan.isRetryable(DeskPeerError.offsetMismatch(5)))
    #expect(DeskPeerTransferPlan.isRetryable(DeskPeerError.incomplete))
    #expect(DeskPeerTransferPlan.isRetryable(DeskPeerError.status(503)))
    for status in [401, 403, 404, 413, 422] {
        #expect(!DeskPeerTransferPlan.isRetryable(DeskPeerError.status(status)))
    }
    #expect(!DeskPeerTransferPlan.isRetryable(DeskPeerError.integrity))

    let endpoint = DeskPeerEndpoint(address: "100.64.0.5", port: 47900, token: "t")
    #expect(DeskPeerTransferPlan.route(endpoint: endpoint, pingSucceeded: true) == .peer)
    #expect(DeskPeerTransferPlan.route(endpoint: endpoint, pingSucceeded: false) == .unavailable)
    #expect(DeskPeerTransferPlan.route(endpoint: nil, pingSucceeded: true) == .unavailable)

    #expect(DeskPeerTransferPlan.hostShouldOffer(transfer: DeskHostTransfer(token: "t", maxFileTransferMb: 5), listening: true))
    #expect(!DeskPeerTransferPlan.hostShouldOffer(transfer: DeskHostTransfer(token: "t", maxFileTransferMb: 5), listening: false))
    #expect(!DeskPeerTransferPlan.hostShouldOffer(transfer: nil, listening: true))
}

@Test func announcesRelayedOffersOnce() throws {
    let sha = String(repeating: "ab", count: 32)
    let update = """
    { "type": "file-offered", "fileId": "6F1C2A8E-58B4-4A52-9A52-0B0F0F6F1C2A", "name": "a.zip", "size": 42,
      "sha256": "\(sha.uppercased())", "direction": "host-to-controller", "via": "p2p" }
    """
    let offer = try #require(DeskPeerOffer(try JSONDecoder().decode(DeskControllerUpdate.self, from: Data(update.utf8))))
    #expect(offer.fileId == "6f1c2a8e-58b4-4a52-9a52-0b0f0f6f1c2a")
    #expect(offer.sha256 == sha)

    var ledger = DeskOfferLedger()
    let accepted = ledger.acceptOffer(fileId: offer.fileId)
    let duplicate = ledger.acceptOffer(fileId: offer.fileId.uppercased())
    #expect(accepted)
    #expect(!duplicate)
    ledger.noteRelayRequested(offer)
    let relayedID = "11111111-2222-3333-4444-555555555555"
    #expect(ledger.classifyTransferred(fileId: relayedID, size: 42, sha256: sha.uppercased())
        == .relayedOffer(fileId: offer.fileId))
    #expect(ledger.classifyTransferred(fileId: relayedID, size: 42, sha256: sha) == .duplicate)
    #expect(ledger.classifyTransferred(fileId: "99999999-2222-3333-4444-555555555555", size: 42, sha256: sha) == .new)

    let delivered = """
    { "type": "file-delivered", "fileId": "6f1c2a8e-58b4-4a52-9a52-0b0f0f6f1c2a", "name": "a.zip", "size": 42,
      "sha256": "\(sha)" }
    """
    #expect(DeskPeerOffer(try JSONDecoder().decode(DeskControllerUpdate.self, from: Data(delivered.utf8))) == nil)
}
