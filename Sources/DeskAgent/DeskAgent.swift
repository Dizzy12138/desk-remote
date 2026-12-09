import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import DeskCore
import Foundation
import Security

private struct StoredAgentState: Codable {
    let server: String
    var credential: String?
    let name: String
    let address: String?
    var pendingInvitation: String?
    var id: String?
    var awaitingApproval: Bool?
    var controllerKey: String?
    var deploymentRegistered: Bool?
    var hostOnlyDeployment: Bool?
    var localConnectionPassword: String?
}

private struct AgentState {
    let server: String
    let credential: String
    let name: String
    let address: String?
    var pendingInvitation: String?
    var id: String?
    var awaitingApproval: Bool?
    var controllerKey: String?
    var deploymentRegistered: Bool?
    var hostOnlyDeployment: Bool?
    var localConnectionPassword: String?

    var isRegistered: Bool { pendingInvitation == nil && awaitingApproval != true }
}

private enum AgentKeychain {
    private static let service = "com.deskremote.agent"

    static func read(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func write(_ value: String, account: String) -> Bool {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecSuccess { return true }
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
        }
        return false
    }
}

@main
enum DeskAgent {
    private static let environment = ProcessInfo.processInfo.environment
    private static let stateFile = environment["DESK_AGENT_STATE"].map { URL(fileURLWithPath: $0) }
        ?? URL.applicationSupportDirectory.appending(path: "DeskRemote/agent.json")
    private static var captureRetryFile: URL { stateFile.deletingLastPathComponent().appending(path: "retry-capture") }
    private static var disconnectStreamFile: URL { stateFile.deletingLastPathComponent().appending(path: "disconnect-stream") }
    private static var keychainPrefix: String { stateFile.standardizedFileURL.path }
    private static var useKeychain: Bool { environment["DESK_AGENT_USE_KEYCHAIN"] == "1" }

    static func main() async {
        umask(0o077)
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            switch arguments.first {
            case "request-registration":
                guard arguments.count == 2 else { throw DeskError.response("请提供管理地址。") }
                try writeRegistration(await requestRegistration(server: arguments[1]))
            case "registered-server":
                if FileManager.default.fileExists(atPath: stateFile.path),
                   let state = try? load(),
                   state.isRegistered {
                    print(state.server)
                }
            case "local-identity":
                let state = try load()
                guard state.deploymentRegistered == true, let id = state.id else {
                    throw DeskError.response("本机尚未完成安装登记。")
                }
                var payload: [String: String] = ["id": id, "server": state.server]
                if let key = state.controllerKey, state.hostOnlyDeployment != true {
                    payload["key"] = key
                }
                FileHandle.standardOutput.write(try JSONEncoder().encode(payload))
            case "device-code", "device-health", "get-connection-password", "connection-password", "set-connection-password", "assistance-password":
                var state = try load()
                guard state.isRegistered else { throw DeskError.response("请先登记这台 Mac。") }
                let api = try deviceAPI(state)
                if arguments.first == "device-code" {
                    print(try await api.localDeviceCode())
                } else if arguments.first == "device-health" {
                    FileHandle.standardOutput.write(try await JSONEncoder().encode(api.localDevice()))
                } else if arguments.first == "assistance-password" {
                    FileHandle.standardOutput.write(try await JSONEncoder().encode(api.generateAssistance()))
                } else if arguments.first == "get-connection-password" {
                    if let existing = state.localConnectionPassword, !existing.isEmpty {
                        print(existing)
                    } else {
                        let pwd = try generateLocalPassword()
                        try await api.setConnectionPassword(password: pwd)
                        state.localConnectionPassword = pwd
                        try save(state)
                        print(pwd)
                    }
                } else if arguments.first == "set-connection-password" {
                    let raw = (environment["DESK_NEW_CONNECTION_PASSWORD"] ?? (arguments.count >= 2 ? arguments[1] : ""))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    guard (6...64).contains(raw.count) else {
                        throw DeskError.response("本机连接密码长度需为 6 至 64 位字符。")
                    }
                    try await api.setConnectionPassword(password: raw)
                    state.localConnectionPassword = raw
                    try save(state)
                    print(raw)
                } else {
                    let pwd = try generateLocalPassword()
                    try await api.setConnectionPassword(password: pwd)
                    state.localConnectionPassword = pwd
                    try save(state)
                    print(pwd)
                }
            case "approve-session", "reject-session", "disconnect-session":
                guard arguments.count == 2 else { throw DeskError.response("缺少会话标识。") }
                let state = try load()
                guard state.isRegistered else { throw DeskError.response("请先登记这台 Mac。") }
                let api = try deviceAPI(state)
                if arguments.first == "approve-session" {
                    try await api.decideHostSession(lease: arguments[1], approve: true)
                } else if arguments.first == "reject-session" {
                    try await api.decideHostSession(lease: arguments[1], approve: false)
                } else {
                    try await api.disconnectHostSession(lease: arguments[1])
                    try? Data().write(to: disconnectStreamFile, options: .atomic)
                }
            case "bind-controller-host":
                guard arguments.count == 3 else { throw DeskError.response("缺少控制端地址或凭据。") }
                let state = try load()
                guard state.isRegistered, serverMatches(arguments[1], state: state) else {
                    throw DeskError.response("本机尚未登记到同一管理服务。")
                }
                let controllerAPI = try DeskAPI(server: arguments[1], key: arguments[2])
                _ = try await controllerAPI.bindControllerHost(deviceCredential: state.credential)
            case "registration-status":
                try writeRegistration(await registrationStatus(load()))
            case "retry-capture":
                let state = try load()
                guard state.isRegistered else { throw DeskError.response("请先登记这台 Mac。") }
                try Data().write(to: captureRetryFile, options: .atomic)
            case "finish-registration":
                var state = try load()
                let progress = try await registrationStatus(state)
                guard progress.state == .approved else { throw DeskError.response("请先完成本机登记审批。") }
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
                let state = try await applyProfile(profile)
                print(state.id.map { "设备 ID：\($0)" } ?? "此 Mac 已注册。")
            case "setup-url":
                let allowRebind = arguments.count == 3 && arguments[1] == "--rebind"
                guard arguments.count == 2 || allowRebind else {
                    throw DeskError.response("用法：desk-agent setup-url [--rebind] <deskremote://enroll?...>")
                }
                let rawLink = allowRebind ? arguments[2] : arguments[1]
                let link = try DeskEnrollmentLink(string: rawLink)
                guard link.mode != .controller else {
                    throw DeskError.response("此链接用于登记控制端，请在 Desk Remote 应用中打开。")
                }
                let state = try await applyProfile(link.profile, allowRebind: allowRebind)
                print(state.id.map { "设备 ID：\($0)" } ?? "此 Mac 已注册。")
            case "setup-managed":
                guard let link = DeskManagedPolicy.current().enrollmentLink, link.mode != .controller else {
                    throw DeskError.response("未检测到企业 MDM 托管登记配置。")
                }
                let state = try await applyProfile(link.profile)
                print(state.id.map { "设备 ID：\($0)" } ?? "此 Mac 已注册。")
            case "enroll":
                let state = try await register(server: environment["DESK_SERVER"], invitation: environment["DESK_INVITATION"])
                print(state.id.map { "设备 ID：\($0)" } ?? "此 Mac 已注册。")
            case "run", "once":
                var state = try load()
                guard state.isRegistered else { throw DeskError.response("请先完成设备注册。") }
                let api = try deviceAPI(state)
                if arguments.first == "once" {
                    try await heartbeat(state: state, api: api)
                } else {
                    let directory = stateFile.deletingLastPathComponent()
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                    let runLock = open(directory.appending(path: "agent-run.lock").path, O_CREAT | O_WRONLY | O_NOFOLLOW, 0o600)
                    if runLock >= 0, flock(runLock, LOCK_EX | LOCK_NB) != 0 {
                        close(runLock)
                        return
                    }
                    if state.localConnectionPassword == nil || state.localConnectionPassword?.isEmpty == true,
                       let pwd = try? generateLocalPassword(),
                       (try? await api.setConnectionPassword(password: pwd)) != nil {
                        state.localConnectionPassword = pwd
                        try? save(state)
                    }
                    try await monitor(state: state, api: api)
                }
            default:
                throw DeskError.response("用法：desk-agent request-registration <管理地址> | registration-status | finish-registration | setup <配置.json> | setup-url [--rebind] <链接> | setup-managed | enroll | run | once")
            }
        } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    private static func applyProfile(_ profile: DeskEnrollmentProfile, allowRebind: Bool = false) async throws -> AgentState {
        if profile.deployment == true {
            let state = try await deploy(profile, allowRebind: allowRebind)
            try? await heartbeat(state: state, api: deviceAPI(state))
            return state
        } else {
            let state = try await register(server: profile.server, invitation: profile.invitation)
            try await heartbeat(state: state, api: deviceAPI(state))
            return state
        }
    }

    private static func requestRegistration(server: String) async throws -> DeskDeviceRegistration {
        let management = try DeskAPI(server: server)
        let loaded = FileManager.default.fileExists(atPath: stateFile.path) ? (try? load()) : nil
        var state = try loaded ?? makeState(server: server)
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
        if FileManager.default.fileExists(atPath: stateFile.path), let existing = try? load() {
            state = existing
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

    private static func deploy(_ profile: DeskEnrollmentProfile, allowRebind: Bool = false) async throws -> AgentState {
        let directory = stateFile.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lock = open(directory.appending(path: "enrollment.lock").path, O_CREAT | O_WRONLY | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw DeskError.response("无法锁定本机注册配置。") }
        defer { close(lock) }
        guard flock(lock, LOCK_EX) == 0 else { throw DeskError.response("无法锁定本机注册配置。") }

        let canRebind = allowRebind && (DeskManagedPolicy.current().server?.isEmpty ?? true)
        let loaded = FileManager.default.fileExists(atPath: stateFile.path) ? (try? load()) : nil
        var state = try loaded ?? makeState(server: profile.server)
        if !serverMatches(profile.server, state: state) {
            if canRebind {
                state = try makeState(server: profile.server)
            } else {
                try requireMatchingServer(profile.server, state: state)
            }
        }
        if state.deploymentRegistered == true && !canRebind { return state }

        let wantsController = profile.hostOnly == false
        func performDeploy(_ target: inout AgentState) async throws -> DeskDeployResult {
            let id = target.id ?? UUID().uuidString.lowercased()
            let key = wantsController ? try (target.controllerKey ?? generateCredential()) : nil
            target.id = id
            if let key { target.controllerKey = key }
            try save(target)
            let api = try deviceAPI(target)
            return try await api.deploy(
                invitation: profile.invitation,
                credential: target.credential,
                controllerKey: key,
                id: id,
                name: target.name
            )
        }

        let deployed: DeskDeployResult
        do {
            deployed = try await performDeploy(&state)
        } catch let error as DeskError where canRebind {
            if case .response(_, let status) = error, status == 409 || status == 403 {
                state = try makeState(server: profile.server)
                deployed = try await performDeploy(&state)
            } else {
                throw error
            }
        }

        state.id = deployed.id
        state.awaitingApproval = nil
        state.pendingInvitation = nil
        state.deploymentRegistered = true
        state.hostOnlyDeployment = deployed.hostOnly ?? !wantsController
        if state.hostOnlyDeployment == true {
            state.controllerKey = nil
        }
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

    private static func enumerateDisplays() -> [DeskDisplayInfo] {
        var displayCount: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &displayCount) == .success, displayCount > 0 else { return [] }
        let cap = min(Int(displayCount), 16)
        var ids = [CGDirectDisplayID](repeating: 0, count: cap)
        guard CGGetActiveDisplayList(UInt32(cap), &ids, &displayCount) == .success else { return [] }
        let mainID = CGMainDisplayID()
        return ids.prefix(Int(displayCount)).enumerated().map { idx, id in
            let width = max(1, CGDisplayPixelsWide(id))
            let height = max(1, CGDisplayPixelsHigh(id))
            return DeskDisplayInfo(
                index: idx,
                name: id == mainID ? "主显示器" : "显示器 \(idx + 1)",
                width: width,
                height: height,
                primary: id == mainID
            )
        }
    }

    private static func heartbeat(state: AgentState, api: DeskAPI) async throws {
        let address = locateAddress(state)
        try await api.heartbeat(
            ready: DeskAPI.sunshineReady(),
            address: address,
            unattended: geteuid() == 0,
            displays: enumerateDisplays()
        )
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

    private actor HostPushInbox {
        private var connected = false
        private var latestJob: PairingJob?
        private var requestedDisplayIndex: Int?
        private var waiter: CheckedContinuation<Void, Never>?

        func setConnected(_ value: Bool) {
            connected = value
        }

        func isConnected() -> Bool {
            connected
        }

        func push(job: PairingJob?, displayIndex: Int?) {
            if let job { latestJob = job }
            if let displayIndex { requestedDisplayIndex = displayIndex }
            waiter?.resume()
            waiter = nil
        }

        func takeJob() -> PairingJob? {
            let job = latestJob
            latestJob = nil
            return job
        }

        func takeDisplayIndex() -> Int? {
            let idx = requestedDisplayIndex
            requestedDisplayIndex = nil
            return idx
        }

        func waitNext(maxDelay: Duration) async {
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    try? await Task.sleep(for: maxDelay)
                }
                group.addTask {
                    await self.awaitPush()
                }
                _ = await group.next()
                group.cancelAll()
            }
            waiter?.resume()
            waiter = nil
        }

        private func awaitPush() async {
            waiter?.resume()
            await withCheckedContinuation { continuation in
                waiter = continuation
            }
        }
    }

    private static func handleHostDataChannelEvent(_ payload: DeskHostEventPayload, api: DeskAPI) async {
        guard let lease = payload.lease ?? payload.localDevice.activeSession?.lease else { return }
        if payload.type == "clipboard-updated", payload.direction == "controller-to-host" {
            if let state = try? await api.pullClipboard(lease: lease), let text = state.text, !text.isEmpty {
                await MainActor.run {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
            }
        } else if payload.type == "file-transferred", payload.direction == "controller-to-host",
                  let fileId = payload.fileId {
            let rawName = (payload.name ?? "received.bin").replacingOccurrences(of: "/", with: "_")
            let downloads = URL.homeDirectory.appending(path: "Downloads/DeskRemote")
            let target = downloads.appending(path: rawName)
            try? await api.downloadSessionFile(lease: lease, fileId: fileId, destination: target)
        }
    }

    private static func monitorManaged(api: DeskAPI) async throws {
        let sunshine = ManagedSunshine(directory: stateFile.deletingLastPathComponent().appending(path: "Sunshine"))
        let inbox = HostPushInbox()
        let eventWatcher = Task {
            var backoff = 1
            while !Task.isCancelled {
                do {
                    try await api.streamHostEvents(
                        onConnected: {
                            await inbox.setConnected(true)
                        },
                        onEvent: { payload in
                            let display = payload.displayIndex ?? payload.localDevice.activeSession?.displayIndex
                            await inbox.push(job: payload.pairingJob, displayIndex: display)
                            await handleHostDataChannelEvent(payload, api: api)
                        }
                    )
                    backoff = 1
                } catch {
                    backoff = min(backoff * 2, 15)
                }
                await inbox.setConnected(false)
                try? await Task.sleep(for: .seconds(backoff))
            }
        }
        defer { eventWatcher.cancel() }

        var address: String?
        var nextHeartbeat = ContinuousClock.now
        var lastError: String?
        while !Task.isCancelled {
            if (try? FileManager.default.removeItem(at: disconnectStreamFile)) != nil {
                await sunshine.stop()
                nextHeartbeat = .now
            } else if (try? FileManager.default.removeItem(at: captureRetryFile)) != nil,
                      let issue = await sunshine.issue(), issue != .starting {
                await sunshine.stop()
                nextHeartbeat = .now
            }
            if let nextDisplay = await inbox.takeDisplayIndex() {
                try? await sunshine.switchDisplay(index: nextDisplay)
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
                var issue: DeskHostIssue? = if address != nil { await sunshine.issue() } else { .network }
                if issue == nil && !AXIsProcessTrusted() {
                    issue = .accessibilityPermission
                }
                do {
                    try await api.heartbeat(
                        ready: issue == nil,
                        address: address,
                        issue: issue,
                        unattended: geteuid() == 0,
                        displays: enumerateDisplays()
                    )
                }
                catch DeskError.unauthorized(let message) { throw DeskError.unauthorized(message) }
                catch { /* Retry the heartbeat on the next interval. */ }
            }
            if address != nil, sunshine.running {
                if let pushed = await inbox.takeJob() {
                    try? await sunshine.handle(pushed)
                } else if !(await inbox.isConnected()), let polled = try? await api.pendingPairing() {
                    try? await sunshine.handle(polled)
                }
            }
            await inbox.waitNext(maxDelay: .seconds(2))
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
        let raw = try JSONDecoder().decode(StoredAgentState.self, from: Data(contentsOf: stateFile))
        let deviceAccount = "device:\(keychainPrefix)"
        let controllerAccount = "controller:\(keychainPrefix)"
        let credential: String
        var shouldRewrite = false
        if useKeychain, let stored = AgentKeychain.read(account: deviceAccount) {
            credential = stored
            if raw.credential != nil { shouldRewrite = true }
        } else if let plain = raw.credential {
            credential = plain
            if useKeychain && AgentKeychain.write(plain, account: deviceAccount) {
                shouldRewrite = true
            }
        } else {
            throw DeskError.response("本机设备凭据需要重新登记。")
        }

        var controllerKey = raw.controllerKey
        if useKeychain {
            if let storedController = AgentKeychain.read(account: controllerAccount) {
                controllerKey = storedController
                if raw.controllerKey != nil { shouldRewrite = true }
            } else if let plainController = raw.controllerKey,
                      AgentKeychain.write(plainController, account: controllerAccount) {
                shouldRewrite = true
            }
        }

        let state = AgentState(
            server: raw.server, credential: credential, name: raw.name, address: raw.address,
            pendingInvitation: raw.pendingInvitation, id: raw.id, awaitingApproval: raw.awaitingApproval,
            controllerKey: controllerKey, deploymentRegistered: raw.deploymentRegistered,
            hostOnlyDeployment: raw.hostOnlyDeployment,
            localConnectionPassword: raw.localConnectionPassword
        )
        if shouldRewrite { try? save(state) }
        return state
    }

    private static func save(_ state: AgentState) throws {
        try FileManager.default.createDirectory(
            at: stateFile.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let deviceInKeychain = useKeychain && AgentKeychain.write(state.credential, account: "device:\(keychainPrefix)")
        let controllerInKeychain = useKeychain && (state.controllerKey.map {
            AgentKeychain.write($0, account: "controller:\(keychainPrefix)")
        } ?? true)
        let disk = StoredAgentState(
            server: state.server,
            credential: deviceInKeychain ? nil : state.credential,
            name: state.name,
            address: state.address,
            pendingInvitation: state.pendingInvitation,
            id: state.id,
            awaitingApproval: state.awaitingApproval,
            controllerKey: controllerInKeychain ? nil : state.controllerKey,
            deploymentRegistered: state.deploymentRegistered,
            hostOnlyDeployment: state.hostOnlyDeployment,
            localConnectionPassword: state.localConnectionPassword
        )
        try JSONEncoder().encode(disk).write(to: stateFile, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stateFile.path)
    }

    private static func generateCredential() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw DeskError.response("无法生成设备密钥。")
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func generateLocalPassword(length: Int = 8) throws -> String {
        let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789")
        var bytes = [UInt8](repeating: 0, count: length)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw DeskError.response("无法在本机生成随机连接密码。")
        }
        return String(bytes.map { alphabet[Int($0) % alphabet.count] })
    }
}
