import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import DeskCore
import Foundation
import Security

private struct AgentState: Codable {
    let credential: String
    let server: String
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

/// These cases require the owner to restore an existing identity. They must never initiate enrollment.
private enum IdentityError: LocalizedError {
    case missingCredentials
    case unreadable

    var errorDescription: String? {
        switch self {
        case .missingCredentials:
            "本机 agent.json 缺少凭据，可能仅保存在旧版钥匙串中。已保留原身份。请从本机备份恢复含凭据的 agent.json 后重新打开应用。没有备份时请联系管理员核对旧设备后再手动登记。"
        case .unreadable:
            "无法安全读取本机 agent.json，已停止登记。请检查文件归属、权限和内容，或从本机备份恢复后重试。"
        }
    }
}

/// Recheck a restarting stream without permanently accelerating idle heartbeats.
struct StreamRecoverySchedule {
    private var remaining = 6
    mutating func retrySoon(after issue: DeskHostIssue?) -> Bool {
        guard issue == .starting || issue == .stream else {
            self = Self()
            return false
        }
        guard remaining > 0 else { return false }
        remaining -= 1
        return true
    }
}

package enum DeskAgent {
    private static let environment = ProcessInfo.processInfo.environment
    private static let stateFile = environment["DESK_AGENT_STATE"].map { URL(fileURLWithPath: $0) }
        ?? RTCBuild.supportDirectory.appending(path: "agent.json")
    private static var captureRetryFile: URL { stateFile.deletingLastPathComponent().appending(path: "retry-capture") }
    private static var disconnectStreamFile: URL { stateFile.deletingLastPathComponent().appending(path: "disconnect-stream") }
    private static var reception: DeskReception { DeskReception(directory: stateFile.deletingLastPathComponent()) }
    private static var usesDefaultStateLocation: Bool { environment["DESK_AGENT_STATE"] == nil }

    @MainActor package static func runCommand() async {
        umask(0o077)
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            switch arguments.first {
            case "request-registration":
                guard arguments.count == 2 else { throw DeskError.response("请提供管理地址。") }
                try writeRegistration(await requestRegistration(server: arguments[1]))
            case "registered-server":
                if let state = try loadIfPresent(), state.isRegistered {
                    print(state.server)
                }
            case "local-identity":
                guard arguments.count == 1 || (arguments.count == 2 && arguments[1] == "--show-secret") else {
                    throw DeskError.response("用法：desk-agent local-identity [--show-secret]")
                }
                let showSecret = arguments.count == 2
                let state = try load()
                guard state.deploymentRegistered == true, let id = state.id else {
                    throw DeskError.response("本机尚未完成安装登记。")
                }
                var payload: [String: String] = ["id": id, "server": state.server]
                if let key = state.controllerKey, state.hostOnlyDeployment != true {
                    if showSecret {
                        payload["key"] = key
                    } else {
                        payload["keyHint"] = LocalSecretStorage.masked(key)
                    }
                }
                FileHandle.standardOutput.write(try JSONEncoder().encode(payload))
            case "device-code", "device-health", "get-connection-password", "connection-password", "set-connection-password", "assistance-password":
                let state = try load()
                guard state.isRegistered else { throw DeskError.response("请先登记这台 Mac。") }
                let api = try deviceAPI(state)
                if arguments.first == "device-code" {
                    print(try await api.localDeviceCode())
                } else if arguments.first == "device-health" {
                    FileHandle.standardOutput.write(try await JSONEncoder().encode(api.localDevice()))
                } else if arguments.first == "assistance-password" {
                    FileHandle.standardOutput.write(try await JSONEncoder().encode(api.generateAssistance()))
                } else if arguments.first == "get-connection-password" {
                    print(try await ensureLocalConnectionPassword(api: api))
                } else if arguments.first == "set-connection-password" {
                    let raw = (environment["DESK_NEW_CONNECTION_PASSWORD"] ?? (arguments.count >= 2 ? arguments[1] : ""))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    guard (6...64).contains(raw.count) else {
                        throw DeskError.response("本机连接密码长度需为 6 至 64 位字符。")
                    }
                    try await replaceLocalConnectionPassword(raw, api: api)
                    print(raw)
                } else {
                    let pwd = try generateLocalPassword()
                    try await replaceLocalConnectionPassword(pwd, api: api)
                    print(pwd)
                }
            case "pause-reception", "resume-reception":
                let state = try load()
                guard state.isRegistered else { throw DeskError.response("请先登记这台 Mac。") }
                let enable = arguments.first == "resume-reception"
                // Stopping does not require server availability. Resumption must
                // never revive an old lease while a delayed disconnect is in flight.
                if !enable { try reception.pause() }
                guard !reception.enabled else { return }
                let api = try deviceAPI(state)
                try await reportPaused(api)
                if enable {
                    try reception.resume()
                    try? Data().write(to: captureRetryFile, options: .atomic)
                }
            case "approve-session", "reject-session", "disconnect-session":
                guard arguments.count == 2 else { throw DeskError.response("缺少会话标识。") }
                let state = try load()
                guard state.isRegistered else { throw DeskError.response("请先登记这台 Mac。") }
                let api = try deviceAPI(state)
                if arguments.first == "approve-session" {
                    guard reception.enabled else { throw DeskError.response("本机已关闭接收连接。") }
                    try await api.decideHostSession(lease: arguments[1], approve: true)
                } else if arguments.first == "reject-session" {
                    try await api.decideHostSession(lease: arguments[1], approve: false)
                } else {
                    try await api.disconnectHostSession(lease: arguments[1])
                    try? Data(arguments[1].utf8).write(to: disconnectStreamFile, options: .atomic)
                }
            case "bind-controller-host":
                // The controller key is read from stdin so it never appears in argv (visible via `ps`).
                guard arguments.count == 2 else {
                    throw DeskError.response("用法：desk-agent bind-controller-host <控制端地址>（凭据经标准输入传入）")
                }
                let state = try load()
                guard state.isRegistered, serverMatches(arguments[1], state: state) else {
                    throw DeskError.response("本机尚未登记到同一管理服务。")
                }
                let controllerKey = try readSecretFromStandardInput(prompt: "控制端凭据: ")
                let controllerAPI = try DeskAPI(server: arguments[1], key: controllerKey)
                _ = try await controllerAPI.bindControllerHost(deviceCredential: state.credential)
            case "registration-status":
                try writeRegistration(await registrationStatus(load()))
            case "send-file":
                guard arguments.count == 3 else { throw DeskError.response("用法：desk-agent send-file <会话标识> <文件路径>") }
                let state = try load()
                guard state.isRegistered else { throw DeskError.response("请先登记这台 Mac。") }
                guard reception.enabled else { throw DeskError.response("已关闭接收连接。") }
                let device = try await deviceAPI(state).localDevice()
                guard let active = device.activeSession, active.lease == arguments[1], active.transfer != nil,
                      active.directOnly == true, let source = active.controllerAddress else {
                    throw DeskError.response("当前会话没有可用的直连文件通道。")
                }
                try await ManagedNetwork.probePath(to: source).requireDirect()
                let queued = try HostFileOutbox.enqueue(URL(fileURLWithPath: arguments[2]), lease: active.lease,
                                                        stateDirectory: stateFile.deletingLastPathComponent())
                print("已提交发送：\(queued.lastPathComponent)")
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
                let given = allowRebind ? arguments[2] : arguments[1]
                // "-" reads the link from DESK_SETUP_LINK so the one-time ticket never shows up in `ps`.
                let rawLink = given == "-" ? (environment["DESK_SETUP_LINK"] ?? "") : given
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
            case "session-guard":
                guard HostSessionControls.actionsEnabled else {
                    throw DeskError.response("当前版本暂不支持隐私屏、屏蔽本地输入和远程锁屏。")
                }
                // Child process started by `run` while privacy screen / input blocking is on (HostSessionGuard.swift).
                let privacy = arguments.contains("--privacy")
                let blockInput = arguments.contains("--block-input")
                await MainActor.run { () -> Void in SessionGuardHelper.run(privacy: privacy, blockInput: blockInput) }
            case "run", "once":
                var state = try load()
                guard state.isRegistered else { throw DeskError.response("请先完成设备注册。") }
                let api = try deviceAPI(state)
                if arguments.first == "once" {
                    if RTCBuild.enabled { try await api.requireRTCServer() }
                    try await heartbeat(state: state, api: api)
                } else {
                    let directory = stateFile.deletingLastPathComponent()
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                    let runLock = open(directory.appending(path: "agent-run.lock").path, O_CREAT | O_WRONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
                    guard runLock >= 0 else { throw DeskError.response("无法确认本机后台运行状态。") }
                    if flock(runLock, LOCK_EX | LOCK_NB) != 0 {
                        close(runLock)
                        return
                    }
                    defer { close(runLock) }
                    if reception.enabled, state.localConnectionPassword?.isEmpty != false {
                        // Under the state lock: the app may run `get-connection-password` at the same moment.
                        if let pwd = try? await ensureLocalConnectionPassword(api: api) {
                            state.localConnectionPassword = pwd
                        }
                    }
                    // launchctl and the foreground fallback both stop us with SIGTERM.
                    // Let the monitor revoke this run's media and file connections first.
                    signal(SIGTERM, SIG_IGN)
                    let end = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
                    let task = Task { try await monitor(state: state, api: api) }
                    // This handler runs on a global queue. Inheriting runCommand's
                    // MainActor isolation traps before shutdown can revoke the host.
                    end.setEventHandler { @Sendable in task.cancel() }
                    end.resume()
                    defer { end.cancel() }
                    do {
                        try await task.value
                    } catch {
                        // URLSession can report a transport error when cancellation
                        // interrupts the initial network policy request.
                        if task.isCancelled || error is CancellationError { return }
                        throw error
                    }
                }
            default:
                throw DeskError.response("用法：desk-agent request-registration <管理地址> | registration-status | finish-registration | setup <配置.json> | setup-url [--rebind] <链接> | setup-managed | enroll | run | once | local-identity [--show-secret] | bind-controller-host <控制端地址> | send-file <会话标识> <文件路径>")
            }
        } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            // The LaunchAgent restarts `run` only after a failing exit. Errors that a restart cannot fix
            // (not registered, credential revoked) exit 0 so launchd stops; re-registration restarts the agent.
            if CommandLine.arguments.dropFirst().first == "run", isPermanentRunFailure(error) { exit(0) }
            // EX_CONFIG lets the UI distinguish a preserved legacy identity from a first installation.
            exit(error is IdentityError ? EX_CONFIG : 1)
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
        let loaded = try loadIfPresent()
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
        return try AgentState(credential: generateCredential(), server: server, name: String(name.prefix(100)),
                              address: address, pendingInvitation: nil, id: nil, awaitingApproval: true)
    }

    private static func register(server: String?, invitation: String?) async throws -> AgentState {
        var state: AgentState
        if let existing = try loadIfPresent() {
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

        let loaded = try loadIfPresent()
        let canRebind = allowRebind && (DeskManagedPolicy.current().server?.isEmpty ?? true)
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
            // Never replace a working registration before the server has accepted the
            // change. A fresh install still persists its ID for idempotent retries.
            if loaded?.isRegistered != true { try save(target) }
            let api = try deviceAPI(target)
            return try await api.deploy(
                invitation: profile.invitation,
                credential: target.credential,
                controllerKey: key,
                id: id,
                name: target.name
            )
        }

        let deployed = try await performDeploy(&state)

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
                                        name: state.name, address: state.address, id: state.id)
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
        guard reception.enabled else { return try await reportPaused(api) }
        // A one-shot enrollment heartbeat must never borrow another application's network address.
        let address = state.address
        try await api.heartbeat(
            ready: RTCBuild.enabled ? FileManager.default.isExecutableFile(atPath: RTCBuild.executable.path) : DeskAPI.sunshineReady(),
            address: address,
            unattended: geteuid() == 0,
            displays: enumerateDisplays()
        )
    }

    private static func reportPaused(_ api: DeskAPI) async throws {
        try await api.heartbeat(ready: false, address: nil, issue: .receiveDisabled, reportsP2PFilePort: true)
        let device = try await api.localDevice()
        if let lease = device.activeSession?.lease ?? device.pendingSession?.lease {
            try await api.disconnectHostSession(lease: lease)
        }
    }

    private static func isPermanentRunFailure(_ error: any Error) -> Bool {
        if error is IdentityError { return true }
        // Retrying an inadmissible stored origin cannot repair it.
        if case DeskError.invalidServer = error { return true }
        if !FileManager.default.fileExists(atPath: stateFile.path) { return true }
        if (try? load())?.isRegistered == false { return true }
        if case DeskError.unauthorized = error { return true }
        return false
    }

    private static func monitor(state: AgentState, api: DeskAPI) async throws {
        if RTCBuild.enabled {
            try await api.requireRTCServer()
            try await monitorManaged(api: api)
            return
        }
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
        private var waiter: CheckedContinuation<Void, Never>?
        private var waiterTimeout: Task<Void, Never>?
        private var waiterGeneration: UInt64 = 0
        private var pendingPush = false

        func setConnected(_ value: Bool) {
            connected = value
        }

        func isConnected() -> Bool {
            connected
        }

        func wake() {
            if waiter != nil {
                resumeWaiter()
            } else {
                // Nobody is waiting yet (the main loop is busy); make the next waitNext return at once.
                pendingPush = true
            }
        }

        /// Suspends until a push arrives or `maxDelay` elapses, whichever comes first.
        /// Only the single main loop calls this; the continuation is resumed exactly once by `resumeWaiter`.
        func waitNext(maxDelay: Duration) async {
            if pendingPush {
                pendingPush = false
                return
            }
            // Defensive: never leave an earlier continuation hanging if waitNext were ever re-entered.
            resumeWaiter()
            waiterGeneration &+= 1
            let generation = waiterGeneration
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                waiter = continuation
                waiterTimeout = Task.detached { [self] in
                    try? await Task.sleep(for: maxDelay)
                    await self.timeoutFired(generation: generation)
                }
            }
            pendingPush = false
        }

        private func timeoutFired(generation: UInt64) {
            // A timer belonging to an earlier wait must not cut a newer wait short.
            guard generation == waiterGeneration else { return }
            resumeWaiter()
        }

        private func resumeWaiter() {
            waiterTimeout?.cancel()
            waiterTimeout = nil
            guard let continuation = waiter else { return }
            waiter = nil
            continuation.resume()
        }
    }

    private static func monitorManaged(api: DeskAPI) async throws {
        let rtc = RTCReception()
        var captureAllowed = false, captureRequested = false
        let sunshine = ManagedSunshine(directory: stateFile.deletingLastPathComponent().appending(path: "Sunshine"))
        if HostSessionControls.needsAgentAccessibility {
            // Ask once, from the process that needs it, so desk-agent appears in the Accessibility list.
            // The literal value of kAXTrustedCheckOptionPrompt (that global is not concurrency-safe in Swift 6).
            let prompt = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(prompt)
        }
        let inbox = HostPushInbox()
        let sessionControls = HostSessionControls()
        // The file listener accepts only the verified controller address of the current lease.
        let peerFiles = PeerFileHost(api: api,
                                     incomingDirectory: stateFile.deletingLastPathComponent().appending(path: "p2p-incoming"))
        let authorization = HostAuthorization(device: { try await api.localDevice() },
                                              pairing: { try await api.pendingPairing() }) { generation, lease in
            await rtc.stop(at: generation)
            async let stopped: Void = sunshine.stop(revokedAt: generation)
            await peerFiles.observe(session: nil, generation: generation)
            await sessionControls.observe(activeSession: nil, eventLease: nil, eventControls: nil)
            if let lease {
                HostFileOutbox.discard(lease: lease, stateDirectory: stateFile.deletingLastPathComponent())
            }
            await stopped
            await inbox.wake()
        }

        // Neither a pending Sunshine request nor a blocked network/heartbeat call may delay expiration.
        let watchdog = Task {
            while !Task.isCancelled {
                await authorization.setReceiving(reception.enabled)
                await authorization.expireIfNeeded()
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        let revalidation = Task {
            while !Task.isCancelled {
                if !reception.enabled {
                    await authorization.setReceiving(false)
                    try? await Task.sleep(for: .milliseconds(500))
                    continue
                }
                let before = await authorization.current
                await authorization.refreshIfDue(connected: inbox.isConnected())
                let after = await authorization.current
                if before?.generation != after?.generation || before?.session != after?.session {
                    await inbox.wake()
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
        let eventWatcher = Task {
            var backoff = 1
            while !Task.isCancelled {
                do {
                    try await api.streamHostEvents(
                        onConnected: { await inbox.setConnected(true) },
                        onEvent: { payload in
                            await authorization.observe(payload)
                            await inbox.wake()
                            if payload.type == "lock-requested" { await sessionControls.lockRequested() }
                            if payload.type == "file-delivered", payload.direction == "host-to-controller" {
                                FileHandle.standardError.write(Data("控制端已直连收到「\(payload.name ?? "文件")」。\n".utf8))
                            }
                        }
                    )
                    backoff = 1
                } catch {
                    await authorization.failed(error)
                    backoff = min(backoff * 2, 15)
                }
                await inbox.setConnected(false)
                try? await Task.sleep(for: .seconds(backoff))
            }
        }

        var address: String?
        var nextHeartbeat = ContinuousClock.now
        var recovery = StreamRecoverySchedule()
        var lastError: String?
        var verifiedGeneration: UInt64?
        var rejectedLease: String?
        var pausedHeartbeat = ContinuousClock.now
        while !Task.isCancelled {
            if !reception.enabled {
                await authorization.setReceiving(false)
                verifiedGeneration = nil
                address = nil
                if ContinuousClock.now >= pausedHeartbeat {
                    do {
                        try await reportPaused(api)
                        pausedHeartbeat = .now + .seconds(27)
                    } catch {
                        pausedHeartbeat = .now + .seconds(5)
                    }
                }
                await inbox.waitNext(maxDelay: .seconds(1))
                continue
            }
            pausedHeartbeat = .now
            guard let snapshot = await authorization.current else {
                verifiedGeneration = nil
                nextHeartbeat = .now
                await inbox.waitNext(maxDelay: .seconds(1))
                continue
            }
            let generation = snapshot.generation
            let active = snapshot.session
            if generation != verifiedGeneration {
                nextHeartbeat = .now
                recovery = StreamRecoverySchedule()
            }
            if RTCBuild.enabled {
                if let active, active.rtc != true || active.directOnly != true {
                    await authorization.revoke()
                    try? await api.disconnectHostSession(lease: active.lease)
                    continue
                }
                verifiedGeneration = generation
                // A delayed stop marker from a previous connection must not cancel an immediate reconnect.
                if let requested = try? String(contentsOf: disconnectStreamFile, encoding: .utf8) {
                    try? FileManager.default.removeItem(at: disconnectStreamFile)
                    if active?.lease == requested {
                        await authorization.revoke()
                        continue
                    }
                }
                await rtc.observe(active, generation: generation, api: api)
                if ContinuousClock.now >= nextHeartbeat {
                    let ready = FileManager.default.isExecutableFile(atPath: RTCBuild.executable.path)
                    if ready, !captureAllowed {
                        captureAllowed = await RTCReception.permission(captureRequested ? "check" : "request")
                        captureRequested = true
                        if captureAllowed { Task { await RTCReception.permission("test") } }
                    }
                    do {
                        try await api.heartbeat(ready: ready && captureAllowed, address: nil,
                            issue: !ready ? .stream : captureAllowed ? nil : .capturePermission,
                            unattended: false, displays: Array(enumerateDisplays().prefix(1)),
                            encoders: ["h264"], reportsP2PFilePort: true)
                        nextHeartbeat = .now + .seconds(ready && !captureAllowed ? 5 : 25)
                    } catch {
                        _ = await authorization.failed(error)
                        nextHeartbeat = .now + .seconds(2)
                    }
                }
                await inbox.waitNext(maxDelay: .seconds(1))
                continue
            }
            if let active {
                guard active.lease != rejectedLease else {
                    await inbox.waitNext(maxDelay: .seconds(2))
                    continue
                }
                let path = await ManagedNetwork.probePath(to: active.controllerAddress ?? "",
                                                           establishing: verifiedGeneration != generation)
                guard await authorization.current?.generation == generation else { continue }
                guard active.directOnly == true, path.direct else {
                    rejectedLease = active.lease
                    await authorization.revoke()
                    FileHandle.standardError.write(Data("无法确认控制端直连，已停止串流和文件传输。\n".utf8))
                    try? await api.disconnectHostSession(lease: active.lease)
                    continue
                }
            }
            verifiedGeneration = generation
            await sessionControls.observe(activeSession: active, eventLease: nil, eventControls: nil)
            await peerFiles.observe(session: active, generation: generation)
            if (try? FileManager.default.removeItem(at: disconnectStreamFile)) != nil {
                await authorization.revoke()
                continue
            } else if (try? FileManager.default.removeItem(at: captureRetryFile)) != nil,
                      let issue = await sunshine.issue(), issue != .starting {
                await sunshine.stop()
                nextHeartbeat = .now
            }
            if let nextDisplay = active?.displayIndex {
                try? await sunshine.switchDisplay(index: nextDisplay, generation: generation)
            }
            if let active, active.transfer != nil {
                for file in HostFileOutbox.drain(stateDirectory: stateFile.deletingLastPathComponent(), lease: active.lease) {
                    Task { await peerFiles.send(fileURL: file, requestedLease: active.lease, generation: generation) }
                }
            }
            if ContinuousClock.now >= nextHeartbeat {
                nextHeartbeat = .now + .seconds(27)
                address = nil
                do {
                    let local = try await ManagedNetwork.connect(api: api, role: .host)
                    guard await authorization.current?.generation == generation else { continue }
                    guard Self.hasMeshInterface(local) else {
                        await sunshine.stop()
                        throw DeskError.response("本机组网地址还未生效，正在等待网络就绪。")
                    }
                    address = local
                    try await sunshine.start(address: local, generation: generation)
                    lastError = nil
                } catch {
                    if await authorization.failed(error) { continue }
                    if error.localizedDescription != lastError {
                        lastError = error.localizedDescription
                        FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
                    }
                }
                var issue: DeskHostIssue? = if address != nil { await sunshine.issue() } else { .network }
                // Revocation closes the host. Do not leave a restarted encoder
                // marked unavailable for a full idle heartbeat interval.
                if recovery.retrySoon(after: issue) {
                    nextHeartbeat = .now + .seconds(1)
                }
                // desk-agent itself only needs Accessibility for local input blocking (an event
                // tap in the session-guard helper). Remote input is injected by Sunshine, whose
                // permission desk-agent cannot query. Do not block hosting on a permission no
                // enabled feature uses.
                if issue == nil && HostSessionControls.needsAgentAccessibility && !AXIsProcessTrusted() {
                    issue = .accessibilityPermission
                }
                let peerListening = await peerFiles.ensureListening(address: address)
                guard await authorization.current?.generation == generation else { continue }
                do {
                    try await api.heartbeat(
                        ready: issue == nil,
                        address: address,
                        issue: issue,
                        unattended: geteuid() == 0,
                        displays: enumerateDisplays(),
                        encoders: sunshine.encoders,
                        p2pFilePort: peerListening ? DeskPeerTransferPlan.port : nil,
                        reportsP2PFilePort: true
                    )
                } catch {
                    if await authorization.failed(error) { continue }
                }
            }
            if address != nil, let job = await authorization.pendingJob,
               await authorization.current?.generation == generation,
               (try? await sunshine.handle(job, generation: generation, confirm: {
                   await authorization.confirm(job, generation: generation)
               })) == true {
                await authorization.consumed(job)
            }
            await inbox.waitNext(maxDelay: nextHeartbeat <= .now + .seconds(1) ? .seconds(1) : .seconds(2))
        }
        eventWatcher.cancel()
        revalidation.cancel()
        watchdog.cancel()
        await authorization.revoke()
        await peerFiles.shutdown()
        await sunshine.stop()
    }

    /// Require an address on a live local interface in addition to the daemon's identity.
    private static func hasMeshInterface(_ address: String) -> Bool {
        guard isTailnetIPv4(address) else { return false }
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return false }
        defer { freeifaddrs(first) }
        var expected = in_addr()
        guard inet_pton(AF_INET, address, &expected) == 1 else { return false }
        var cursor = list
        while let entry = cursor?.pointee {
            cursor = entry.ifa_next
            guard entry.ifa_flags & UInt32(IFF_UP) != 0, let addr = entry.ifa_addr,
                  addr.pointee.sa_family == AF_INET else { continue }
            let local = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            if local.s_addr == expected.s_addr { return true }
        }
        return false
    }

    /// ENOENT is the only condition that permits creating a new identity. Do not follow links,
    /// rewrite files on read, or consult a different credential store based on an inherited environment.
    private static func loadIfPresent() throws -> AgentState? {
        let fd = open(stateFile.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw IdentityError.unreadable
        }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_mode & 0o7777 == 0o600 || fchmod(fd, 0o600) == 0 else {
            throw IdentityError.unreadable
        }
        try secureStateDirectory()
        let state: AgentState
        do {
            state = try JSONDecoder().decode(AgentState.self, from: file.readToEnd() ?? Data())
        } catch DecodingError.keyNotFound(let key, _) where key.stringValue == "credential" {
            throw IdentityError.missingCredentials
        } catch DecodingError.valueNotFound(_, let context) where context.codingPath.last?.stringValue == "credential" {
            throw IdentityError.missingCredentials
        } catch {
            throw IdentityError.unreadable
        }
        // Pre-host-only deployment profiles also included a controller key.
        let needsController = state.deploymentRegistered == true && state.hostOnlyDeployment != true
        guard !state.credential.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !needsController || state.controllerKey?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            throw IdentityError.missingCredentials
        }
        return state
    }

    private static func load() throws -> AgentState {
        guard let state = try loadIfPresent() else { throw DeskError.response("请先登记这台 Mac。") }
        return state
    }

    private static func save(_ state: AgentState) throws {
        try FileManager.default.createDirectory(
            at: stateFile.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try secureStateDirectory()
        try JSONEncoder().encode(state).write(to: stateFile, options: .atomic)
        guard LocalSecretStorage.restrictPermissions(atPath: stateFile.path, mode: 0o600) else {
            throw IdentityError.unreadable
        }
    }

    /// A custom DESK_AGENT_STATE path may share a directory with unrelated files.
    private static func secureStateDirectory() throws {
        if usesDefaultStateLocation,
           !LocalSecretStorage.restrictPermissions(atPath: stateFile.deletingLastPathComponent().path, mode: 0o700) {
            throw IdentityError.unreadable
        }
    }

    /// Serializes read-modify-write cycles of the state file across agent processes (the LaunchAgent or the
    /// app's embedded `run`, plus one-shot commands the app starts), so two of them can never register
    /// different connection passwords and leave the saved one out of step with the server's hash.
    private static func withStateLock<T>(_ body: () async throws -> T) async throws -> T {
        let directory = stateFile.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lock = open(directory.appending(path: "state.lock").path, O_CREAT | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw DeskError.response("无法锁定本机状态文件。") }
        defer { close(lock) }
        guard flock(lock, LOCK_EX) == 0 else { throw DeskError.response("无法锁定本机状态文件。") }
        return try await body()
    }

    /// The saved local connection password; when there is none yet, one is generated, registered with the server
    /// (as a SHA-256 hash) and saved, all under the state lock.
    private static func ensureLocalConnectionPassword(api: DeskAPI) async throws -> String {
        try await withStateLock { () async throws -> String in
            var current = try load()
            if let existing = current.localConnectionPassword, !existing.isEmpty { return existing }
            let pwd = try generateLocalPassword()
            try await api.setConnectionPassword(password: pwd)
            current.localConnectionPassword = pwd
            try save(current)
            return pwd
        }
    }

    private static func replaceLocalConnectionPassword(_ pwd: String, api: DeskAPI) async throws {
        try await withStateLock { () async throws -> Void in
            var current = try load()
            try await api.setConnectionPassword(password: pwd)
            current.localConnectionPassword = pwd
            try save(current)
        }
    }

    private static func readSecretFromStandardInput(prompt: String) throws -> String {
        let raw: String
        if isatty(STDIN_FILENO) == 1 {
            guard let input = getpass(prompt) else { throw DeskError.response("缺少控制端凭据。") }
            raw = String(cString: input)
        } else {
            guard let data = try FileHandle.standardInput.read(upToCount: 4_097), data.count <= 4_096 else {
                throw DeskError.response("缺少控制端凭据。")
            }
            raw = String(decoding: data, as: UTF8.self)
        }
        let secret = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !secret.isEmpty else { throw DeskError.response("缺少控制端凭据。") }
        return secret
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
