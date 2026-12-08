import Darwin
import DeskCore
import Foundation
import Security

private struct AgentState: Codable {
    let server: String
    let credential: String
    let name: String
    let address: String?
    var pendingInvitation: String?
    var id: String?
    var awaitingApproval: Bool?
    var controllerKey: String?
    var deploymentRegistered: Bool?

    var isRegistered: Bool { pendingInvitation == nil && awaitingApproval != true }
}

@main
enum DeskAgent {
    private static let environment = ProcessInfo.processInfo.environment
    private static let stateFile = environment["DESK_AGENT_STATE"].map { URL(fileURLWithPath: $0) }
        ?? URL.applicationSupportDirectory.appending(path: "DeskRemote/agent.json")
    private static var captureRetryFile: URL { stateFile.deletingLastPathComponent().appending(path: "retry-capture") }

    static func main() async {
        umask(0o077)
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            switch arguments.first {
            case "request-registration":
                guard arguments.count == 2 else { throw DeskError.response("请提供管理地址。") }
                try writeRegistration(await requestRegistration(server: arguments[1]))
            case "registered-server":
                if FileManager.default.fileExists(atPath: stateFile.path) {
                    let state = try load()
                    if state.isRegistered { print(state.server) }
                }
            case "local-identity":
                let state = try load()
                guard state.deploymentRegistered == true, let id = state.id, let key = state.controllerKey else {
                    throw DeskError.response("本机尚未完成安装登记。")
                }
                FileHandle.standardOutput.write(try JSONEncoder().encode(["id": id, "server": state.server, "key": key]))
            case "device-code", "device-health", "connection-password", "assistance-password":
                let state = try load()
                guard state.isRegistered else { throw DeskError.response("请先登记这台 Mac。") }
                let api = try deviceAPI(state)
                if arguments.first == "device-code" {
                    print(try await api.localDeviceCode())
                } else if arguments.first == "device-health" {
                    FileHandle.standardOutput.write(try await JSONEncoder().encode(api.localDevice()))
                } else if arguments.first == "assistance-password" {
                    FileHandle.standardOutput.write(try await JSONEncoder().encode(api.generateAssistance()))
                } else {
                    print(try await api.generateConnectionPassword())
                }
            case "registration-status":
                try writeRegistration(await registrationStatus(load()))
            case "retry-capture":
                let state = try load()
                guard state.isRegistered else { throw DeskError.response("请先登记这台 Mac。") }
                try Data().write(to: captureRetryFile, options: .atomic)
            case "finish-registration":
                var state = try load()
                let progress = try await registrationStatus(state)
                guard progress.state == .approved else { throw DeskError.response("请先在网页后台批准此 Mac。") }
                state.id = progress.id ?? state.id
                state.awaitingApproval = nil
                state.pendingInvitation = nil
                try save(state)
                try await heartbeat(state: state, api: deviceAPI(state))
                print(state.id.map { "设备 ID：\($0)" } ?? "此 Mac 已注册。")
            case "setup":
                guard arguments.count == 2 else { throw DeskError.response("用法：desk-agent setup <注册配置.json>") }
                let file = try FileHandle(forReadingFrom: URL(fileURLWithPath: arguments[1]))
                defer { try? file.close() }
                guard let data = try file.read(upToCount: 4_097), data.count <= 4_096 else {
                    throw DeskError.response("注册配置文件无效。")
                }
                let profile = try JSONDecoder().decode(DeskEnrollmentProfile.self, from: data)
                let state: AgentState
                if profile.deployment == true {
                    state = try await deploy(profile)
                    try? await heartbeat(state: state, api: deviceAPI(state))
                } else {
                    state = try await register(server: profile.server, invitation: profile.invitation)
                    try await heartbeat(state: state, api: deviceAPI(state))
                }
                print(state.id.map { "设备 ID：\($0)" } ?? "此 Mac 已注册。")
            case "enroll":
                let state = try await register(server: environment["DESK_SERVER"], invitation: environment["DESK_INVITATION"])
                print(state.id.map { "设备 ID：\($0)" } ?? "此 Mac 已注册。")
            case "run", "once":
                let state = try load()
                guard state.isRegistered else { throw DeskError.response("请先完成设备注册。") }
                let api = try deviceAPI(state)
                if arguments.first == "once" {
                    try await heartbeat(state: state, api: api)
                } else {
                    try await monitor(state: state, api: api)
                }
            default:
                throw DeskError.response("用法：desk-agent request-registration <管理地址> | registration-status | finish-registration | setup <注册配置.json> | enroll | run | once")
            }
        } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    private static func requestRegistration(server: String) async throws -> DeskDeviceRegistration {
        let management = try DeskAPI(server: server)
        var state = FileManager.default.fileExists(atPath: stateFile.path) ? try load() : try makeState(server: server)
        if !serverMatches(server, state: state) {
            guard !state.isRegistered, state.pendingInvitation == nil,
                  (try? await registrationStatus(state))?.state != .approved else {
                throw DeskError.response("此 Mac 已配置其他管理服务。")
            }
            state = try makeState(server: server)
        }
        if state.isRegistered { return .init(state: .approved, id: state.id) }
        do {
            try await management.checkHealth()
        } catch let error as URLError {
            throw DeskError.response("无法连接管理服务（\(server)）。\(error.localizedDescription)")
        }
        let api = try deviceAPI(state)
        if state.pendingInvitation != nil, let result = try? await api.deviceRegistration(), result.state == .approved {
            return result
        }
        let id = state.id ?? UUID().uuidString.lowercased()
        state.id = id
        state.awaitingApproval = true
        try save(state)
        return try await api.requestDeviceRegistration(id: id, name: state.name)
    }

    private static func registrationStatus(_ state: AgentState) async throws -> DeskDeviceRegistration {
        if state.isRegistered { return .init(state: .approved, id: state.id) }
        return try await deviceAPI(state).deviceRegistration()
    }

    private static func writeRegistration(_ result: DeskDeviceRegistration) throws {
        FileHandle.standardOutput.write(try JSONEncoder().encode(result))
    }

    private static func requireMatchingServer(_ server: String?, state: AgentState) throws {
        if let server, !serverMatches(server, state: state) {
            throw DeskError.response("此 Mac 已配置其他管理服务。")
        }
    }

    private static func serverMatches(_ server: String, state: AgentState) -> Bool {
        let slashes = CharacterSet(charactersIn: "/")
        return server.trimmingCharacters(in: slashes) == state.server.trimmingCharacters(in: slashes)
    }

    private static func makeState(server: String) throws -> AgentState {
        let address = environment["DESK_ADDRESS"]
        if let address, !isPrivateIPv4(address) { throw DeskError.invalidAddress }
        let name = environment["DESK_DEVICE_NAME"] ?? Host.current().localizedName ?? "Mac"
        return try AgentState(server: server, credential: generateCredential(), name: String(name.prefix(100)),
                              address: address, pendingInvitation: nil, id: nil, awaitingApproval: true)
    }

    private static func register(server: String?, invitation: String?) async throws -> AgentState {
        var state: AgentState
        if FileManager.default.fileExists(atPath: stateFile.path) {
            state = try load()
            try requireMatchingServer(server, state: state)
            if state.isRegistered { return state }
            guard let pending = state.pendingInvitation ?? invitation else {
                throw DeskError.response("请先批准本机的注册申请，或导入注册配置。")
            }
            if state.pendingInvitation == nil {
                state.pendingInvitation = pending
                try save(state)
            }
            let api = try DeskAPI(server: state.server)
            do {
                return try await complete(state, invitation: pending, api: api)
            } catch let error as DeskError {
                guard let invitation, invitation != pending,
                      case .response(_, status: 403) = error else { throw error }
                state.pendingInvitation = invitation
                try save(state)
                return try await complete(state, invitation: invitation, api: api)
            }
        }

        guard let server else { throw DeskError.response("请导入注册配置，或先设置 DESK_SERVER。") }
        let api = try DeskAPI(server: server)
        let code: String
        if let invitation {
            code = invitation
        } else {
            guard isatty(STDIN_FILENO) == 1, let input = getpass("一次性邀请码: ") else {
                throw DeskError.response("需要一次性邀请码。")
            }
            code = String(cString: input)
        }
        state = try makeState(server: server)
        state.id = UUID().uuidString.lowercased()
        state.pendingInvitation = code
        try save(state)
        return try await complete(state, invitation: code, api: api)
    }

    private static func deploy(_ profile: DeskEnrollmentProfile) async throws -> AgentState {
        let directory = stateFile.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lock = open(directory.appending(path: "enrollment.lock").path, O_CREAT | O_WRONLY | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw DeskError.response("无法锁定本机注册配置。") }
        defer { close(lock) }
        guard flock(lock, LOCK_EX) == 0 else { throw DeskError.response("无法锁定本机注册配置。") }

        var state = FileManager.default.fileExists(atPath: stateFile.path) ? try load() : try makeState(server: profile.server)
        try requireMatchingServer(profile.server, state: state)
        if state.deploymentRegistered == true { return state }
        let id = state.id ?? UUID().uuidString.lowercased()
        let key = try state.controllerKey ?? generateCredential()
        state.id = id
        state.controllerKey = key
        try save(state)
        let api = try deviceAPI(state)
        state.id = try await api.deploy(invitation: profile.invitation, credential: state.credential,
                                        controllerKey: key, id: id, name: state.name)
        state.awaitingApproval = nil
        state.pendingInvitation = nil
        state.deploymentRegistered = true
        try save(state)
        return state
    }

    private static func complete(_ savedState: AgentState, invitation: String, api: DeskAPI) async throws -> AgentState {
        var state = savedState
        state.id = try await api.enroll(invitation: invitation, credential: state.credential,
                                        name: state.name, address: locateAddress(state), id: state.id)
        state.pendingInvitation = nil
        state.awaitingApproval = nil
        try save(state)
        return state
    }

    private static func deviceAPI(_ state: AgentState) throws -> DeskAPI {
        try DeskAPI(server: state.server, key: state.credential)
    }

    private static func heartbeat(state: AgentState, api: DeskAPI) async throws {
        let address = locateAddress(state)
        try await api.heartbeat(ready: DeskAPI.sunshineReady(), address: address)
    }

    private static func monitor(state: AgentState, api: DeskAPI) async throws {
        let managed = try await api.usesManagedNetwork()
        if managed {
            try await monitorManaged(api: api)
            return
        }
        var backoff = 2
        while !Task.isCancelled {
            let delay: Double
            do {
                try await heartbeat(state: state, api: api)
                backoff = 2
                delay = Double.random(in: 27...30)
            } catch let error as DeskError {
                if case .unauthorized = error { throw error }
                delay = Double(backoff)
                backoff = min(backoff * 2, 30)
            } catch {
                delay = Double(backoff)
                backoff = min(backoff * 2, 30)
            }
            try await Task.sleep(for: .seconds(delay))
        }
    }

    private static func monitorManaged(api: DeskAPI) async throws {
        let sunshine = ManagedSunshine(directory: stateFile.deletingLastPathComponent().appending(path: "Sunshine"))
        var address: String?
        var nextHeartbeat = ContinuousClock.now
        var lastError: String?
        while !Task.isCancelled {
            if (try? FileManager.default.removeItem(at: captureRetryFile)) != nil,
               let issue = await sunshine.issue(), issue != .starting {
                await sunshine.stop()
                nextHeartbeat = .now
            }
            if ContinuousClock.now >= nextHeartbeat {
                nextHeartbeat = .now + .seconds(27)
                address = nil
                do {
                    address = try await ManagedNetwork.connect(api: api, role: .host)
                    try await sunshine.start()
                    lastError = nil
                } catch {
                    if error.localizedDescription != lastError {
                        lastError = error.localizedDescription
                        FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
                    }
                }
                let issue: DeskHostIssue? = if address != nil { await sunshine.issue() } else { .network }
                do { try await api.heartbeat(ready: issue == nil, address: address, issue: issue) }
                catch DeskError.unauthorized(let message) { throw DeskError.unauthorized(message) }
                catch { /* Retry the heartbeat on the next interval. */ }
            }
            if address != nil, sunshine.running,
               let job = try? await api.pendingPairing() {
                try? await sunshine.handle(job)
            }
            try await Task.sleep(for: .seconds(2))
        }
    }

    private static func locateAddress(_ state: AgentState) -> String? {
        if let address = state.address { return address }
        let candidates = [
            "/usr/local/bin/tailscale",
            "/opt/homebrew/bin/tailscale",
            "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
            URL.homeDirectory.appending(path: "Applications/Tailscale.app/Contents/MacOS/Tailscale").path,
        ]
        for candidate in candidates where FileManager.default.isExecutableFile(atPath: candidate) {
            let process = Process()
            let output = Pipe()
            let done = DispatchSemaphore(value: 0)
            process.executableURL = URL(fileURLWithPath: candidate)
            process.arguments = ["ip", "-4"]
            process.environment = environment.filter { !$0.key.hasPrefix("DESK_") }
                .merging(["TAILSCALE_BE_CLI": "1"]) { _, new in new }
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { _ in done.signal() }
            do { try process.run() } catch { continue }
            guard done.wait(timeout: .now() + 2) == .success else {
                if process.isRunning { process.terminate() }
                continue
            }
            guard process.terminationStatus == 0 else { continue }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            let address = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if isTailnetIPv4(address) { return address }
        }
        return nil
    }

    private static func load() throws -> AgentState {
        try JSONDecoder().decode(AgentState.self, from: Data(contentsOf: stateFile))
    }

    private static func save(_ state: AgentState) throws {
        try FileManager.default.createDirectory(at: stateFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(state).write(to: stateFile, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stateFile.path)
    }

    private static func generateCredential() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw DeskError.response("无法生成设备密钥。")
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
