import DeskCore
import Foundation
import SwiftUI

/// The operator key lives in a 0600 file inside a 0700 directory rather than the Keychain: the legacy
/// Keychain prompts for the login password after every ad-hoc rebuild (see b094841), and the
/// data-protection Keychain requires a provisioned keychain-access-group entitlement that ad-hoc
/// signed builds do not have. Permissions are re-checked on every load and save.
struct ControllerSettings: Codable, Equatable {
    let server: String
    let key: String

    private static var storeFile: URL {
        URL.applicationSupportDirectory.appending(path: "DeskRemote/controller.json")
    }

    private static func enforceStoragePermissions() {
        LocalSecretStorage.restrictPermissions(atPath: storeFile.deletingLastPathComponent().path, mode: 0o700)
        if FileManager.default.fileExists(atPath: storeFile.path) {
            LocalSecretStorage.restrictPermissions(atPath: storeFile.path, mode: 0o600)
        }
    }

    static func load() -> Self? {
        let environment = ProcessInfo.processInfo.environment
        if let server = environment["DESK_SERVER"], let key = environment["DESK_OPERATOR_KEY"] {
            return Self(server: server, key: key)
        }
        enforceStoragePermissions()
        guard let data = try? Data(contentsOf: storeFile),
              let saved = try? JSONDecoder().decode(Self.self, from: data),
              !saved.server.isEmpty, !saved.key.isEmpty else {
            return nil
        }
        return saved
    }

    func save() throws {
        let dir = Self.storeFile.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let encoded = try JSONEncoder().encode(self)
        try encoded.write(to: Self.storeFile, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.storeFile.path)
        Self.enforceStoragePermissions()
        UserDefaults.standard.set(server, forKey: "server")
    }

    static func clear() {
        try? FileManager.default.removeItem(at: storeFile)
        UserDefaults.standard.removeObject(forKey: "server")
        UserDefaults.standard.removeObject(forKey: "accountDisplayName")
    }
}

/// Progress of a file being sent to the remote host (resumable upload).
struct FileTransferStatus: Equatable, Identifiable {
    let id: UUID
    let name: String
    var sent: Int
    var total: Int

    var fraction: Double { total > 0 ? min(1, Double(sent) / Double(total)) : 0 }
}

@MainActor
@Observable
final class ControllerModel {
    private(set) var settings: ControllerSettings?
    private(set) var accountDisplayName: String?
    private(set) var devices: [DeskDevice] = []
    private(set) var monitorError: String?
    private(set) var loading = false
    private(set) var loaded = false
    private(set) var activeDevice: String?
    private(set) var activeLease: String?
    private(set) var activeDisplays: [DeskDisplayInfo] = []
    private(set) var selectedDisplayIndex: Int = 0
    private(set) var activeCapabilities: DeskSessionCapabilities?
    /// Network path (direct or relayed) and stream profile of the current session, shown in the session toolbar.
    private(set) var activePath: DeskNetworkPath?
    private(set) var activeProfile: DeskStreamProfile?
    private(set) var busy = false
    private(set) var waitingConsentLease: String?
    private(set) var connectionStage: String?
    private(set) var updateStatus: DeskUpdateStatus?
    /// Privacy screen / input blocking / lock-on-end of the current session.
    private(set) var activeControls = DeskSessionControls.off
    private(set) var controlsBusy = false
    private(set) var transfer: FileTransferStatus?
    /// A host file being received (offered for direct download or relayed).
    private(set) var receiving: FileTransferStatus?
    /// One-line confirmation for the window (file received); the view shows it and clears it.
    var sessionNotice: String?
    var sessionError: String?

    @ObservationIgnored private var player: Process?
    @ObservationIgnored private var adaptation: Task<Void, Never>?
    @ObservationIgnored private var playerExecutable: URL?
    @ObservationIgnored private var activeAddress: String?
    @ObservationIgnored private var activeNegotiation: DeskStreamNegotiation?
    @ObservationIgnored private var endRequested = false
    @ObservationIgnored private var renewal: Task<Void, Never>?
    /// The host-consent wait of the connection in progress, cancelled by 「取消请求」.
    @ObservationIgnored private var consentWait: Task<DeskLease, any Error>?
    @ObservationIgnored private var lastClipboardSequence = 0
    /// Host mesh file port of the current session (`p2p`), refreshed from the session status before each transfer.
    @ObservationIgnored private var activePeer: DeskPeerEndpoint?
    @ObservationIgnored private var sessionEvents: Task<Void, Never>?
    @ObservationIgnored private var offerLedger = DeskOfferLedger()

    init(settings: ControllerSettings? = ControllerSettings.load()) {
        self.settings = settings
        self.accountDisplayName = UserDefaults.standard.string(forKey: "accountDisplayName")
    }

    var forceUpdateRequired: Bool {
        updateStatus?.forceUpdate == true
    }

    var updateDownloadURL: URL? {
        let policy = DeskManagedPolicy.current()
        if let custom = policy.updateURL, let url = URL(string: custom) { return url }
        if let urlString = updateStatus?.downloadUrl, let url = URL(string: urlString) { return url }
        return nil
    }

    func checkUpdate(serverHint: String? = nil) async {
        let policy = DeskManagedPolicy.current()
        let target = settings?.server
            ?? HostDeployment.nonLocal(serverHint)
            ?? policy.server
            ?? DeskAPI.defaultServer
        guard let api = try? DeskAPI(server: target) else { return }
        guard let status = try? await api.clientVersion() else { return }
        if policy.disableAutoUpdate && !status.forceUpdate {
            updateStatus = nil
        } else {
            updateStatus = status
        }
    }

    func signOutController() {
        disconnect()
        ControllerSettings.clear()
        settings = nil
        accountDisplayName = nil
        devices = []
        loaded = false
        monitorError = nil
        sessionError = nil
    }

    @discardableResult
    func authenticateDirect(
        register: Bool,
        server: String,
        account: String,
        password: String? = nil,
        name: String? = nil,
        smsCode: String? = nil,
        totp: String? = nil,
        organization: String? = nil,
        bindHost: Bool
    ) async throws -> (result: DeskDirectAuthResult, hostBoundServer: String?) {
        let api = try DeskAPI(server: server)
        let hostName = String((Host.current().localizedName ?? "Mac").prefix(100))
        let result: DeskDirectAuthResult
        if register {
            guard let password, password.count >= 8 else {
                throw DeskError.response("请设置至少 8 位的登录密码。")
            }
            result = try await api.directRegister(
                account: account,
                password: password,
                name: name,
                smsCode: smsCode,
                controllerName: hostName,
                bindHost: bindHost
            )
        } else {
            result = try await api.directLogin(
                account: account,
                password: password,
                smsCode: smsCode,
                totp: totp,
                organization: organization,
                controllerName: hostName,
                bindHost: bindHost
            )
        }

        guard let provisioned = result.controller else {
            throw DeskError.response("当前企业组织要求先在网页后台开启两步验证（2FA），完成后再登录客户端。")
        }

        var boundServer: String? = nil
        if bindHost, let enrollment = result.hostEnrollment {
            if (try? await HostSetupView.rebindWithURL(enrollment.link)) != nil {
                UserDefaults.standard.set(server, forKey: "hostServer")
                UserDefaults.standard.set(server, forKey: HostDeployment.completedServerKey)
                boundServer = server
            }
        }

        let nextSettings = ControllerSettings(server: server, key: provisioned.key)
        try await configure(nextSettings)
        let display = result.user.displayAccount
        UserDefaults.standard.set(display, forKey: "accountDisplayName")
        accountDisplayName = display

        let authedAPI = try DeskAPI(server: nextSettings.server, key: nextSettings.key)
        if (try? await authedAPI.usesManagedNetwork()) == true {
            _ = try? await HostSetupView.hostCommand(["bind-controller-host", nextSettings.server],
                                                     input: Data(nextSettings.key.utf8))
            _ = try? await ManagedNetwork.connect(api: authedAPI, role: .controller)
        }
        return (result, boundServer)
    }

    func installControllerProfile(_ url: URL) async {
        do {
            let profile = try JSONDecoder().decode(DeskEnrollmentProfile.self, from: Data(contentsOf: url))
            await redeemControllerInvitation(server: profile.server, invitation: profile.invitation)
        } catch {
            guard !Task.isCancelled else { return }
            sessionError = error.localizedDescription
        }
    }

    func redeemControllerLink(_ link: DeskEnrollmentLink) async {
        await redeemControllerInvitation(server: link.server, invitation: link.ticket)
    }

    private func redeemControllerInvitation(server: String, invitation: String) async {
        let marker = "provisioningController"
        do {
            let nextSettings: ControllerSettings
            if let saved = self.settings ?? ControllerSettings.load(),
               saved.server == server, UserDefaults.standard.bool(forKey: marker) {
                nextSettings = saved
            } else {
                nextSettings = ControllerSettings(server: server, key: [UUID(), UUID()].map(\.uuidString).joined())
                try nextSettings.save()
                UserDefaults.standard.set(true, forKey: marker)
            }
            let api = try DeskAPI(server: nextSettings.server, key: nextSettings.key)
            try await api.redeemControllerInvitation(invitation)
            try await configure(nextSettings)
            UserDefaults.standard.removeObject(forKey: marker)
            if try await api.usesManagedNetwork() { _ = try await ManagedNetwork.connect(api: api, role: .controller) }
        } catch {
            guard !Task.isCancelled else { return }
            sessionError = error.localizedDescription
        }
    }

    func activateLocalIdentity(_ settings: ControllerSettings) async throws {
        guard self.settings != settings else { return }
        try Task.checkCancellation()
        try settings.save()
        self.settings = settings
        devices = []
        loaded = false
        monitorError = nil
        await refresh()
    }

    func configure(_ settings: ControllerSettings) async throws {
        let api = try DeskAPI(server: settings.server, key: settings.key)
        let initialDevices = try await api.devices()
        try Task.checkCancellation()
        try settings.save()
        self.settings = settings
        devices = initialDevices
        loaded = true
        monitorError = nil
        await checkUpdate(serverHint: settings.server)
    }

    func refresh() async {
        guard !loading, let settings else { return }
        loading = true
        defer { loading = false }
        do {
            let api = try DeskAPI(server: settings.server, key: settings.key)
            let latest = try await api.devices()
            guard !Task.isCancelled, self.settings == settings else { return }
            devices = latest
            loaded = true
            monitorError = nil
        } catch {
            guard !Task.isCancelled, self.settings == settings else { return }
            monitorError = error.localizedDescription
        }
    }

    func connect(_ device: DeskDevice, quality: StreamQuality) async {
        await startConnection(quality: quality, deviceID: device.id) { api in
            try await api.acquire(deviceID: device.id, quality: quality)
        }
    }

    func connect(code: String, password: String, quality: StreamQuality) async {
        await startConnection(quality: quality) { api in
            try await api.acquire(code: code, password: password, quality: quality)
        }
    }

    func switchRemoteDisplay(_ index: Int) async {
        guard let lease = activeLease, let settings, index != selectedDisplayIndex else { return }
        do {
            let api = try DeskAPI(server: settings.server, key: settings.key)
            try await api.switchDisplay(lease: lease, displayIndex: index)
            selectedDisplayIndex = index
        } catch {
            sessionError = error.localizedDescription
        }
    }

    func pushLocalClipboard(text: String) async throws {
        guard let lease = activeLease, let settings else { return }
        let api = try DeskAPI(server: settings.server, key: settings.key)
        lastClipboardSequence = try await api.pushClipboard(lease: lease, text: text)
    }

    func pullRemoteClipboard() async throws -> String? {
        guard let lease = activeLease, let settings else { return nil }
        let api = try DeskAPI(server: settings.server, key: settings.key)
        let state = try await api.pullClipboard(lease: lease, after: lastClipboardSequence)
        if state.unchanged == true { return nil }
        lastClipboardSequence = state.sequence
        return state.text
    }

    /// Sends straight to the host over the mesh when the session offers a `p2p` endpoint that answers, and through
    /// the server relay otherwise (or when the direct attempt fails after its retries).
    func sendFileToRemote(_ fileURL: URL) async throws -> DeskTransferredFile {
        guard let lease = activeLease, let settings else { throw DeskError.response("当前没有激活的远控会话。") }
        guard transfer == nil else { throw DeskError.response("正在发送其他文件，请稍候。") }
        let api = try DeskAPI(server: settings.server, key: settings.key)
        let id = UUID()
        let name = fileURL.lastPathComponent
        transfer = FileTransferStatus(id: id, name: name, sent: 0, total: 0)
        defer { if transfer?.id == id { transfer = nil } }
        let peer = await currentPeer(api: api, lease: lease)
        let result = try await DeskFileTransfer.sendToHost(
            api: api, lease: lease, peer: peer, fileURL: fileURL,
            resumableRelay: activeCapabilities?.resumableUpload == true
        ) { [weak self] sent, total in
            Task { @MainActor in
                guard let self, self.transfer?.id == id else { return }
                self.transfer = FileTransferStatus(id: id, name: name, sent: sent, total: total)
            }
        }
        return result.file
    }

    /// The session's `p2p` endpoint as the server reports it now (the host may have bound its listener after the
    /// session started); the cached value when the status cannot be read.
    private func currentPeer(api: DeskAPI, lease: String) async -> DeskPeerEndpoint? {
        guard activeCapabilities?.fileTransfer != false else { return nil }
        if let status = try? await api.sessionStatus(lease: lease), activeLease == lease {
            activePeer = status.p2p
        }
        return activePeer
    }

    // MARK: Session events (files from the host)

    /// Follows the controller event stream for the whole session: host files offered for direct download and
    /// files relayed through the server are received automatically into ~/Downloads/DeskRemote.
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
                    // `ended` or 401/403/404: the session is over; the renewal loop reports it.
                    if case .response(_, let status?) = error, (400..<500).contains(status) { return }
                    if case .unauthorized = error { return }
                    backoff = min(backoff * 2, 15)
                } catch {
                    backoff = min(backoff * 2, 15)
                }
                do { try await Task.sleep(for: .seconds(backoff)) } catch { return }
            }
        }
    }

    private func handleSessionUpdate(_ update: DeskControllerUpdate, api: DeskAPI, lease: String) async {
        guard activeLease == lease, activeCapabilities?.fileTransfer != false else { return }
        switch update.type {
        case "file-offered":
            guard let offer = DeskPeerOffer(update), offerLedger.acceptOffer(fileId: offer.fileId) else { return }
            Task { await receiveOffer(offer, api: api, lease: lease) }
        case "file-transferred":
            guard update.direction == "host-to-controller", let fileId = update.fileId, let size = update.size,
                  let sha256 = update.sha256 else { return }
            if case .duplicate = offerLedger.classifyTransferred(fileId: fileId, size: size, sha256: sha256) { return }
            let name = update.name ?? "received.bin"
            Task { await receiveRelayed(fileId: fileId, name: name, api: api, lease: lease) }
        default:
            // `file-delivered` confirms a direct upload this controller already reported as sent; clipboard events are
            // pulled on demand.
            break
        }
    }

    private static func downloadTarget(for rawName: String) -> URL {
        var name = rawName.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        if name.isEmpty || name.hasPrefix(".") { name = "received-\(name)" }
        let downloads = URL.homeDirectory.appending(path: "Downloads/DeskRemote")
        return DeskTransferPlan.uniqueDestination(downloads.appending(path: name)) {
            FileManager.default.fileExists(atPath: $0.path)
        }
    }

    private func receivingProgress(_ id: UUID, name: String) -> @Sendable (Int, Int?) -> Void {
        { [weak self] received, total in
            Task { @MainActor in
                guard let self, self.receiving?.id == id else { return }
                self.receiving = FileTransferStatus(id: id, name: name, sent: received, total: total ?? 0)
            }
        }
    }

    private func receiveOffer(_ offer: DeskPeerOffer, api: DeskAPI, lease: String) async {
        let id = UUID()
        receiving = FileTransferStatus(id: id, name: offer.name, sent: 0, total: offer.size)
        defer { if receiving?.id == id { receiving = nil } }
        let target = Self.downloadTarget(for: offer.name)
        let peer = await currentPeer(api: api, lease: lease)
        do {
            let outcome = try await DeskFileTransfer.receiveOffer(
                api: api, lease: lease, peer: peer, offer: offer, destination: target,
                progress: receivingProgress(id, name: offer.name))
            switch outcome {
            case .delivered(let saved):
                if activeLease == lease { sessionNotice = "已接收远端文件「\(offer.name)」，保存至 \(saved.path)。" }
            case .relayRequested:
                // The relayed copy arrives as `file-transferred` and is announced once, when it is saved.
                offerLedger.noteRelayRequested(offer)
            }
        } catch is CancellationError {
        } catch {
            if activeLease == lease { sessionError = "接收「\(offer.name)」失败：\(error.localizedDescription)" }
        }
    }

    private func receiveRelayed(fileId: String, name: String, api: DeskAPI, lease: String) async {
        let id = UUID()
        receiving = FileTransferStatus(id: id, name: name, sent: 0, total: 0)
        defer { if receiving?.id == id { receiving = nil } }
        let target = Self.downloadTarget(for: name)
        do {
            let saved = try await api.downloadSessionFileResumable(lease: lease, fileId: fileId, destination: target,
                                                                   progress: receivingProgress(id, name: name))
            if activeLease == lease { sessionNotice = "已接收远端文件「\(name)」，保存至 \(saved.path)。" }
        } catch is CancellationError {
        } catch {
            if activeLease == lease { sessionError = "接收「\(name)」失败：\(error.localizedDescription)" }
        }
    }

    /// Sends files one after another (drag-and-drop onto the window); returns the names that arrived.
    func sendFilesToRemote(_ urls: [URL]) async -> [String] {
        var sent: [String] = []
        for url in urls where url.isFileURL {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
                sessionError = "暂不支持发送文件夹：\(url.lastPathComponent)"
                continue
            }
            do {
                sent.append(try await sendFileToRemote(url).name)
            } catch {
                sessionError = "发送「\(url.lastPathComponent)」失败：\(error.localizedDescription)"
            }
        }
        return sent
    }

    func updateControls(privacyScreen: Bool? = nil, blockInput: Bool? = nil, lockOnEnd: Bool? = nil) async {
        guard let lease = activeLease, let settings, !controlsBusy else { return }
        controlsBusy = true
        defer { controlsBusy = false }
        do {
            let api = try DeskAPI(server: settings.server, key: settings.key)
            let updated = try await api.setSessionControls(lease: lease, privacyScreen: privacyScreen,
                                                           blockInput: blockInput, lockOnEnd: lockOnEnd)
            if activeLease == lease { activeControls = updated }
        } catch {
            sessionError = error.localizedDescription
        }
    }

    func lockRemoteNow() async {
        guard let lease = activeLease, let settings else { return }
        do {
            let api = try DeskAPI(server: settings.server, key: settings.key)
            try await api.lockHost(lease: lease)
        } catch {
            sessionError = error.localizedDescription
        }
    }

    func downloadLatestRemoteFile(into directory: URL) async throws -> URL? {
        guard let lease = activeLease, let settings else { return nil }
        let api = try DeskAPI(server: settings.server, key: settings.key)
        let files = try await api.listSessionFiles(lease: lease)
        guard let remote = files.first(where: { $0.direction == "host-to-controller" }) ?? files.first else {
            return nil
        }
        var name = remote.name.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        if name.isEmpty || name.hasPrefix(".") { name = "received-\(name)" }
        let target = DeskTransferPlan.uniqueDestination(directory.appending(path: name)) {
            FileManager.default.fileExists(atPath: $0.path)
        }
        // Streams to a `.part` file with Range resume and SHA-256 verification instead of buffering the whole
        // file in memory (session files can be up to 100 GB).
        return try await api.downloadSessionFileResumable(lease: lease, fileId: remote.id, destination: target)
    }

    private func startConnection(quality: StreamQuality, deviceID: String? = nil,
                                 acquire: (DeskAPI) async throws -> DeskLease) async {
        guard !busy, activeDevice == nil, monitorError == nil, !forceUpdateRequired, let settings else { return }
        busy = true
        sessionError = nil
        connectionStage = "准备连接"
        defer {
            waitingConsentLease = nil
            connectionStage = nil
            busy = false
        }
        do {
            let executable = try findPlayer()
            let api = try DeskAPI(server: settings.server, key: settings.key)
            if try await api.usesManagedNetwork() {
                connectionStage = "建立组网通道"
                _ = try? await HostSetupView.hostCommand(["bind-controller-host", settings.server],
                                                         input: Data(settings.key.utf8))
                _ = try await ManagedNetwork.connect(api: api, role: .controller)
            }
            connectionStage = "验证设备访问权限"
            var session = try await acquire(api)
            do {
                if session.isPending {
                    waitingConsentLease = session.lease
                    connectionStage = "等待对方在电脑上确认连接…"
                    session = try await waitForHostConsent(api: api, lease: session.lease)
                    waitingConsentLease = nil
                }
                guard let address = session.address, !address.isEmpty else {
                    throw DeskError.response("未获取到被控设备的组网地址。")
                }
                if let pin = session.pin {
                    connectionStage = "正在配对"
                    try await pair(executable: executable, address: address, pin: pin)
                    try await api.completePairing(lease: session.lease)
                }
                connectionStage = "正在检测网络路径"
                let path = await ManagedNetwork.probePath(to: address)
                let profile = quality.capped(quality.profile(negotiated: session.stream, direct: path.direct),
                                             direct: path.direct)
                activePath = path
                activeProfile = profile
                connectionStage = "正在打开远程画面（\(profile.height)p\(profile.fps) · \(profile.codec.uppercased()) · \(path.summary)）"
                endRequested = false
                try launchPlayer(executable: executable, address: address, profile: profile, api: api, lease: session.lease)
                playerExecutable = executable
                activeAddress = address
                activeNegotiation = session.stream
                activeControls = session.controls ?? .off
                lastClipboardSequence = 0
                activeDevice = session.deviceID ?? deviceID
                activeLease = session.lease
                activeDisplays = session.displays ?? []
                selectedDisplayIndex = session.displayIndex ?? 0
                activeCapabilities = session.capabilities
                activePeer = session.p2p
                keepAlive(api: api, lease: session.lease)
                followSessionEvents(api: api, lease: session.lease)
                startAdaptation(api: api, lease: session.lease, address: address, initialPath: path, quality: quality)
            } catch {
                try? await api.release(session.lease)
                throw error
            }
        } catch let error as DeskError {
            if case .upgradeRequired = error { await checkUpdate() }
            if !(error.localizedDescription.isEmpty) { sessionError = error.localizedDescription }
            await refresh()
        } catch is CancellationError {
            await refresh()
        } catch {
            sessionError = error.localizedDescription
            await refresh()
        }
    }

    /// Waits for the host's decision in a child task that `disconnect()` cancels: the SSE request can stay open
    /// until the host answers, so merely clearing `waitingConsentLease` would leave the UI waiting and could even
    /// open the stream after the user had cancelled.
    private func waitForHostConsent(api: DeskAPI, lease: String) async throws -> DeskLease {
        let wait = Task { try await ControllerModel.awaitHostConsent(api: api, lease: lease) }
        consentWait = wait
        defer { if consentWait == wait { consentWait = nil } }
        do {
            let status = try await withTaskCancellationHandler {
                try await wait.value
            } onCancel: {
                wait.cancel()
            }
            guard waitingConsentLease == lease else { throw CancellationError() }
            return status
        } catch {
            if waitingConsentLease != lease || wait.isCancelled { throw CancellationError() }
            throw error
        }
    }

    nonisolated private static func awaitHostConsent(api: DeskAPI, lease: String) async throws -> DeskLease {
        while true {
            try Task.checkCancellation()
            do {
                return try await api.awaitSessionConsent(lease: lease)
            } catch let error as DeskError {
                throw error
            } catch {
                // Fallback to HTTP polling if an intermediate proxy drops or buffers SSE (or the stream ended).
                try Task.checkCancellation()
                try await Task.sleep(for: .seconds(2))
                let status = try await api.sessionStatus(lease: lease)
                if !status.isPending { return status }
            }
        }
    }

    private func pair(executable: URL, address: String, pin: String) async throws {
        guard isTailnetIPv4(address), pin.utf8.count == 4, pin.utf8.allSatisfy({ (48...57).contains($0) }) else {
            throw DeskError.response("管理服务返回了无效的配对信息。")
        }
        if (try? await MacTools.run(executable, ["list", address], timeout: 10))?.status == 0 { return }
        let result = try await MacTools.run(executable, ["pair", address, "--pin", pin], timeout: 25)
        if result.status == 0 { return }
        guard (try? await MacTools.run(executable, ["list", address], timeout: 6))?.status == 0 else {
            throw DeskError.response("自动配对失败。请确认被控设备的串流权限和组网状态。")
        }
    }

    func disconnect() {
        if waitingConsentLease != nil {
            waitingConsentLease = nil
            consentWait?.cancel()
        }
        if activeLease != nil { endRequested = true }
        if let player, player.isRunning { player.terminate() }
    }

    private func launchPlayer(executable: URL, address: String, profile: DeskStreamProfile, api: DeskAPI,
                              lease: String) throws {
        let process = Process()
        process.executableURL = executable
        process.arguments = try StreamQuality.arguments(address: address, profile: profile)
        process.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DESK_") }
        process.terminationHandler = { [weak self] finished in
            let failed = finished.terminationReason == .exit && finished.terminationStatus != 0
            let identifier = ObjectIdentifier(finished)
            Task { @MainActor in
                await self?.playerExited(identifier, api: api, lease: lease, failed: failed)
            }
        }
        try process.run()
        player = process
    }

    /// Only the current Moonlight process ends the session; one replaced by a profile switch is ignored.
    private func playerExited(_ identifier: ObjectIdentifier, api: DeskAPI, lease: String, failed: Bool) async {
        guard let player, ObjectIdentifier(player) == identifier else { return }
        await finished(api: api, lease: lease, failed: failed)
    }

    /// Mid-session adaptation: reports the initial path, then probes every 15 s off the main actor. A different
    /// path class must show up in two consecutive probes before it is reported; Moonlight is restarted only when
    /// the recommended profile (never above a fixed quality the user chose) differs from the running one.
    private func startAdaptation(api: DeskAPI, lease: String, address: String, initialPath: DeskNetworkPath,
                                 quality: StreamQuality) {
        adaptation?.cancel()
        adaptation = Task { [weak self] in
            var hysteresis = DeskPathHysteresis(current: initialPath.pathClass)
            if let initial = initialPath.pathClass {
                await self?.reportPath(initial, probe: initialPath, api: api, lease: lease, quality: quality)
            }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                let probe = await ManagedNetwork.probePath(to: address)
                guard !Task.isCancelled else { return }
                if let changed = hysteresis.observe(probe.pathClass) {
                    await self?.reportPath(changed, probe: probe, api: api, lease: lease, quality: quality)
                } else if probe.pathClass != nil, probe.pathClass == hysteresis.current {
                    self?.refreshPathDisplay(probe, lease: lease)
                }
            }
        }
    }

    private func refreshPathDisplay(_ probe: DeskNetworkPath, lease: String) {
        guard activeLease == lease else { return }
        activePath = probe
    }

    private func reportPath(_ path: DeskStreamPathClass, probe: DeskNetworkPath, api: DeskAPI, lease: String,
                            quality: StreamQuality) async {
        guard activeLease == lease else { return }
        activePath = probe
        let direct = path != .relay
        let recommended: DeskStreamProfile
        do {
            recommended = try await api.reportStreamPath(lease: lease, path: path, tier: activeProfile?.tier,
                                                         latencyMs: probe.latencyMs, quality: quality)
        } catch {
            // Servers without path reporting: use the ladder negotiated when the session started.
            recommended = quality.profile(negotiated: activeNegotiation, direct: direct)
        }
        let target = quality.capped(recommended, direct: direct)
        guard activeLease == lease, target != activeProfile else { return }
        await relaunchPlayer(with: target, api: api, lease: lease)
    }

    private func relaunchPlayer(with profile: DeskStreamProfile, api: DeskAPI, lease: String) async {
        guard let executable = playerExecutable, let address = activeAddress, activeLease == lease,
              !endRequested else { return }
        connectionStage = "网络路径已变化，正在按 \(profile.summary) 重新打开远程画面"
        defer { connectionStage = nil }
        let previous = player
        player = nil
        if let previous, previous.isRunning {
            previous.terminate()
            for _ in 0..<30 where previous.isRunning {
                try? await Task.sleep(for: .milliseconds(100))
            }
            // Never run two Moonlight windows against the same host.
            if previous.isRunning { kill(previous.processIdentifier, SIGKILL) }
        }
        guard activeLease == lease else { return }
        if endRequested {
            await finished(api: api, lease: lease, failed: false)
            return
        }
        do {
            try launchPlayer(executable: executable, address: address, profile: profile, api: api, lease: lease)
            activeProfile = profile
        } catch {
            sessionError = "无法重新打开远程画面：\(error.localizedDescription)"
            await finished(api: api, lease: lease, failed: true)
        }
    }

    /// Renews the 45 s lease every 12 s. A transient failure (network blip, 5xx) is retried a few times after
    /// 3 s instead of tearing down a stream that is still flowing over the mesh; a definite answer (409 expired,
    /// 401) or repeated failures end the session.
    private func keepAlive(api: DeskAPI, lease: String) {
        renewal?.cancel()
        renewal = Task { [weak self] in
            var failures = 0
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(failures == 0 ? 12 : 3))
                } catch {
                    return
                }
                do {
                    try await api.renew(lease)
                    failures = 0
                } catch {
                    guard !Task.isCancelled else { return }
                    failures += 1
                    if failures < 3, ControllerModel.isTransientRenewFailure(error) { continue }
                    self?.sessionError = "远控会话已结束：\(error.localizedDescription)"
                    self?.disconnect()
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

    private func finished(api: DeskAPI, lease: String, failed: Bool) async {
        guard activeLease == nil || activeLease == lease else { return }
        renewal?.cancel()
        renewal = nil
        adaptation?.cancel()
        adaptation = nil
        sessionEvents?.cancel()
        sessionEvents = nil
        activePeer = nil
        receiving = nil
        playerExecutable = nil
        activeAddress = nil
        activeNegotiation = nil
        activeControls = .off
        endRequested = false
        if failed && sessionError == nil {
            sessionError = "远控画面已退出。请检查被控设备状态后重试。"
        }
        try? await api.release(lease)
        player = nil
        activeDevice = nil
        activeLease = nil
        activeDisplays = []
        selectedDisplayIndex = 0
        activeCapabilities = nil
        activePath = nil
        activeProfile = nil
        await refresh()
    }

    private func findPlayer() throws -> URL {
        guard let executable = MacTools.application("Moonlight") else {
            throw DeskError.response("缺少串流播放器，请使用包含 Moonlight 的 Desk Remote 安装包。")
        }
        return executable
    }
}
