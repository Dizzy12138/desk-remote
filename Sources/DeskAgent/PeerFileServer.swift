import CryptoKit
import DeskCore
import Foundation
@preconcurrency import Network

// Host side of peer-to-peer session files (docs/session-controls-api.md):
// a minimal HTTP/1.1 server on TCP 47900 bound only to this Mac's mesh address, plus the host → controller send
// flow (offer for direct download only while the verified peer is reachable).

private func agentLog(_ message: String) {
    FileHandle.standardError.write(Data("\(message)\n".utf8))
}

private func localFileSize(_ url: URL) -> Int? {
    guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
          (attributes[.type] as? FileAttributeType) == .typeRegular,
          let size = attributes[.size] as? NSNumber else { return nil }
    return size.intValue
}

/// Hashes off the cooperative thread pool (files can be up to 100 GB).
private func offloadedSHA256(of url: URL) async throws -> String {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, any Error>) in
        DispatchQueue.global(qos: .utility).async {
            continuation.resume(with: Result { try DeskAPI.sha256Hex(of: url) })
        }
    }
}

/// Where received direct session files go: ~/Downloads/DeskRemote, never overwriting a file.
enum HostDownloads {
    static var directory: URL { URL.homeDirectory.appending(path: "Downloads/DeskRemote") }

    static func destination(for name: String) -> URL {
        var rawName = name.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        if rawName.isEmpty || rawName.hasPrefix(".") { rawName = "received-\(rawName)" }
        return DeskTransferPlan.uniqueDestination(directory.appending(path: rawName)) {
            FileManager.default.fileExists(atPath: $0.path)
        }
    }
}

/// `desk-agent send-file <lease> <path>` drops a request here; the running agent picks it up within a couple of seconds.
enum HostFileOutbox {
    private struct Request: Codable { let path: String; let lease: String }

    static func directory(stateDirectory: URL) -> URL { stateDirectory.appending(path: "outbox") }

    @discardableResult
    static func enqueue(_ file: URL, lease: String, stateDirectory: URL) throws -> URL {
        let resolved = file.standardizedFileURL.resolvingSymlinksInPath()
        guard let size = localFileSize(resolved) else { throw DeskError.response("只能发送普通文件：\(file.path)") }
        guard size > 0 else { throw DeskError.response("不能传输空文件。") }
        guard FileManager.default.isReadableFile(atPath: resolved.path) else {
            throw DeskError.response("无法读取要发送的文件。")
        }
        let folder = directory(stateDirectory: stateDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let target = folder.appending(path: "\(UUID().uuidString.lowercased()).json")
        try JSONEncoder().encode(Request(path: resolved.path, lease: lease)).write(to: target, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        return resolved
    }

    /// Takes every queued request (oldest first) and deletes it.
    static func drain(stateDirectory: URL, lease: String?) -> [URL] {
        takeRequests(stateDirectory: stateDirectory, lease: lease, discardOthers: true)
    }

    /// Remove only this session's queued metadata, never the file a user selected or the next lease's request.
    static func discard(lease: String, stateDirectory: URL) {
        _ = takeRequests(stateDirectory: stateDirectory, lease: lease, discardOthers: false)
    }

    private static func takeRequests(stateDirectory: URL, lease: String?, discardOthers: Bool) -> [URL] {
        let folder = directory(stateDirectory: stateDirectory)
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.creationDateKey], options: [.skipsHiddenFiles]) else { return [] }
        let requests = entries.filter { $0.pathExtension == "json" }.sorted {
            let left = (try? $0.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            let right = (try? $1.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            return left < right
        }
        return requests.compactMap { entry -> URL? in
            guard let data = try? Data(contentsOf: entry), data.count <= 8_192,
                  let request = try? JSONDecoder().decode(Request.self, from: data), request.lease == lease else {
                if discardOthers { try? FileManager.default.removeItem(at: entry) }
                return nil
            }
            try? FileManager.default.removeItem(at: entry)
            return URL(fileURLWithPath: request.path)
        }
    }
}

/// Session state, offered files, partial uploads and the NWListener of the mesh file port.
actor PeerFileHost {
    struct Offered: Sendable {
        let url: URL
        let name: String
        let size: Int
        let sha256: String
    }

    enum Authorization: Sendable {
        case allowed(lease: String, transfer: DeskHostTransfer)
        case forbidden
        case unauthorized
    }

    enum UploadStart: Sendable {
        case ready(part: URL)
        case mismatch(current: Int)
        case completed(sha256: String)
        case tooLarge
        case invalid
    }

    private struct IncomingMeta: Codable {
        let name: String
        let size: Int
        let sha256: String
    }

    private struct Completed {
        let size: Int
        let sha256: String
    }

    static let maxConnections = 16

    nonisolated let api: DeskAPI
    nonisolated let incomingDirectory: URL
    private var lease: String?
    private var generation: UInt64 = 0
    // A token change can retire a file channel without changing the stream lease.
    // Pin each accepted socket and every deferred upload callback to this epoch.
    private(set) var transferEpoch: UInt64 = 0
    private var transfer: DeskHostTransfer?
    private var offered: [String: Offered] = [:]
    private var completed: [String: Completed] = [:]
    private var activeUploads: Set<String> = []
    private var controllerAddress: String?
    private var listener: NWListener?
    private var listenerAddress: String?
    private var listenerReady = false
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private let queue = DispatchQueue(label: "com.deskremote.p2p-files")

    init(api: DeskAPI, incomingDirectory: URL) {
        self.api = api
        self.incomingDirectory = incomingDirectory
        // Partial uploads never outlive the agent process: the session they belonged to is unknown after a restart.
        try? FileManager.default.removeItem(at: incomingDirectory)
        try? FileManager.default.createDirectory(at: incomingDirectory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
    }

    // MARK: Session

    /// Follows `activeSession` from snapshots and events. A different lease (or none) ends the previous session:
    /// unfinished uploads are deleted, offers withdrawn, open peer connections cancelled.
    func observe(session: DeskHostSession?, generation: UInt64) {
        guard generation >= self.generation else { return }
        self.generation = generation
        let current = session?.lease.lowercased()
        if current != lease || session?.controllerAddress != controllerAddress || session?.transfer != transfer {
            endSession()
            lease = current
        }
        controllerAddress = session?.controllerAddress
        transfer = session?.transfer
    }

    private func endSession() {
        transferEpoch &+= 1
        offered = [:]
        completed = [:]
        activeUploads = []
        // Graceful cancellation could flush a buffered response to the same
        // address when the next lease reopens network access.
        for connection in connections.values { connection.forceCancel() }
        connections = [:]
        let manager = FileManager.default
        if let leftovers = try? manager.contentsOfDirectory(at: incomingDirectory, includingPropertiesForKeys: nil) {
            for item in leftovers { try? manager.removeItem(at: item) }
        }
    }

    func authorize(_ header: String?, epoch: UInt64) -> Authorization {
        guard epoch == transferEpoch else { return .forbidden }
        guard let lease, let transfer, !transfer.token.isEmpty else { return .forbidden }
        guard let token = DeskPeerTransferPlan.bearerToken(fromAuthorization: header),
              DeskPeerTransferPlan.constantTimeEquals(token, transfer.token) else { return .unauthorized }
        return .allowed(lease: lease, transfer: transfer)
    }

    // MARK: Listener

    /// Keeps the listener bound to `address` (the mesh address from the last heartbeat) and returns whether it is
    /// accepting connections, so the heartbeat reports `p2pFilePort` only while it really is.
    func ensureListening(address: String?) async -> Bool {
        guard let address, DeskPeerTransferPlan.isMeshAddress(address) else {
            stopListener()
            return false
        }
        if listener == nil || listenerAddress != address {
            stopListener()
            startListener(address: address)
        }
        for _ in 0..<20 where listener != nil && !listenerReady {
            try? await Task.sleep(for: .milliseconds(100))
        }
        return listenerReady
    }

    func shutdown() {
        observe(session: nil, generation: .max)
        stopListener()
    }

    private func startListener(address: String) {
        guard let port = NWEndpoint.Port(rawValue: UInt16(DeskPeerTransferPlan.port)) else { return }
        let parameters = NWParameters.tcp
        // Bind to the mesh address only (never 0.0.0.0): the port is unreachable from the LAN or the internet.
        parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(address), port: port)
        parameters.allowLocalEndpointReuse = true
        parameters.includePeerToPeer = false
        let created: NWListener
        do {
            created = try NWListener(using: parameters)
        } catch {
            agentLog("无法监听点对点文件端口：\(error.localizedDescription)")
            return
        }
        let identifier = ObjectIdentifier(created)
        created.stateUpdateHandler = { @Sendable [weak self] state in
            let ready: Bool?
            switch state {
            case .ready: ready = true
            case .failed, .cancelled: ready = false
            default: ready = nil
            }
            guard let ready, let self else { return }
            Task { await self.listenerChanged(identifier, ready: ready) }
        }
        created.newConnectionHandler = { @Sendable [weak self] connection in
            guard let self else {
                connection.cancel()
                return
            }
            Task { await self.accept(connection) }
        }
        listener = created
        listenerAddress = address
        listenerReady = false
        created.start(queue: queue)
    }

    private func listenerChanged(_ identifier: ObjectIdentifier, ready: Bool) {
        guard let listener, ObjectIdentifier(listener) == identifier else { return }
        if ready {
            listenerReady = true
        } else {
            // Failed (port taken, address gone): drop it so the next heartbeat binds again.
            listener.cancel()
            self.listener = nil
            listenerAddress = nil
            listenerReady = false
        }
    }

    private func stopListener() {
        listener?.cancel()
        listener = nil
        listenerAddress = nil
        listenerReady = false
    }

    private func accept(_ connection: NWConnection) {
        guard listener != nil, connections.count < Self.maxConnections, transfer != nil,
              let controllerAddress, case .hostPort(.ipv4(let peer), _) = connection.endpoint,
              let expected = IPv4Address(controllerAddress), peer.rawValue == expected.rawValue else {
            connection.cancel()
            return
        }
        let identifier = ObjectIdentifier(connection)
        connections[identifier] = connection
        connection.stateUpdateHandler = { @Sendable [weak self] state in
            switch state {
            case .failed, .cancelled:
                guard let self else { return }
                Task { await self.forget(identifier) }
            default:
                break
            }
        }
        connection.start(queue: queue)
        let handler = PeerRequestHandler(host: self, io: PeerConnectionIO(connection), epoch: transferEpoch)
        Task.detached { await handler.run() }
    }

    private func forget(_ identifier: ObjectIdentifier) {
        connections.removeValue(forKey: identifier)
    }

    // MARK: Controller → host uploads

    // An old handler may still be opening its reserved URL when a new controller
    // starts an upload with the same file ID. Never reuse a retired path.
    private func partURL(_ fileId: String) -> URL { incomingDirectory.appending(path: "\(transferEpoch)-\(fileId).part") }
    private func metaURL(_ fileId: String) -> URL { incomingDirectory.appending(path: "\(transferEpoch)-\(fileId).json") }

    private func readMeta(_ fileId: String) -> IncomingMeta? {
        guard let data = try? Data(contentsOf: metaURL(fileId)) else { return nil }
        return try? JSONDecoder().decode(IncomingMeta.self, from: data)
    }

    /// `HEAD`: bytes held for `fileId` (the full size once it completed in this session, 0 when unknown).
    func uploadedOffset(fileId: String, epoch: UInt64) -> Int? {
        guard epoch == transferEpoch else { return nil }
        if let done = completed[fileId] { return done.size }
        guard readMeta(fileId) != nil else { return 0 }
        return localFileSize(partURL(fileId)) ?? 0
    }

    /// Validates a `PUT` against what the host holds and reserves `fileId` for this request.
    func beginUpload(fileId: String, epoch: UInt64, name: String, size: Int, sha256: String, offset: Int,
                     bodyLength: Int?, maxBytes: Int) -> UploadStart {
        guard epoch == transferEpoch, lease != nil, transfer != nil else { return .invalid }
        if size > maxBytes { return .tooLarge }
        if let done = completed[fileId] {
            guard done.size == size, done.sha256 == sha256 else { return .invalid }
            return offset == size ? .completed(sha256: done.sha256) : .mismatch(current: size)
        }
        let part = partURL(fileId)
        if activeUploads.contains(fileId) { return .mismatch(current: localFileSize(part) ?? 0) }
        var received = 0
        if let meta = readMeta(fileId), meta.size == size, meta.sha256 == sha256 {
            received = localFileSize(part) ?? 0
        } else {
            // New upload, or a different file under the same id: start over.
            try? FileManager.default.removeItem(at: part)
            let meta = IncomingMeta(name: name, size: size, sha256: sha256)
            guard let encoded = try? JSONEncoder().encode(meta),
                  (try? encoded.write(to: metaURL(fileId), options: .atomic)) != nil,
                  FileManager.default.createFile(atPath: part.path, contents: nil,
                                                 attributes: [.posixPermissions: 0o600]) else { return .invalid }
        }
        switch DeskPeerTransferPlan.uploadDecision(size: size, offset: offset, bodyLength: bodyLength,
                                                   received: received, maxBytes: maxBytes) {
        case .accept:
            activeUploads.insert(fileId)
            return .ready(part: part)
        case .offsetMismatch(let current):
            return .mismatch(current: current)
        case .tooLarge:
            return .tooLarge
        case .invalid:
            return .invalid
        }
    }

    /// The request ended without the whole file: keep the `.part` for `HEAD` and a resumed `PUT`.
    func pauseUpload(fileId: String, epoch: UInt64) {
        guard epoch == transferEpoch else { return }
        activeUploads.remove(fileId)
    }

    /// SHA-256 mismatch: delete the temporary file.
    func discardUpload(fileId: String, epoch: UInt64) {
        guard epoch == transferEpoch else { return }
        activeUploads.remove(fileId)
        try? FileManager.default.removeItem(at: partURL(fileId))
        try? FileManager.default.removeItem(at: metaURL(fileId))
    }

    /// Verified direct upload. Returns nil when the session ended meanwhile.
    func finishUpload(fileId: String, epoch: UInt64, name: String, size: Int, sha256: String) -> URL? {
        guard epoch == transferEpoch, activeUploads.contains(fileId) else { return nil }
        activeUploads.remove(fileId)
        let part = partURL(fileId)
        defer { try? FileManager.default.removeItem(at: metaURL(fileId)) }
        do {
            try FileManager.default.createDirectory(at: HostDownloads.directory, withIntermediateDirectories: true)
            let target = HostDownloads.destination(for: name)
            try FileManager.default.moveItem(at: part, to: target)
            completed[fileId] = Completed(size: size, sha256: sha256)
            return target
        } catch {
            agentLog("保存直连接收的文件「\(name)」失败：\(error.localizedDescription)")
            try? FileManager.default.removeItem(at: part)
            return nil
        }
    }

    // MARK: Host → controller

    func offeredFile(fileId: String, epoch: UInt64) -> Offered? {
        guard epoch == transferEpoch else { return nil }
        return offered[fileId]
    }

    /// Offers are bound to the exact session that queued them, even across a rapid reconnect.
    func send(fileURL: URL, requestedLease: String, generation: UInt64) async {
        let name = fileURL.lastPathComponent
        guard generation == self.generation, let lease, requestedLease.lowercased() == lease,
              DeskPeerTransferPlan.hostShouldOffer(transfer: transfer, listening: listenerReady) else {
            agentLog("当前没有可用的文件直连通道，未发送「\(name)」。")
            return
        }
        guard let size = localFileSize(fileURL), size > 0 else {
            agentLog("无法读取要发送的文件「\(name)」。")
            return
        }
        let epoch = transferEpoch
        let digest: String
        do {
            digest = try await offloadedSHA256(of: fileURL)
        } catch {
            agentLog("读取「\(name)」失败：\(error.localizedDescription)")
            return
        }
        guard self.lease == lease, self.generation == generation, epoch == transferEpoch else { return }
        if DeskPeerTransferPlan.hostShouldOffer(transfer: transfer, listening: listenerReady) {
            let fileId = UUID().uuidString.lowercased()
            // Registered before the offer is announced: the controller may ask for it the moment the event arrives.
            offered[fileId] = Offered(url: fileURL, name: name, size: size, sha256: digest)
            do {
                try await api.recordPeerFile(lease: lease, fileId: fileId, name: name, size: size, sha256: digest,
                                             stage: .offered)
                return
            } catch {
                offered.removeValue(forKey: fileId)
                agentLog("无法提供直连下载「\(name)」，已取消发送：\(error.localizedDescription)")
            }
        }
    }
}

// MARK: - Connection I/O

/// async wrappers around one NWConnection, tracking the last activity for the idle watchdog.
final class PeerConnectionIO: @unchecked Sendable {
    let connection: NWConnection
    private let lock = NSLock()
    private var lastActivity = ContinuousClock.now

    init(_ connection: NWConnection) {
        self.connection = connection
    }

    func touch() {
        lock.withLock { lastActivity = .now }
    }

    var idle: Duration {
        lock.withLock { ContinuousClock.now - lastActivity }
    }

    /// Next bytes; nil at end of stream or on error. May return empty data, which callers skip.
    func receive(maximum: Int = 1 << 20) async -> Data? {
        await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: maximum) { [self] data, _, isComplete, error in
                touch()
                if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                } else if error != nil || isComplete {
                    continuation.resume(returning: nil)
                } else {
                    continuation.resume(returning: Data())
                }
            }
        }
    }

    func send(_ data: Data, final: Bool) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(content: data, contentContext: final ? .finalMessage : .defaultMessage, isComplete: final,
                            completion: .contentProcessed { [self] error in
                touch()
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }
}

// MARK: - Request handling (one request per connection)

struct PeerRequestHandler: Sendable {
    let host: PeerFileHost
    let io: PeerConnectionIO
    let epoch: UInt64

    private static let idleLimit: Duration = .seconds(60)

    func run() async {
        let io = io
        let watchdog = Task.detached {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                if io.idle > Self.idleLimit {
                    io.connection.cancel()
                    return
                }
            }
        }
        defer {
            watchdog.cancel()
            io.connection.cancel()
        }
        await handle()
    }

    private func respond(_ data: Data) async {
        try? await io.send(data, final: true)
    }

    private func error(_ status: Int, _ code: String, extra: [String: any Sendable] = [:],
                       headers: [(String, String)] = []) async {
        var body: [String: any Sendable] = ["code": code]
        body.merge(extra) { _, new in new }
        await respond(DeskHTTPResponse.json(status: status, body, extraHeaders: headers))
    }

    private func handle() async {
        var buffer = Data()
        var terminator: Range<Data.Index>?
        while terminator == nil {
            guard buffer.count <= DeskPeerTransferPlan.maxHeadBytes else {
                await error(431, "HEADERS_TOO_LARGE")
                return
            }
            guard let chunk = await io.receive(maximum: 16 * 1024) else { return }
            buffer.append(chunk)
            terminator = DeskHTTPRequestHead.headTerminator(in: buffer)
        }
        guard let terminator,
              let head = DeskHTTPRequestHead.parse(Data(buffer[buffer.startIndex..<terminator.lowerBound])) else {
            await error(400, "BAD_REQUEST")
            return
        }
        let leftover = Data(buffer[terminator.upperBound...])
        let route = DeskPeerTransferPlan.route(method: head.method, target: head.target)
        switch route {
        case .notFound:
            await error(404, "NOT_FOUND")
            return
        case .methodNotAllowed:
            await error(405, "METHOD_NOT_ALLOWED", headers: [("Allow", "GET, HEAD, PUT")])
            return
        default:
            break
        }
        let lease: String
        let transfer: DeskHostTransfer
        switch await host.authorize(head.header("authorization"), epoch: epoch) {
        case .forbidden:
            await error(403, "TRANSFER_UNAVAILABLE")
            return
        case .unauthorized:
            await error(401, "TRANSFER_TOKEN_INVALID", headers: [("WWW-Authenticate", "Bearer")])
            return
        case .allowed(let currentLease, let currentTransfer):
            lease = currentLease
            transfer = currentTransfer
        }
        switch route {
        case .ping:
            await respond(DeskHTTPResponse.json(status: 200, ["ok": true]))
        case .uploadStatus(let fileId):
            guard let offset = await host.uploadedOffset(fileId: fileId, epoch: epoch) else { return }
            await respond(DeskHTTPResponse.head(status: 200, headers: [
                ("X-Desk-Offset", String(offset)), ("Content-Length", "0"), ("Cache-Control", "no-store"),
            ]))
        case .upload(let fileId):
            await upload(fileId: fileId, lease: lease, transfer: transfer, head: head, leftover: leftover)
        case .download(let fileId):
            await download(fileId: fileId, head: head)
        case .notFound, .methodNotAllowed:
            break
        }
    }

    // MARK: PUT

    private enum BodyError: Error {
        case malformed
        case overflow
    }

    private func upload(fileId: String, lease: String, transfer: DeskHostTransfer, head: DeskHTTPRequestHead,
                        leftover: Data) async {
        guard let name = DeskPeerTransferPlan.decodedFileName(head.header("x-desk-file-name")),
              let size = DeskPeerTransferPlan.parseNonNegative(head.header("x-desk-file-size")), size > 0,
              let sha256 = head.header("x-desk-file-sha256")?.lowercased(), DeskPeerTransferPlan.isSHA256Hex(sha256),
              let offset = DeskPeerTransferPlan.parseNonNegative(head.header("x-desk-offset")) else {
            await error(400, "INVALID_UPLOAD")
            return
        }
        let chunked = head.isChunked
        let bodyLength = head.contentLength
        guard chunked || bodyLength != nil else {
            await error(411, "LENGTH_REQUIRED")
            return
        }
        let start = await host.beginUpload(fileId: fileId, epoch: epoch, name: name, size: size, sha256: sha256,
                                           offset: offset, bodyLength: bodyLength, maxBytes: transfer.maxBytes)
        let part: URL
        switch start {
        case .tooLarge:
            await error(413, "FILE_TOO_LARGE")
            return
        case .invalid:
            await error(400, "INVALID_UPLOAD")
            return
        case .mismatch(let current):
            await error(409, "UPLOAD_OFFSET_MISMATCH", extra: ["offset": current])
            return
        case .completed(let digest):
            await respond(DeskHTTPResponse.json(status: 200, ["complete": true, "sha256": digest]))
            return
        case .ready(let reserved):
            part = reserved
        }

        var hasher = SHA256()
        var written = offset
        let handle: FileHandle
        do {
            handle = try FileHandle(forUpdating: part)
            // Hash what an earlier request already stored, then everything that arrives now: no second pass at the end.
            if offset > 0 {
                try handle.seek(toOffset: 0)
                var remaining = offset
                while remaining > 0, let block = try handle.read(upToCount: min(4 << 20, remaining)), !block.isEmpty {
                    guard await host.transferEpoch == epoch else { try? handle.close(); return }
                    hasher.update(data: block)
                    remaining -= block.count
                }
                guard remaining == 0 else { throw BodyError.malformed }
            }
            try handle.truncate(atOffset: UInt64(offset))
            try handle.seek(toOffset: UInt64(offset))
        } catch {
            await host.discardUpload(fileId: fileId, epoch: epoch)
            await self.error(500, "STORAGE_FAILED")
            return
        }

        var decoder: DeskChunkedDecoder? = chunked ? DeskChunkedDecoder() : nil
        var remainingBody = bodyLength ?? 0
        func absorb(_ raw: Data) throws -> Bool {
            let payload: Data
            if var current = decoder {
                do { payload = try current.feed(raw) } catch { throw BodyError.malformed }
                decoder = current
            } else {
                let take = min(raw.count, remainingBody)
                payload = raw.prefix(take)
                remainingBody -= take
            }
            guard written + payload.count <= size else { throw BodyError.overflow }
            if !payload.isEmpty {
                try handle.write(contentsOf: payload)
                hasher.update(data: payload)
                written += payload.count
            }
            return decoder?.isComplete ?? (remainingBody == 0)
        }

        var finished = false
        do {
            if leftover.isEmpty {
                finished = decoder == nil && remainingBody == 0
            } else {
                finished = try absorb(leftover)
            }
            while !finished {
                guard let chunk = await io.receive() else { break }
                if chunk.isEmpty { continue }
                finished = try absorb(chunk)
            }
        } catch BodyError.overflow, BodyError.malformed {
            try? handle.close()
            await host.pauseUpload(fileId: fileId, epoch: epoch)
            await self.error(400, "INVALID_BODY", extra: ["offset": written])
            return
        } catch {
            try? handle.close()
            await host.pauseUpload(fileId: fileId, epoch: epoch)
            await self.error(500, "STORAGE_FAILED")
            return
        }
        try? handle.close()
        guard finished else {
            // Connection dropped mid-body: keep the `.part` for HEAD and a resumed PUT.
            await host.pauseUpload(fileId: fileId, epoch: epoch)
            return
        }
        guard written == size else {
            await host.pauseUpload(fileId: fileId, epoch: epoch)
            await respond(DeskHTTPResponse.json(status: 200, ["complete": false, "offset": written]))
            return
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == sha256 else {
            await host.discardUpload(fileId: fileId, epoch: epoch)
            await self.error(422, "SHA256_MISMATCH")
            return
        }
        guard let saved = await host.finishUpload(fileId: fileId, epoch: epoch, name: name, size: size,
                                                  sha256: digest) else {
            await self.error(403, "TRANSFER_UNAVAILABLE")
            return
        }
        await respond(DeskHTTPResponse.json(status: 200, ["complete": true, "sha256": digest]))
        agentLog("已直连接收文件「\(saved.lastPathComponent)」。")
        // Direct deliveries are audited through `delivered`.
        let api = host.api
        Task.detached {
            do {
                try await api.recordPeerFile(lease: lease, fileId: fileId, name: name, size: size, sha256: digest,
                                             stage: .delivered)
            } catch {
                agentLog("上报直连传输记录失败：\(error.localizedDescription)")
            }
        }
    }

    // MARK: GET

    private func download(fileId: String, head: DeskHTTPRequestHead) async {
        guard let file = await host.offeredFile(fileId: fileId, epoch: epoch),
              localFileSize(file.url) == file.size,
              let handle = try? FileHandle(forReadingFrom: file.url) else {
            await error(404, "FILE_NOT_FOUND")
            return
        }
        defer { try? handle.close() }
        let start: Int
        let end: Int
        let status: Int
        switch DeskPeerTransferPlan.parseRange(head.header("range"), size: file.size) {
        case .unsatisfiable:
            await respond(DeskHTTPResponse.head(status: 416, headers: [
                ("Content-Range", "bytes */\(file.size)"), ("Content-Length", "0"),
            ]))
            return
        case .full:
            start = 0
            end = file.size - 1
            status = 200
        case .partial(let first, let last):
            start = first
            end = last
            status = 206
        }
        var headers: [(String, String)] = [
            ("Content-Type", "application/octet-stream"),
            ("Content-Length", String(end - start + 1)),
            ("Accept-Ranges", "bytes"),
            ("X-Desk-SHA256", file.sha256),
            ("Content-Disposition", DeskPeerTransferPlan.contentDisposition(fileName: file.name)),
            ("Cache-Control", "no-store"),
        ]
        if status == 206 { headers.append(("Content-Range", "bytes \(start)-\(end)/\(file.size)")) }
        do {
            try await io.send(DeskHTTPResponse.head(status: status, headers: headers), final: false)
            try handle.seek(toOffset: UInt64(start))
            var remaining = end - start + 1
            while remaining > 0 {
                guard await host.transferEpoch == epoch,
                      let block = try handle.read(upToCount: min(1 << 20, remaining)), !block.isEmpty else { return }
                remaining -= block.count
                try await io.send(block, final: remaining == 0)
            }
        } catch {
            // The controller resumes with Range from what reached it.
        }
    }
}
