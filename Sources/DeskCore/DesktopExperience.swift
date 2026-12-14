#if os(macOS)
import Foundation
import Darwin

/// The receive switch is independent of account login and of an internet connection.
/// Every process observes the same per-user preference, even after a crash or upgrade.
public struct DeskReception: Sendable {
    let directory: URL
    public init(directory: URL = URL.applicationSupportDirectory.appending(path: "DeskRemote")) {
        self.directory = directory
    }
    private var marker: URL { directory.appending(path: "receive-disabled") }
    public var enabled: Bool {
        var st = stat()
        return lstat(marker.path, &st) != 0 && errno == ENOENT
    }

    public var agentRunning: Bool {
        let path = directory.appending(path: "agent-run.lock").path
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_uid == geteuid() else { return false }
        // A shared lock is held only for this check. An exclusive lock is owned by desk-agent run.
        return flock(fd, LOCK_SH | LOCK_NB) < 0 && errno == EWOULDBLOCK
    }

    public func pause() throws {
        guard LocalSecretStorage.restrictPermissions(atPath: directory.path, mode: 0o700) else {
            throw DeskError.response("无法写入本机接收设置，请检查登记目录。")
        }
        let fd = open(marker.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        if fd >= 0 { close(fd) }
        else if errno != EEXIST { throw DeskError.response("无法保存关闭接收的设置。") }
    }

    public func resume() throws {
        var st = stat()
        guard lstat(marker.path, &st) == 0 else {
            if errno == ENOENT { return }
            throw DeskError.response("读取接收设置失败。")
        }
        guard st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1, st.st_uid == geteuid(),
              st.st_size == 0, unlink(marker.path) == 0 else {
            throw DeskError.response("接收设置文件异常，仍保持关闭。")
        }
    }
}

public enum DeskEntry {
    /// Never truncate a malformed paste to a different valid target.
    public static func formattedInput(_ input: String) -> String {
        let normalized = input.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? input
        return String(normalized.filter { !$0.isWhitespace && $0 != "-" }.prefix(64))
    }

    public static func validCode(_ code: String) -> Bool {
        code.utf8.count == 9 && code.utf8.allSatisfy { (48...57).contains($0) }
    }

    public static func downloadURL(_ address: String?) -> URL? {
        guard let address, let parts = URLComponents(string: address),
              parts.scheme?.lowercased() == "https", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.fragment == nil,
              (1...65535).contains(parts.port ?? 443) else { return nil }
        return parts.url
    }
}

/// Only device IDs are kept. Names, codes, credentials and hosts never enter the history.
public struct DeskDeviceHistory: Equatable, Codable, Sendable {
    public private(set) var favorites: Set<String> = []
    public private(set) var recent: [String] = []

    public init() {}
    public mutating func toggle(_ id: String) {
        if !favorites.insert(id).inserted { favorites.remove(id) }
    }
    public mutating func record(_ id: String) {
        recent.removeAll { $0 == id }
        recent.insert(id, at: 0)
        recent = Array(recent.prefix(12))
    }
    public mutating func clearRecent() { recent = [] }

    public enum Filter: String, CaseIterable, Identifiable, Sendable {
        case all = "全部", favorites = "收藏", recent = "最近"
        public var id: String { rawValue }
    }
    public func devices(_ devices: [DeskDevice], filter: Filter, query: String) -> [DeskDevice] {
        let name = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = DeskEntry.formattedInput(name)
        let matches = devices.filter { device in
            name.isEmpty || device.name.localizedCaseInsensitiveContains(name) ||
                (!digits.isEmpty && device.code?.contains(digits) == true)
        }
        switch filter {
        case .all: return matches
        case .favorites: return matches.filter { favorites.contains($0.id) }
        case .recent:
            let authorized = Dictionary(matches.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            return recent.compactMap { authorized[$0] }
        }
    }
}
#endif
