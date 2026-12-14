import Foundation

#if os(macOS)
// `Process` and the bundled tailscale/Moonlight helpers only exist on macOS; iOS builds use the API client alone.
public enum MacTools {
    public static func application(_ name: String) -> URL? {
        let bundleVendor = Bundle.main.resourceURL?.appending(path: "Vendor")
        let applications = URL(fileURLWithPath: "/Applications")
        let installedVendor = applications.appending(path: "Desk Remote.app/Contents/Resources/Vendor")
        let directories = [bundleVendor, installedVendor, applications, URL.homeDirectory.appending(path: "Applications")]
            .compactMap { $0 }
        return directories.lazy.compactMap { directory in
            Bundle(url: directory.appending(path: "\(name).app"))?.executableURL
        }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    public static func run(_ executable: URL, _ arguments: [String], timeout: Int = 20,
                           environment: [String: String] = [:], workingDirectory: URL? = nil, includeErrorOutput: Bool = false) async throws -> (status: Int32, data: Data) {
        let directory = FileManager.default.temporaryDirectory.appending(path: "desk-tool-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = directory.appending(path: "output")
        guard FileManager.default.createFile(atPath: output.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw DeskError.response("无法创建进程输出文件。")
        }
        let handle = try FileHandle(forWritingTo: output)
        defer { try? handle.close() }
        let process = Process()
        process.executableURL = executable
        if let workingDirectory { process.currentDirectoryURL = workingDirectory }
        process.arguments = arguments
        process.environment = cleanEnvironment.merging(environment) { _, replacement in replacement }
        process.standardOutput = handle
        process.standardError = includeErrorOutput ? handle : FileHandle.nullDevice
        try Task.checkCancellation()
        // Install before launch so even an immediate CLI exit wakes the probe.
        let (exit, signal) = AsyncStream<Void>.makeStream()
        process.terminationHandler = { _ in signal.finish() }
        try process.run()
        defer {
            if process.isRunning {
                process.terminate()
                Task {
                    try? await Task.sleep(for: .seconds(2))
                    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                }
            }
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { for await _ in exit {} }
            group.addTask {
                try await Task.sleep(for: .seconds(timeout))
                throw DeskError.response("连接组件响应超时。")
            }
            defer { group.cancelAll() }
            try await group.next()
        }
        try Task.checkCancellation()
        guard !process.isRunning else { throw DeskError.response("连接组件响应超时。") }
        let reader = try FileHandle(forReadingFrom: output)
        defer { try? reader.close() }
        return (process.terminationStatus, try reader.read(upToCount: 4_194_304) ?? Data())
    }

    public static var cleanEnvironment: [String: String] {
        ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DESK_") }
    }
}

public enum ManagedNetwork {
    public static let executable = URL(fileURLWithPath: "/Library/PrivilegedHelperTools/local.deskremote.tailscale")
    public static let socketArgument = "--socket=/Library/Application Support/DeskRemoteNetwork/socket/tailscaled.sock"

    /// Require the direct-only build on both ends of the private control socket. An updated CLI alone
    /// cannot guarantee that an older running daemon will reject relay traffic.
    static func supportsDirectOnly(_ data: Data) -> Bool {
        struct Version: Decodable { let long: String; let daemonLong: String }
        guard let version = try? JSONDecoder().decode(Version.self, from: data) else { return false }
        return version.long.hasSuffix("-deskremote-direct-only") && version.daemonLong == version.long
    }

    /// Root-owned 0700 directory. Administrators reach it through a group ACL; standard accounts only
    /// after an administrator approved them (installation or 修复组件 while that account is signed in).
    static let socketDirectory = "/Library/Application Support/DeskRemoteNetwork/socket"

    public static func requireDirectComponents() async throws {
        if FileManager.default.fileExists(atPath: socketDirectory), access(socketDirectory, X_OK) != 0 {
            throw DeskError.response("当前 Mac 账户尚未获准使用 Desk Remote 组网服务。请在「帮助与诊断」中点「修复组件」，由管理员授权后即可使用。")
        }
        guard FileManager.default.isExecutableFile(atPath: executable.path),
              let (status, data) = try? await cli(executable, ["version", "--daemon", "--json"]), status == 0,
              supportsDirectOnly(data) else {
            throw DeskError.response("未检测到新版仅直连组网组件，或后台服务未就绪。请重新运行最新的 Desk Remote 通用安装包。")
        }
    }

    public static func connect(api: DeskAPI, role: NetworkRole) async throws -> String {
        try await requireDirectComponents()
        let identity = try await api.networkIdentity(role: role)
        guard origin(identity.server) != nil, !identity.tag.isEmpty else { throw DeskError.invalidServer }
        guard let status = try await readStatus(executable) else {
            throw DeskError.response("Desk Remote 组网服务未响应，请确认已安装新版通用包。")
        }
        if let address = readyAddress(status, tag: identity.tag) { return address }
        let tags = status.node?.tags ?? []
        switch admission(backend: status.backend, tags: tags, expected: identity.tag) {
        case .restore:
            _ = try await cli(executable, ["up", "--login-server=\(identity.server)", "--accept-dns=false",
                                           "--accept-routes=false", "--timeout=15s"], timeout: 18)
            if let address = readyAddress(try await readStatus(executable), tag: identity.tag) { return address }
            throw DeskError.response("无法恢复此设备的组网，请确认 Desk Remote 组网服务正在运行。")
        case .reject:
            throw DeskError.response("Desk Remote 组网服务已连接其他设备身份，请确认当前部署。")
        case .wait:
            throw DeskError.response("组网服务正在等待就绪，请稍后重试。")
        case .reauthorize:
            // Some expired nodes retain the tag. Never move one to another server or
            // discard its identity. An existing live mapping must still be refused by the API.
            let prefs = try await cli(executable, ["debug", "prefs"])
            guard prefs.0 == 0, sameOrigin(prefs.1, expected: identity.server) else {
                throw DeskError.response("无法核对旧节点的组网服务地址，已保留本机身份。请检查当前部署。")
            }
        case .enroll: break
        }
        let ticket = try await api.networkTicket(role: role)
        guard ticket.server == identity.server, !ticket.key.isEmpty else {
            throw DeskError.response("无法验证入网服务地址。")
        }
        let folder = FileManager.default.temporaryDirectory.appending(path: "desk-enrollment-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let key = folder.appending(path: "ticket")
        guard FileManager.default.createFile(atPath: key.path, contents: Data(ticket.key.utf8),
                                             attributes: [.posixPermissions: 0o600]) else {
            throw DeskError.response("无法保存临时入网凭据。")
        }
        let (code, _) = try await cli(executable, ["up", "--login-server=\(ticket.server)", "--auth-key=file:\(key.path)",
                                                     "--accept-dns=false", "--accept-routes=false", "--timeout=15s"], timeout: 18)
        if code == 0, let address = readyAddress(try await readStatus(executable), tag: identity.tag) { return address }
        throw DeskError.response("组网尚未完成，请检查协调服务是否可达、试点证书是否受信任。")
    }

    enum Admission { case restore, reauthorize, enroll, wait, reject }

    static func admission(backend: String, tags: [String], expected: String) -> Admission {
        guard !expected.isEmpty, tags.allSatisfy({ $0 == expected }) else { return .reject }
        if backend == "NeedsLogin" { return tags.isEmpty ? .enroll : .reauthorize }
        if backend == "Stopped" { return tags.isEmpty ? .enroll : .restore }
        if backend == "Running" && tags.isEmpty { return .reject }
        if backend == "NoState" && tags.isEmpty { return .enroll }
        return .wait
    }

    private static func origin(_ server: String) -> String? {
        guard let url = try? DeskAPI(server: server).baseURL, url.scheme == "https",
              let host = url.host, (1...65535).contains(url.port ?? 443) else { return nil }
        return "\(host.lowercased()):\(url.port ?? 443)"
    }

    static func sameOrigin(_ data: Data, expected: String) -> Bool {
        struct Prefs: Decodable { let ControlURL: String }
        guard let prefs = try? JSONDecoder().decode(Prefs.self, from: data),
              let required = origin(expected) else { return false }
        return origin(prefs.ControlURL) == required
    }

    /// During setup allow NAT traversal to converge. Subsequent probes accept just one fresh pong.
    public static func probePath(to address: String, establishing: Bool = false) async -> DeskNetworkPath {
        let count = establishing ? "5" : "1"
        let unknown = DeskNetworkPath(direct: false, relay: nil, latencyMs: nil)
        guard isTailnetIPv4(address), (try? await requireDirectComponents()) != nil else { return unknown }
        for attempt in 0...6 {
            guard let result = try? await MacTools.run(executable,
                [socketArgument, "ping", "--c", count, "--timeout", "2s", address],
                timeout: establishing ? 12 : 4, includeErrorOutput: true) else { return unknown }
            let text = String(decoding: result.data, as: UTF8.self)
            if !awaitingPeer(establishing: establishing, attempt: attempt, status: result.status, output: text) {
                return DeskNetworkPath.parse(text, target: address, exitStatus: result.status)
            }
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return unknown }
        }
        return unknown
    }

    /// Runs `tailscale netcheck` through the bundled CLI against our daemon's socket (it reads the
    /// daemon's DERP/STUN map from there) and interprets the result. Never throws: a failure to run the
    /// check is itself reported as a diagnosis.
    public static func diagnoseDirectPath(timeout: Int = 30) async -> DirectPathDiagnosis {
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            return .unavailable("未找到 Desk Remote 组网组件，无法进行网络检测。请覆盖安装最新的通用安装包。")
        }
        do {
            let result = try await MacTools.run(executable, [socketArgument, "netcheck", "--format=json"],
                                                timeout: timeout)
            return DirectPathDiagnosis.interpret(netcheckOutput: result.data, exitStatus: result.status)
        } catch is CancellationError {
            return .unavailable("网络检测已取消。")
        } catch {
            return .unavailable("网络检测未能在 \(timeout) 秒内完成，当前网络可能拦截了探测流量。")
        }
    }

    static func awaitingPeer(establishing: Bool, attempt: Int, status: Int32, output: String) -> Bool {
        establishing && attempt < 6 && status != 0 &&
            output.trimmingCharacters(in: .whitespacesAndNewlines) == "no matching peer"
    }

    private static func cli(_ executable: URL, _ args: [String], timeout: Int = 6) async throws -> (Int32, Data) {
        let result = try await MacTools.run(executable, [socketArgument] + args, timeout: timeout)
        return (result.status, result.data)
    }

    private static func readStatus(_ executable: URL) async throws -> Status? {
        let (_, data) = try await cli(executable, ["status", "--json", "--peers=false"])
        return try? JSONDecoder().decode(Status.self, from: data)
    }

    private static func readyAddress(_ status: Status?, tag: String) -> String? {
        guard let status, status.backend == "Running", let node = status.node,
              !node.tags.isEmpty, node.tags.allSatisfy({ $0 == tag }) else { return nil }
        return node.addresses.first(where: isTailnetIPv4)
    }

    private struct Status: Decodable {
        let backend: String
        let node: Node?

        enum CodingKeys: String, CodingKey { case backend = "BackendState", node = "Self" }
    }

    private struct Node: Decodable {
        var tags: [String] { rawTags ?? [] }
        var addresses: [String] { rawAddresses ?? [] }
        let rawTags: [String]?
        let rawAddresses: [String]?

        enum CodingKeys: String, CodingKey { case rawTags = "Tags", rawAddresses = "TailscaleIPs" }
    }
}

#endif

/// Hardening helpers for the 0600 local state files (agent.json / controller.json) that hold device
/// credentials and operator keys. They are deliberately file based: the legacy Keychain prompts after
/// every ad-hoc rebuild, and the data-protection Keychain needs a provisioned keychain-access-group.
public enum LocalSecretStorage {
    /// Tightens permission bits on `path` if it is owned by the current user. Symlinks and paths owned by
    /// anyone else are left untouched. Returns true when the path ends up with exactly `mode`.
    @discardableResult
    public static func restrictPermissions(atPath path: String, mode: mode_t) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0 else { return false }
        let fileType = info.st_mode & mode_t(0o170000)
        guard fileType != mode_t(0o120000), info.st_uid == geteuid() else { return false }
        if info.st_mode & mode_t(0o7777) == mode { return true }
        return chmod(path, mode) == 0
    }

    /// A display-safe rendering of a secret: never reveals more than its last four characters.
    public static func masked(_ secret: String) -> String {
        let bullets = String(repeating: "•", count: 8)
        guard secret.count > 12 else { return bullets }
        return bullets + String(secret.suffix(4))
    }
}
