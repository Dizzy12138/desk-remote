#if os(macOS)
import Foundation

extension DeskAPI {
    /// Old servers ignore the transport header. Do not consume a one-time password or acquire a mesh lease there.
    public func requireRTCServer() async throws {
        struct Status: Decodable {
            struct Features: Decodable {
                let rtcLab, rtc, directOnly, relayAllowed, leaseScopedAccess: Bool?
            }
            let capabilities: Features?
        }
        let response: Status = try await requestURL(baseURL.appending(path: "v1/public/status"), timeout: 4)
        guard let caps = response.capabilities, (!RTCBuild.lab || caps.rtcLab == true), caps.rtc == true, caps.directOnly == true,
              caps.relayAllowed == false, caps.leaseScopedAccess == true else {
            throw DeskError.response("当前协调服务尚未支持 2.0 视频直连，请使用已升级的服务。")
        }
    }
}

public enum RTCBuild {
    #if DESK_RTC_LAB
    public static let lab = true
    public static let supportName = "DeskRemoteRTC2Lab"
    public static let agentLabel = "local.deskremote.rtc2lab.agent"
    public static let application = "Desk Remote Lab.app"
    #else
    public static let lab = false
    public static let supportName = "DeskRemote"
    public static let agentLabel = "local.deskremote.agent"
    public static let application = "Desk Remote.app"
    #endif
    public static var supportDirectory: URL {
        URL.applicationSupportDirectory.appending(path: supportName)
    }
    public static var enabled: Bool {
        #if DESK_RTC2
        true
        #else
        false
        #endif
    }
    public static var executable: URL {
        let main = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        let directory = main.deletingLastPathComponent()
        // LaunchAgent is copied to Application Support. Never load a media binary from that directory.
        if directory.lastPathComponent == supportName {
            return URL(fileURLWithPath: "/Applications/\(application)/Contents/MacOS/DeskRTC")
        }
        let bin = directory.lastPathComponent == "Resources"
            ? directory.deletingLastPathComponent().appending(path: "MacOS") : directory
        return bin.appending(path: "DeskRTC")
    }
}

/// One isolated media process per approved lease. Credentials never enter its argv, environment or SDP.
public actor RTCSession {
    struct Progress {
        private(set) var localUDP = false, remoteUDP = false, remoteSDP = false
        private(set) var localMapping = false, remoteMapping = false

        mutating func observe(kind: String, value: String, local: Bool) {
            if !local && (kind == "offer" || kind == "answer") { remoteSDP = true }
            guard kind == "ice" else { return }
            let fields = value.lowercased().split(separator: " ")
            guard fields.count >= 8, fields[2] == "udp", fields[6] == "typ",
                  ["host", "srflx", "prflx"].contains(fields[7]) else { return }
            if local {
                localUDP = true
                localMapping = localMapping || fields[7] != "host"
            } else {
                remoteUDP = true
                remoteMapping = remoteMapping || fields[7] != "host"
            }
        }

        func failure(connected: Bool, path: PathFacts = PathFacts()) -> String {
            if connected { return "直连已建立，但没有收到首帧。请检查被控端的录屏授权和显示器状态。" }
            if !remoteSDP { return "未收到对方的串流应答，请确认对方仍在线。" }
            if !localUDP || !remoteUDP { return "未收到完整的 UDP 地址，请检查双方网络。" }
            let hint = "请检查代理、UDP 限制或尝试手机热点。"
            if !localMapping || !remoteMapping {
                let side = localMapping ? "对方" : remoteMapping ? "本机" : "双方"
                return "直连失败，未发现" + side + "的公网映射。" + hint
            }
            return "已交换公网映射，但 UDP 无法直连。" + (path.advice ?? hint)
        }
    }
    /// Counts the media process reports while it is not connected. Only known names with plain numbers are kept.
    struct PathFacts {
        static let names = ["held", "refused", "opened", "shortened", "heard", "waiting", "varies", "inside", "stun_errors", "sent", "seen", "answered"]
        private(set) var values = [String: Int]()
        mutating func read(_ line: String) {
            guard line.hasPrefix("path ") else { return }
            var found = [String: Int]()
            for word in line.dropFirst(5).split(separator: " ") {
                let pair = word.split(separator: "=", maxSplits: 1).map(String.init)
                if pair.count == 2, Self.names.contains(pair[0]), let n = Int(pair[1]), (-1...1_000_000).contains(n) {
                    found[pair[0]] = n
                }
            }
            if !found.isEmpty { values = found }
        }
        var summary: String {
            Self.names.compactMap { name in values[name].map { "\(name)=\($0)" } }.joined(separator: " ")
        }
        var advice: String? {
            if values["varies"] == 1 { return "本机所在网络会不断更换出口端口，不利于直连，请换一个网络或尝试手机热点。" }
            if values["inside"] == 1 { return "本机只查到内网地址，对方无法使用，请尝试手机热点。" }
            return nil
        }
    }
    private var path = PathFacts()
    // Never persist raw ScreenCaptureKit messages, which may contain private metadata.
    struct CaptureDiagnostics {
        private(set) var state = "pending"
        private(set) var readyMS = -1
        mutating func read(_ line: String) {
            if line.hasPrefix("capture_ready_ms="), state == "pending",
               let ms = Int(line.dropFirst("capture_ready_ms=".count)), (0...3600000).contains(ms) {
                readyMS = ms
                state = "ready"
            } else if line.hasPrefix("capture:") { state = "start_failed" }
            else if line.hasPrefix("capture stopped") { state = "stopped" }
            else if line == "capture configuration failed" { state = "configuration_failed" }
            else if line == "no display" || line == "display unavailable" { state = "no_display" }
        }
        var summary: String { "capture=\(state) capture_ready_ms=\(readyMS)" }
    }
    private var capture = CaptureDiagnostics()
    struct Presentation {
        private var previous: Int?
        private var elapsed = 0, frames = 0, worst = 0, replaced = 0
        private(set) var first = -1

        mutating func read(_ line: String) {
            guard line.hasPrefix("first_present_ms=") || line.hasPrefix("t_ms=") else { return }
            var fields = [String: Int]()
            for word in line.split(separator: " ") {
                let pair = word.split(separator: "=", maxSplits: 1)
                if pair.count == 2, let n = Int(pair[1]), (0...Int(Int32.max)).contains(n) {
                    fields[String(pair[0])] = n
                }
            }
            if let value = fields["first_present_ms"], first < 0 { first = value; return }
            guard first >= 0, let t = fields["t_ms"], t >= first,
                  let count = fields["presented"], let gap = fields["gap_ms"] else { return }
            worst = max(worst, gap)
            guard let last = previous else { previous = t; return }
            guard t > last else { return }
            previous = t
            elapsed += t - last
            frames += count
            replaced += fields["replaced"] ?? 0
        }

        var summary: String {
            "first_ms=\(first) sample_ms=\(elapsed) presented=\(frames) max_gap_ms=\(worst) replaced=\(replaced)"
        }
    }
    private var presentation = Presentation()
    private var progress = Progress()
    private struct Signal: Codable, Sendable { let kind: String; let value: String }
    private struct Reply: Decodable { let sent: Int; let messages: [Signal] }
    private let process = Process()
    private let input = Pipe()
    private var tasks = [Task<Void, Never>]()
    private var outgoing = [Signal]()
    private var stopped = false
    private var connected = false
    private var rendered = false
    private(set) var inputReady = false
    private var problem: String?
    public init() {}
    #if DEBUG
    private var testHelper: URL?
    init(testWindowHelper: URL) { testHelper = testWindowHelper }
    #endif

    // A blocking read on Foundation's shared async file queue can starve the other pipe.
    // Give each direction a separate reader, and yield complete lines immediately.
    private nonisolated static func lines(_ handle: FileHandle) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { stream in
            DispatchQueue.global(qos: .userInitiated).async {
                var pending = Data()
                do {
                    while true {
                        let data = handle.availableData
                        if data.isEmpty { break }
                        pending.append(data)
                        while let index = pending.firstIndex(of: 10) {
                            let line = String(decoding: pending[..<index], as: UTF8.self)
                            pending.removeSubrange(...index)
                            if case .terminated = stream.yield(line) { return }
                        }
                        if pending.count > 65536 { throw DeskError.response("串流信令过长。") }
                    }
                    stream.finish()
                } catch { stream.finish(throwing: error) }
            }
        }
    }

    public func stop() {
        guard !stopped else { return }
        stopped = true
        tasks.forEach { $0.cancel() }
        tasks.removeAll()
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
    }

    /// `trustable` identifies the controller for the host's "always allow" choice; nil means ask every time.
    public func run(api: DeskAPI, lease: String, host: Bool, fileMB: Int? = nil,
                    stun: [String]? = nil, trustable: String? = nil,
                    onFrame: @escaping @Sendable () async -> Void = {}) async throws {
        guard !stopped, UUID(uuidString: lease) != nil, !process.isRunning else { throw CancellationError() }
        let output = Pipe(), diagnostics = Pipe()
        process.executableURL = RTCBuild.executable
        process.arguments = [host ? "host" : "view", "session"]
        #if DEBUG
        if let testHelper {
            process.executableURL = testHelper
            process.arguments = host ? ["window", "30"] : ["view", "session"]
        }
        #endif
        process.environment = ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin"]
        if RTCBuild.lab { process.environment?["DESK_LAB_DISCOVERY"] = "1" }
        if let fileMB, (1...102400).contains(fileMB) { process.environment?["DESK_FILE_MB"] = String(fileMB) }
        if let stun, !stun.isEmpty { process.environment?["DESK_STUN"] = stun.joined(separator: ",") }
        if host, let trustable { process.environment?["DESK_TRUSTABLE"] = trustable }
        if !host {
            process.environment?["DESK_QUALITY"] = String(UserDefaults.standard.integer(forKey: "rtcQuality"))
        }
        process.standardInput = input
        process.standardOutput = output
        process.standardError = diagnostics
        try Task.checkCancellation()
        try process.run()
        // A close during ICE gathering must not terminate the parent on a write to a closed pipe.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        defer {
            stop()
            if RTCBuild.lab {
                let role = host ? "host" : "controller"
                let line = ConnectPhases.prefix + "role=\(role) session=\(ConnectPhases.sessionTag(lease)) "
                    + "ice=\(connected) peer_sdp=\(progress.remoteSDP) local_mapping=\(progress.localMapping) "
                    + "peer_mapping=\(progress.remoteMapping) input_ready=\(inputReady) " + presentation.summary
                    + (host ? " " + capture.summary : "") + (path.values.isEmpty ? "" : " " + path.summary)
                try? ConnectTimingLog.append(line, to: RTCBuild.supportDirectory.appending(path: "rtc-\(role).log"))
            }
        }
        tasks.append(Task {
            do {
                for try await line in Self.lines(output.fileHandleForReading) {
                    guard !stopped else { return }
                    guard outgoing.count < 65 else { throw DeskError.response("直连候选地址过多。") }
                    let message = try JSONDecoder().decode(Signal.self, from: Data(line.utf8))
                    progress.observe(kind: message.kind, value: message.value, local: true)
                    outgoing.append(message)
                }
            } catch { problem = "串流组件返回了无效的协商数据。" }
        })
        tasks.append(Task {
            do {
                for try await line in Self.lines(diagnostics.fileHandleForReading) {
                    guard !stopped else { return }
                    path.read(line)
                    if RTCBuild.lab {
                        if host { capture.read(line) } else { presentation.read(line) }
                    }
                    if line == "P2P failed" { problem = progress.failure(connected: false, path: path) }
                    if line == "input_channel_ready" { inputReady = true }
                    if line.hasPrefix("ice=") { connected = true }
                    if line.hasPrefix("first_present_ms="), !rendered {
                        rendered = true
                        await onFrame()
                    }
                    if line.hasPrefix("capture:") || line.hasPrefix("capture stopped") {
                        problem = "无法采集屏幕，请在被控 Mac 上检查 Desk Remote 的录屏授权。"
                    }
                }
            } catch { return }
        })
        let endpoint = api.baseURL.appending(path: "v1/\(host ? "host" : "controller")/sessions/\(lease)/rtc")
        let start = ContinuousClock.now
        var sent = 0, received = 0, failures = 0
        while !stopped && process.isRunning {
            try Task.checkCancellation()
            if let problem { throw DeskError.response(problem) }
            let elapsed = start.duration(to: .now)
            if elapsed > .seconds(18), !connected || (!host && !rendered) {
                throw DeskError.response(progress.failure(connected: connected, path: path))
            }
            // ICE gathering is short-lived. The existing lease watchdog and SSE supervise ongoing sessions.
            if elapsed < .seconds(20) || sent < outgoing.count {
                let batch = outgoing.dropFirst(sent).map { ["kind": $0.kind, "value": $0.value] }
                do {
                    let reply: Reply = try await api.requestURL(endpoint, method: "POST",
                        body: ["offset": sent, "after": received, "messages": batch], timeout: 4)
                    guard !stopped, !Task.isCancelled, process.isRunning else { break }
                    guard reply.sent == sent + batch.count, received + reply.messages.count <= 65 else {
                        throw DeskError.response("串流协商序号不一致。")
                    }
                    sent = reply.sent
                    for message in reply.messages {
                        progress.observe(kind: message.kind, value: message.value, local: false)
                        try input.fileHandleForWriting.write(contentsOf: JSONEncoder().encode(message) + Data([10]))
                        received += 1
                    }
                    failures = 0
                } catch where stopped || Task.isCancelled {
                    // A concurrent local disconnect can delete the lease before the last poll returns.
                    return
                } catch is URLError where failures < 2 {
                    failures += 1
                }
            }
            if sent < outgoing.count { continue }
            try await Task.sleep(for: .milliseconds(connected ? 500 : elapsed < .seconds(2) ? 35 : 90))
        }
        if !stopped && !Task.isCancelled {
            if let problem { throw DeskError.response(problem) }
            if !process.isRunning && process.terminationStatus != 0 {
                throw DeskError.response("直连串流已停止，请检查双方网络和被控 Mac 的录屏权限。")
            }
        }
    }
}
#endif
