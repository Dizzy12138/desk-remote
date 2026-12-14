import CryptoKit
import Foundation

/// Phase names shared with the Windows client (Sources/DeskWindows/ConnectTiming.cs) and
/// scripts/interop/connect-timing.py. Controller phases are measured from the connect click,
/// host phases from the session-start event.
public enum ConnectPhases {
    public static let prefix = "DESK-TIMING "

    /// network: managed network ready, before the lease request. lease: authorization granted (after consent).
    /// direct: first direct-path check passed. paired: pairing confirmed or skipped (note "pairing").
    /// player: player process launched. rtsp: the player started its RTSP handshake. packet: first video
    /// packet. frame: the player reported rendered frames while the stream was live. input: the player
    /// started its input stream (its last connection stage).
    public static let controller = ["network", "lease", "direct", "paired", "player", "rtsp", "packet", "frame", "input"]

    /// Recorded by the Windows host; listed here so both sides keep one schema.
    public static let host = ["event", "sunshine", "pin", "reprobe", "launch", "rtsp", "connected", "encoder"]

    /// Correlates both sides without writing the lease id: first 8 hex digits of its SHA-256.
    public static func sessionTag(_ lease: String?) -> String {
        guard let lease, !lease.isEmpty else { return "" }
        let normalized = lease.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return SHA256.hash(data: Data(normalized.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
    }
}

/// Monotonic milestones of one connection. Each phase keeps its first time. The summary is produced once.
public struct ConnectTimeline: Sendable {
    public let role: String
    public let os: String
    private let origin: ContinuousClock.Instant
    private let order: [String]
    private var marks: [String: Int] = [:]
    private var notes: [String: String] = [:]
    public private(set) var session = ""
    public private(set) var finished = false

    public init(role: String = "controller", os: String = "mac", origin: ContinuousClock.Instant = .now) {
        self.role = role == "host" ? "host" : "controller"
        self.os = os
        self.origin = origin
        order = role == "host" ? ConnectPhases.host : ConnectPhases.controller
    }

    public func elapsedMs(at now: ContinuousClock.Instant = .now) -> Int {
        guard now > origin else { return 0 }
        let duration = now - origin
        return Int(duration.components.seconds) * 1000 + Int(duration.components.attoseconds / 1_000_000_000_000_000)
    }

    public mutating func bind(lease: String?) {
        if session.isEmpty { session = ConnectPhases.sessionTag(lease) }
    }

    /// Records a phase. Returns false for an unknown or already recorded phase, or after the summary.
    @discardableResult
    public mutating func mark(_ phase: String, at now: ContinuousClock.Instant = .now) -> Bool {
        guard !finished, order.contains(phase), marks[phase] == nil else { return false }
        marks[phase] = elapsedMs(at: now)
        return true
    }

    public subscript(phase: String) -> Int? { marks[phase] }

    /// Notes use a short fixed vocabulary (warm, pin, skipped…), never free text that could carry an address.
    public mutating func note(_ key: String, _ value: String) {
        guard !finished, Self.word(key, extra: ""), Self.word(value, extra: "-.") else { return }
        notes[key] = value
    }

    private static func word(_ text: String, extra: String) -> Bool {
        (1...32).contains(text.utf8.count) && text.unicodeScalars.allSatisfy {
            ($0.isASCII && CharacterSet.alphanumerics.contains($0)) || extra.unicodeScalars.contains($0)
        }
    }

    /// Freezes the timeline and returns its one-line summary; nil when it was already finished.
    public mutating func finish(_ outcome: String, at now: ContinuousClock.Instant = .now) -> String? {
        guard !finished, Self.word(outcome, extra: "-.") else { return nil }
        finished = true
        // Keys and values are validated words, phase names and numbers: no escaping needed.
        var fields = ["\"v\":1", "\"role\":\"\(role)\"", "\"os\":\"\(Self.word(os, extra: "-.") ? os : "unknown")\"",
                      "\"session\":\"\(session)\"", "\"outcome\":\"\(outcome)\"", "\"totalMs\":\(elapsedMs(at: now))"]
        fields.append("\"phases\":{" + order.compactMap { phase in marks[phase].map { "\"\(phase)\":\($0)" } }
            .joined(separator: ",") + "}")
        if !notes.isEmpty {
            fields.append("\"notes\":{" + notes.keys.sorted().map { "\"\($0)\":\"\(notes[$0]!)\"" }
                .joined(separator: ",") + "}")
        }
        return ConnectPhases.prefix + "{" + fields.joined(separator: ",") + "}"
    }
}

/// Moonlight 6.2 (moonlight-common-c) connection milestones in its log lines.
public struct PlayerMilestones: Sendable {
    private var global = false
    private var packet = false
    public init() {}

    /// The controller phase a log line proves, or nil.
    public mutating func read(_ line: Substring) -> String? {
        if line.contains("Global video stats") { global = true; return nil }
        if line.contains("Starting video stream...") { global = false }
        if line.contains("Starting RTSP handshake") { return "rtsp" }
        if line.contains("Starting input stream") { return "input" }
        if line.contains("Received first video packet after ") { packet = true; return "packet" }
        // The test decoder before the stream and the end-of-stream summary print the same statistic.
        // Only a live one after the first packet shows a rendered frame.
        guard !global, packet, let range = line.range(of: "Rendering frame rate: ") else { return nil }
        let fields = line[range.upperBound...].split(separator: " ")
        guard fields.count >= 2, fields[1] == "FPS", fields[0].count <= 12,
              fields[0].utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }),
              let fps = Double(fields[0]), fps.isFinite, fps > 0 else { return nil }
        return "frame"
    }

    public mutating func read(text: String) -> [String] {
        text.split(whereSeparator: \.isNewline).compactMap { read($0) }
    }
}

/// A bounded file of summary lines for "复制诊断" and the measurement scripts.
public enum ConnectTimingLog {
    public static let keep = 40

    public static func append(_ line: String, to url: URL, keep: Int = ConnectTimingLog.keep) throws {
        guard line.hasPrefix(ConnectPhases.prefix), !line.contains(where: \.isNewline) else { return }
        var lines = tail(url, count: max(0, keep - 1))
        lines.append(line)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url, options: .atomic)
    }

    public static func tail(_ url: URL, count: Int) -> [String] {
        guard count > 0, let data = try? Data(contentsOf: url), data.count <= 1_048_576 else { return [] }
        let lines = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
            .map(String.init).filter { $0.hasPrefix(ConnectPhases.prefix) }
        return Array(lines.suffix(count))
    }
}
