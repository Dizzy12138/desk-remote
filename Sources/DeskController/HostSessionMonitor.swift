import AppKit
import DeskCore
import Observation

@MainActor
@Observable
final class HostSessionMonitor {
    var localDevice: DeskLocalDevice?
    var hostServer: String?
    var localConnectionPassword: String?
    private(set) var actionBusy = false
    private(set) var loginIssue: String?
    @ObservationIgnored private let loginState: () async -> HostAgentClient.LoginState

    init(loginState: @escaping () async -> HostAgentClient.LoginState = { await HostAgentClient.loginState() }) {
        self.loginState = loginState
    }
    private(set) var receiving = DeskReception().enabled
    private(set) var monitorIssue: String?
    private(set) var checked = false
    private(set) var maintaining = false
    @ObservationIgnored private var polling: Task<Void, Never>?
    @ObservationIgnored private var requestID = UUID()
    @ObservationIgnored var showRequest: (() -> Void)?
    private var lastAlertedLease: String?
    private var agentChecked = false
    private(set) var identityIssue: String?
    @ObservationIgnored private var reloadTask: Task<Void, Never>?
    var upgradeError: String?
    @ObservationIgnored private var embeddedAgent: Process?
    @ObservationIgnored private var lastAgentEnsure = Date.distantPast

    func startPolling() {
        guard polling == nil else { return }
        polling = Task { [weak self] in
            while !Task.isCancelled, let self {
                await self.reload()
                do { try await Task.sleep(for: .seconds(self.hostServer == nil ? 10 : 2)) }
                catch { return }
            }
        }
    }

    private func invalidate() {
        requestID = UUID()
        reloadTask?.cancel()
        reloadTask = nil
        localDevice = nil
        localConnectionPassword = nil
        lastAlertedLease = nil
        monitorIssue = nil
        loginIssue = nil
    }

    func prepareMaintenance() {
        maintaining = true
        invalidate()
        stopEmbeddedAgent()
    }

    func completeUninstall() {
        polling?.cancel()
        polling = nil
        didBind(nil)
        maintaining = false
    }

    func finishMaintenance() async {
        maintaining = false
        didBind(hostServer)
        await reload(recheck: true)
    }

    func didBind(_ server: String?) {
        invalidate()
        hostServer = server
        agentChecked = false
        identityIssue = nil
        upgradeError = nil
    }

    func changeReception(_ enabled: Bool) async throws {
        guard !maintaining, !actionBusy, loginIssue == nil, receiving != enabled else { return }
        actionBusy = true
        defer { actionBusy = false }
        invalidate()
        do {
            _ = try await HostAgentClient.localValue(enabled ? "resume-reception" : "pause-reception")
        } catch {
            receiving = DeskReception().enabled
            if !receiving && !enabled {
                throw DeskError.response("本机已关闭接收。暂时无法同步状态，联网后将自动重试。")
            }
            throw error
        }
        receiving = DeskReception().enabled
    }

    func restoreIdentity(_ restore: @Sendable @escaping () async throws -> Void) async throws {
        guard identityIssue != nil, !maintaining, !actionBusy else { return }
        actionBusy = true
        let operation = requestID
        do {
            // A nonisolated async operation runs away from the UI and inherits cancellation.
            try Task.checkCancellation()
            try await restore()
        } catch {
            actionBusy = false
            throw error
        }
        actionBusy = false
        guard requestID == operation, !maintaining else { return }
        await reload(recheck: true)
        if !Task.isCancelled, identityIssue == nil, loginIssue == nil, upgradeError == nil,
           hostServer != nil, !maintaining {
            await HostAgentClient.wakeRestoredAgent()
        }
    }

    func pauseDuringRecovery() throws {
        guard identityIssue != nil, !actionBusy, !maintaining else { return }
        try DeskReception().pause()
        receiving = false
        localConnectionPassword = nil
    }

    func requireRecovery(_ error: HostIdentityError) {
        invalidate()
        checked = true
        stopEmbeddedAgent()
        hostServer = nil
        agentChecked = false
        identityIssue = error.localizedDescription
    }

    func reload(recheck: Bool = false) async {
        guard !maintaining, !actionBusy else { return }
        if let reloadTask { return await reloadTask.value }
        guard identityIssue == nil || recheck else { return }
        if recheck { upgradeError = nil; lastAgentEnsure = .distantPast }
        let id = UUID()
        requestID = id
        let task = Task {
            guard !Task.isCancelled, id == requestID else { return }
            defer { if id == requestID { checked = true } }
            do {
                try await refreshHost()
                try Task.checkCancellation()
                identityIssue = nil
                monitorIssue = nil
            } catch let error as HostIdentityError {
                if id == requestID { requireRecovery(error) }
            } catch {
                guard id == requestID else { return }
                monitorIssue = "暂时无法确认本机状态，将自动重试。"
            }
        }
        reloadTask = task
        await task.value
        if id == requestID { reloadTask = nil }
    }

    private func refreshHost() async throws {
        receiving = DeskReception().enabled
        if !receiving { localConnectionPassword = nil }
        if hostServer == nil {
            let server = try await HostAgentClient.existingServer()
            try Task.checkCancellation()
            hostServer = server
        }
        guard hostServer != nil, upgradeError == nil else { return }
        if !agentChecked {
            do {
                if RTCBuild.enabled, let hostServer {
                    try await DeskAPI(server: hostServer).requireRTCServer()
                }
                try await HostAgentClient.upgradeExistingAgent()
                try Task.checkCancellation()
                agentChecked = true
                lastAgentEnsure = Date()
            } catch let error as HostIdentityError {
                throw error
            } catch {
                try Task.checkCancellation()
                upgradeError = "本机代理更新失败，请重新打开应用重试。\(error.localizedDescription)"
                return
            }
        }
        // Re-read system policy before any fallback, including an immediate heartbeat.
        // A disabled login item must stay disabled even if the app remains open.
        if !DeskReception().agentRunning || embeddedAgent?.isRunning == true || loginIssue != nil {
            let policy = await loginState()
            try Task.checkCancellation()
            if policy != .enabled {
                stopEmbeddedAgent()
                localDevice = nil
                localConnectionPassword = nil
                lastAlertedLease = nil
                loginIssue = policy == .disabled
                    ? "系统已关闭后台接收。如需接收连接，请在“登录项与扩展”中允许 Desk Remote。"
                    : "暂时无法核对后台接收权限。请稍后重新检查。"
                return
            }
        }
        loginIssue = nil
        ensureAgentRunning()
        if receiving && localConnectionPassword == nil {
            do {
                let pwd = try await HostAgentClient.localValue("get-connection-password")
                try Task.checkCancellation()
                if !pwd.isEmpty { localConnectionPassword = pwd }
            } catch let error as HostIdentityError { throw error }
            catch { /* Password availability does not gate health checks. */ }
        }
        try Task.checkCancellation()
        let value = try await HostAgentClient.localValue("device-health")
        let device = try JSONDecoder().decode(DeskLocalDevice.self, from: Data(value.utf8))
        try Task.checkCancellation()
        localDevice = device
        if receiving && device.statusDetail == "设备离线" {
            _ = try await HostAgentClient.localValue("once")
            try Task.checkCancellation()
            let refreshed = try await HostAgentClient.localValue("device-health")
            try Task.checkCancellation()
            localDevice = try JSONDecoder().decode(DeskLocalDevice.self, from: Data(refreshed.utf8))
        }
        if receiving, let pending = localDevice?.pendingSession, pending.lease != lastAlertedLease {
            lastAlertedLease = pending.lease
            showRequest?()
            NSApplication.shared.activate(ignoringOtherApps: true)
        } else if localDevice?.pendingSession == nil {
            lastAlertedLease = nil
        }
    }

    private func ensureAgentRunning() {
        if let embeddedAgent, embeddedAgent.isRunning { return }
        // The login agent owns a lock for its lifetime. Never spawn a second helper every poll.
        if DeskReception().agentRunning { return }
        guard Date().timeIntervalSince(lastAgentEnsure) > 15 else { return }
        lastAgentEnsure = Date()
        embeddedAgent = HostAgentClient.spawnBackgroundAgent()
    }

    func stopEmbeddedAgent() {
        if let embeddedAgent, embeddedAgent.isRunning {
            embeddedAgent.terminate()
        }
        embeddedAgent = nil
    }

    func decide(lease: String, approve: Bool, onError: (String) -> Void) async {
        guard localDevice?.pendingSession?.lease == lease, !approve || (receiving && DeskReception().enabled && monitorIssue == nil) else { return }
        await perform([approve ? "approve-session" : "reject-session", lease], onError: onError)
    }

    func disconnectHost(lease: String, onError: (String) -> Void) async {
        guard localDevice?.activeSession?.lease == lease else { return }
        await perform(["disconnect-session", lease], onError: onError)
    }

    private func perform(_ command: [String], onError: (String) -> Void) async {
        guard !actionBusy, !maintaining, identityIssue == nil, loginIssue == nil else { return }
        actionBusy = true
        // Discard any pre-action snapshot before a decision; never reuse it as the result.
        requestID = UUID()
        let operation = requestID
        reloadTask?.cancel()
        reloadTask = nil
        do {
            _ = try await HostAgentClient.hostCommand(command)
        } catch let error as HostIdentityError {
            if operation == requestID { requireRecovery(error) }
        } catch {
            if operation == requestID { onError(error.localizedDescription) }
        }
        actionBusy = false
        if operation == requestID { await reload() }
    }
}
