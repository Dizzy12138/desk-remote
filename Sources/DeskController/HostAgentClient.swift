import DeskCore
import Foundation

/// The agent found an existing identity that must be recovered, never auto-enrolled.
struct HostIdentityError: LocalizedError {
    var errorDescription: String? {
        "无法读取原登记。请在本机的“恢复原设备码”中选择旧版钥匙串或本机登记备份。"
    }
}

struct LocalIdentity: Decodable {
    let id: String
    let server: String
    let key: String?
}

enum HostDeployment {
    static let localServer = "http://127.0.0.1:8787"
    static let completedServerKey = "completedHostRegistrationServer"

    static var presetServer: String? {
        if let managed = DeskManagedPolicy.current().server, (try? DeskAPI(server: managed)) != nil {
            return managed
        }
        guard let server = Bundle.main.object(forInfoDictionaryKey: "DeskDefaultServer") as? String,
              (try? DeskAPI(server: server)) != nil else { return nil }
        return server
    }

    static var enrollOnLaunch: Bool {
        Bundle.main.object(forInfoDictionaryKey: "DeskEnrollOnLaunch") as? Bool == true
    }

    static var enrollmentProfile: URL? {
        Bundle.main.url(forResource: "enrollment", withExtension: "json")
    }

    static func nonLocal(_ candidate: String?) -> String? {
        guard let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty, trimmed != localServer else { return nil }
        return trimmed
    }

    static func initialServer(suggested: String?) -> String {
        if let saved = nonLocal(UserDefaults.standard.string(forKey: "hostServer")) { return saved }
        return presetServer ?? nonLocal(suggested) ?? DeskAPI.defaultServer
    }
}

/// The only controller boundary to the bundled agent and its per-user installer.
enum HostAgentClient {
    static func registration(_ arguments: [String]) async throws -> DeskDeviceRegistration {
        let agent = try bundledAgent()
        let data = try await run(executable: agent, arguments: arguments)
        return try JSONDecoder().decode(DeskDeviceRegistration.self, from: data)
    }

    static func localValue(_ command: String) async throws -> String {
        let data = try await run(executable: bundledAgent(), arguments: [command])
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func setLocalConnectionPassword(_ password: String) async throws -> String {
        let data = try await run(
            executable: try bundledAgent(),
            arguments: ["set-connection-password"],
            environment: ["DESK_NEW_CONNECTION_PASSWORD": password]
        )
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    enum LoginState: Equatable { case enabled, disabled, unavailable }

    static func loginState(from output: String) -> LoginState {
        guard output.contains("disabled services = {"), output.contains("}") else { return .unavailable }
        for line in output.split(separator: "\n") {
            let parts = line.components(separatedBy: "=>").map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.first == "\"local.deskremote.agent\"" else { continue }
            guard parts.count == 2 else { return .unavailable }
            switch parts[1] {
            case "disabled", "true": return .disabled
            case "enabled", "false": return .enabled
            default: return .unavailable
            }
        }
        return .enabled
    }

    static func loginState() async -> LoginState {
        let plist = URL.homeDirectory.appending(path: "Library/LaunchAgents/local.deskremote.agent.plist")
        if FileManager.default.fileExists(atPath: plist.path) {
            guard let bytes = try? Data(contentsOf: plist),
                  let job = (try? PropertyListSerialization.propertyList(from: bytes, format: nil)) as? [String: Any],
                  job["Label"] as? String == "local.deskremote.agent" else { return .unavailable }
            if (job["Disabled"] as? NSNumber)?.boolValue == true { return .disabled }
        }
        guard let data = try? await run(executable: URL(fileURLWithPath: "/bin/launchctl"),
                                        arguments: ["print-disabled", "gui/\(getuid())"]) else { return .unavailable }
        return loginState(from: String(decoding: data, as: UTF8.self))
    }

    /// The old login job may remain registered but stopped after a permanent identity failure.
    /// Respect disabled jobs and never interrupt an existing process or start a missing job.
    static func wakeRestoredAgent() async {
        guard !DeskReception().agentRunning, await loginState() == .enabled else { return }
        _ = try? await run(executable: URL(fileURLWithPath: "/bin/launchctl"),
                           arguments: ["kickstart", "gui/\(getuid())/local.deskremote.agent"])
    }

    static func spawnBackgroundAgent() -> Process? {
        guard let agent = try? bundledAgent() else { return nil }
        let process = Process()
        process.executableURL = agent
        process.arguments = ["run"]
        process.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DESK_") }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            return process
        } catch {
            return nil
        }
    }

    /// `input` is fed to the agent's stdin (used for secrets such as the controller key, which must not appear in argv).
    static func hostCommand(_ arguments: [String], input: Data? = nil) async throws -> String {
        let data = try await run(executable: bundledAgent(), arguments: arguments, input: input)
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Upgrade only an already enrolled per-user LaunchAgent. The installer compares the embedded
    /// binary and service configuration so launching an unchanged app does not interrupt a session.
    static func upgradeExistingAgent() async throws {
        _ = try await runInstaller(arguments: ["--upgrade-existing"])
    }

    static func enrollWithURL(_ link: String) async throws -> String {
        try await runInstaller(arguments: ["--url"], environment: ["DESK_SETUP_LINK": link])
    }

    static func rebindWithURL(_ link: String) async throws -> String {
        try await runInstaller(arguments: ["--rebind-url"], environment: ["DESK_SETUP_LINK": link])
    }

    static func enrollManaged() async throws -> String {
        try await runInstaller(arguments: ["--managed"])
    }

    static func loadLocalIdentity(_ profile: URL) async throws -> LocalIdentity {
        let agent = try bundledAgent()
        if try await existingServer() == nil {
            _ = try await runInstaller(arguments: [profile.path])
        }
        let data = try await run(executable: agent, arguments: ["local-identity", "--show-secret"])
        let identity = try JSONDecoder().decode(LocalIdentity.self, from: data)
        let expected = try JSONDecoder().decode(DeskEnrollmentProfile.self, from: Data(contentsOf: profile)).server
        let slashes = CharacterSet(charactersIn: "/")
        guard identity.server.trimmingCharacters(in: slashes) == expected.trimmingCharacters(in: slashes) else {
            throw DeskError.response("这台 Mac 已登记到其他管理服务。")
        }
        return identity
    }

    static func existingServer() async throws -> String? {
        let output = try await run(executable: bundledAgent(), arguments: ["registered-server"])
        let server = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !server.isEmpty else { return nil }
        // Never treat a malformed existing registration as permission to enroll over it.
        guard (try? DeskAPI(server: server)) != nil else { throw HostIdentityError() }
        return server
    }

    /// `environment` carries secrets such as the one-time enrollment link, which must not appear in argv.
    static func runInstaller(arguments: [String], environment extra: [String: String] = [:]) async throws -> String {
        guard let script = Bundle.main.url(forResource: "install-agent", withExtension: "sh") else {
            throw DeskError.response("当前构建缺少安装脚本，请打开打包后的应用。")
        }
        let agent = try bundledAgent()
        let output = try await run(executable: URL(fileURLWithPath: "/bin/bash"), arguments: [script.path] + arguments,
                                   environment: extra.merging(["DESK_AGENT_BINARY": agent.path]) { _, new in new })
        let message = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return message.isEmpty ? "设备已注册。" : message
    }

    private static func bundledAgent() throws -> URL {
        guard let agent = Bundle.main.url(forResource: "desk-agent", withExtension: nil) else {
            throw DeskError.response("当前构建缺少代理，请打开打包后的应用。")
        }
        return agent
    }

    /// Runs a child process to completion. Output goes to a private temporary file instead of a Pipe so a
    /// chatty child can never fill the ~64 KB pipe buffer and deadlock while we wait for it to exit.
    private static func run(executable: URL, arguments: [String], environment: [String: String] = [:],
                            input: Data? = nil) async throws -> Data {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appending(path: "desk-run-\(UUID().uuidString)")
        try manager.createDirectory(at: directory, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: directory) }
        let outputURL = directory.appending(path: "output")
        guard manager.createFile(atPath: outputURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw DeskError.response("无法创建进程输出文件。")
        }
        let output = try FileHandle(forWritingTo: outputURL)
        defer { try? output.close() }

        // Stdin also comes from a file: writing to a Pipe would raise SIGPIPE if the child exits early.
        let standardInput: FileHandle
        if let input {
            let inputURL = directory.appending(path: "input")
            guard manager.createFile(atPath: inputURL.path, contents: input, attributes: [.posixPermissions: 0o600]) else {
                throw DeskError.response("无法创建进程输入文件。")
            }
            standardInput = try FileHandle(forReadingFrom: inputURL)
        } else {
            standardInput = FileHandle.nullDevice
        }
        defer { if input != nil { try? standardInput.close() } }

        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DESK_") }
            .merging(environment) { _, new in new }
        process.standardInput = standardInput
        process.standardOutput = output
        process.standardError = output
        try Task.checkCancellation()
        try process.run()
        let timeout = executable.lastPathComponent == "launchctl" ? 5 : (executable.lastPathComponent == "desk-agent" ? 60 : 150)
        let deadline = ContinuousClock.now + .seconds(timeout)
        defer {
            if process.isRunning {
                process.terminate()
                Task {
                    try? await Task.sleep(for: .seconds(2))
                    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                }
            }
        }
        while process.isRunning {
            guard ContinuousClock.now < deadline else {
                throw DeskError.response("本机组件响应超时，请在帮助与诊断中重新检查。")
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        try Task.checkCancellation()
        let status = process.terminationStatus
        if status == 78 { throw HostIdentityError() }
        let reader = try FileHandle(forReadingFrom: outputURL)
        defer { try? reader.close() }
        let data = try reader.readToEnd() ?? Data()
        if status == 0 { return data }
        let message = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        throw DeskError.response(message.isEmpty ? "操作失败，请重试。" : message)
    }
}
