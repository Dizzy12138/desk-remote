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
                           environment: [String: String] = [:]) async throws -> (status: Int32, data: Data) {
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
        process.arguments = arguments
        process.environment = cleanEnvironment.merging(environment) { _, replacement in replacement }
        process.standardOutput = handle
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let deadline = ContinuousClock.now + .seconds(timeout)
        while process.isRunning && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(150))
        }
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

    public static func connect(api: DeskAPI, role: NetworkRole) async throws -> String {
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw DeskError.response("组网服务尚未安装，请运行 Desk Remote 通用安装包。")
        }
        let identity = try await api.networkIdentity(role: role)
        guard let status = try await readStatus(executable) else {
            throw DeskError.response("Desk Remote 组网服务未响应，请确认已安装新版通用包。")
        }
        if let address = readyAddress(status, tag: identity.tag) { return address }
        if status.node?.tags.contains(identity.tag) == true, status.backend == "Stopped" {
            _ = try await cli(executable, ["up", "--login-server=\(identity.server)", "--accept-dns=false",
                                           "--accept-routes=false", "--timeout=15s"], timeout: 18)
            if let address = readyAddress(try await readStatus(executable), tag: identity.tag) { return address }
            throw DeskError.response("无法恢复此设备的组网，请确认 Desk Remote 组网服务正在运行。")
        }
        if status.node?.tags.isEmpty == false || status.backend == "Running" {
            throw DeskError.response("Desk Remote 组网服务已连接其他设备身份，请确认当前部署。")
        }
        let ticket = try await api.networkTicket(role: role)
        guard ticket.server == identity.server, URL(string: ticket.server)?.scheme == "https" else {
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

    /// Measures the path to `address`: `tailscale ping` keeps trying until NAT traversal yields a direct path (or
    /// gives up), so the last pong says whether the stream will flow peer-to-peer or through a DERP relay.
    public static func probePath(to address: String) async -> DeskNetworkPath {
        guard isTailnetIPv4(address), FileManager.default.isExecutableFile(atPath: executable.path),
              let (_, data) = try? await cli(executable, ["ping", "--c", "8", "--timeout", "2s", address], timeout: 20) else {
            return DeskNetworkPath(direct: false, relay: nil, latencyMs: nil)
        }
        return DeskNetworkPath.parse(String(decoding: data, as: UTF8.self))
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
        guard let status, status.backend == "Running", let node = status.node, node.tags.contains(tag) else { return nil }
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
