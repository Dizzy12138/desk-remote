import CryptoKit
import Foundation

// MARK: - Session controls

/// Host-side session controls set by the controller (`PUT /v1/sessions/:id/controls`). Missing keys decode as
/// `false`, so snapshots from servers without session controls mean "everything off".
public struct DeskSessionControls: Codable, Equatable, Sendable {
    public var privacyScreen: Bool
    public var blockInput: Bool
    public var lockOnEnd: Bool

    public static let off = DeskSessionControls()

    public init(privacyScreen: Bool = false, blockInput: Bool = false, lockOnEnd: Bool = false) {
        self.privacyScreen = privacyScreen
        self.blockInput = blockInput
        self.lockOnEnd = lockOnEnd
    }

    private enum CodingKeys: String, CodingKey {
        case privacyScreen, blockInput, lockOnEnd
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        privacyScreen = try container.decodeIfPresent(Bool.self, forKey: .privacyScreen) ?? false
        blockInput = try container.decodeIfPresent(Bool.self, forKey: .blockInput) ?? false
        lockOnEnd = try container.decodeIfPresent(Bool.self, forKey: .lockOnEnd) ?? false
    }

    /// Whether the host needs its overlay / input-blocking helper running.
    public var needsHostGuard: Bool { privacyScreen || blockInput }
}

// MARK: - Mesh path classification and hysteresis

/// Path classes understood by `POST /v1/sessions/:id/stream`.
public enum DeskStreamPathClass: String, Codable, CaseIterable, Identifiable, Sendable {
    case direct, relay, local

    public var id: Self { self }

    public var label: String {
        switch self {
        case .direct: "直连"
        case .relay: "中继"
        case .local: "局域网"
        }
    }
}

extension DeskNetworkPath {
    /// The class of a probe result, or nil when the probe got no pong at all (unknown, not "relayed").
    public var pathClass: DeskStreamPathClass? {
        if direct { return .direct }
        if relay != nil { return .relay }
        return nil
    }
}

/// Switches the reported path only after `required` consecutive probes agree on a new class, so a single
/// flapping probe never restarts the stream. Unknown probes break a streak.
public struct DeskPathHysteresis: Equatable, Sendable {
    public private(set) var current: DeskStreamPathClass?
    public let required: Int
    private var candidate: DeskStreamPathClass?
    private var streak = 0

    public init(current: DeskStreamPathClass? = nil, required: Int = 2) {
        self.current = current
        self.required = max(1, required)
    }

    /// Feeds one probe result. Returns the new class when the switch is confirmed, otherwise nil.
    public mutating func observe(_ observed: DeskStreamPathClass?) -> DeskStreamPathClass? {
        guard let observed else {
            candidate = nil
            streak = 0
            return nil
        }
        if observed == current {
            candidate = nil
            streak = 0
            return nil
        }
        if observed == candidate {
            streak += 1
        } else {
            candidate = observed
            streak = 1
        }
        guard streak >= required else { return nil }
        current = observed
        candidate = nil
        streak = 0
        return observed
    }
}

extension DeskStreamProfile {
    public static let disabled = DeskStreamProfile(tier: "disabled", width: 0, height: 0, fps: 0,
                                                   codec: "disabled", bitrateKbps: 0)

    public var summary: String {
        if tier == "disabled" { return "仅支持设备直连" }
        return "\(height)p\(fps) · \(codec.uppercased()) · \(max(1, bitrateKbps / 1000)) Mbps"
    }
}

extension StreamQuality {
    /// Highest vertical resolution the user allows; nil for automatic.
    public var maxHeight: Int? {
        switch self {
        case .auto: nil
        case .ultra: 2160
        case .high: 1440
        case .standard: 1080
        }
    }

    /// Never runs above a fixed quality the user picked, whatever the server recommends.
    public func capped(_ profile: DeskStreamProfile, direct: Bool) -> DeskStreamProfile {
        guard direct else { return .disabled }
        guard let maxHeight, profile.height > maxHeight else { return profile }
        return self.profile(negotiated: nil, direct: direct)
    }
}

// MARK: - Resumable transfer planning (pure logic)

public enum DeskTransferPlan {
    /// Recommended chunk size for `PUT /uploads/:id` (the server accepts up to `chunkLimit`, 64 MiB).
    public static let defaultChunkSize = 8 * 1024 * 1024
    public static let maxAttempts = 6

    public static func chunkSize(preferred: Int = defaultChunkSize, serverLimit: Int?) -> Int {
        let limit = serverLimit.flatMap { $0 > 0 ? $0 : nil } ?? preferred
        return max(1, min(preferred, limit))
    }

    /// The byte range of the next chunk to send, or nil when `offset` already covers the whole file.
    public static func nextChunk(offset: Int, size: Int, chunkSize: Int) -> Range<Int>? {
        guard offset >= 0, offset < size, chunkSize > 0 else { return nil }
        return offset..<min(size, offset + chunkSize)
    }

    /// `Range` header resuming after `existingBytes` already in the `.part` file.
    public static func rangeHeader(existingBytes: Int) -> String? {
        existingBytes > 0 ? "bytes=\(existingBytes)-" : nil
    }

    public struct ContentRange: Equatable, Sendable {
        public let start: Int?
        public let end: Int?
        public let total: Int?

        public init(start: Int?, end: Int?, total: Int?) {
            self.start = start
            self.end = end
            self.total = total
        }
    }

    /// Parses `bytes 100-199/1000` and `bytes */1000`.
    public static func parseContentRange(_ header: String?) -> ContentRange? {
        guard let raw = header?.trimmingCharacters(in: .whitespaces), raw.lowercased().hasPrefix("bytes ") else {
            return nil
        }
        let value = raw.dropFirst(6).trimmingCharacters(in: .whitespaces)
        let parts = value.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let total: Int?
        if parts[1] == "*" {
            total = nil
        } else {
            guard let parsed = Int(parts[1]), parsed >= 0 else { return nil }
            total = parsed
        }
        if parts[0] == "*" { return ContentRange(start: nil, end: nil, total: total) }
        let bounds = parts[0].split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard bounds.count == 2, let start = Int(bounds[0]), let end = Int(bounds[1]), start >= 0, start <= end else {
            return nil
        }
        return ContentRange(start: start, end: end, total: total)
    }

    public enum DownloadAction: Equatable, Sendable {
        /// 206 starting exactly where the `.part` file ends: append the body.
        case append
        /// 200: the server sent the whole file, write it from byte zero.
        case overwrite
        /// The `.part` file cannot be continued (mismatched 206, 416): delete it and request again.
        case restart
        /// Any other status: report the error (retry if transient).
        case fail
    }

    public static func downloadAction(status: Int, contentRange: String?, existingBytes: Int) -> DownloadAction {
        switch status {
        case 206:
            if let range = parseContentRange(contentRange), range.start == existingBytes { return .append }
            return .restart
        case 200:
            return .overwrite
        case 416:
            return .restart
        default:
            return .fail
        }
    }

    /// Exponential backoff: 1, 2, 4, 8, 16, then 30 seconds.
    public static func retryDelay(attempt: Int) -> Duration {
        .seconds(min(30, 1 << min(max(attempt, 0), 5)))
    }

    public static func isRetryable(status: Int) -> Bool {
        status == 408 || status == 429 || (500...599).contains(status)
    }

    public static func partURL(for destination: URL) -> URL {
        destination.deletingLastPathComponent().appending(path: destination.lastPathComponent + ".part")
    }

    /// `name.ext`, then `name (1).ext`, `name (2).ext`… for the first URL `exists` rejects.
    public static func uniqueDestination(_ url: URL, exists: (URL) -> Bool) -> URL {
        guard exists(url) else { return url }
        let directory = url.deletingLastPathComponent()
        let ext = url.pathExtension
        let stem = url.deletingPathExtension().lastPathComponent
        for index in 1..<10_000 {
            let name = ext.isEmpty ? "\(stem) (\(index))" : "\(stem) (\(index)).\(ext)"
            let candidate = directory.appending(path: name)
            if !exists(candidate) { return candidate }
        }
        return directory.appending(path: "\(UUID().uuidString)-\(url.lastPathComponent)")
    }
}

// MARK: - API

extension DeskAPI {
    func sessionPath(_ lease: String, _ suffix: String = "") throws -> String {
        guard let uuid = UUID(uuidString: lease) else { throw DeskError.response("会话标识无效。") }
        return "v1/sessions/\(uuid.uuidString.lowercased())\(suffix)"
    }

    static func fileSize(_ url: URL) -> Int? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber else { return nil }
        return size.intValue
    }

    /// Streams the file through SHA-256 in 4 MiB blocks (files can be up to 100 GB).
    public static func sha256Hex(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let block = try handle.read(upToCount: 4 * 1024 * 1024), !block.isEmpty {
            try Task.checkCancellation()
            hasher.update(data: block)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Session controls

    /// Merges the given switches into the session controls and returns the complete state.
    @discardableResult
    public func setSessionControls(
        lease: String, privacyScreen: Bool? = nil, blockInput: Bool? = nil, lockOnEnd: Bool? = nil
    ) async throws -> DeskSessionControls {
        var body: [String: any Sendable] = [:]
        if let privacyScreen { body["privacyScreen"] = privacyScreen }
        if let blockInput { body["blockInput"] = blockInput }
        if let lockOnEnd { body["lockOnEnd"] = lockOnEnd }
        guard !body.isEmpty else { throw DeskError.response("请至少修改一项会话控制。") }
        struct Updated: Decodable { let controls: DeskSessionControls }
        let updated: Updated = try await request(try sessionPath(lease, "/controls"), method: "PUT", body: body)
        return updated.controls
    }

    /// Locks the host workstation now.
    public func lockHost(lease: String) async throws {
        let _: OK = try await request(try sessionPath(lease, "/lock"), method: "POST")
    }

    /// Reports the measured mesh path and the running tier; returns the profile the server recommends for it
    /// (already limited by `quality`).
    public func reportStreamPath(
        lease: String, path: DeskStreamPathClass, tier: String? = nil, latencyMs: Int? = nil,
        quality: StreamQuality = .auto
    ) async throws -> DeskStreamProfile {
        var body: [String: any Sendable] = ["path": path.rawValue, "quality": quality.tier]
        if let tier, ["2160p60", "1440p60", "1080p60", "1080p30"].contains(tier) { body["tier"] = tier }
        if let latencyMs { body["latencyMs"] = min(max(latencyMs, 0), 60_000) }
        struct Reported: Decodable { let profile: DeskStreamProfile }
        let reported: Reported = try await request(try sessionPath(lease, "/stream"), method: "POST", body: body)
        return reported.profile
    }

    /// Submits the 4-digit PIN a mobile Moonlight client shows, so the host accepts that pairing.
    public func setPairingPin(lease: String, pin: String) async throws {
        guard pin.utf8.count == 4, pin.utf8.allSatisfy({ (48...57).contains($0) }) else {
            throw DeskError.response("请输入 Moonlight 显示的 4 位数字 PIN。")
        }
        let _: OK = try await request(try sessionPath(lease, "/pairing-pin"), method: "PUT", body: ["pin": pin])
    }

    /// Legacy mobile callers must never request a file payload from the coordination service.
    @discardableResult
    public func downloadSessionFileResumable(
        lease: String,
        fileId: String,
        destination: URL,
        progress: (@Sendable (_ received: Int, _ total: Int?) -> Void)? = nil
    ) async throws -> URL {
        throw DeskError.response("已停用服务器文件中转。请通过设备直连重新发送。")
    }

    /// Writes the response body to `part` in 1 MiB blocks, flushing what arrived even when the stream fails.
    static func write(
        _ bytes: URLSession.AsyncBytes, to part: URL, append: Bool, start: Int, total: Int?,
        progress: (@Sendable (_ received: Int, _ total: Int?) -> Void)?
    ) async throws -> Int {
        let manager = FileManager.default
        if !append || !manager.fileExists(atPath: part.path) {
            guard manager.createFile(atPath: part.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw DeskError.response("无法创建下载临时文件。")
            }
        }
        let handle = try FileHandle(forWritingTo: part)
        defer { try? handle.close() }
        if append {
            try handle.truncate(atOffset: UInt64(start))
            try handle.seek(toOffset: UInt64(start))
        }
        var written = start
        var buffer: [UInt8] = []
        buffer.reserveCapacity(1 << 20)
        do {
            for try await byte in bytes {
                buffer.append(byte)
                if buffer.count >= 1 << 20 {
                    try handle.write(contentsOf: buffer)
                    written += buffer.count
                    buffer.removeAll(keepingCapacity: true)
                    progress?(written, total)
                }
            }
        } catch {
            if !buffer.isEmpty, (try? handle.write(contentsOf: buffer)) != nil { written += buffer.count }
            throw error
        }
        if !buffer.isEmpty {
            try handle.write(contentsOf: buffer)
            written += buffer.count
        }
        progress?(written, total)
        return written
    }
}
