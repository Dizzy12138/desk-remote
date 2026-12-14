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
    /// A host file being received peer-to-peer (`file-offered`).
    private(set) var receiving: MobileTransfer?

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
    @ObservationIgnored private var sessionEvents: Task<Void, Never>?
    @ObservationIgnored private var offerLedger = DeskOfferLedger()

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
            errorMessage = Self.describe(error)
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
            errorMessage = Self.describe(error)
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
            errorMessage = Self.describe(error)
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
            followSessionEvents(api: api, lease: lease.lease)
        } catch is CancellationError {
            if let pendingLease { try? await api.release(pendingLease) }
        } catch {
            if let pendingLease { try? await api.release(pendingLease) }
            errorMessage = Self.describe(error)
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

    /// Paths the app can show or report. Sessions are direct-only: the server ends a session that reports a relay
    /// path (409 `DIRECT_REQUIRED`), so a relay value is never offered or reported.
    static let reportablePaths: [DeskStreamPathClass] = [.direct, .local]

    private func apply(_ lease: DeskLease) {
        session = lease
        if let current = lease.controls { controls = current }
        if let path = lease.streamPath.flatMap(DeskStreamPathClass.init(rawValue:)),
           Self.reportablePaths.contains(path) {
            reportedPath = path
        }
        if recommendedProfile == nil, let stream = lease.stream {
            recommendedProfile = quality.capped(stream.direct, direct: true)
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
                    let reason = await MobileModel.preciseEndReason(api: api, lease: lease, error: error)
                    self?.sessionEnded("远控会话已结束：\(MobileModel.describe(reason))")
                    return
                }
            }
        }
    }

    /// Renewal only says the lease is gone; the session status says why (e.g. 409 `DIRECT_REQUIRED`).
    nonisolated private static func preciseEndReason(api: DeskAPI, lease: String, error: any Error) async -> any Error {
        do {
            _ = try await api.sessionStatus(lease: lease)
            return error
        } catch {
            return error
        }
    }

    /// What to try when two devices cannot connect directly (mirrors the Android app).
    nonisolated static let directGuidance = "Desk Remote 只在两台设备之间直接连接，服务器不中转画面、文件或剪贴板。请依次尝试："
        + "① 确认双方设备都已开机、在线并已登录；② 切换网络（例如改用手机热点）后重新连接；"
        + "③ 在公司或学校网络中，请联系 IT 放行 UDP 出站连接。"

    /// Plain Chinese for an error. The direct-only refusals (409 `DIRECT_REQUIRED`, 410 `RELAY_DISABLED`) and
    /// failed direct file transfers get guidance; a bare status line is replaced by readable text.
    nonisolated static func describe(_ error: any Error) -> String {
        if let deskError = error as? DeskError, case .directPathRequired(let message) = deskError {
            return message + "\n" + directGuidance
        }
        guard let deskError = error as? DeskError, case .response(let message, let status) = deskError else {
            return error.localizedDescription
        }
        if status == 410 {
            return "此功能需要设备直连，服务器不再中转文件或剪贴板。请把双方更新到最新版本后重新连接。\n" + directGuidance
        }
        if message.contains("文件直连不可用") {
            let action = message.contains("接收") ? "文件未接收" : "文件未发送"
            return "无法直连对方，\(action)。\n" + directGuidance
        }
        if status == 409, message.contains("直连") || message.contains("中继") {
            return message + "\n" + directGuidance
        }
        if let status, message.hasPrefix("服务请求失败（") {
            return fallbackMessage(status: status)
        }
        return message
    }

    nonisolated private static func fallbackMessage(status: Int) -> String {
        let plain: String
        switch status {
        case 400: plain = "请求内容无效，请检查输入后重试"
        case 401: plain = "登录已失效，请重新登录"
        case 402: plain = "账号的服务已到期，请联系管理员续费"
        case 403: plain = "没有权限执行此操作"
        case 404: plain = "要访问的内容不存在或已结束"
        case 409: plain = "操作与当前状态冲突，请刷新后重试"
        case 410: plain = "此功能已停用，请更新应用"
        case 413: plain = "内容过大，无法发送"
        case 429: plain = "请求过于频繁，请稍后再试"
        case 500...599: plain = "服务暂时不可用，请稍后再试"
        default: plain = "操作失败，请稍后重试"
        }
        return "\(plain)（HTTP \(status)）"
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
        sessionEvents?.cancel()
        sessionEvents = nil
        receiving = nil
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
            let reason = await MobileModel.preciseEndReason(api: api, lease: lease, error: error)
            sessionEnded("远控会话已结束：\(MobileModel.describe(reason))")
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
            errorMessage = Self.describe(error)
        }
    }

    func completePairing() async {
        guard let api, let lease = session?.lease else { return }
        do {
            try await api.completePairing(lease: lease)
            pairingCompleted = true
        } catch {
            errorMessage = Self.describe(error)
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
            errorMessage = Self.describe(error)
        }
    }

    func lockNow() async {
        guard let api, let lease = session?.lease else { return }
        do {
            try await api.lockHost(lease: lease)
            infoMessage = "已请求对方电脑立即锁屏。"
        } catch {
            errorMessage = Self.describe(error)
        }
    }

    // MARK: Path report

    /// Reports that Moonlight reaches the host directly (or on the local network) to get the recommended
    /// profile. Only `direct` and `local` exist here: a relayed session is ended by the server.
    func reportPath(_ path: DeskStreamPathClass) async {
        guard Self.reportablePaths.contains(path), let api, let lease = session?.lease else { return }
        do {
            let profile = try await api.reportStreamPath(lease: lease, path: path, tier: recommendedProfile?.tier,
                                                         quality: quality)
            reportedPath = path
            recommendedProfile = quality.capped(profile, direct: true)
        } catch {
            errorMessage = Self.describe(error)
        }
    }

    // MARK: Files (peer-to-peer only; the server never relays the clipboard or files)

    /// Sends a file chosen in the Files picker straight to the host over the mesh. Without a `p2p` endpoint that
    /// answers the file is not sent (there is no server relay). Picker URLs are security scoped: access is held
    /// for the whole upload.
    func sendFile(_ url: URL) async {
        guard let api, let lease = session?.lease, transfer == nil else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let id = UUID()
        let name = url.lastPathComponent
        transfer = MobileTransfer(id: id, name: name, sent: 0, total: 0)
        defer { if transfer?.id == id { transfer = nil } }
        do {
            let sent = try await DeskFileTransfer.sendToHost(
                api: api, lease: lease, peer: currentPeer, fileURL: url, resumableRelay: false
            ) { [weak self] done, total in
                Task { @MainActor in
                    guard let self, self.transfer?.id == id else { return }
                    self.transfer = MobileTransfer(id: id, name: name, sent: done, total: total)
                }
            }
            infoMessage = "已发送「\(sent.file.name)」（直连，SHA-256 已校验）。"
        } catch {
            errorMessage = "发送「\(name)」失败：\(Self.describe(error))"
        }
    }

    /// The `p2p` endpoint from the last session status (refreshed by every renewal).
    private var currentPeer: DeskPeerEndpoint? {
        capabilities?.fileTransfer == false ? nil : session?.p2p
    }

    /// Received host files go to the app's Documents/DeskRemote folder.
    private static func downloadTarget(for rawName: String) -> URL {
        var name = rawName.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        if name.isEmpty || name.hasPrefix(".") { name = "received-\(name)" }
        let folder = URL.documentsDirectory.appending(path: "DeskRemote")
        return DeskTransferPlan.uniqueDestination(folder.appending(path: name)) {
            FileManager.default.fileExists(atPath: $0.path)
        }
    }

    /// Follows the controller event stream: files the host offers are downloaded directly, each announced once.
    private func followSessionEvents(api: DeskAPI, lease: String) {
        sessionEvents?.cancel()
        offerLedger = DeskOfferLedger()
        sessionEvents = Task { [weak self] in
            var backoff = 1
            while !Task.isCancelled {
                do {
                    try await api.streamControllerUpdates(lease: lease) { [weak self] update in
                        await self?.handleSessionUpdate(update, api: api, lease: lease)
                    }
                    backoff = 1
                } catch let error as DeskError {
                    if case .response(_, let status?) = error, (400..<500).contains(status) { return }
                    if case .unauthorized = error { return }
                    backoff = min(backoff * 2, 15)
                } catch {
                    backoff = min(backoff * 2, 15)
                }
                // Suspended in the background the stream simply drops; reconnect after a short wait.
                do { try await Task.sleep(for: .seconds(backoff)) } catch { return }
            }
        }
    }

    private func handleSessionUpdate(_ update: DeskControllerUpdate, api: DeskAPI, lease: String) async {
        guard session?.lease == lease, capabilities?.fileTransfer != false else { return }
        switch update.type {
        case "file-offered":
            guard let offer = DeskPeerOffer(update), offerLedger.acceptOffer(fileId: offer.fileId) else { return }
            Task { await receiveOffer(offer, api: api, lease: lease) }
        default:
            // `file-delivered` confirms a direct upload already reported as sent. Relay events of older hosts
            // (`file-transferred`) are ignored: the server no longer stores files.
            break
        }
    }

    private func receivingProgress(_ id: UUID, name: String) -> @Sendable (Int, Int?) -> Void {
        { [weak self] received, total in
            Task { @MainActor in
                guard let self, self.receiving?.id == id else { return }
                self.receiving = MobileTransfer(id: id, name: name, sent: received, total: total ?? 0)
            }
        }
    }

    private func receiveOffer(_ offer: DeskPeerOffer, api: DeskAPI, lease: String) async {
        let id = UUID()
        receiving = MobileTransfer(id: id, name: offer.name, sent: 0, total: offer.size)
        defer { if receiving?.id == id { receiving = nil } }
        do {
            let outcome = try await DeskFileTransfer.receiveOffer(
                api: api, lease: lease, peer: currentPeer, offer: offer,
                destination: Self.downloadTarget(for: offer.name), progress: receivingProgress(id, name: offer.name))
            if case .delivered = outcome, session?.lease == lease {
                infoMessage = "已接收「\(offer.name)」，保存在本 App 的 DeskRemote 文件夹。"
            }
        } catch is CancellationError {
        } catch {
            if session?.lease == lease { errorMessage = "接收「\(offer.name)」失败：\(Self.describe(error))" }
        }
    }
}
