#if os(macOS)
import Foundation

/// A short-lived optimization for a recently streamed, paired desktop.
/// Never persisted and never used to authorize access or infer a network path.
public struct RecentDesktop: Sendable {
    private let device, address: String
    private let profile, executable: URL
    private let created: ContinuousClock.Instant
    public let networkLossPercent: Double?
    private let inode: ino_t
    private let modified: timespec

    public init?(device: String, address: String, profile: URL, executable: URL,
                 networkLossPercent: Double? = nil, now: ContinuousClock.Instant = .now) {
        var info = stat()
        guard !device.isEmpty, isTailnetIPv4(address), executable.lastPathComponent == "Moonlight",
              MoonlightDiagnostics.canCheckPairing(in: profile, requireHost: true),
              lstat(profile.appending(path: "Moonlight.ini").path, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { return nil }
        self.device = device
        self.address = address
        self.profile = profile
        self.executable = executable
        self.networkLossPercent = networkLossPercent
        created = now
        inode = info.st_ino
        modified = info.st_mtimespec
    }

    public func matches(device: String?, address: String, profile: URL, executable: URL,
                        now: ContinuousClock.Instant = .now) -> Bool {
        guard now >= created, now - created < .seconds(60), device == self.device,
              address == self.address, profile.path == self.profile.path, executable == self.executable,
              let current = Self(device: self.device, address: address, profile: profile,
                                 executable: executable, now: now) else { return false }
        return current.inode == inode && current.modified.tv_sec == modified.tv_sec &&
            current.modified.tv_nsec == modified.tv_nsec
    }
}

extension DeskStreamProfile {
    /// Reserve headroom on a lossy reconnect before dropping resolution or frame rate.
    /// The server profile remains the authorization and fallback reference.
    public func reconnectBudget(lossPercent: Double?) -> Self {
        guard let lossPercent, (3...100).contains(lossPercent), bitrateKbps > 3000 else { return self }
        let budget = lossPercent >= 10 ? bitrateKbps / 2 : bitrateKbps - bitrateKbps / 4
        return Self(tier: tier, width: width, height: height, fps: fps, codec: codec,
                    bitrateKbps: max(3000, budget))
    }
}

/// Evidence from this launch only. Receiving packets does not imply a decoded or displayed frame.
public enum MoonlightVideoState: Equatable, Sendable {
    case waiting, packet, rendering, captureFailed, noFrame, noTraffic

    public var label: String {
        switch self {
        case .waiting: "画面待确认"
        case .packet: "已收视频包"
        case .rendering: "已检测到渲染"
        case .captureFailed: "采集失败"
        case .noFrame: "画面解码失败"
        case .noTraffic: "未收到视频"
        }
    }

    public func exitMessage(failed: Bool, early: Bool) -> String? {
        switch self {
        case .captureFailed: return "被控端无法采集或编码画面（503）。请检查显示器、录屏权限和编码器。"
        case .noFrame: return "播放器未能显示视频帧。请检查被控端编码及本机解码能力。"
        case .noTraffic: return "未收到被控端的视频数据，请检查两端的直连路径和 UDP 网络。"
        case .waiting where early, .packet where early:
            return "播放器在确认画面前退出。请检查被控端的串流权限、显示器和编码器。"
        case .waiting, .packet:
            return failed ? "远控画面异常退出，未能确认画面显示。" : "会话已结束，播放器没有提供有效的画面显示记录。"
        case .rendering: return failed ? "远控画面异常退出，请检查被控设备状态后重试。" : nil
        }
    }

    public func reading(_ text: String) -> Self {
        if self == .captureFailed || text.contains("Failed to initialize video capture/encoding") { return .captureFailed }
        if self == .noTraffic || text.contains("No video traffic was ever received from the host!") { return .noTraffic }
        if self == .noFrame || text.contains("Terminating connection due to lack of a successful video frame")
            || text.contains("Failed to recreate decoder after reset") { return .noFrame }
        if self == .rendering { return self }
        // The bundled player runs a test decoder before opening the session. Only its
        // final statistics or actual traffic can establish that this is live video.
        var state = self
        var global = false
        for line in text.split(whereSeparator: \.isNewline) {
            if line.contains("Received first video packet after ") { state = .packet }
            if line.contains("Global video stats") { global = true }
            if line.contains("Starting video stream...") { global = false; state = .waiting }
            guard global || state == .packet, line.hasPrefix("Rendering frame rate: ") else { continue }
            let fields = line.dropFirst("Rendering frame rate: ".count).split(whereSeparator: { $0.isWhitespace })
            guard fields.count == 2, fields[1] == "FPS", fields[0].count <= 12,
                  fields[0].utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }),
                  let fps = Double(fields[0]), fps.isFinite else { continue }
            if fps > 0 { return .rendering }
            if global && state == .packet { return .noFrame }
        }
        return state
    }
}

/// Moonlight logs network status transitions, not a periodic sample. Track the offset of the
/// POOR transition so OKAY followed by POOR between two reads starts a fresh interval.
public struct MoonlightSample: Sendable {
    public private(set) var state: MoonlightVideoState
    public private(set) var decoderFailed = false
    public private(set) var networkLossPercent: Double?
    private var poorOffset: Int64?
    private var source: UInt64 = 0

    public init(after state: MoonlightVideoState = .waiting) { self.state = state }

    mutating func ingest(_ text: String, offset: Int64, inode: UInt64, contiguous: Bool = false) {
        state = state.reading(text)
        if source != inode || !contiguous { poorOffset = nil }
        source = inode
        for line in text.split(whereSeparator: \.isNewline) {
            let prefix = "Frames dropped by your network connection: "
            if line.hasPrefix(prefix), line.last == "%",
               let loss = Double(line.dropFirst(prefix.count).dropLast()), (0...100).contains(loss) {
                networkLossPercent = loss
            }
            if line.hasSuffix("Failed to recreate decoder after reset") { decoderFailed = true }
            if line.contains("Starting video stream...") || line.contains("Global video stats")
                || line.contains("Stopping video stream") || line.contains("Terminating connection") {
                poorOffset = nil
            }
            guard line.contains("Connection status update: ") else { continue }
            poorOffset = nil
            guard line.endIndex < text.endIndex, line.hasSuffix("SDL Info (0): Connection status update: 1")
            else { continue }
            poorOffset = offset + Int64(text.utf8.distance(from: text.startIndex, to: line.startIndex))
        }
    }

    public var canRetryDecoder: Bool { decoderFailed && state == .noFrame }
    public var poorConnection: Bool { poorOffset != nil }

    public struct LossWindow: Sendable {
        private var first: ContinuousClock.Instant?
        private var previous: MoonlightSample?
        public init() {}

        public mutating func sustained(_ sample: MoonlightSample, at now: ContinuousClock.Instant = .now) -> Bool {
            defer { previous = sample }
            guard sample.state == .packet || sample.state == .rendering, sample.poorOffset != nil else {
                first = nil
                return false
            }
            if previous?.poorOffset != sample.poorOffset || previous?.source != sample.source || first == nil {
                first = now
            }
            return first.map { now - $0 >= .seconds(10) } ?? false
        }
    }
}

/// Only inspect bounded portions of this player's private logs. Never follow symlinks, scan a
/// user's global temporary folder or copy diagnostic output (which can contain addresses) into UI.
public final class MoonlightDiagnostics: Sendable {
    public let directory: URL

    /// On macOS Moonlight 6.2.0 ignores TMPDIR for logs unless portable mode is enabled.
    /// Give each invocation a unique cwd but share its pairing identity with the same operator.
    public init(profile: URL? = nil, metal: Bool = false) throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "desk-player-\(UUID().uuidString)")
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        do {
            if let profile {
                try manager.createDirectory(at: profile, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
                var info = stat()
                guard lstat(profile.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                      LocalSecretStorage.restrictPermissions(atPath: profile.path, mode: 0o700) else {
                    throw DeskError.response("无法安全打开播放器配对目录。")
                }
                let ini = profile.appending(path: "Moonlight.ini")
                if lstat(ini.path, &info) == 0 {
                    guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                          LocalSecretStorage.restrictPermissions(atPath: ini.path, mode: 0o600) else {
                        throw DeskError.response("播放器配对文件权限异常。")
                    }
                } else if errno != ENOENT {
                    throw DeskError.response("无法检查播放器配对文件。")
                } else {
                    // The remote desktop always uses an absolute pointer. Do not delay
                    // every stream to show Moonlight's game-specific configuration tips.
                    // Runtime connection warnings and errors remain enabled.
                    let prefs = Data("[General]\nmdns=false\nconfwarnings=false\n".utf8)
                    try prefs.write(to: ini, options: .withoutOverwriting)
                    guard LocalSecretStorage.restrictPermissions(atPath: ini.path, mode: 0o600) else {
                        throw DeskError.response("无法保护播放器配对文件。")
                    }
                }
                let settings = directory.appending(path: "moonlight-stream.com")
                if metal {
                    // Moonlight 6.2 selects Vulkan for RS_AUTO. RS_METAL (2) is a
                    // portable preference, not a VT_FORCE_METAL=1 environment override.
                    // Only the stream gets a snapshot. Pair/list still use the shared profile.
                    let fd = open(ini.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
                    guard fd >= 0 else { throw DeskError.response("无法打开播放器配置。") }
                    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                    defer { try? file.close() }
                    let limit = 8 * 1024 * 1024
                    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                          info.st_nlink == 1, info.st_size <= limit,
                          let data = try file.read(upToCount: limit + 1), data.count == info.st_size,
                          let text = String(data: data, encoding: .utf8) else {
                        throw DeskError.response("无法读取播放器配置。")
                    }
                    var general = false
                    var found = false
                    var lines: [String] = []
                    for line in text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
                        let key = line.trimmingCharacters(in: .whitespaces)
                        if key.hasPrefix("[") { general = key == "[General]" }
                        if general && key.hasPrefix("renderer=") { continue }
                        lines.append(line)
                        if key == "[General]" { lines.append("renderer=2"); found = true }
                    }
                    if !found { lines.insert("[General]\nrenderer=2", at: 0) }
                    try manager.createDirectory(at: settings, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
                    let snapshot = settings.appending(path: "Moonlight.ini")
                    try Data(lines.joined(separator: "\n").utf8).write(to: snapshot, options: .withoutOverwriting)
                    guard LocalSecretStorage.restrictPermissions(atPath: snapshot.path, mode: 0o600) else {
                        throw DeskError.response("无法保护临时播放器配置。")
                    }
                } else {
                    try manager.createSymbolicLink(at: settings, withDestinationURL: profile)
                }
            }
            try Data().write(to: directory.appending(path: "portable.dat"), options: .withoutOverwriting)
        } catch {
            try? manager.removeItem(at: directory)
            throw error
        }
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    /// A concurrent Moonlight process may create a second identity if the first
    /// process has not persisted its keys. This is a scheduling hint only. Only
    /// an authenticated Desktop listing is proof of a usable pairing.
    public static func canCheckPairing(in profile: URL, requireHost: Bool) -> Bool {
        let directory = open(profile.path, O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { return false }
        defer { close(directory) }
        let fd = openat(directory, "Moonlight.ini", O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return false }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1, info.st_uid == geteuid(), info.st_size > 0,
              let data = try? file.read(upToCount: 262144) else { return false }
        var general = false, hosts = false, cert = false, key = false, id = false
        for line in data.split(whereSeparator: { $0 == 10 || $0 == 13 }) {
            if line.first == 91 {
                general = line.elementsEqual("[General]".utf8)
                hosts = line.elementsEqual("[hosts]".utf8)
            } else if line.last != 61 {
                if general {
                    cert = cert || line.starts(with: "certificate=".utf8)
                    key = key || line.starts(with: "key=".utf8)
                    id = id || line.starts(with: "uniqueid=".utf8)
                    if !requireHost && cert && key && id { return true }
                } else if hosts && cert && key && id, let end = line.firstIndex(of: 61),
                          line[..<end].suffix(8).elementsEqual("\\srvcert".utf8),
                          !line[(end + 1)...].elementsEqual("@ByteArray()".utf8) {
                    return true
                }
            }
        }
        return false
    }

    public func read(after state: MoonlightVideoState) -> MoonlightVideoState {
        sample(after: state).state
    }

    private func withLog(_ read: (FileHandle, stat) -> Void) {
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in entries.filter({ $0.hasPrefix("Moonlight-") && $0.hasSuffix(".log") }).sorted().suffix(4).reversed() {
            let fd = open(directory.appending(path: name).path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard fd >= 0 else { continue }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? file.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_nlink == 1, info.st_uid == geteuid() else { continue }
            read(file, info)
            return
        }
    }

    /// Consume complete new lines once. During loss Moonlight can emit more than 64 KiB
    /// between checks. Replaying a moving tail would forget a still-active POOR transition.
    public struct Cursor: Sendable {
        fileprivate var offset: Int64 = 0
        fileprivate var source: UInt64?
        fileprivate var sample = MoonlightSample()
        fileprivate var milestones = PlayerMilestones()
        /// Connection phases seen in this launch's log, in order (ConnectPhases.controller names).
        public fileprivate(set) var reached: [String] = []
        public init() {}
    }

    public func poll(_ cursor: inout Cursor) -> MoonlightSample {
        var success = false
        withLog { file, info in
            let limit: Int64 = 262144
            if cursor.source != info.st_ino || info.st_size < cursor.offset {
                let reached = cursor.reached
                cursor = Cursor()
                cursor.reached = reached
                cursor.source = info.st_ino
            }
            let remaining = info.st_size - cursor.offset
            if remaining == 0 { success = true; return }
            let offset = max(cursor.offset, info.st_size - limit)
            guard (try? file.seek(toOffset: UInt64(offset))) != nil,
                  let data = try? file.read(upToCount: Int(info.st_size - offset)) else { return }
            var start = 0
            if offset > cursor.offset {
                // A lost range may include a recovery event. Never infer sustained loss across a gap.
                cursor.sample = MoonlightSample(after: cursor.sample.state)
                start = (data.firstIndex(of: 10) ?? (data.count - 1)) + 1
            }
            if let end = data.lastIndex(of: 10), end >= start {
                let text = String(decoding: data[start...end], as: UTF8.self)
                cursor.sample.ingest(text, offset: offset + Int64(start), inode: info.st_ino, contiguous: true)
                for phase in cursor.milestones.read(text: text) where !cursor.reached.contains(phase) {
                    cursor.reached.append(phase)
                }
                cursor.offset = offset + Int64(end + 1)
            }
            success = true
        }
        if !success { cursor.sample = MoonlightSample(after: cursor.sample.state) }
        return cursor.sample
    }

    public func sample(after state: MoonlightVideoState) -> MoonlightSample {
        var result = MoonlightSample(after: state)
        withLog { file, info in
            let limit = 65536
            if let data = try? file.read(upToCount: limit) {
                result.ingest(String(decoding: data, as: UTF8.self), offset: 0, inode: info.st_ino)
            }
            if info.st_size > limit {
                let start = info.st_size - Int64(limit)
                guard (try? file.seek(toOffset: UInt64(start))) != nil else { return }
                if let tail = try? file.read(upToCount: limit) {
                    result.ingest(String(decoding: tail, as: UTF8.self), offset: start, inode: info.st_ino)
                }
            }
        }
        return result
    }
}
#endif
