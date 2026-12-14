import Foundation

// MARK: - Server bookkeeping and controller events

extension DeskAPI {
    /// `POST /v1/sessions/:id/p2p-files`: `offered` (host, before serving a file) or `delivered` (receiver, after
    /// the SHA-256 matched).
    public func recordPeerFile(lease: String, fileId: String, name: String, size: Int, sha256: String,
                               stage: DeskPeerFileStage) async throws {
        guard let file = DeskPeerTransferPlan.normalizedFileID(fileId) else { throw DeskError.response("文件标识无效。") }
        let _: OK = try await request(try sessionPath(lease, "/p2p-files"), method: "POST", body: [
            "fileId": file,
            "name": String(name.prefix(1024)),
            "size": size,
            "sha256": sha256.lowercased(),
            "stage": stage.rawValue,
        ])
    }

    /// Receives metadata only. File payloads are available exclusively over the mesh.
    public func streamControllerUpdates(
        lease: String,
        onConnected: (@Sendable () async -> Void)? = nil,
        onUpdate: @Sendable (DeskControllerUpdate) async -> Void
    ) async throws {
        guard let uuid = UUID(uuidString: lease) else { throw DeskError.response("会话标识无效。") }
        var components = URLComponents(url: baseURL.appending(path: "v1/controller/events"), resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "lease", value: uuid.uuidString.lowercased())]
        guard let url = components?.url else { throw DeskError.invalidServer }
        struct Ended: Decodable { let status: Int?; let message: String }
        let _: Never? = try await readServerSentEvents(url: url, onConnected: onConnected) { (event, payload) -> Never? in
            guard let data = payload.data(using: .utf8) else { return nil }
            if event == "update", let update = try? JSONDecoder().decode(DeskControllerUpdate.self, from: data) {
                await onUpdate(update)
            } else if event == "ended", let ended = try? JSONDecoder().decode(Ended.self, from: data) {
                throw DeskError.response(ended.message, status: ended.status ?? 409)
            }
            return nil
        }
    }
}

// MARK: - Direct client (controller → host mesh file port)

private final class PeerRedirectBlocker: NSObject, URLSessionTaskDelegate {
    // The bearer token must never follow a redirect to another host.
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// Per-task delegate of a streamed PUT: reports progress and re-creates the body stream when URLSession needs to
/// send it again.
private final class PeerUploadDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let fileURL: URL
    let offset: Int
    let total: Int
    let progress: (@Sendable (_ sent: Int, _ total: Int) -> Void)?

    init(fileURL: URL, offset: Int, total: Int, progress: (@Sendable (_ sent: Int, _ total: Int) -> Void)?) {
        self.fileURL = fileURL
        self.offset = offset
        self.total = total
        self.progress = progress
    }

    /// A file stream positioned at `offset` (the property is applied when URLSession opens the stream).
    func makeStream() -> InputStream? {
        guard let stream = InputStream(url: fileURL) else { return nil }
        if offset > 0, !stream.setProperty(NSNumber(value: Int64(offset)), forKey: .fileCurrentOffsetKey) {
            return nil
        }
        return stream
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    needNewBodyStream completionHandler: @escaping @Sendable (InputStream?) -> Void) {
        completionHandler(makeStream())
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        progress?(min(total, offset + Int(totalBytesSent)), total)
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// Talks to the host's mesh file port (`http://<mesh address>:47900`). Plain HTTP is fine: the mesh is
/// WireGuard-encrypted end to end, and the client refuses any non-mesh address before sending its token.
public struct DeskPeerClient: Sendable {
    public let endpoint: DeskPeerEndpoint
    let baseURL: URL

    public init?(endpoint: DeskPeerEndpoint?) {
        guard let endpoint, DeskPeerTransferPlan.isUsable(endpoint),
              let url = DeskPeerTransferPlan.baseURL(address: endpoint.address, port: endpoint.port) else { return nil }
        self.endpoint = endpoint
        baseURL = url
    }

    static let session: URLSession = {
        let settings = URLSessionConfiguration.ephemeral
        settings.timeoutIntervalForRequest = 30
        settings.timeoutIntervalForResource = 86_400
        settings.waitsForConnectivity = false
        settings.requestCachePolicy = .reloadIgnoringLocalCacheData
        settings.urlCache = nil
        settings.httpCookieStorage = nil
        // Mesh addresses must be reached directly, never through a configured HTTP proxy.
        settings.connectionProxyDictionary = [:]
        return URLSession(configuration: settings, delegate: PeerRedirectBlocker(), delegateQueue: nil)
    }()

    private func request(_ path: String, method: String) -> URLRequest {
        var request = URLRequest(url: baseURL.appending(path: path))
        request.httpMethod = method
        request.setValue("Bearer \(endpoint.token)", forHTTPHeaderField: "Authorization")
        request.setValue(DeskClientInfo.platform, forHTTPHeaderField: "X-Desk-Client-Platform")
        request.setValue(DeskClientInfo.version, forHTTPHeaderField: "X-Desk-Client-Version")
        return request
    }

    private func verifyDirectPath() async throws {
        try Task.checkCancellation()
        #if os(macOS)
        try await ManagedNetwork.probePath(to: endpoint.address).requireDirect()
        #endif
    }

    /// `GET /v1/p2p/ping` with a hard 2 s limit; any failure stops the transfer.
    public func ping() async -> Bool {
        do { try await verifyDirectPath() } catch { return false }
        var probe = request("v1/p2p/ping", method: "GET")
        probe.timeoutInterval = 2
        let ping = probe
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                guard let (data, response) = try? await Self.session.data(for: ping),
                      (response as? HTTPURLResponse)?.statusCode == 200 else { return false }
                struct Pong: Decodable { let ok: Bool }
                return (try? JSONDecoder().decode(Pong.self, from: data))?.ok == true
            }
            group.addTask {
                try? await Task.sleep(for: DeskPeerTransferPlan.pingTimeout)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    /// `HEAD /v1/p2p/files/:id`: bytes the host already holds for an upload (0 when it has none).
    public func uploadedOffset(fileId: String) async throws -> Int {
        try await verifyDirectPath()
        guard let id = DeskPeerTransferPlan.normalizedFileID(fileId) else { throw DeskPeerError.invalidEndpoint }
        var head = request("v1/p2p/files/\(id)", method: "HEAD")
        head.timeoutInterval = 10
        let (_, response) = try await Self.session.data(for: head)
        guard let http = response as? HTTPURLResponse else { throw DeskPeerError.incomplete }
        guard http.statusCode == 200 else { throw DeskPeerError.status(http.statusCode) }
        return DeskPeerTransferPlan.parseNonNegative(http.value(forHTTPHeaderField: "X-Desk-Offset")) ?? 0
    }

    private struct PutResult: Decodable {
        let complete: Bool
        let sha256: String?
        let offset: Int?
    }

    private struct Conflict: Decodable {
        let code: String?
        let offset: Int?
    }

    /// One streamed PUT of `fileURL[offset...]`.
    private func put(fileURL: URL, fileId: String, name: String, size: Int, sha256: String, offset: Int,
                     progress: (@Sendable (_ sent: Int, _ total: Int) -> Void)?) async throws -> PutResult {
        var upload = request("v1/p2p/files/\(fileId)", method: "PUT")
        // Idle limit: the host hashes nothing at the end (it hashes while receiving), but a slow disk can pause it.
        upload.timeoutInterval = 300
        upload.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        upload.setValue(DeskPeerTransferPlan.percentEncode(name), forHTTPHeaderField: "X-Desk-File-Name")
        upload.setValue(String(size), forHTTPHeaderField: "X-Desk-File-Size")
        upload.setValue(sha256.lowercased(), forHTTPHeaderField: "X-Desk-File-Sha256")
        upload.setValue(String(offset), forHTTPHeaderField: "X-Desk-Offset")
        let remaining = max(0, size - offset)
        // An explicit length keeps URLSession from switching a streamed body to chunked encoding (the host accepts
        // both).
        upload.setValue(String(remaining), forHTTPHeaderField: "Content-Length")
        let delegate = PeerUploadDelegate(fileURL: fileURL, offset: offset, total: size, progress: progress)
        if remaining > 0 {
            guard let stream = delegate.makeStream() else { throw DeskPeerError.unreadableFile }
            upload.httpBodyStream = stream
        } else {
            upload.httpBody = Data()
        }
        let (data, response) = try await Self.session.data(for: upload, delegate: delegate)
        guard let http = response as? HTTPURLResponse else { throw DeskPeerError.incomplete }
        switch http.statusCode {
        case 200..<300:
            guard let result = try? JSONDecoder().decode(PutResult.self, from: data) else {
                throw DeskPeerError.incomplete
            }
            return result
        case 409:
            if let conflict = try? JSONDecoder().decode(Conflict.self, from: data), let current = conflict.offset {
                throw DeskPeerError.offsetMismatch(current)
            }
            throw DeskPeerError.status(409)
        default:
            throw DeskPeerError.status(http.statusCode)
        }
    }

    /// Uploads the whole file to the host. After an interruption it asks `HEAD` for the host's offset and resumes,
    /// at most twice (1 s, then 3 s later); then the error is thrown.
    public func upload(fileURL: URL, fileId: String, name: String, size: Int, sha256: String,
                       progress: (@Sendable (_ sent: Int, _ total: Int) -> Void)? = nil) async throws {
        guard let id = DeskPeerTransferPlan.normalizedFileID(fileId) else { throw DeskPeerError.invalidEndpoint }
        var offset = 0
        var failures = 0
        while true {
            try Task.checkCancellation()
            do {
                try await verifyDirectPath()
                let result = try await put(fileURL: fileURL, fileId: id, name: name, size: size, sha256: sha256,
                                           offset: offset, progress: progress)
                if result.complete {
                    if let confirmed = result.sha256?.lowercased(), confirmed != sha256.lowercased() {
                        throw DeskPeerError.integrity
                    }
                    progress?(size, size)
                    return
                }
                if let current = result.offset { offset = current }
                throw DeskPeerError.incomplete
            } catch {
                if Task.isCancelled { throw CancellationError() }
                failures += 1
                guard DeskPeerTransferPlan.isRetryable(error),
                      let delay = DeskPeerTransferPlan.retryDelay(afterFailure: failures) else { throw error }
                try await Task.sleep(for: delay)
                if case DeskPeerError.offsetMismatch(let current) = error {
                    offset = current
                } else if let current = try? await uploadedOffset(fileId: id) {
                    offset = current
                }
                offset = min(max(0, offset), size)
                progress?(offset, size)
            }
        }
    }

    /// Downloads an offered file into `<destination>.part` with `Range: bytes=<have>-`, retrying at most twice
    /// (1 s, 3 s), verifies the SHA-256 of the offer (and `X-Desk-SHA256`) and only then renames it to `destination`.
    @discardableResult
    public func download(fileId: String, destination: URL, expectedSHA256: String?,
                         progress: (@Sendable (_ received: Int, _ total: Int?) -> Void)? = nil) async throws -> URL {
        guard let id = DeskPeerTransferPlan.normalizedFileID(fileId) else { throw DeskPeerError.invalidEndpoint }
        let manager = FileManager.default
        try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let part = DeskTransferPlan.partURL(for: destination)
        var failures = 0
        var restarts = 0
        while true {
            try Task.checkCancellation()
            let existing = DeskAPI.fileSize(part) ?? 0
            try await verifyDirectPath()
            var fetch = request("v1/p2p/files/\(id)", method: "GET")
            fetch.timeoutInterval = 30
            if let range = DeskTransferPlan.rangeHeader(existingBytes: existing) {
                fetch.setValue(range, forHTTPHeaderField: "Range")
            }
            do {
                let (bytes, response) = try await Self.session.bytes(for: fetch)
                guard let http = response as? HTTPURLResponse else { throw DeskPeerError.incomplete }
                let contentRange = http.value(forHTTPHeaderField: "Content-Range")
                let action = DeskTransferPlan.downloadAction(status: http.statusCode, contentRange: contentRange,
                                                             existingBytes: existing)
                switch action {
                case .fail:
                    bytes.task.cancel()
                    throw DeskPeerError.status(http.statusCode)
                case .restart:
                    bytes.task.cancel()
                    try? manager.removeItem(at: part)
                    restarts += 1
                    guard restarts <= 2 else { throw DeskPeerError.status(416) }
                    continue
                case .append, .overwrite:
                    let start = action == .append ? existing : 0
                    let declared = DeskTransferPlan.parseContentRange(contentRange)?.total
                    let total = declared ?? (http.expectedContentLength >= 0 ? start + Int(http.expectedContentLength) : nil)
                    let written = try await DeskAPI.write(bytes, to: part, append: action == .append, start: start,
                                                          total: total, progress: progress)
                    if let total, written < total { throw DeskPeerError.incomplete }
                    let actual = try DeskAPI.sha256Hex(of: part)
                    let advertised = http.value(forHTTPHeaderField: "X-Desk-SHA256")?.lowercased()
                    let expected = [expectedSHA256?.lowercased(), advertised].compactMap { $0 }.filter { !$0.isEmpty }
                    guard !expected.isEmpty, expected.allSatisfy({ $0 == actual }) else {
                        try? manager.removeItem(at: part)
                        throw DeskPeerError.integrity
                    }
                    if manager.fileExists(atPath: destination.path) { try manager.removeItem(at: destination) }
                    try manager.moveItem(at: part, to: destination)
                    return destination
                }
            } catch {
                if Task.isCancelled { throw CancellationError() }
                failures += 1
                guard DeskPeerTransferPlan.isRetryable(error),
                      let delay = DeskPeerTransferPlan.retryDelay(afterFailure: failures) else { throw error }
                try await Task.sleep(for: delay)
            }
        }
    }
}

// MARK: - Peer-only orchestration (controllers)

public enum DeskFileRoute: String, Sendable {
    case p2p
}

public struct DeskSentFile: Sendable {
    public let file: DeskTransferredFile
    public let route: DeskFileRoute
}

public enum DeskOfferOutcome: Sendable {
    /// Downloaded directly, verified and reported as `delivered`.
    case delivered(URL)
    /// Kept so older mobile callers compile. Never produced by the direct-only transfer path.
    case relayRequested
}

public enum DeskFileTransfer {
    /// Retain the previous signature for mobile clients. No file data is ever sent to the server.
    public static func sendToHost(
        api: DeskAPI,
        lease: String,
        peer: DeskPeerEndpoint?,
        fileURL: URL,
        resumableRelay: Bool,
        progress: (@Sendable (_ sent: Int, _ total: Int) -> Void)? = nil
    ) async throws -> DeskSentFile {
        guard let size = DeskAPI.fileSize(fileURL) else { throw DeskError.response("无法读取要发送的文件。") }
        guard size > 0 else { throw DeskError.response("不能传输空文件。") }
        guard let client = DeskPeerClient(endpoint: peer), await client.ping() else {
            throw DeskError.response("文件直连不可用，已取消发送。请检查两端网络后重试。")
        }
        progress?(0, size)
        let hash = try DeskAPI.sha256Hex(of: fileURL)
        let fileId = UUID().uuidString.lowercased()
        let name = fileURL.lastPathComponent
        try await client.upload(fileURL: fileURL, fileId: fileId, name: name, size: size, sha256: hash,
                                progress: progress)
        let file = DeskTransferredFile(id: fileId, direction: "controller-to-host", name: name, size: size,
                                       sha256: hash, createdAt: Date().timeIntervalSince1970 * 1000)
        return DeskSentFile(file: file, route: .p2p)
    }

    public static func receiveOffer(
        api: DeskAPI,
        lease: String,
        peer: DeskPeerEndpoint?,
        offer: DeskPeerOffer,
        destination: URL,
        progress: (@Sendable (_ received: Int, _ total: Int?) -> Void)? = nil
    ) async throws -> DeskOfferOutcome {
        guard let client = DeskPeerClient(endpoint: peer), await client.ping() else {
            throw DeskError.response("文件直连不可用，已取消接收。请检查两端网络后重试。")
        }
        let saved = try await client.download(fileId: offer.fileId, destination: destination,
                                              expectedSHA256: offer.sha256, progress: progress)
        // Bookkeeping only: the file is already verified and saved.
        try? await api.recordPeerFile(lease: lease, fileId: offer.fileId, name: offer.name, size: offer.size,
                                      sha256: offer.sha256, stage: .delivered)
        return .delivered(saved)
    }
}
