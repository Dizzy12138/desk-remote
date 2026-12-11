import Foundation
#if canImport(Darwin)
import Darwin
#endif

// Peer-to-peer session files over the mesh (docs/session-controls-api.md, 点对点文件传输（优先）与服务端中转（兜底）).
// This file holds the models and the pure logic shared by the host listener (desk-agent) and the controllers;
// the URLSession client and the fallback orchestration live in PeerFileClient.swift.

// MARK: - Models

/// `p2p` of the controller's session (`POST /v1/devices/:id/session`, `GET /v1/sessions/:id`).
public struct DeskPeerEndpoint: Codable, Equatable, Sendable {
    public let address: String
    public let port: Int
    public let token: String

    public init(address: String, port: Int, token: String) {
        self.address = address
        self.port = port
        self.token = token
    }
}

/// `activeSession.transfer` of the host snapshot: the token peers must present, and the organization size limit.
public struct DeskHostTransfer: Codable, Equatable, Sendable {
    public let token: String
    public let maxFileTransferMb: Int

    public init(token: String, maxFileTransferMb: Int) {
        self.token = token
        self.maxFileTransferMb = maxFileTransferMb
    }

    public var maxBytes: Int { max(0, maxFileTransferMb) * 1024 * 1024 }
}

public enum DeskPeerFileStage: String, Sendable {
    case offered, delivered
}

/// `update` events of the controller event stream (`/v1/controller/events?lease=`).
public struct DeskControllerUpdate: Decodable, Sendable {
    public let type: String?
    public let fileId: String?
    public let name: String?
    public let size: Int?
    public let sha256: String?
    public let direction: String?
    public let via: String?
    public let sequence: Int?
}

/// A file the host offered for download from its mesh file port (`file-offered`).
public struct DeskPeerOffer: Equatable, Sendable {
    public let fileId: String
    public let name: String
    public let size: Int
    public let sha256: String

    public init(fileId: String, name: String, size: Int, sha256: String) {
        self.fileId = fileId
        self.name = name
        self.size = size
        self.sha256 = sha256
    }

    public init?(_ update: DeskControllerUpdate) {
        guard update.type == "file-offered", update.direction == nil || update.direction == "host-to-controller",
              let fileId = update.fileId.flatMap(DeskPeerTransferPlan.normalizedFileID),
              let name = update.name, let size = update.size, size > 0,
              let sha256 = update.sha256?.lowercased(), DeskPeerTransferPlan.isSHA256Hex(sha256) else { return nil }
        self.init(fileId: fileId, name: name, size: size, sha256: sha256)
    }
}

public enum DeskPeerError: LocalizedError, Equatable, Sendable {
    case invalidEndpoint
    case unreachable
    case unreadableFile
    case status(Int)
    case offsetMismatch(Int)
    case incomplete
    case integrity

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint: "点对点地址无效。"
        case .unreachable: "无法直连对方设备。"
        case .unreadableFile: "无法读取要发送的文件。"
        case .status(let status): "直连传输失败（\(status)）。"
        case .offsetMismatch: "直连续传位置不一致。"
        case .incomplete: "直连传输中断。"
        case .integrity: "直连传输的文件 SHA-256 校验失败。"
        }
    }
}

// MARK: - Pure planning helpers

public enum DeskPeerTransferPlan {
    /// The only port the server accepts in `p2pFilePort`.
    public static let port = 47900
    /// Controllers probe `GET /v1/p2p/ping` for at most this long before going straight to the relay.
    public static let pingTimeout: Duration = .seconds(2)
    /// Waits before the 1st and 2nd retry of an interrupted direct transfer; after that the relay takes over.
    public static let retryDelays: [Duration] = [.seconds(1), .seconds(3)]
    /// Largest request head the host accepts.
    public static let maxHeadBytes = 16 * 1024

    /// The delay before retrying after `failures` failed attempts (1-based), or nil when the relay should take over.
    public static func retryDelay(afterFailure failures: Int) -> Duration? {
        guard failures >= 1, failures <= retryDelays.count else { return nil }
        return retryDelays[failures - 1]
    }

    /// Whether a failed direct attempt is worth resuming (network drop, offset resync, 5xx) rather than giving up
    /// on the direct path at once (401/403/404/413/422, integrity failure).
    public static func isRetryable(_ error: any Error) -> Bool {
        if let peer = error as? DeskPeerError {
            switch peer {
            case .offsetMismatch, .incomplete: return true
            case .status(let status): return DeskTransferPlan.isRetryable(status: status)
            case .invalidEndpoint, .unreachable, .unreadableFile, .integrity: return false
            }
        }
        if let urlError = error as? URLError { return urlError.code != .cancelled }
        return false
    }

    /// 100.64.0.0/10 (CGNAT range used by the mesh) or fd7a:115c:a1e0::/48.
    public static func isMeshAddress(_ address: String) -> Bool {
        let parts = address.split(separator: ".", omittingEmptySubsequences: false)
        if parts.count == 4 {
            let octets = parts.compactMap { UInt8($0) }
            guard octets.count == 4, octets.map(String.init).joined(separator: ".") == address else { return false }
            return octets[0] == 100 && (octets[1] & 0xC0) == 64
        }
        guard address.contains(":"), !address.contains("%") else { return false }
        var raw = in6_addr()
        guard address.withCString({ inet_pton(AF_INET6, $0, &raw) }) == 1 else { return false }
        let bytes = withUnsafeBytes(of: raw) { Array($0) }
        return bytes.count == 16 && bytes[0] == 0xFD && bytes[1] == 0x7A && bytes[2] == 0x11 && bytes[3] == 0x5C
            && bytes[4] == 0xA1 && bytes[5] == 0xE0
    }

    /// `http://100.64.0.5:47900` or `http://[fd7a:115c:a1e0::5]:47900`.
    public static func baseURL(address: String, port: Int) -> URL? {
        guard isMeshAddress(address), (1...65_535).contains(port) else { return nil }
        let host = address.contains(":") ? "[\(address)]" : address
        return URL(string: "http://\(host):\(port)")
    }

    /// An endpoint the controller may send its token to: a mesh address, the agreed port and a non-empty token.
    public static func isUsable(_ endpoint: DeskPeerEndpoint?) -> Bool {
        guard let endpoint else { return false }
        return endpoint.port == port && !endpoint.token.isEmpty && endpoint.token.utf8.count <= 512
            && baseURL(address: endpoint.address, port: endpoint.port) != nil
    }

    public enum Route: Equatable, Sendable {
        case peer
        case relay
    }

    /// Fallback decision before a transfer: direct only with a usable endpoint that answered the ping.
    public static func route(endpoint: DeskPeerEndpoint?, pingSucceeded: Bool) -> Route {
        isUsable(endpoint) && pingSucceeded ? .peer : .relay
    }

    /// Host side: offer a file for direct download only while the session has a transfer token and the listener
    /// is bound; otherwise upload it through the relay straight away.
    public static func hostShouldOffer(transfer: DeskHostTransfer?, listening: Bool) -> Bool {
        guard let transfer else { return false }
        return listening && !transfer.token.isEmpty
    }

    // MARK: Headers

    /// The token of `Authorization: Bearer <token>` (scheme case-insensitive).
    public static func bearerToken(fromAuthorization header: String?) -> String? {
        guard let header else { return nil }
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        guard trimmed.count > 7, trimmed.prefix(7).lowercased() == "bearer " else { return nil }
        let token = trimmed.dropFirst(7).trimmingCharacters(in: .whitespaces)
        return token.isEmpty ? nil : token
    }

    /// Compares every byte regardless of where the first difference is, so response timing does not reveal how
    /// much of a guessed token was right. Empty tokens never match.
    public static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let left = Array(lhs.utf8)
        let right = Array(rhs.utf8)
        var difference = left.count ^ right.count
        for index in 0..<max(left.count, right.count) {
            let a = index < left.count ? left[index] : 0
            let b = index < right.count ? right[index] : 0
            difference |= Int(a ^ b)
        }
        return difference == 0 && !left.isEmpty
    }

    /// A non-negative decimal header value (`X-Desk-Offset`, `X-Desk-File-Size`, `Content-Length`).
    public static func parseNonNegative(_ header: String?) -> Int? {
        guard let raw = header?.trimmingCharacters(in: .whitespaces), !raw.isEmpty, raw.utf8.count <= 18,
              raw.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int(raw)
    }

    public static func isSHA256Hex(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// Lowercased UUID, or nil when `value` is not one.
    public static func normalizedFileID(_ value: String) -> String? {
        UUID(uuidString: value).map { $0.uuidString.lowercased() }
    }

    private static let unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    /// UTF-8 percent encoding for `X-Desk-File-Name` and `filename*=` (only RFC 3986 unreserved bytes stay).
    public static func percentEncode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? "file.bin"
    }

    /// Decodes `X-Desk-File-Name` and keeps only the last path component, so a peer can never pick the directory.
    public static func decodedFileName(_ header: String?) -> String? {
        guard let header, !header.isEmpty, let decoded = header.removingPercentEncoding else { return nil }
        let last = decoded.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? ""
        let cleaned = String(last.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
            .trimmingCharacters(in: .whitespaces)
        guard !cleaned.isEmpty, cleaned != ".", cleaned != ".." else { return nil }
        return String(cleaned.prefix(255))
    }

    public static func contentDisposition(fileName: String) -> String {
        "attachment; filename*=UTF-8''\(percentEncode(fileName))"
    }

    // MARK: Host upload rules

    public enum UploadDecision: Equatable, Sendable {
        case accept
        case offsetMismatch(current: Int)
        case tooLarge
        case invalid
    }

    /// `PUT /v1/p2p/files/:id`: 413 above the organization limit, 409 when the offset is not what the host holds,
    /// 400 when the body would run past the declared size.
    public static func uploadDecision(size: Int, offset: Int, bodyLength: Int?, received: Int,
                                      maxBytes: Int) -> UploadDecision {
        guard size > 0, offset >= 0 else { return .invalid }
        if size > maxBytes { return .tooLarge }
        if offset != received { return .offsetMismatch(current: received) }
        if let bodyLength, bodyLength < 0 || offset + bodyLength > size { return .invalid }
        return .accept
    }

    public enum ByteRangeRequest: Equatable, Sendable {
        case full
        case partial(start: Int, end: Int)
        case unsatisfiable
    }

    /// Single `Range: bytes=…` request against a file of `size` bytes. Malformed or multi-range headers are
    /// ignored (whole file), as RFC 9110 allows.
    public static func parseRange(_ header: String?, size: Int) -> ByteRangeRequest {
        guard let raw = header?.trimmingCharacters(in: .whitespaces), raw.lowercased().hasPrefix("bytes="),
              size > 0 else { return .full }
        let spec = raw.dropFirst(6).trimmingCharacters(in: .whitespaces)
        guard !spec.contains(",") else { return .full }
        let bounds = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard bounds.count == 2 else { return .full }
        let first = String(bounds[0]).trimmingCharacters(in: .whitespaces)
        let second = String(bounds[1]).trimmingCharacters(in: .whitespaces)
        if first.isEmpty {
            guard let suffix = parseNonNegative(second) else { return .full }
            guard suffix > 0 else { return .unsatisfiable }
            return .partial(start: max(0, size - suffix), end: size - 1)
        }
        guard let start = parseNonNegative(first) else { return .full }
        var end = size - 1
        if !second.isEmpty {
            guard let requested = parseNonNegative(second), requested >= start else { return .full }
            end = min(requested, size - 1)
        }
        guard start < size else { return .unsatisfiable }
        return .partial(start: start, end: end)
    }

    // MARK: Routing

    public enum RequestRoute: Equatable, Sendable {
        case ping
        case uploadStatus(fileId: String)
        case upload(fileId: String)
        case download(fileId: String)
        case methodNotAllowed
        case notFound
    }

    public static func route(method: String, target: String) -> RequestRoute {
        let path = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        if path == "/v1/p2p/ping" { return method == "GET" ? .ping : .methodNotAllowed }
        let prefix = "/v1/p2p/files/"
        guard path.hasPrefix(prefix), let fileId = normalizedFileID(String(path.dropFirst(prefix.count))) else {
            return .notFound
        }
        switch method {
        case "HEAD": return .uploadStatus(fileId: fileId)
        case "PUT": return .upload(fileId: fileId)
        case "GET": return .download(fileId: fileId)
        default: return .methodNotAllowed
        }
    }
}

// MARK: - Minimal HTTP/1.1 framing (host listener)

public struct DeskHTTPRequestHead: Equatable, Sendable {
    public let method: String
    public let target: String
    public let version: String
    /// Lowercased names; repeated headers are joined with ", ".
    public let headers: [String: String]

    public func header(_ name: String) -> String? { headers[name.lowercased()] }

    public var contentLength: Int? { DeskPeerTransferPlan.parseNonNegative(header("content-length")) }

    public var isChunked: Bool {
        header("transfer-encoding")?.lowercased().split(separator: ",")
            .contains { $0.trimmingCharacters(in: .whitespaces) == "chunked" } == true
    }

    /// Index range of the `\r\n\r\n` that ends the head, if `buffer` holds it.
    public static func headTerminator(in buffer: Data) -> Range<Data.Index>? {
        buffer.range(of: Data([13, 10, 13, 10]))
    }

    /// Parses the bytes before `\r\n\r\n`. Rejects folded lines, missing colons, non-HTTP/1.x versions and
    /// requests that declare both Content-Length and chunked encoding.
    public static func parse(_ head: Data) -> DeskHTTPRequestHead? {
        guard head.count <= DeskPeerTransferPlan.maxHeadBytes,
              let text = String(data: head, encoding: .utf8) ?? String(data: head, encoding: .isoLatin1) else {
            return nil
        }
        var lines = text.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { return nil }
        let requestLine = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: false)
        guard requestLine.count == 3 else { return nil }
        let method = String(requestLine[0])
        let target = String(requestLine[1])
        let version = String(requestLine[2])
        guard !method.isEmpty, method.utf8.allSatisfy({ (65...90).contains($0) }), target.hasPrefix("/"),
              version == "HTTP/1.1" || version == "HTTP/1.0" else { return nil }
        var headers: [String: String] = [:]
        for line in lines where !line.isEmpty {
            guard let first = line.first, first != " ", first != "\t",
                  let colon = line.firstIndex(of: ":") else { return nil }
            let name = line[..<colon].lowercased()
            guard !name.isEmpty, !name.contains(" ") else { return nil }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = headers[name].map { "\($0), \(value)" } ?? value
        }
        let parsed = DeskHTTPRequestHead(method: method, target: target, version: version, headers: headers)
        if parsed.isChunked && parsed.header("content-length") != nil { return nil }
        if parsed.header("content-length") != nil && parsed.contentLength == nil { return nil }
        return parsed
    }

    public init(method: String, target: String, version: String, headers: [String: String]) {
        self.method = method
        self.target = target
        self.version = version
        self.headers = headers
    }
}

public enum DeskHTTPResponse {
    public static func reason(_ status: Int) -> String {
        switch status {
        case 200: "OK"
        case 206: "Partial Content"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 409: "Conflict"
        case 411: "Length Required"
        case 413: "Content Too Large"
        case 416: "Range Not Satisfiable"
        case 422: "Unprocessable Content"
        case 431: "Request Header Fields Too Large"
        case 500: "Internal Server Error"
        case 503: "Service Unavailable"
        default: "Status"
        }
    }

    /// Response head; `Connection: close` is always added (one request per connection).
    public static func head(status: Int, headers: [(String, String)]) -> Data {
        var text = "HTTP/1.1 \(status) \(reason(status))\r\n"
        for (name, value) in headers {
            let safe = value.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
            text += "\(name): \(safe)\r\n"
        }
        text += "Connection: close\r\n\r\n"
        return Data(text.utf8)
    }

    /// A complete JSON response.
    public static func json(status: Int, _ object: [String: any Sendable], extraHeaders: [(String, String)] = []) -> Data {
        let body = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        return head(status: status, headers: [
            ("Content-Type", "application/json; charset=utf-8"),
            ("Content-Length", String(body.count)),
            ("Cache-Control", "no-store"),
        ] + extraHeaders) + body
    }
}

/// Incremental decoder for `Transfer-Encoding: chunked` request bodies.
public struct DeskChunkedDecoder: Sendable {
    public enum DecodeError: Error, Equatable { case malformed }

    private enum State: Sendable {
        case size
        case data(remaining: Int)
        case dataEnd
        case trailer
        case done
    }

    private var state = State.size
    private var line: [UInt8] = []
    private static let maxLine = 1024

    public init() {}

    public var isComplete: Bool {
        if case .done = state { return true }
        return false
    }

    /// Feeds raw body bytes; returns the decoded payload bytes they contained. Bytes after the final chunk are
    /// ignored.
    public mutating func feed(_ input: Data) throws -> Data {
        var output = Data()
        var index = input.startIndex
        while index < input.endIndex {
            switch state {
            case .done:
                return output
            case .data(let remaining):
                let take = min(remaining, input.distance(from: index, to: input.endIndex))
                let end = input.index(index, offsetBy: take)
                output.append(input[index..<end])
                index = end
                state = remaining - take == 0 ? .dataEnd : .data(remaining: remaining - take)
            case .size, .dataEnd, .trailer:
                let byte = input[index]
                index = input.index(after: index)
                if byte != 10 {
                    line.append(byte)
                    guard line.count <= Self.maxLine else { throw DecodeError.malformed }
                    continue
                }
                if line.last == 13 { line.removeLast() }
                let current = line
                line.removeAll(keepingCapacity: true)
                try advance(with: current)
            }
        }
        return output
    }

    private mutating func advance(with current: [UInt8]) throws {
        switch state {
        case .size:
            let sizeText = String(decoding: current.prefix { $0 != 59 }, as: UTF8.self)
                .trimmingCharacters(in: .whitespaces)
            guard !sizeText.isEmpty, sizeText.utf8.count <= 15, let size = Int(sizeText, radix: 16), size >= 0 else {
                throw DecodeError.malformed
            }
            state = size == 0 ? .trailer : .data(remaining: size)
        case .dataEnd:
            guard current.isEmpty else { throw DecodeError.malformed }
            state = .size
        case .trailer:
            if current.isEmpty { state = .done }
        case .data, .done:
            break
        }
    }
}

// MARK: - Controller bookkeeping (one notification per file)

/// Tracks offers and relayed files on the controller so a file whose direct download failed and that then arrives
/// through the relay (`file-transferred` with a new id) is handled, and announced, only once.
public struct DeskOfferLedger: Sendable {
    public enum TransferredKind: Equatable, Sendable {
        /// A relayed file nobody offered directly.
        case new
        /// The relay copy of an offer whose direct download failed (the offer's file id).
        case relayedOffer(fileId: String)
        /// Already handled.
        case duplicate
    }

    private struct Fingerprint: Hashable, Sendable {
        let size: Int
        let sha256: String
    }

    private var offers: Set<String> = []
    private var transferred: Set<String> = []
    private var awaitingRelay: [Fingerprint: String] = [:]

    public init() {}

    /// True the first time an offer id is seen.
    public mutating func acceptOffer(fileId: String) -> Bool {
        offers.insert(fileId.lowercased()).inserted
    }

    /// The controller asked the host to send `offer` through the relay instead.
    public mutating func noteRelayRequested(_ offer: DeskPeerOffer) {
        awaitingRelay[Fingerprint(size: offer.size, sha256: offer.sha256.lowercased())] = offer.fileId
    }

    /// Classifies a `file-transferred` (host-to-controller) event. The server re-sanitizes relayed names, so the
    /// match uses size and SHA-256 only.
    public mutating func classifyTransferred(fileId: String, size: Int, sha256: String) -> TransferredKind {
        guard transferred.insert(fileId.lowercased()).inserted else { return .duplicate }
        let key = Fingerprint(size: size, sha256: sha256.lowercased())
        if let offered = awaitingRelay.removeValue(forKey: key) { return .relayedOffer(fileId: offered) }
        return .new
    }
}
