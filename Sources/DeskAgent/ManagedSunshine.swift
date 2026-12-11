import CoreGraphics
import Darwin
import DeskCore
import Foundation
import Security

final class ManagedSunshine {
    private struct Pairings: Decodable {
        struct Request: Decodable {
            let id: String
            let address: String
        }
        let pairings: [Request]
    }
    private struct PairResult: Decodable { let status: Bool }

    private let directory: URL
    private var process: Process?
    /// Lease and PIN of the last accepted pairing: a mobile Moonlight may pair again with a new PIN in the same lease.
    private var lastPairedKey: String?
    private var startupLogOffset: UInt64 = 0
    private var captureIssue: DeskHostIssue? = .starting
    /// Hardware encoders the running Sunshine reported (h264, hevc, av1), sent with heartbeats.
    private(set) var encoders: [String] = []
    private(set) var currentDisplayIndex: Int = 0

    init(directory: URL) {
        self.directory = directory
    }

    func switchDisplay(index: Int) async throws {
        guard index >= 0, index != currentDisplayIndex else { return }
        currentDisplayIndex = index
        if running {
            await stop()
            try await start(displayIndex: index)
        }
    }

    func start(displayIndex: Int? = nil) async throws {
        if let displayIndex { currentDisplayIndex = max(0, displayIndex) }
        guard process?.isRunning != true else { return }
        guard let binary = MacTools.application("Sunshine") else {
            throw DeskError.response("缺少 Sunshine，请安装包含串流组件的 Desk Remote 安装包。")
        }
        // Keep the managed instance separate from any user-configured Sunshine instance.
        if await DeskAPI.sunshineReady() {
            throw DeskError.response("串流端口已被其他 Sunshine 实例占用。")
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let config = file("sunshine.conf")
        var definitions = [
            "origin_web_ui_allowed = pc", "upnp = disabled", "system_tray = disabled",
            "address_family = ipv4", "lan_encryption_mode = 2", "wan_encryption_mode = 2",
            "credentials_file = \(file("credentials.json").path)", "file_state = \(file("state.json").path)",
            "file_apps = \(file("apps.json").path)", "log_path = \(file("sunshine.log").path)",
            "cert = \(file("cert.pem").path)", "pkey = \(file("key.pem").path)",
        ]
        // Sunshine on macOS selects a display by its CGDirectDisplayID, not by position; the server speaks in
        // positions of CGGetActiveDisplayList (index 0 is the main display, Sunshine's default).
        if currentDisplayIndex > 0, let displayID = Self.displayID(atIndex: currentDisplayIndex) {
            definitions.append("output_name = \(displayID)")
        }
        try Data((definitions.joined(separator: "\n") + "\n").utf8).write(to: config, options: .atomic)
        let desktop = Data(#"{"env":{},"apps":[{"name":"Desktop","exclude-global-prep-cmd":true}]}"#.utf8)
        try desktop.write(to: file("apps.json"), options: .atomic)

        let passwordFile = file("local-password")
        if !FileManager.default.fileExists(atPath: passwordFile.path) {
            let password = [UUID(), UUID()].map(\.uuidString).joined()
            try Data(password.utf8).write(to: passwordFile, options: .atomic)
        }
        if !FileManager.default.fileExists(atPath: file("credentials.json").path) {
            let password = try String(contentsOf: passwordFile, encoding: .utf8)
            let command = try await MacTools.run(binary, [config.path, "--creds", "desk-local", password])
            guard command.status == 0, FileManager.default.fileExists(atPath: file("credentials.json").path) else {
                throw DeskError.response("无法创建本机串流服务凭据。")
            }
        }

        startupLogOffset = (try? file("sunshine.log").resourceValues(forKeys: [.fileSizeKey]).fileSize)
            .flatMap(UInt64.init(exactly:)) ?? 0
        captureIssue = .starting
        encoders = []
        let host = Process()
        host.executableURL = binary
        host.arguments = [config.path]
        host.environment = MacTools.cleanEnvironment
        host.standardOutput = FileHandle.nullDevice
        host.standardError = FileHandle.nullDevice
        try host.run()
        process = host
    }

    var running: Bool { process?.isRunning == true }

    func stop() async {
        guard let process, process.isRunning else { return }
        process.terminate()
        let deadline = ContinuousClock.now + .seconds(2)
        while process.isRunning && ContinuousClock.now < deadline && !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(100))
        }
        // A Sunshine that ignores SIGTERM would keep the stream ports, and `start` would then neither restart it
        // (still running) nor apply a display switch.
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
            for _ in 0..<10 where process.isRunning {
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    /// The CGDirectDisplayID at `index` in the active display list (the order the agent reports displays in).
    private static func displayID(atIndex index: Int) -> CGDirectDisplayID? {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return nil }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success, index >= 0, index < Int(count) else { return nil }
        return ids[index]
    }

    func issue() async -> DeskHostIssue? {
        if process != nil, let log = try? FileHandle(forReadingFrom: file("sunshine.log")) {
            defer { try? log.close() }
            if let size = try? log.seekToEnd() {
                if size < startupLogOffset {
                    startupLogOffset = 0
                    captureIssue = .starting
                }
                let window = min(size - startupLogOffset, 65_536)
                if window > 0, (try? log.seek(toOffset: size - window)) != nil,
                   let bytes = try? log.read(upToCount: Int(window)) {
                    for line in String(decoding: bytes, as: UTF8.self).split(whereSeparator: \.isNewline) {
                        if line.contains("No screen capture permission") {
                            captureIssue = .capturePermission
                        } else if line.contains("Found H.264 encoder:") {
                            captureIssue = nil
                            if !encoders.contains("h264") { encoders.append("h264") }
                        } else if line.contains("Found HEVC encoder:") {
                            if !encoders.contains("hevc") { encoders.append("hevc") }
                        } else if line.contains("Found AV1 encoder:") {
                            if !encoders.contains("av1") { encoders.append("av1") }
                        } else if captureIssue != .capturePermission &&
                                  (line.contains("Unable to find display or encoder") || line.contains("Video failed to find working encoder")) {
                            captureIssue = .capture
                        }
                    }
                }
            }
        }
        if let captureIssue, captureIssue != .starting { return captureIssue }
        guard running else { return .stream }
        if captureIssue == .starting { return .starting }
        return await DeskAPI.sunshineReady() ? nil : .stream
    }

    /// Accepts the pending Sunshine pairing from `job.source` with `job.pin`. Returns true when this lease+PIN is
    /// paired (now or earlier) or can never be (invalid job), false while Sunshine has no matching request yet.
    @discardableResult
    func handle(_ job: PairingJob) async throws -> Bool {
        let key = "\(job.lease):\(job.pin)"
        guard isTailnetIPv4(job.source), job.pin.utf8.count == 4,
              job.pin.utf8.allSatisfy({ (48...57).contains($0) }) else { return true }
        guard lastPairedKey != key else { return true }
        guard running else { return false }
        let certificate = try String(contentsOf: file("cert.pem"), encoding: .utf8)
        let pem = certificate.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("-----") }.joined()
        guard let certData = Data(base64Encoded: pem) else { throw DeskError.response("本机串流证书无效。") }
        let password = try String(contentsOf: file("local-password"), encoding: .utf8)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 12
        let connection = URLSession(configuration: config, delegate: LocalCertificate(certData), delegateQueue: nil)
        defer { connection.finishTasksAndInvalidate() }
        var request = URLRequest(url: URL(string: "https://127.0.0.1:47990/api/pin")!)
        let credentials = Data("desk-local:\(password)".utf8).base64EncodedString()
        request.setValue("Basic \(credentials)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await connection.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw DeskError.response("本机串流配对接口不可用。")
        }
        let pending = try JSONDecoder().decode(Pairings.self, from: data).pairings
            .filter { $0.address == job.source || $0.address == "::ffff:\(job.source)" }
        guard pending.count == 1, let selected = pending.first else { return false }
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode([
            "pairing_id": selected.id, "pin": job.pin, "name": "Desk Remote \(job.source)",
        ])
        let (result, answer) = try await connection.data(for: request)
        if (answer as? HTTPURLResponse)?.statusCode == 200,
           (try? JSONDecoder().decode(PairResult.self, from: result))?.status == true {
            lastPairedKey = key
            return true
        }
        return false
    }

    private func file(_ name: String) -> URL { directory.appending(path: name) }
}

private final class LocalCertificate: NSObject, URLSessionTaskDelegate {
    let expected: Data

    init(_ expected: Data) { self.expected = expected }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        if space.host == "127.0.0.1", space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = space.serverTrust, let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
           let leaf = chain.first, SecCertificateCopyData(leaf) as Data == expected {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
