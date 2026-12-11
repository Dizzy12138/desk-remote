import DeskCore
import Foundation
import Observation
import UIKit

/// Login server and one-time key for joining the Headscale mesh from the Tailscale iOS app.
struct MeshEnrollment: Equatable, Sendable {
    let loginServer: String
    /// One-time pre-auth key (valid for a few minutes); nil when this controller already has a mesh node.
    let key: String?
}

struct MobileTransfer: Equatable, Identifiable, Sendable {
    let id: UUID
    let name: String
    var sent: Int
    var total: Int

    var fraction: Double { total > 0 ? min(1, Double(sent) / Double(total)) : 0 }
}

@MainActor
@Observable
final class MobileModel {
    private(set) var credentials: MobileCredentials?
    private(set) var devices: [DeskDevice] = []
    private(set) var loadingDevices = false
    private(set) var busy = false
    private(set) var stage: String?
    private(set) var waitingConsent = false
    private(set) var totpRequired = false
    private(set) var mesh: MeshEnrollment?
    private(set) var meshLoading = false
    private(set) var managedNetwork: Bool?

    /// The active session as last reported by `GET /v1/sessions/:id`.
    private(set) var session: DeskLease?
    private(set) var sessionDeviceName: String?
    private(set) var controls = DeskSessionControls.off
    private(set) var controlsBusy = false
    private(set) var reportedPath: DeskStreamPathClass?
    private(set) var recommendedProfile: DeskStreamProfile?
    private(set) var pairingSubmitted = false
    private(set) var pairingCompleted = false
    private(set) var transfer: MobileTransfer?

    var errorMessage: String?
    var infoMessage: String?

    var quality: StreamQuality {
        didSet { UserDefaults.standard.set(quality.tier, forKey: "streamQualityTier") }
    }

    var meshJoined: Bool {
        didSet { UserDefaults.standard.set(meshJoined, forKey: "meshJoined") }
    }

    @ObservationIgnored private var renewal: Task<Void, Never>?
    @ObservationIgnored private var connectTask: Task<Void, Never>?
    @ObservationIgnored private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    init() {
        credentials = MobileKeychain.load()
        let savedTier = UserDefaults.standard.string(forKey: "streamQualityTier")
        quality = StreamQuality.allCases.first { $0.tier == savedTier } ?? .auto
        meshJoined = UserDefaults.standard.bool(forKey: "meshJoined")
    }

    private var api: DeskAPI? {
        guard let credentials else { return nil }
        return try? DeskAPI(server: credentials.server, key: credentials.key)
    }

    var capabilities: DeskSessionCapabilities? { session?.capabilities }

    // MARK: Sign-in

    /// Direct phone/e-mail sign-in; passing `controllerName` provisions a personal controller key for this
    /// iPhone/iPad (the same native-client flow the Mac app uses).
    func signIn(server: String, account: String, password: String, totp: String, organization: String) async -> Bool {
        guard !busy else { return false }
        busy = true
        errorMessage = nil
        defer { busy = false }
        do {
            let target = server.trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let anonymous = try DeskAPI(server: target)
            let controllerName = String("\(UIDevice.current.name) · 移动端".prefix(100))
            let result = try await anonymous.directLogin(
                account: account.trimmingCharacters(in: .whitespacesAndNewlines),
                password: password,
                totp: totp.isEmpty ? nil : totp,
                organization: organization.isEmpty ? nil : organization,
                controllerName: controllerName,
                bindHost: false
            )
            guard let controller = result.controller else {
                throw DeskError.response("当前组织要求先在网页后台开启两步验证（2FA），完成后再登录。")
            }
            let saved = MobileCredentials(server: target, key: controller.key, account: result.user.displayAccount)
            try MobileKeychain.save(saved)
            credentials = saved
            totpRequired = false
            meshJoined = false
            mesh = nil
            await refreshDevices()
            return true
        } catch DeskError.totpRequired(let message) {
            totpRequired = true
            errorMessage = message
        } catch {
            errorMessage = error.localizedDescription
        }
        return false
    }

    func signOut() async {
        await endSession()
        MobileKeychain.clear()
        credentials = nil
        devices = []
        mesh = nil
        managedNetwork = nil
        meshJoined = false
    }

    // MARK: Devices and mesh

    func refreshDevices() async {
        guard let api, !loadingDevices else { return }
        loadingDevices = true
        defer { loadingDevices = false }
        do {
            devices = try await api.devices()
        } catch DeskError.unauthorized(let message) {
            errorMessage = "登录已失效，请重新登录：\(message)"
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Fetches the mesh login server and a one-time key for the controller role (`POST /v1/network/controller`).
    func loadMeshEnrollment() async {
        guard let api, !meshLoading else { return }
        meshLoading = true
        defer { meshLoading = false }
        do {
            let managed = try await api.usesManagedNetwork()
            managedNetwork = managed
            guard managed else { return }
            let identity = try await api.networkIdentity(role: .controller)
            do {
                let ticket = try await api.networkTicket(role: .controller)
                mesh = MeshEnrollment(loginServer: ticket.server, key: ticket.key)
            } catch DeskError.response(_, status: 409) {
                // NETWORK_NODE_EXISTS: this controller already joined from this (or another) device.
                mesh = MeshEnrollment(loginServer: identity.server, key: nil)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: Connecting

    func connect(device: DeskDevice) {
        let quality = quality
        let deviceID = device.id
        begin(deviceName: device.name) { api in
            try await api.acquire(deviceID: deviceID, quality: quality)
        }
    }

    func connect(code: String, password: String) {
        let quality = quality
        begin(deviceName: "设备 \(code)") { api in
            try await api.acquire(code: code, password: password, quality: quality)
        }
    }

    func cancelConnecting() {
        connectTask?.cancel()
    }

    private func begin(deviceName: String, acquire: @escaping @Sendable (DeskAPI) async throws -> DeskLease) {
        guard connectTask == nil, session == nil, let api else { return }
        connectTask = Task { [weak self] in
            await self?.start(api: api, deviceName: deviceName, acquire: acquire)
            self?.connectTask = nil
        }
    }

    private func start(api: DeskAPI, deviceName: String,
                       acquire: @Sendable (DeskAPI) async throws -> DeskLease) async {
        busy = true
        errorMessage = nil
        stage = "验证设备访问权限"
        var pendingLease: String?
        defer {
            busy = false
            stage = nil
            waitingConsent = false
        }
        do {
            var lease = try await acquire(api)
            pendingLease = lease.lease
            if lease.isPending {
                waitingConsent = true
                stage = "等待对方在电脑上确认连接…"
                lease = try await waitForConsent(api: api, lease: lease.lease)
                waitingConsent = false
            }
            try Task.checkCancellation()
            guard let address = lease.address, !address.isEmpty else {
                throw DeskError.response("未获取到被控设备的组网地址，请确认对方已接入私网。")
            }
            pendingLease = nil
            sessionDeviceName = deviceName
            pairingSubmitted = false
            pairingCompleted = lease.pin == nil
            reportedPath = nil
            recommendedProfile = nil
            apply(lease)
            keepAlive(api: api, lease: lease.lease)
        } catch is CancellationError {
            if let pendingLease { try? await api.release(pendingLease) }
        } catch {
            if let pendingLease { try? await api.release(pendingLease) }
            errorMessage = error.localizedDescription
        }
    }

    /// Waits for host consent over SSE, falling back to polling when a proxy buffers the event stream.
    private func waitForConsent(api: DeskAPI, lease: String) async throws -> DeskLease {
        while true {
            try Task.checkCancellation()
            do {
                return try await api.awaitSessionConsent(lease: lease)
            } catch let error as DeskError {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try await Task.sleep(for: .seconds(2))
                let status = try await api.sessionStatus(lease: lease)
                if !status.isPending { return status }
            }
        }
    }

    private func apply(_ lease: DeskLease) {
        session = lease
        if let current = lease.controls { controls = current }
        if let path = lease.streamPath.flatMap(DeskStreamPathClass.init(rawValue:)) {
            reportedPath = path
        }
        if recommendedProfile == nil, let stream = lease.stream {
            recommendedProfile = quality.capped(reportedPath == .relay ? stream.relay : stream.direct,
                                                direct: reportedPath != .relay)
        }
    }

    /// Renews the lease every 15 s and refreshes controls / path from the session status. Transient failures
    /// (no network right after a resume, a 5xx) are retried after 3 s a few times; only a definite answer
    /// (409 expired, 401) or repeated failures end the session.
    private func keepAlive(api: DeskAPI, lease: String) {
        renewal?.cancel()
        renewal = Task { [weak self] in
            var failures = 0
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(failures == 0 ? 15 : 3))
                } catch {
                    return
                }
                do {
                    try await self?.renewOnce(api: api, lease: lease)
                    failures = 0
                } catch {
                    guard !Task.isCancelled else { return }
                    failures += 1
                    if failures < 3, MobileModel.isTransientRenewFailure(error) { continue }
                    self?.sessionEnded("远控会话已结束：\(error.localizedDescription)")
                    return
                }
            }
        }
    }

    nonisolated private static func isTransientRenewFailure(_ error: any Error) -> Bool {
        if let urlError = error as? URLError { return urlError.code != .cancelled }
        if let deskError = error as? DeskError, case .response(_, let status?) = deskError {
            return status == 408 || status == 429 || (500...599).contains(status)
        }
        return false
    }

    private func renewOnce(api: DeskAPI, lease: String) async throws {
        try await api.renew(lease)
        if let status = try? await api.sessionStatus(lease: lease), session?.lease == lease {
            apply(status)
        }
    }

    private func sessionEnded(_ message: String?) {
        renewal?.cancel()
        renewal = nil
        session = nil
        sessionDeviceName = nil
        controls = .off
        reportedPath = nil
        recommendedProfile = nil
        transfer = nil
        if let message { errorMessage = message }
        endBackgroundTask()
        Task { await refreshDevices() }
    }

    func endSession() async {
        connectTask?.cancel()
        guard let lease = session?.lease else { return }
        renewal?.cancel()
        if let api { try? await api.release(lease) }
        sessionEnded(nil)
    }

    // MARK: Background

    /// Asks the server to hold the session for 10 minutes *before* handing the screen to Moonlight, so the hold
    /// is in place even if iOS suspends us before `didEnterBackground` can send it. Waits at most 3 s.
    func openMoonlight() async {
        if let lease = session?.lease, let api {
            await withTaskGroup(of: Void.self) { group in
                group.addTask { try? await api.renew(lease, holdSeconds: 600) }
                group.addTask { try? await Task.sleep(for: .seconds(3)) }
                await group.next()
                group.cancelAll()
            }
        }
        ExternalApps.open(ExternalApps.moonlight, fallback: ExternalApps.moonlightStore)
    }


    /// iOS suspends the app soon after Moonlight comes to the front; ask for the extra background time so the
    /// lease keeps renewing as long as the system allows (and holds the lease for 10 minutes server-side).
    func didEnterBackground() {
        guard let lease = session?.lease, backgroundTask == .invalid else { return }
        // Renewals stop once iOS suspends us; ask the server to hold the session for 10 minutes.
        if let api { Task { try? await api.renew(lease, holdSeconds: 600) } }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "DeskRemoteLease") { [weak self] in
            MainActor.assumeIsolated { self?.endBackgroundTask() }
        }
    }

    func willEnterForeground() async {
        endBackgroundTask()
        guard let api, let lease = session?.lease else { return }
        do {
            try await renewOnce(api: api, lease: lease)
        } catch {
            // The network is often not back yet right after a resume; the renewal loop keeps retrying those.
            guard !MobileModel.isTransientRenewFailure(error), session?.lease == lease else { return }
            sessionEnded("远控会话已结束：\(error.localizedDescription)")
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    // MARK: Pairing (mobile Moonlight shows its own PIN)

    func submitPairingPin(_ pin: String) async {
        guard let api, let lease = session?.lease else { return }
        do {
            try await api.setPairingPin(lease: lease, pin: pin)
            pairingSubmitted = true
            infoMessage = "PIN 已提交，被控端会自动接受配对。Moonlight 显示配对成功后点「配对完成」。"
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func completePairing() async {
        guard let api, let lease = session?.lease else { return }
        do {
            try await api.completePairing(lease: lease)
            pairingCompleted = true
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: Session controls

    func updateControls(privacyScreen: Bool? = nil, blockInput: Bool? = nil, lockOnEnd: Bool? = nil) async {
        guard let api, let lease = session?.lease, !controlsBusy else { return }
        controlsBusy = true
        defer { controlsBusy = false }
        do {
            let updated = try await api.setSessionControls(lease: lease, privacyScreen: privacyScreen,
                                                           blockInput: blockInput, lockOnEnd: lockOnEnd)
            if session?.lease == lease { controls = updated }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func lockNow() async {
        guard let api, let lease = session?.lease else { return }
        do {
            try await api.lockHost(lease: lease)
            infoMessage = "已请求对方电脑立即锁屏。"
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: Path report

    /// The Tailscale app shows whether the peer is direct or relayed; report it to get the recommended profile.
    func reportPath(_ path: DeskStreamPathClass) async {
        guard let api, let lease = session?.lease else { return }
        do {
            let profile = try await api.reportStreamPath(lease: lease, path: path, tier: recommendedProfile?.tier,
                                                         quality: quality)
            reportedPath = path
            recommendedProfile = quality.capped(profile, direct: path != .relay)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: Clipboard and files

    func sendClipboard() async {
        guard let api, let lease = session?.lease else { return }
        guard let text = UIPasteboard.general.string, !text.isEmpty else {
            errorMessage = "剪贴板中没有可发送的文本。"
            return
        }
        do {
            _ = try await api.pushClipboard(lease: lease, text: text)
            infoMessage = "已将剪贴板发送到远端。"
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func pullClipboard() async {
        guard let api, let lease = session?.lease else { return }
        do {
            let state = try await api.pullClipboard(lease: lease)
            if let text = state.text, !text.isEmpty {
                UIPasteboard.general.string = text
                infoMessage = "已复制远端剪贴板。"
            } else {
                infoMessage = "远端剪贴板暂无内容。"
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Sends a file chosen in the Files picker. Picker URLs are security scoped: access is held for the whole
    /// (resumable) upload.
    func sendFile(_ url: URL) async {
        guard let api, let lease = session?.lease, transfer == nil else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let id = UUID()
        let name = url.lastPathComponent
        transfer = MobileTransfer(id: id, name: name, sent: 0, total: 0)
        defer { if transfer?.id == id { transfer = nil } }
        do {
            let sent: DeskTransferredFile
            if capabilities?.resumableUpload == true {
                sent = try await api.uploadSessionFileResumable(lease: lease, fileURL: url) { [weak self] done, total in
                    Task { @MainActor in
                        guard let self, self.transfer?.id == id else { return }
                        self.transfer = MobileTransfer(id: id, name: name, sent: done, total: total)
                    }
                }
            } else {
                sent = try await api.uploadSessionFile(lease: lease, fileURL: url)
            }
            infoMessage = "已发送「\(sent.name)」（SHA-256 已校验）。"
        } catch {
            errorMessage = "发送「\(name)」失败：\(error.localizedDescription)"
        }
    }
}
