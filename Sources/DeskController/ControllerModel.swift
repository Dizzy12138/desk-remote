import DeskCore
import Foundation
import SwiftUI
#if DESK_NATIVE_PLAYER
import DeskStream
#endif

/// The operator key lives in a 0600 file inside a 0700 directory rather than the Keychain: the legacy
/// Keychain prompts for the login password after every ad-hoc rebuild (see b094841), and the
/// data-protection Keychain requires a provisioned keychain-access-group entitlement that ad-hoc
/// signed builds do not have. Permissions are re-checked on every load and save.
struct ControllerSettings: Codable, Equatable {
    let server: String
    let key: String

    private static var storeFile: URL {
        RTCBuild.supportDirectory.appending(path: "controller.json")
    }

    private static func enforceStoragePermissions() -> Bool {
        guard LocalSecretStorage.restrictPermissions(atPath: storeFile.deletingLastPathComponent().path, mode: 0o700)
            else { return false }
        var info = stat()
        if lstat(storeFile.path, &info) != 0 { return errno == ENOENT }
        return info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1 &&
            LocalSecretStorage.restrictPermissions(atPath: storeFile.path, mode: 0o600)
    }

    static func load() -> Self? {
        let environment = ProcessInfo.processInfo.environment
        if let server = environment["DESK_SERVER"], let key = environment["DESK_OPERATOR_KEY"] {
            return Self(server: server, key: key)
        }
        guard enforceStoragePermissions(), let data = try? Data(contentsOf: storeFile),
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
        guard Self.enforceStoragePermissions() else {
            throw DeskError.response("无法安全保存控制账号，请检查 DeskRemote 目录及账号文件权限。")
        }
        let encoded = try JSONEncoder().encode(self)
        try encoded.write(to: Self.storeFile, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.storeFile.path)
        guard Self.enforceStoragePermissions() else { throw DeskError.response("保存控制账号后无法核对文件权限。") }
        UserDefaults.standard.set(server, forKey: "server")
    }

    static func clear() throws {
        if FileManager.default.fileExists(atPath: storeFile.path) {
            guard enforceStoragePermissions() else { throw DeskError.response("无法安全清除上次登录，请检查控制账号文件权限。") }
            try FileManager.default.removeItem(at: storeFile)
        }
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

/// Test sessions can substitute just the local network and player without touching installed services.
@MainActor
struct ControllerRuntime {
    var player: () throws -> URL
    var prepare: (DeskAPI, ControllerSettings) async throws -> Void
    var probe: (String, Bool) async -> DeskNetworkPath

    var trace: (String) -> Void = { _ in }

    static let live = ControllerRuntime(player: {
        guard let executable = MacTools.application("Moonlight") else {
            throw DeskError.response("缺少串流播放器，请使用包含 Moonlight 的 Desk Remote 安装包。")
        }
        return executable
    }, prepare: { api, settings in
        _ = try? await HostAgentClient.hostCommand(["bind-controller-host", settings.server],
                                                 input: Data(settings.key.utf8))
        try Task.checkCancellation()
        _ = try await ManagedNetwork.connect(api: api, role: .controller)
    }, probe: { address, establishing in
        await ManagedNetwork.probePath(to: address, establishing: establishing)
    })
}

@MainActor
@Observable
final class ControllerModel {
    static let synchronize4KKey = "synchronize4K60"
    static let disableMetalPacingKey = "disableMetalPacing1080p60"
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
    /// Verified direct network path and stream profile of the current session, shown in the session toolbar.
    private(set) var activePath: DeskNetworkPath?
    private(set) var activeProfile: DeskStreamProfile?
    private(set) var busy = false
    private(set) var waitingConsentLease: String?
    @ObservationIgnored private var recentDesktop: RecentDesktop?
    @ObservationIgnored private var reconnectAfter: ContinuousClock.Instant?
    private(set) var connectionStage: String?
    private(set) var updateStatus: DeskUpdateStatus?
    private(set) var transfer: FileTransferStatus?
    /// A host file being received (offered for direct download).
    private(set) var receiving: FileTransferStatus?
    /// One-line confirmation for the window (file received); the view shows it and clears it.
    var sessionNotice: String?
    var sessionError: String? {
        didSet { if sessionError == nil { directPathFailed = false } }
    }
    /// The last failure was "no direct path" (server 409 DIRECT_REQUIRED or a failed local probe):
    /// the window offers a network check next to the error.
    private(set) var directPathFailed = false

    private(set) var videoState = MoonlightVideoState.waiting
    private(set) var videoLoss = false
    @ObservationIgnored private var playbackActivity: (any NSObjectProtocol)?
    private let runtime: ControllerRuntime
    @ObservationIgnored private var rtcSession: RTCSession?
    @ObservationIgnored private var player: Process?
    /// The native player (preview, DESK_NATIVE_PLAYER=1) in place of `player`; never both.
    @ObservationIgnored private var nativePlayer: (any NativePlayback)?
    /// Follows the native session's events until it terminates; not part of cancelSessionTasks(), because the
    /// termination event is what hands the lease back (like the Moonlight process's terminationHandler).
    @ObservationIgnored private var nativeEvents: Task<Void, Never>?
    @ObservationIgnored private var loweringForLoss = false
    @ObservationIgnored private var playerMonitor: Task<Void, Never>?
    @ObservationIgnored private var preparing: Task<Void, any Error>?
    @ObservationIgnored private var startingLease: String?
    @ObservationIgnored private var inbound: Task<Void, Never>?
    @ObservationIgnored private var pendingOffers: [DeskPeerOffer] = []
    @ObservationIgnored private var pathMonitor: Task<Void, Never>?
    @ObservationIgnored private var activeAddress: String?
    @ObservationIgnored private var endRequested = false
    @ObservationIgnored private var renewal: Task<Void, Never>?
    @ObservationIgnored private var expiry: Task<Void, Never>?
    @ObservationIgnored private var renewBy: ContinuousClock.Instant?
    @ObservationIgnored private var outbound: Task<DeskSentFile, any Error>?
    @ObservationIgnored private var sessionEvents: Task<Void, Never>?
    @ObservationIgnored private var offerLedger = DeskOfferLedger()
    /// Phase timing of the connection being set up or watched; nil once its summary was written.
    @ObservationIgnored private var timeline: ConnectTimeline?
    /// The last one-line DESK-TIMING summary, included in "复制诊断". Contains no address or account.
    private(set) var lastConnectTiming: String?
    nonisolated static var timingLogURL: URL {
        RTCBuild.supportDirectory.appending(path: "connect-timing.log")
    }

    init(settings: ControllerSettings? = ControllerSettings.load(), runtime: ControllerRuntime = .live) {
        self.runtime = runtime
        self.settings = settings
        self.accountDisplayName = UserDefaults.standard.string(forKey: "accountDisplayName")
    }

    var forceUpdateRequired: Bool {
        updateStatus?.forceUpdate == true
    }

    var updateDownloadURL: URL? {
        let policy = DeskManagedPolicy.current()
        return DeskEntry.downloadURL(policy.updateURL ?? updateStatus?.downloadUrl)
    }

    private var updateRequest = UUID()
    private(set) var versionCheckFailed = false

    func checkUpdate(serverHint: String? = nil) async {
        let request = UUID()
        updateRequest = request
        let policy = DeskManagedPolicy.current()
        let target = settings?.server
            ?? HostDeployment.nonLocal(serverHint)
            ?? HostDeployment.presetServer
            ?? DeskAPI.defaultServer
        guard let api = try? DeskAPI(server: target), let status = try? await api.clientVersion() else {
            if updateRequest == request, !Task.isCancelled { versionCheckFailed = true }
            return
        }
        guard updateRequest == request, !Task.isCancelled else { return }
        versionCheckFailed = false
        if policy.disableAutoUpdate && !status.forceUpdate {
            updateStatus = nil
        } else {
            updateStatus = status
        }
    }

    func signOutController() throws {
        try ControllerSettings.clear()
        disconnect()
        settings = nil
        updateRequest = UUID()
        versionCheckFailed = false
        updateStatus = nil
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
        emailCode: String? = nil,
        totp: String? = nil,
        organization: String? = nil,
        bindHost: Bool
    ) async throws -> (result: DeskDirectAuthResult, hostBoundServer: String?) {
        let api = try DeskAPI(server: server)
        if RTCBuild.enabled { try await api.requireRTCServer() }
        if bindHost, let previous = try await HostAgentClient.existingServer(),
           previous.trimmingCharacters(in: CharacterSet(charactersIn: "/")) !=
            server.trimmingCharacters(in: CharacterSet(charactersIn: "/")) {
            throw DeskError.response("这台 Mac 已登记到另一服务。请取消勾选绑定本机，或使用原服务登录。")
        }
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
                emailCode: emailCode,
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
        var setupNotice: String?
        if bindHost && result.hostEnrollment == nil { setupNotice = "已登录。服务没有提供绑定凭据，请在首页重新验证并绑定。" }
        if bindHost, let enrollment = result.hostEnrollment {
            do {
                let link = try DeskEnrollmentLink(string: enrollment.link)
                guard link.mode != .controller,
                      link.server.trimmingCharacters(in: CharacterSet(charactersIn: "/")) ==
                      server.trimmingCharacters(in: CharacterSet(charactersIn: "/")) else {
                    throw DeskError.response("登记链接与当前登录服务不匹配，请联系管理员。")
                }
                _ = try await HostAgentClient.rebindWithURL(link.url.absoluteString)
                UserDefaults.standard.set(server, forKey: "hostServer")
                UserDefaults.standard.set(server, forKey: HostDeployment.completedServerKey)
                boundServer = server
            } catch {
                setupNotice = "已登录，但本机绑定失败：\(error.localizedDescription)"
            }
        }

        let nextSettings = ControllerSettings(server: server, key: provisioned.key)
        try await configure(nextSettings)
        let display = result.user.displayAccount
        UserDefaults.standard.set(display, forKey: "accountDisplayName")
        accountDisplayName = display

        let authedAPI = try DeskAPI(server: nextSettings.server, key: nextSettings.key)
        if !RTCBuild.enabled, (try? await authedAPI.usesManagedNetwork()) == true {
            _ = try? await HostAgentClient.hostCommand(["bind-controller-host", nextSettings.server],
                                                     input: Data(nextSettings.key.utf8))
            do {
                _ = try await ManagedNetwork.connect(api: authedAPI, role: .controller)
            } catch {
                setupNotice = setupNotice ?? "已登录，组网暂未就绪：\(error.localizedDescription)"
            }
        }
        if let setupNotice { sessionError = setupNotice }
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
                if self.settings == nil {
                    try nextSettings.save()
                    UserDefaults.standard.set(true, forKey: marker)
                }
            }
            let api = try DeskAPI(server: nextSettings.server, key: nextSettings.key)
            try await api.redeemControllerInvitation(invitation)
            try await configure(nextSettings)
            accountDisplayName = nil
            UserDefaults.standard.removeObject(forKey: "accountDisplayName")
            UserDefaults.standard.removeObject(forKey: marker)
            if !RTCBuild.enabled, try await api.usesManagedNetwork() { _ = try await ManagedNetwork.connect(api: api, role: .controller) }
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

    func sendFileToRemote(_ fileURL: URL) async throws -> DeskTransferredFile {
        guard let lease = activeLease, let settings else { throw DeskError.response("当前没有激活的远控会话。") }
        guard transfer == nil else { throw DeskError.response("正在发送其他文件，请稍候。") }
        let api = try DeskAPI(server: settings.server, key: settings.key)
        let id = UUID()
        let name = fileURL.lastPathComponent
        transfer = FileTransferStatus(id: id, name: name, sent: 0, total: 0)
        defer { if transfer?.id == id { transfer = nil } }
        let peer = try await currentPeer(api: api, lease: lease)
        let task = Task {
            try await DeskFileTransfer.sendToHost(
                api: api, lease: lease, peer: peer, fileURL: fileURL, resumableRelay: false
            ) { [weak self] sent, total in
                Task { @MainActor in
                    guard let self, self.transfer?.id == id else { return }
                    self.transfer = FileTransferStatus(id: id, name: name, sent: sent, total: total)
                }
            }
        }
        outbound = task
        defer { if transfer?.id == id { outbound = nil } }
        let result = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
        guard activeLease == lease, !endRequested else { throw CancellationError() }
        return result.file
    }

    /// Never reuse a stale endpoint after a permission change, lease expiry or disconnection.
    private func currentPeer(api: DeskAPI, lease: String) async throws -> DeskPeerEndpoint {
        let status = try await api.sessionStatus(lease: lease)
        try status.requireDirectPolicy()
        guard activeLease == lease, status.lease == lease, !endRequested,
              activePath?.direct == true, status.capabilities?.fileTransfer == true,
              let peer = status.p2p, peer.address == activeAddress else {
            throw DeskError.response("当前会话没有可用的直连文件通道。")
        }
        return peer
    }

    // MARK: Session events (files from the host)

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
                    guard !Task.isCancelled, let self, self.activeLease == lease || self.startingLease == lease else { return }
                    switch error {
                    case .unauthorized, .response(_, 401), .response(_, 403), .response(_, 404), .response(_, 409),
                         .directPathRequired:
                        self.report(error, prefix: "远控会话已结束：")
                        self.disconnect()
                        return
                    default:
                        break
                    }
                    backoff = min(backoff * 2, 15)
                } catch {
                    backoff = min(backoff * 2, 15)
                }
                do { try await Task.sleep(for: .seconds(backoff)) } catch { return }
            }
        }
    }

    private func handleSessionUpdate(_ update: DeskControllerUpdate, api: DeskAPI, lease: String) async {
        guard activeLease == lease || startingLease == lease, !endRequested, update.type == "file-offered",
              let offer = DeskPeerOffer(update), offerLedger.acceptOffer(fileId: offer.fileId) else { return }
        // Keep reading the stream so a revoked lease interrupts even a very large download.
        guard pendingOffers.count < 64 else {
            sessionError = "待接收文件过多，请稍后重新发送。"
            return
        }
        pendingOffers.append(offer)
        drainOffers(api: api, lease: lease)
    }

    private func drainOffers(api: DeskAPI, lease: String) {
        guard activeLease == lease, inbound == nil, !pendingOffers.isEmpty else { return }
        inbound = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled, self.activeLease == lease, !self.endRequested, !self.pendingOffers.isEmpty {
                await self.receiveOffer(self.pendingOffers.removeFirst(), api: api, lease: lease)
            }
            if self.activeLease == lease { self.inbound = nil }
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
        do {
            let peer = try await currentPeer(api: api, lease: lease)
            let outcome = try await DeskFileTransfer.receiveOffer(
                api: api, lease: lease, peer: peer, offer: offer, destination: target,
                progress: receivingProgress(id, name: offer.name))
            switch outcome {
            case .delivered(let saved):
                if activeLease == lease { sessionNotice = "已接收远端文件「\(offer.name)」，保存至 \(saved.path)。" }
            case .relayRequested:
                throw DeskError.response("已禁用服务器中转，请通过直连重试。")
            }
        } catch is CancellationError {
        } catch {
            if activeLease == lease, !endRequested { sessionError = "接收「\(offer.name)」失败：\(error.localizedDescription)" }
        }
    }

    /// Sends files one after another (drag-and-drop onto the window); returns the names that arrived.
    func sendFilesToRemote(_ urls: [URL]) async -> [String] {
        guard let requestedLease = activeLease else { return [] }
        var sent: [String] = []
        for url in urls where url.isFileURL {
            guard activeLease == requestedLease, !endRequested else { break }
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
                sessionError = "暂不支持发送文件夹：\(url.lastPathComponent)"
                continue
            }
            do {
                sent.append(try await sendFileToRemote(url).name)
            } catch is CancellationError {
                break
            } catch {
                sessionError = "发送「\(url.lastPathComponent)」失败：\(error.localizedDescription)"
            }
        }
        return sent
    }

    private func startConnection(quality: StreamQuality, deviceID: String? = nil,
                                 acquire: (DeskAPI) async throws -> DeskLease) async {
        guard !busy, activeLease == nil, monitorError == nil, !forceUpdateRequired, let settings else { return }
        busy = true
        endRequested = false
        sessionError = nil
        connectionStage = "准备连接"
        timeline = ConnectTimeline()
        defer {
            waitingConsentLease = nil
            connectionStage = nil
            busy = false
        }
        do {
            // Preview: the native player replaces Moonlight only when explicitly requested.
            let native = !RTCBuild.enabled && NativePlayerFlag.requested
            if native { try NativePlayerFlag.requireAvailable() }
            let executable: URL? = try (native || RTCBuild.enabled) ? nil : runtime.player()
            let api = try DeskAPI(server: settings.server, key: settings.key) { [weak self] seconds in
                guard let self, self.settings == settings else { throw CancellationError() }
                try self.checkConnecting()
                let stage = "正在等待远端串流服务就绪（已等候 \(seconds) 秒）"
                if self.connectionStage != stage { self.connectionStage = stage }
            }
            if !RTCBuild.enabled {
                guard try await api.usesManagedNetwork() else {
                    throw DeskError.response("当前协调服务未启用托管组网，无法验证设备直连。")
                }
                try checkConnecting()
                connectionStage = "建立组网通道"
                try await runtime.prepare(api, settings)
                timeline?.mark("network")
            } else {
                guard FileManager.default.isExecutableFile(atPath: RTCBuild.executable.path) else {
                    throw DeskError.response("内置视频组件缺失，请重新安装 Desk Remote 2.0。")
                }
                try await api.requireRTCServer()
                timeline?.mark("network")
            }
            try checkConnecting()
            if let reconnectAfter, reconnectAfter > .now {
                connectionStage = "等待上一轮串流释放"
                while ContinuousClock.now < reconnectAfter {
                    try await Task.sleep(for: .milliseconds(100))
                    try checkConnecting()
                }
            }
            guard self.settings == settings else { throw CancellationError() }
            connectionStage = "验证设备访问权限"
            let session = try await acquire(api)
            let scope = DeskAPI.sha256Hex(settings.server + "\n" + settings.key)
            let identity = RTCBuild.supportDirectory.appending(path: "Players").appending(path: scope)
            // Keep ownership of the acquired lease outside the cancellable operation so cleanup
            // can still send DELETE even when the user cancels an in-flight pairing or approval.
            let task = Task {
                if RTCBuild.enabled {
                    try await self.prepareRTC(session, api: api, deviceID: deviceID)
                } else if let executable {
                    try await self.preparePlayer(session, executable: executable, api: api, quality: quality,
                                                 deviceID: deviceID, identity: identity)
                } else {
                    try await self.prepareNativePlayer(session, api: api, quality: quality, deviceID: deviceID,
                                                       scope: scope)
                }
            }
            preparing = task
            defer { preparing = nil; startingLease = nil }
            do {
                try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            } catch {
                finishTiming(task.isCancelled || endRequested ? "cancelled" : "failed")
                cancelSessionTasks()
                let release = Task { await Self.releaseSession(api: api, lease: session.lease) }
                _ = await release.value
                if task.isCancelled || endRequested { throw CancellationError() }
                throw error
            }
        } catch let error as DeskError {
            finishTiming("failed")
            if case .upgradeRequired = error { await checkUpdate() }
            if !(error.localizedDescription.isEmpty) { report(error) }
            await refresh()
        } catch is CancellationError {
            finishTiming("cancelled")
            await refresh()
        } catch {
            finishTiming("failed")
            sessionError = error.localizedDescription
            await refresh()
        }
    }

    /// Writes the summary once: to the model (复制诊断), the runtime trace and a small file next to the profiles.
    private func finishTiming(_ outcome: String) {
        guard var current = timeline, let line = current.finish(outcome) else { return }
        timeline = nil
        lastConnectTiming = line
        runtime.trace(line)
        let url = Self.timingLogURL
        Task.detached(priority: .utility) { try? ConnectTimingLog.append(line, to: url) }
    }

    private func markTiming(_ phase: String) {
        timeline?.mark(phase)
    }

    /// Shows `error` and remembers whether it was a direct-path failure.
    private func report(_ error: any Error, prefix: String = "") {
        sessionError = prefix + error.localizedDescription
        directPathFailed = (error as? DeskError)?.isDirectPathFailure == true
    }

    private func prepareRTC(_ initial: DeskLease, api: DeskAPI, deviceID: String?) async throws {
        var session = initial
        if initial.isPending {
            waitingConsentLease = initial.lease
            connectionStage = "等待对方确认共享屏幕…"
            session = try await Self.awaitHostConsent(api: api, lease: initial.lease)
            waitingConsentLease = nil
        }
        try checkConnecting()
        try session.requireDirectPolicy()
        guard session.state == "active", session.rtc == true, session.lease == initial.lease else {
            throw DeskError.response("对方或协调服务尚未支持 2.0 视频直连。")
        }
        let lease = session.lease
        let channel = RTCSession()
        timeline?.bind(lease: lease)
        timeline?.mark("lease")
        timeline?.note("player", "webrtc")
        markTiming("player")
        activeDevice = session.deviceID ?? deviceID ?? lease
        activeLease = lease
        activeCapabilities = session.capabilities
        videoState = .waiting
        rtcSession = channel
        keepAlive(api: api, lease: lease)
        followSessionEvents(api: api, lease: lease)
        Task { [self] in
            do {
                try await channel.run(api: api, lease: lease, host: false, fileMB: session.rtcFileMB,
                                      stun: session.stun) { [weak self] in
                    await self?.rtcPresented(lease)
                }
            } catch {
                if !endRequested && activeLease == lease { report(error) }
            }
            guard activeLease == lease else { return }
            finishTiming(endRequested ? "cancelled" : "failed")
            rtcSession = nil
            await finished(api: api, lease: lease, hint: nil)
        }
    }

    private func rtcPresented(_ lease: String) {
        guard activeLease == lease, !endRequested else { return }
        markTiming("frame")
        finishTiming("frame")
        videoState = .rendering
    }

    private func checkConnecting() throws {
        try Task.checkCancellation()
        if endRequested { throw CancellationError() }
        if let renewBy, ContinuousClock.now >= renewBy {
            throw DeskError.response("会话未能及时续期，请重新连接。")
        }
    }

    private func preparePlayer(_ initial: DeskLease, executable: URL, api: DeskAPI, quality: StreamQuality,
                               deviceID: String?, identity: URL) async throws {
        try checkConnecting()
        var session = initial
        if initial.isPending {
            waitingConsentLease = initial.lease
            connectionStage = "等待对方在电脑上确认连接…"
            session = try await Self.awaitHostConsent(api: api, lease: initial.lease)
            try checkConnecting()
            waitingConsentLease = nil
        }
        guard session.lease == initial.lease, session.state == "active", let address = session.address,
              isTailnetIPv4(address) else { throw DeskError.response("未获取到有效的被控设备组网地址。") }
        try session.requireDirectPolicy()
        timeline?.bind(lease: session.lease)
        markTiming("lease")
        // Approval starts a 45 s lease. Discovery, CLI pairing and profile negotiation can take longer.
        startingLease = session.lease
        keepAlive(api: api, lease: session.lease)
        followSessionEvents(api: api, lease: session.lease)
        connectionStage = "正在验证设备直连"
        // One-shot hint only. Every connection still needs a fresh approved
        // lease and two live direct checks. A failed launch consumes the hint.
        let hint = recentDesktop
        recentDesktop = nil
        let warm = hint?.matches(device: session.deviceID ?? deviceID, address: address,
                                 profile: identity, executable: executable) == true
        runtime.trace(warm ? "resume.match" : hint == nil ? "resume.empty" : "resume.mismatch")
        // A saved identity's read-only list overlaps the first direct check. It cannot pair or stream, the
        // managed tunnel drops relayed traffic, and its answer is used only after the path is confirmed
        // direct. A PIN is never sent before that. A new profile has nothing to list (see pair()).
        var listing: Task<Bool, any Error>?
        if !warm && Self.listsFirst(pin: session.pin, identity: identity) {
            listing = Task { try await Self.hasDesktop(executable, address: address, identity: identity, timeout: 10) }
        }
        var path = await runtime.probe(address, !warm)
        do {
            if warm && !path.direct {
                try checkConnecting()
                path = await runtime.probe(address, true)
            }
            try checkConnecting()
            try path.requireDirect()
        } catch {
            listing?.cancel()
            throw error
        }
        markTiming("direct")
        connectionStage = "正在确认远端桌面"
        // Moonlight stream resolves Desktop and authenticates the saved client itself.
        // Do not serialize another HTTP readiness probe and a whole list process
        // ahead of an authenticated stream on an unchanged one-shot reconnect.
        if !warm {
            runtime.trace("desktop.pair")
            let pairing = try await pair(executable: executable, address: address, pin: session.pin,
                                         identity: identity, listed: listing)
            timeline?.note("pairing", pairing)
        } else {
            timeline?.note("pairing", "resume")
        }
        markTiming("paired")
        try checkConnecting()
        if session.pin != nil {
            try await api.completePairing(lease: session.lease)
        }
        try checkConnecting()
        connectionStage = "正在确认直连画质"
        let negotiated = try await api.reportStreamPath(lease: session.lease, path: .direct,
                                                        latencyMs: path.latencyMs, quality: quality)
        try checkConnecting()
        let profile = quality.capped(negotiated, direct: true)
        path = await runtime.probe(address, false)
        try checkConnecting()
        try path.requireDirect()
        connectionStage = "正在打开远程画面"
        let playback = profile.reconnectBudget(lossPercent: warm ? hint?.networkLossPercent : nil)
        if playback != profile { timeline?.note("bitrateKbps", String(playback.bitrateKbps)) }
        try launchPlayer(executable: executable, address: address, profile: profile, api: api, lease: session.lease,
                         automatic: quality == .auto ? session.stream : nil, identity: identity, playback: playback)
        activePath = path
        activeProfile = playback
        activeAddress = address
        activeDevice = session.deviceID ?? deviceID ?? session.lease
        activeLease = session.lease
        activeDisplays = session.displays ?? []
        selectedDisplayIndex = session.displayIndex ?? 0
        activeCapabilities = session.capabilities
        drainOffers(api: api, lease: session.lease)
        watchDirectPath(lease: session.lease, address: address)
    }

    nonisolated private static func awaitHostConsent(api: DeskAPI, lease: String) async throws -> DeskLease {
        try await withThrowingTaskGroup(of: DeskLease?.self) { group in
            defer { group.cancelAll() }
            group.addTask {
                do { return try await api.awaitSessionConsent(lease: lease) }
                catch {
                    try Task.checkCancellation()
                    if !isTransientRenewFailure(error) { throw error }
                    return nil
                }
            }
            // Keep polling independently: an open SSE connection can miss the approval event.
            group.addTask {
                while true {
                    try await Task.sleep(for: RTCBuild.enabled ? .milliseconds(750) : .seconds(3))
                    do {
                        let status = try await api.sessionStatus(lease: lease)
                        if !status.isPending { return status }
                    } catch {
                        try Task.checkCancellation()
                        if !isTransientRenewFailure(error) { throw error }
                    }
                }
            }
            group.addTask {
                try await Task.sleep(for: .seconds(65))
                throw DeskError.response("等待对方确认超时，请重新连接。")
            }
            while let response = try await group.next() {
                if let response { return response }
            }
            throw CancellationError()
        }
    }

    /// A new profile has no Moonlight certificate, so it cannot be paired yet. Avoid
    /// launching a discovery process just to get a guaranteed negative answer.
    nonisolated private static func listsFirst(pin: String?, identity: URL) -> Bool {
        pin == nil || FileManager.default.fileExists(atPath: identity.appending(path: "Moonlight.ini").path)
    }

    /// Returns "skipped" when the saved identity already lists Desktop, or "pin" after PIN pairing.
    private func pair(executable: URL, address: String, pin: String?, identity: URL,
                      listed: Task<Bool, any Error>? = nil) async throws -> String {
        guard isTailnetIPv4(address),
              pin.map({ $0.utf8.count == 4 && $0.utf8.allSatisfy({ (48...57).contains($0) }) }) ?? true else {
            listed?.cancel()
            throw DeskError.response("管理服务返回了无效的配对信息。")
        }
        if let listed {
            let found = try await withTaskCancellationHandler { try await listed.value } onCancel: { listed.cancel() }
            if found { return "skipped" }
        } else if Self.listsFirst(pin: pin, identity: identity) {
            if try await Self.hasDesktop(executable, address: address, identity: identity, timeout: 10) { return "skipped" }
        }
        try checkConnecting()
        guard let pin else { throw DeskError.response("当前设备尚未配对，未收到配对授权。请重新连接。") }
        connectionStage = "正在配对"
        // Moonlight may keep the pairing UI alive after the host accepted it.
        // Verify with the same client's authenticated list, never a second PIN.
        let paired = try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask {
                do {
                    let session = try MoonlightDiagnostics(profile: identity)
                    defer { withExtendedLifetime(session) {} }
                    _ = try await MacTools.run(executable, ["pair", address, "--pin", pin], timeout: 25,
                                               workingDirectory: session.directory)
                    // The process exited. Only the subsequent list can confirm a usable pairing.
                    return false
                } catch {
                    try Task.checkCancellation()
                    return false
                }
            }
            group.addTask {
                // The CLI can wait indefinitely for a click in its success dialog.
                // Wait for the profile to land before opening a second CLI. A host
                // entry may not fit in the bounded read on large deployments.
                // The profile check is a local file read, so start it early and repeat it in short
                // steps. Each list is a whole player process: space those at a fixed second.
                let fallback = ContinuousClock.now + .seconds(5)
                try await Task.sleep(for: .milliseconds(250))
                while true {
                    guard MoonlightDiagnostics.canCheckPairing(in: identity, requireHost: ContinuousClock.now < fallback) else {
                        try await Task.sleep(for: .milliseconds(250))
                        continue
                    }
                    if try await Self.hasDesktop(executable, address: address, identity: identity, timeout: 6) {
                        return true
                    }
                    try await Task.sleep(for: .seconds(1))
                }
            }
            defer { group.cancelAll() }
            return try await group.next() ?? false
        }
        try checkConnecting()
        if paired { return "pin" }
        guard try await Self.hasDesktop(executable, address: address, identity: identity, timeout: 10) else {
            try checkConnecting()
            throw DeskError.response("自动配对失败。请确认被控设备的串流权限和组网状态。")
        }
        return "pin"
    }

    nonisolated private static func hasDesktop(_ executable: URL, address: String, identity: URL, timeout: Int) async throws -> Bool {
        let session = try MoonlightDiagnostics(profile: identity)
        defer { withExtendedLifetime(session) {} }
        guard let result = try? await MacTools.run(executable, ["list", address], timeout: timeout, workingDirectory: session.directory),
              result.status == 0 else { return false }
        let found = String(decoding: result.data, as: UTF8.self).split(whereSeparator: \.isNewline)
            .contains { $0.trimmingCharacters(in: .whitespaces) == "Desktop" }
        guard found else { throw DeskError.response("已配对，但被控端未提供 Desktop 桌面。请检查被控端的串流设置。") }
        return true
    }

    func disconnect() {
        guard busy || activeLease != nil else { return }
        endRequested = true
        waitingConsentLease = nil
        preparing?.cancel()
        cancelSessionTasks()
        if let player { stopPlayer(player) }
        nativePlayer?.stop()
        if let rtcSession { Task { await rtcSession.stop() } }
    }

    private func stopPlayer(_ process: Process) {
        guard player === process, process.isRunning else { return }
        process.terminate()
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, self.player === process, process.isRunning else { return }
            kill(process.processIdentifier, SIGKILL)
        }
    }

    /// Recheck both the live route and the server. The old player can disappear, or the user
    /// can disconnect, at any await. Only the owner of this exact process may launch a successor.
    private func verifyFallback(_ process: Process, api: DeskAPI, lease: String, address: String,
                                current: DeskStreamProfile, playback: DeskStreamProfile, next: DeskStreamProfile) async throws -> DeskNetworkPath {
        try checkConnecting()
        let path = await runtime.probe(address, false)
        try checkConnecting()
        try path.requireDirect()
        let status = try await api.sessionStatus(lease: lease)
        try checkConnecting()
        try status.requireDirectPolicy()
        guard player === process, activeLease == lease, activeAddress == address, activeProfile == playback,
              status.lease == lease, status.state == "active", status.address == address,
              status.deviceID == activeDevice, status.streamPath == "direct",
              let expires = status.expires, expires > Date().timeIntervalSince1970 * 1000,
              status.stream?.lowerDirectProfile(after: current) == next else {
            throw DeskError.response("会话授权、设备或画质已变更，已停止自动切换。请重新连接。")
        }
        return path
    }

    private func launchPlayer(executable: URL, address: String, profile: DeskStreamProfile, api: DeskAPI,
                              lease: String, automatic: DeskStreamNegotiation?, identity: URL, playback: DeskStreamProfile, attempts: Int = 0) throws {
        let lower = attempts < 2 ? automatic?.lowerDirectProfile(after: profile) : nil
        let process = Process()
        process.executableURL = executable
        #if arch(arm64)
        let metal = attempts == 0 && profile.fps == 60 && profile.width <= 1920 && profile.height <= 1080
            && executable.lastPathComponent == "Moonlight"
            && !UserDefaults.standard.bool(forKey: "useAutomaticRenderer1080p60")
        #else
        let metal = false
        #endif
        process.arguments = try StreamQuality.arguments(
            address: address, profile: playback,
            synchronize4K: UserDefaults.standard.bool(forKey: Self.synchronize4KKey),
            paceMetal: metal && !UserDefaults.standard.bool(forKey: Self.disableMetalPacingKey)
        )
        let diagnostics = try MoonlightDiagnostics(profile: identity, metal: metal)
        process.currentDirectoryURL = diagnostics.directory
        var environment = MacTools.cleanEnvironment
        environment["TMPDIR"] = diagnostics.directory.path + "/"
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let started = ContinuousClock.now
        process.terminationHandler = { [weak self] finished in
            let failed = finished.terminationReason != .exit || finished.terminationStatus != 0
            let early = ContinuousClock.now - started < .seconds(12)
            Task { @MainActor in
                guard let self, self.player === finished, self.activeLease == lease else { return }
                self.playerMonitor?.cancel()
                let last = diagnostics.sample(after: self.videoState)
                if attempts == 0 {
                    self.finishTiming(last.state == .captureFailed || last.state == .noFrame || last.state == .noTraffic
                                      ? "failed" : "exited")
                }
                let loss = self.loweringForLoss && (last.state == .packet || last.state == .rendering)
                if let lower, !self.endRequested, loss || last.canRetryDecoder {
                    // Only the termination handler hands off the lease. Never overlap players.
                    let restart = Task {
                        do {
                            let path = try await self.verifyFallback(finished, api: api, lease: lease, address: address,
                                                                     current: profile, playback: playback, next: lower)
                            try self.launchPlayer(executable: executable, address: address, profile: lower, api: api,
                                                  lease: lease, automatic: automatic, identity: identity, playback: lower, attempts: attempts + 1)
                            self.activeProfile = lower
                            self.activePath = path
                            let reason = loss ? "持续丢帧" : "解码失败"
                            self.sessionNotice = "\(reason)，已自动切换到 \(lower.height)p \(lower.fps) FPS。"
                        } catch {
                            if !self.endRequested { self.sessionError = error.localizedDescription }
                        }
                    }
                    self.playerMonitor = restart
                    await restart.value
                    guard self.player === finished, self.activeLease == lease else { return }
                }
                if !self.endRequested, self.sessionError == nil {
                    self.sessionError = last.state.exitMessage(failed: failed, early: early)
                }
                let hint: RecentDesktop?
                if (self.endRequested || !failed || last.networkLossPercent != nil),
                   last.state == .rendering || last.state == .packet,
                   let device = self.activeDevice {
                    hint = RecentDesktop(device: device, address: address, profile: identity, executable: executable,
                                         networkLossPercent: last.networkLossPercent)
                } else { hint = nil }
                await self.finished(api: api, lease: lease, hint: hint)
            }
        }
        try checkConnecting()
        try process.run()
        runtime.trace("player.started")
        if attempts == 0 { markTiming("player") }
        player = process
        if playbackActivity == nil {
            playbackActivity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                                     reason: "监测直连画面与会话续期")
        }
        loweringForLoss = false
        videoLoss = false
        videoState = .waiting
        playerMonitor = Task { [weak self] in
            var loss = MoonlightSample.LossWindow()
            var cursor = MoonlightDiagnostics.Cursor()
            while !Task.isCancelled {
                // Read the private log in short steps until the connection summary is written, so the
                // player's milestones are timed to within 0.2 s. Then fall back to the usual cadence.
                let timing = attempts == 0 && self?.timeline != nil && ContinuousClock.now - started < .seconds(30)
                let interval: Duration = timing ? .milliseconds(200)
                    : lower == nil && ContinuousClock.now - started > .seconds(30) ? .seconds(5) : .seconds(1)
                do { try await Task.sleep(for: interval) } catch { return }
                guard let self, self.activeLease == lease, self.player === process, process.isRunning,
                      !self.endRequested else { return }
                let sample = diagnostics.poll(&cursor)
                if attempts == 0, self.timeline != nil {
                    let now = ContinuousClock.now
                    for phase in cursor.reached { self.timeline?.mark(phase, at: now) }
                    if self.timeline?["frame"] != nil {
                        self.finishTiming("frame")
                    } else if let packet = self.timeline?["packet"], let elapsed = self.timeline?.elapsedMs(at: now),
                              elapsed - packet >= 10_000 {
                        // Moonlight may print render statistics only when the stream ends.
                        self.finishTiming("packet")
                    }
                }
                let state = sample.state
                if state != self.videoState { self.videoState = state }
                if self.videoLoss != sample.poorConnection { self.videoLoss = sample.poorConnection }
                if let lower, loss.sustained(sample) {
                    do {
                        _ = try await self.verifyFallback(process, api: api, lease: lease, address: address,
                                                          current: profile, playback: playback, next: lower)
                        guard process.isRunning, !Task.isCancelled else { return }
                        // A healthy transition while waiting for the server cancels the restart.
                        guard loss.sustained(diagnostics.poll(&cursor)) else { continue }
                        self.loweringForLoss = true
                        self.stopPlayer(process)
                    } catch {
                        guard !Task.isCancelled, !self.endRequested, self.player === process else { return }
                        self.report(error)
                        self.disconnect()
                    }
                    return
                }
                if state == .captureFailed || state == .noFrame || state == .noTraffic {
                    if lower != nil && sample.canRetryDecoder {
                        self.stopPlayer(process)
                    } else {
                        self.sessionError = state.exitMessage(failed: true, early: false)
                        self.disconnect()
                    }
                    return
                }
            }
        }
    }

    /// A missing or relayed pong stops streaming immediately. The managed tunnel separately rejects
    /// relay traffic between probes. Quality changes must stay on the verified direct path.
    private func watchDirectPath(lease: String, address: String) {
        pathMonitor?.cancel()
        let probe = runtime.probe
        pathMonitor = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                let path = await probe(address, false)
                guard !Task.isCancelled, let self, self.activeLease == lease, !self.endRequested else { return }
                do {
                    try path.requireDirect()
                    self.activePath = path
                } catch {
                    self.report(error, prefix: "远控会话已停止：")
                    self.disconnect()
                    return
                }
            }
        }
    }

    // A stalled network request or a sleeping Mac must not allow a stream to outlive its lease.
    private func setRenewalDeadline(_ sent: ContinuousClock.Instant, lease: String) {
        let deadline = sent + .seconds(40)
        renewBy = deadline
        expiry?.cancel()
        expiry = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard !Task.isCancelled, let self, self.renewBy == deadline,
                  self.startingLease == lease || self.activeLease == lease else { return }
            self.sessionError = "会话未能及时续期，请重新连接。"
            self.disconnect()
        }
    }

    /// Renews the 45 s lease every 12 s. A transient failure (network blip, 5xx) is retried a few times after
    /// 3 s instead of tearing down a stream that is still flowing over the mesh; a definite answer (409 expired,
    /// 401) or repeated failures end the session.
    private func keepAlive(api: DeskAPI, lease: String) {
        renewal?.cancel()
        setRenewalDeadline(.now, lease: lease)
        renewal = Task { [weak self] in
            var failures = 0
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(failures == 0 ? 12 : 3))
                } catch {
                    return
                }
                do {
                    let sent = ContinuousClock.now
                    guard let deadline = self?.renewBy, sent < deadline else { return }
                    try await api.renew(lease)
                    guard !Task.isCancelled, ContinuousClock.now < deadline else { return }
                    self?.setRenewalDeadline(sent, lease: lease)
                    failures = 0
                } catch {
                    guard !Task.isCancelled else { return }
                    failures += 1
                    if failures < 3, ControllerModel.isTransientRenewFailure(error) { continue }
                    self?.report(error, prefix: "远控会话已结束：")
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

    private func cancelSessionTasks() {
        playerMonitor?.cancel()
        playerMonitor = nil
        inbound?.cancel()
        inbound = nil
        pendingOffers.removeAll()
        renewal?.cancel()
        renewal = nil
        expiry?.cancel()
        expiry = nil
        renewBy = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        sessionEvents?.cancel()
        sessionEvents = nil
        outbound?.cancel()
        outbound = nil
        transfer = nil
        receiving = nil
    }

    @discardableResult nonisolated private static func releaseSession(api: DeskAPI, lease: String) async -> Bool {
        do {
            try await api.release(lease, timeout: 3)
            return true
        } catch {
            guard !Task.isCancelled, isTransientRenewFailure(error) else { return false }
            try? await Task.sleep(for: .milliseconds(200))
            do { try await api.release(lease, timeout: 3); return true } catch { return false }
        }
    }

    private func finished(api: DeskAPI, lease: String, hint: RecentDesktop?) async {
        guard activeLease == lease else { return }
        if let playbackActivity {
            ProcessInfo.processInfo.endActivity(playbackActivity)
            self.playbackActivity = nil
        }
        videoLoss = false
        cancelSessionTasks()
        activeAddress = nil
        endRequested = true
        let released = await Self.releaseSession(api: api, lease: lease)
        recentDesktop = released ? hint : nil
        runtime.trace(!released ? "release.failed" : hint == nil ? "resume.unavailable" : "resume.saved")
        reconnectAfter = released ? nil : .now + .seconds(3)
        player = nil
        nativePlayer?.close()
        nativePlayer = nil
        nativeEvents?.cancel()
        nativeEvents = nil
        activeDevice = nil
        activeLease = nil
        endRequested = false
        activeDisplays = []
        selectedDisplayIndex = 0
        activeCapabilities = nil
        activePath = nil
        activeProfile = nil
        await refresh()
    }
}

// MARK: Native player (preview)

#if DESK_NATIVE_PLAYER
extension ControllerModel {
    /// The native counterpart of preparePlayer(): same lease, consent, direct-path, pairing-job and negotiation
    /// steps, then the stream core instead of a Moonlight process. Pairing uses the coordinator's PIN for this
    /// lease (the host agent enters it), and the host certificate learnt then is pinned per host identity.
    fileprivate func prepareNativePlayer(_ initial: DeskLease, api: DeskAPI, quality: StreamQuality,
                                         deviceID: String?, scope: String) async throws {
        try checkConnecting()
        var session = initial
        if initial.isPending {
            waitingConsentLease = initial.lease
            connectionStage = "等待对方在电脑上确认连接…"
            session = try await Self.awaitHostConsent(api: api, lease: initial.lease)
            try checkConnecting()
            waitingConsentLease = nil
        }
        guard session.lease == initial.lease, session.state == "active", let address = session.address,
              isTailnetIPv4(address) else { throw DeskError.response("未获取到有效的被控设备组网地址。") }
        try session.requireDirectPolicy()
        timeline?.bind(lease: session.lease)
        timeline?.note("player", "native")
        markTiming("lease")
        startingLease = session.lease
        keepAlive(api: api, lease: session.lease)
        followSessionEvents(api: api, lease: session.lease)
        connectionStage = "正在验证设备直连"
        // The identity (RSA key generation on first use) loads while the first direct check runs.
        let loading = Task.detached(priority: .userInitiated) {
            try NativePlayerStore.loadOrCreateIdentity(scope: scope)
        }
        var path = await runtime.probe(address, true)
        let identity: StreamIdentity
        do {
            try checkConnecting()
            try path.requireDirect()
            identity = try await withTaskCancellationHandler { try await loading.value } onCancel: { loading.cancel() }
        } catch {
            loading.cancel()
            throw error
        }
        markTiming("direct")
        // Pinned per host identity (the device id), so a changed tailnet address does not lose the pairing.
        let hostKey = NativePlayerStore.hostKey(session.deviceID ?? deviceID ?? address)
        var pinned = try NativePlayerStore.pinnedCertificate(scope: scope, host: hostKey)
        if pinned == nil {
            // A PIN is sent only now that the path is confirmed direct (same rule as the Moonlight path).
            guard let pin = session.pin else {
                throw DeskError.response("当前设备尚未配对，未收到配对授权。请重新连接。")
            }
            guard pin.utf8.count == 4, pin.utf8.allSatisfy({ (48...57).contains($0) }) else {
                throw DeskError.response("管理服务返回了无效的配对信息。")
            }
            connectionStage = "正在配对"
            runtime.trace("native.pair")
            let host = try await Self.nativePair(identity: identity, address: address, pin: pin)
            try checkConnecting()
            try NativePlayerStore.savePinnedCertificate(host.certificatePEM, scope: scope, host: hostKey)
            pinned = host.certificatePEM
            timeline?.note("pairing", "pin")
        } else {
            timeline?.note("pairing", "skipped")
        }
        markTiming("paired")
        try checkConnecting()
        if session.pin != nil {
            try await api.completePairing(lease: session.lease)
        }
        try checkConnecting()
        connectionStage = "正在确认直连画质"
        let negotiated = try await api.reportStreamPath(lease: session.lease, path: .direct,
                                                        latencyMs: path.latencyMs, quality: quality)
        try checkConnecting()
        let profile = quality.capped(negotiated, direct: true)
        path = await runtime.probe(address, false)
        try checkConnecting()
        try path.requireDirect()
        connectionStage = "正在打开远程画面"
        guard let certificate = pinned else { throw DeskError.response("当前设备尚未配对，请重新连接。") }
        // No await from here on: the session starts and the lease becomes active in one main-actor step.
        try launchNativePlayer(identity: identity, address: address, certificate: certificate, profile: profile, api: api,
                               lease: session.lease, scope: scope, hostKey: hostKey)
        activePath = path
        activeProfile = profile
        activeAddress = address
        activeDevice = session.deviceID ?? deviceID ?? session.lease
        activeLease = session.lease
        activeDisplays = session.displays ?? []
        selectedDisplayIndex = session.displayIndex ?? 0
        activeCapabilities = session.capabilities
        drainOffers(api: api, lease: session.lease)
        watchDirectPath(lease: session.lease, address: address)
    }

    /// PIN pairing through the stream core, bounded like the Moonlight CLI pairing. Cancelling the connection
    /// cancels the pairing at once.
    nonisolated private static func nativePair(identity: StreamIdentity, address: String,
                                               pin: String) async throws -> PairedHost {
        let deviceName = String((Host.current().localizedName ?? "Mac").prefix(60))
        let result = try await withThrowingTaskGroup(of: PairedHost?.self) { group in
            group.addTask {
                try await StreamPairing.pair(identity: identity, host: address, pin: pin, deviceName: deviceName)
            }
            group.addTask {
                try await Task.sleep(for: .seconds(30))
                return nil
            }
            defer { group.cancelAll() }
            return try await group.next() ?? nil
        }
        guard let result else {
            throw DeskError.response("自动配对超时。请确认被控设备的串流权限和组网状态。")
        }
        return result
    }

    private func launchNativePlayer(identity: StreamIdentity, address: String, certificate: Data,
                                    profile: DeskStreamProfile, api: DeskAPI, lease: String, scope: String,
                                    hostKey: String) throws {
        guard (320...7680).contains(profile.width), (240...4320).contains(profile.height),
              (1...240).contains(profile.fps), (500...500_000).contains(profile.bitrateKbps) else {
            throw DeskError.response("管理服务返回了无效的画质配置。")
        }
        try checkConnecting()
        var config = StreamSessionConfig(host: address, width: UInt32(profile.width), height: UInt32(profile.height),
                                         fps: UInt32(profile.fps), bitrateKbps: UInt32(profile.bitrateKbps))
        config.serverCertificatePEM = certificate
        config.codecs = StreamCodec.preference(for: profile.codec)
        let player = try NativeStreamPlayer(
            identity: identity, config: config, title: "Desk Remote（预览版）",
            onFirstFrame: { [weak self] instant in
                guard let self, self.activeLease == lease || self.startingLease == lease else { return }
                self.timeline?.mark("frame", at: instant)
                self.finishTiming("frame")
                if self.videoState != .rendering { self.videoState = .rendering }
            },
            onUserClose: { [weak self] in self?.disconnect() })
        runtime.trace("native.started")
        markTiming("player")
        nativePlayer = player
        if playbackActivity == nil {
            playbackActivity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                                     reason: "监测直连画面与会话续期")
        }
        loweringForLoss = false
        videoLoss = false
        videoState = .waiting
        let events = player.session.events
        nativeEvents = Task { [weak self] in
            var lastLost: UInt64 = 0
            for await event in events {
                guard let self else { return }
                switch event {
                case .stage(let stage, _, let instant):
                    switch stage {
                    // The core's "launched" is where its RTSP handshake begins (Moonlight's "rtsp" milestone).
                    case .launched: self.timeline?.mark("rtsp", at: instant)
                    case .firstPacket:
                        self.timeline?.mark("packet", at: instant)
                        if self.videoState == .waiting { self.videoState = .packet }
                    default: break
                    }
                case .stats(let stats):
                    let lost = stats.framesLost > lastLost + 1
                    lastLost = stats.framesLost
                    if self.videoLoss != lost { self.videoLoss = lost }
                case .terminated(let termination):
                    await self.nativeTerminated(termination, player: player, api: api, lease: lease, scope: scope,
                                                hostKey: hostKey)
                    return
                }
            }
        }
    }

    private func nativeTerminated(_ termination: StreamTermination, player: NativeStreamPlayer, api: DeskAPI,
                                  lease: String, scope: String, hostKey: String) async {
        guard nativePlayer === player, activeLease == lease else {
            player.close()
            return
        }
        runtime.trace("native.terminated")
        finishTiming(endRequested ? "cancelled" : videoState == .rendering ? "exited" : "failed")
        if case .failed(let error) = termination, error.code == .notPaired || error.code == .certificateMismatch {
            // The host forgot this client or changed its certificate: pair again on the next connection.
            NativePlayerStore.forgetPinnedCertificate(scope: scope, host: hostKey)
        }
        if !endRequested, sessionError == nil {
            sessionError = termination.userMessage ?? "串流已结束。"
        }
        await finished(api: api, lease: lease, hint: nil)
    }
}
#else
extension ControllerModel {
    /// Unreachable: startConnection() checks NativePlayerFlag.requireAvailable() first.
    fileprivate func prepareNativePlayer(_ initial: DeskLease, api: DeskAPI, quality: StreamQuality,
                                         deviceID: String?, scope: String) async throws {
        try NativePlayerFlag.requireAvailable()
    }
}
#endif
