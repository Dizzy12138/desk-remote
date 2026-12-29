import AppKit
import DeskAgent
import DeskCore
import SwiftUI

@MainActor
private final class DesktopLifecycle: NSObject, NSApplicationDelegate {
    weak var model: ControllerModel?
    weak var monitor: HostSessionMonitor?
    private var quitting = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if monitor?.maintaining == true { NSSound.beep(); return .terminateCancel }
        guard let model, model.busy || model.activeLease != nil else { return .terminateNow }
        if quitting { return .terminateLater }
        quitting = true
        model.disconnect()
        Task { @MainActor in
            let deadline = ContinuousClock.now + .seconds(8)
            while (model.busy || model.activeLease != nil) && ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(100))
            }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        monitor?.stopEmbeddedAgent()
    }
}

@main
enum DeskMain {
    @MainActor static func main() {
        // The 2.0 login item runs the application itself, without a window. macOS then asks for and lists the screen
        // and input permissions as "Desk Remote" instead of a separate "desk-agent".
        if RTCBuild.enabled, Array(CommandLine.arguments.dropFirst()) == ["run"] {
            Task { @MainActor in
                await DeskAgent.runCommand()
                exit(0)
            }
            dispatchMain()
        }
        DeskControllerApp.main()
    }
}

struct DeskControllerApp: App {
    @NSApplicationDelegateAdaptor(DesktopLifecycle.self) private var lifecycle
    @State private var model = ControllerModel()
    @State private var hostMonitor = HostSessionMonitor()

    private var menuBarIcon: String {
        if hostMonitor.localDevice?.activeSession != nil { return "bolt.horizontal.circle.fill" }
        if hostMonitor.receiving, hostMonitor.localDevice?.pendingSession != nil { return "bell.badge.fill" }
        return "rectangle.on.rectangle"
    }

    var body: some Scene {
        Window("Desk Remote", id: "main") {
            ControllerView(model: model, hostMonitor: hostMonitor)
                .frame(minWidth: 820, minHeight: 560)
                .onAppear {
                    lifecycle.model = model
                    lifecycle.monitor = hostMonitor
                }
        }
        .defaultSize(width: 960, height: 650)

        MenuBarExtra("Desk Remote", systemImage: menuBarIcon) {
            HostMenuBarView(model: model, hostMonitor: hostMonitor)
        }
    }
}

private struct HostMenuBarView: View {
    @Environment(\.openWindow) private var openWindow
    let model: ControllerModel
    let hostMonitor: HostSessionMonitor

    var body: some View {
        if hostMonitor.receiving, hostMonitor.monitorIssue == nil, let pending = hostMonitor.localDevice?.pendingSession {
            Text("收到远控请求：\(pending.displayCaller)")
            Button("允许连接") {
                Task { await hostMonitor.decide(lease: pending.lease, approve: true) { model.sessionError = $0 } }
            }
            Button("拒绝连接") {
                Task { await hostMonitor.decide(lease: pending.lease, approve: false) { model.sessionError = $0 } }
            }
            Divider()
        }
        if let active = hostMonitor.localDevice?.activeSession {
            Text(RTCBuild.enabled ? "正在共享屏幕给 \(active.displayCaller)" : "正在被远控：\(active.displayCaller)")
            Button("立即断开被控连接") {
                Task { await hostMonitor.disconnectHost(lease: active.lease) { model.sessionError = $0 } }
            }
            Divider()
        }
        if let code = hostMonitor.localDevice?.code {
            if !hostMonitor.receiving { Text("接收已关闭") }
            Text("本机设备码：\(code)")
            Button("复制设备码") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(code, forType: .string)
            }
            Divider()
        } else {
            Text(hostMonitor.hostServer == nil ? "本机尚未登记" : "正在检查设备状态")
            Divider()
        }
        if model.activeLease != nil {
            Button("断开我发起的远控") { model.disconnect() }
            Divider()
        }
        Button("打开主窗口") {
            NSApplication.shared.activate(ignoringOtherApps: true)
            openWindow(id: "main")
        }
        Button("退出 Desk Remote") {
            NSApplication.shared.terminate(nil)
        }
    }
}

/// An enrollment link that arrived via `deskremote://enroll` and is waiting for the user's explicit approval.
private struct PendingEnrollment: Sendable {
    let link: DeskEnrollmentLink
    /// The management server this Mac is already configured for, when it differs from the link's server.
    let conflictingServer: String?

    var serverHost: String {
        guard let components = URLComponents(string: link.server), let host = components.host else { return link.server }
        if let port = components.port { return "\(host):\(port)" }
        return host
    }

    var modeDescription: String {
        switch link.mode {
        case .controller: "登记为控制端（可用该服务的账号远程控制其他设备）"
        case .deploy: "部署为被控设备（该服务的管理员可远程控制这台 Mac）"
        case .invite: "登记为被控设备（该服务的管理员可远程控制这台 Mac）"
        }
    }

    var title: String {
        conflictingServer == nil ? "确认登记这台 Mac？" : "警告：此链接将更换管理服务"
    }

    var confirmLabel: String {
        conflictingServer == nil ? "确认登记" : "仍然更换并登记"
    }

    var confirmRole: ButtonRole? {
        conflictingServer == nil ? nil : .destructive
    }

    var message: String {
        var lines = [
            "一个外部链接请求登记这台 Mac。",
            "管理服务：\(serverHost)",
            "完整地址：\(link.server)",
            "登记方式：\(modeDescription)",
            "组织：链接未提供，请在确认前核实来源。",
        ]
        if let conflictingServer {
            lines.append("")
            lines.append("这台 Mac 当前已配置管理服务 \(conflictingServer)。继续操作会改为由上述服务管理，原服务的配置可能被替换。如果你没有主动打开此链接，请点击“取消”。")
        } else {
            lines.append("")
            lines.append("只有在你信任该服务并主动打开此链接时才继续。")
        }
        return lines.joined(separator: "\n")
    }
}

private struct ControllerView: View {
    private enum Panel: String, Identifiable {
        case settings, setup, password, assistance, support
        var id: Self { self }
    }

    let model: ControllerModel
    let hostMonitor: HostSessionMonitor
    @Environment(\.openURL) private var openURL
    @Environment(\.openWindow) private var openWindow
    @State private var connectingOnly = false
    @State private var confirmingPause = false
    @State private var copied: String?
    @State private var history = DeskDeviceHistory()
    @State private var panel: Panel?
    @State private var networkCheck = NetworkCheck()
    @State private var checkedAutomaticRegistration = false
    @State private var search = ""
    @State private var localDeviceID: String?
    @State private var registering = false
    @State private var statusBanner: String?
    @State private var directCode = ""
    @State private var directPassword = ""
    @State private var showLocalPassword = false
    @State private var customPasswordInput = ""
    @State private var generatedPassword: String?
    @State private var assistance: DeskAssistance?
    @State private var generating = false
    @State private var passwordError: String?
    @State private var selectedDisplay = 0
    @State private var pendingEnrollment: PendingEnrollment?
    @State private var confirmingEnrollment = false
    @State private var dropTargeted = false

    private var deploymentProfile: URL? {
        guard Bundle.main.object(forInfoDictionaryKey: "DeskUnifiedEnrollment") as? Bool == true else { return nil }
        return HostDeployment.enrollmentProfile
    }

    private func registerLocalDevice(_ profile: URL) async {
        guard !registering else { return }
        registering = true
        defer { registering = false }
        model.sessionError = nil
        do {
            let identity = try await HostAgentClient.loadLocalIdentity(profile)
            hostMonitor.didBind(identity.server)
            if let key = identity.key, !key.isEmpty {
                let settings = ControllerSettings(server: identity.server, key: key)
                try await model.activateLocalIdentity(settings)
            }
            localDeviceID = identity.id
            await hostMonitor.reload()
            await model.checkUpdate(serverHint: identity.server)
        } catch let error as HostIdentityError {
            hostMonitor.requireRecovery(error)
        } catch {
            if !Task.isCancelled { model.sessionError = error.localizedDescription }
        }
    }

    /// URL arrival never acts by itself: it only parses the link and asks the user to confirm it.
    private func handleIncomingURL(_ url: URL) async {
        guard !registering else { return }
        model.sessionError = nil
        statusBanner = nil
        let link: DeskEnrollmentLink
        do {
            link = try DeskEnrollmentLink(url: url)
        } catch {
            model.sessionError = error.localizedDescription
            return
        }
        let existing: String?
        if link.mode == .controller {
            existing = model.settings?.server ?? ControllerSettings.load()?.server
        } else if let known = hostMonitor.hostServer {
            existing = known
        } else {
            do { existing = try await HostAgentClient.existingServer() }
            catch let error as HostIdentityError { hostMonitor.requireRecovery(error); return }
            catch { model.sessionError = error.localizedDescription; return }
        }
        let slashes = CharacterSet(charactersIn: "/")
        let conflicting = existing.flatMap { (current: String) -> String? in
            current.trimmingCharacters(in: slashes) == link.server.trimmingCharacters(in: slashes) ? nil : current
        }
        pendingEnrollment = PendingEnrollment(link: link, conflictingServer: conflicting)
        confirmingEnrollment = true
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    private func performConfirmedEnrollment(_ pending: PendingEnrollment) async {
        guard !registering else { return }
        model.sessionError = nil
        statusBanner = nil
        let link = pending.link
        if link.mode == .controller {
            await model.redeemControllerLink(link)
            if model.sessionError == nil { statusBanner = "控制端登记已完成。" }
            return
        }
        registering = true
        defer { registering = false }
        do {
            // Re-serialise from the parsed link so only server/ticket/mode reach the installer.
            let message = try await HostAgentClient.enrollWithURL(link.url.absoluteString)
            hostMonitor.didBind(link.server)
            await hostMonitor.reload()
            await model.checkUpdate(serverHint: link.server)
            statusBanner = message
        } catch {
            model.sessionError = error.localizedDescription
        }
    }

    @AppStorage("rtcQuality") private var rtcQuality = 0
    @AppStorage("streamQuality") private var quality = StreamQuality.auto

    private static let accent = Color(red: 35 / 255, green: 87 / 255, blue: 222 / 255)
    /// Short git commit stamped into Info.plist by scripts/build-mac.sh (absent in `swift run` builds).
    private static let buildCommit = Bundle.main.object(forInfoDictionaryKey: "DeskBuildCommit") as? String

    // One long expression here exceeds the type checker's time limit on some Macs and Xcode versions. Keep each part
    // small and put work into functions.
    var body: some View {
        windowWithTasks
        .onChange(of: model.videoState) { _, state in
            if state == .packet || state == .rendering, let id = model.activeDevice,
               model.devices.contains(where: { $0.id == id }) { history.record(id) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            showLocalPassword = false
            if panel == .password || panel == .assistance, !generating { panel = nil }
        }
        .task(id: showLocalPassword) {
            guard showLocalPassword else { return }
            do { try await Task.sleep(for: .seconds(20)) } catch { return }
            showLocalPassword = false
        }
        .task(id: copied) {
            guard copied != nil else { return }
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            copied = nil
        }
    }

    private var windowWithTasks: some View {
        windowWithDialogs
        .task { await start() }
        .task(id: model.settings) {
            guard model.settings != nil else { return }
            while !Task.isCancelled {
                await model.refresh()
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            }
        }
        .onChange(of: model.settings, initial: true) { _, settings in settingsChanged(settings) }
        .onChange(of: history) { _, value in
            if let historyKey, let data = try? JSONEncoder().encode(value) {
                UserDefaults.standard.set(data, forKey: historyKey)
            }
        }
    }

    private var windowWithDialogs: some View {
        windowWithDrop
        .onOpenURL { url in
            Task { await handleIncomingURL(url) }
        }
        .onChange(of: model.sessionNotice) { _, notice in
            // Files received from the host are announced once, here.
            guard let notice else { return }
            statusBanner = notice
            model.sessionNotice = nil
        }
        .alert(
            pendingEnrollment?.title ?? "确认登记这台 Mac？",
            isPresented: $confirmingEnrollment,
            presenting: pendingEnrollment
        ) { pending in
            Button(pending.confirmLabel, role: pending.confirmRole) {
                pendingEnrollment = nil
                Task { await performConfirmedEnrollment(pending) }
            }
            Button("取消", role: .cancel) {
                pendingEnrollment = nil
            }
        } message: { pending in
            Text(pending.message)
        }
        .sheet(item: $panel, onDismiss: panelClosed) { panel in content(of: panel) }
    }

    private var windowWithDrop: some View {
        window
        .overlay { dropHighlight }
        .dropDestination(for: URL.self) { urls, _ in
            sendDropped(urls)
        } isTargeted: { targeted in
            dropTargeted = targeted
        }
    }

    private var window: some View {
        VStack(spacing: 0) {
            header
            Divider()
            VStack(spacing: 12) {
                statusNotices
                problemNotices
                panes
            }
            .padding(18)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .tint(Self.accent)
    }

    @ViewBuilder private var statusNotices: some View {
        if let update = model.updateStatus, ((update.updateAvailable && model.updateDownloadURL != nil) || update.forceUpdate) {
            updateBanner(update)
        }
        if hostMonitor.receiving, hostMonitor.monitorIssue == nil, let pending = hostMonitor.localDevice?.pendingSession {
            pendingConsentBanner(pending)
        }
        if let active = hostMonitor.localDevice?.activeSession {
            activeHostBanner(active)
        }
        if model.activeLease != nil {
            activeControllerToolbar
        }
        if let info = statusBanner {
            infoBanner(info)
        }
    }

    @ViewBuilder private var problemNotices: some View {
        if let error = model.monitorError {
            feedback("监控不可用 · \(error)", symbol: "wifi.exclamationmark")
        }
        if let error = hostMonitor.upgradeError {
            feedback(error, symbol: "exclamationmark.circle", dismiss: { hostMonitor.upgradeError = nil })
        }
        if let error = model.sessionError {
            feedback(error, symbol: "exclamationmark.circle", dismiss: { model.sessionError = nil })
            if model.directPathFailed {
                // Direct-only: explain why no peer-to-peer path was found instead of a generic error.
                NetworkCheckView(check: networkCheck, automatic: true)
                    .padding(12)
                    .background(Color.orange.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
            }
        }
        if let stage = model.connectionStage {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(stage).font(.callout.weight(.medium))
                Spacer()
                if model.busy {
                    Button("取消连接") { model.disconnect() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }
            .padding(12)
            .background(Self.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            .accessibilityElement(children: .contain)
        }
    }

    private var panes: some View {
        HStack(alignment: .top, spacing: 16) {
            devicePanel
            ScrollView {
                VStack(spacing: 14) {
                    if !registering { directConnect }
                    localPanel
                }
                .padding(1)
            }
            .frame(width: 326)
        }
    }

    @ViewBuilder private var dropHighlight: some View {
        if dropTargeted && model.activeLease != nil {
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(Self.accent, style: StrokeStyle(lineWidth: 3, dash: [8, 6]))
                .background(Self.accent.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
                .overlay {
                    Label("松开即可发送到远端（支持断点续传）", systemImage: "arrow.up.doc")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(Self.accent)
                }
                .padding(8)
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder private func content(of panel: Panel) -> some View {
        switch panel {
        case .settings:
            SettingsView(model: model, suggestedServer: hostMonitor.hostServer, bindByDefault: !connectingOnly && hostMonitor.hostServer == nil && hostMonitor.identityIssue == nil) { srv in
                hostMonitor.didBind(srv)
                Task {
                    await hostMonitor.reload()
                    await model.refresh()
                }
            }
        case .setup:
            HostSetupView(suggestedServer: model.settings?.server ?? hostMonitor.hostServer) { srv in
                hostMonitor.didBind(srv)
                Task {
                    await hostMonitor.reload()
                    await model.checkUpdate(serverHint: srv)
                }
            }
        case .support: SupportView(model: model, monitor: hostMonitor)
        case .password: passwordSheet
        case .assistance: assistanceSheet
        }
    }

    private func sendDropped(_ urls: [URL]) -> Bool {
        guard model.activeLease != nil, model.activeCapabilities?.fileTransfer == true, !urls.isEmpty else {
            model.sessionError = model.activeLease == nil ? "请先连接远端设备，再拖入文件发送。" : "当前会话没有可用的直连文件通道。"
            return false
        }
        Task {
            let sent = await model.sendFilesToRemote(urls)
            if !sent.isEmpty { statusBanner = "已发送：\(sent.joined(separator: "、"))（SHA-256 已校验）。" }
        }
        return true
    }

    private func panelClosed() {
        customPasswordInput = ""
        connectingOnly = false
        generatedPassword = nil
        showLocalPassword = false
        assistance = nil
        passwordError = nil
        Task { await hostMonitor.reload() }
    }

    private func start() async {
        let show = openWindow
        hostMonitor.showRequest = { show(id: "main") }
        hostMonitor.startPolling()
        guard !checkedAutomaticRegistration else { return }
        checkedAutomaticRegistration = true
        await hostMonitor.reload()
        if RTCBuild.lab, model.settings == nil, hostMonitor.identityIssue == nil,
           hostMonitor.hostServer == nil, panel == nil {
            panel = .settings
            return
        }
        if let deploymentProfile, hostMonitor.identityIssue == nil {
            await registerLocalDevice(deploymentProfile)
            return
        }
        if hostMonitor.identityIssue == nil, hostMonitor.hostServer == nil, hostMonitor.localDevice == nil,
           let managedLink = DeskManagedPolicy.current().enrollmentLink,
           managedLink.mode != .controller {
            registering = true
            do {
                _ = try await HostAgentClient.enrollManaged()
                hostMonitor.didBind(managedLink.server)
                await hostMonitor.reload()
            } catch { model.sessionError = error.localizedDescription }
            registering = false
        }
        await model.checkUpdate(serverHint: hostMonitor.hostServer)
        if let profile = Bundle.main.url(forResource: "controller-enrollment", withExtension: "json") {
            await model.installControllerProfile(profile)
            return
        }
        if HostDeployment.presetServer != nil, HostDeployment.enrollOnLaunch,
           hostMonitor.identityIssue == nil, hostMonitor.hostServer == nil, hostMonitor.localDevice == nil,
           UserDefaults.standard.string(forKey: HostDeployment.completedServerKey) != HostDeployment.initialServer(suggested: model.settings?.server),
           panel == nil {
            panel = .setup
        }
    }

    private func settingsChanged(_ settings: ControllerSettings?) {
        directPassword = ""
        search = ""
        if settings == nil { directCode = "" }
        history = historyKey.flatMap { UserDefaults.standard.data(forKey: $0) }
            .flatMap { try? JSONDecoder().decode(DeskDeviceHistory.self, from: $0) } ?? DeskDeviceHistory()
    }

    private var historyKey: String? {
        guard let settings = model.settings else { return nil }
        return "deviceHistory." + DeskAPI.sha256Hex(settings.server + "\n" + settings.key)
    }

    private func copy(_ value: String, label: String, sensitive: Bool = false) {
        let board = NSPasteboard.general
        board.clearContents()
        guard board.setString(value, forType: .string) else { copied = "复制失败，请重试"; return }
        copied = sensitive ? "\(label)已复制，60 秒后清除" : "\(label)已复制"
        guard sensitive else { return }
        let revision = board.changeCount
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(60))
            if NSPasteboard.general.changeCount == revision { NSPasteboard.general.clearContents() }
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Group {
                if let url = Bundle.main.url(forResource: "desk-remote-mark", withExtension: "png"),
                   let image = NSImage(contentsOf: url) {
                    Image(nsImage: image).resizable().scaledToFit()
                } else {
                    Image(systemName: "rectangle.on.rectangle").foregroundStyle(Self.accent)
                }
            }
            .frame(width: 34, height: 34)
            .accessibilityHidden(true)
            Text("Desk Remote").font(.system(size: 19, weight: .semibold))
            Text("v\(DeskClientInfo.version)\(Self.buildCommit.map { " (\($0))" } ?? "")").font(.caption).foregroundStyle(.secondary)
                .help("构建提交；用于确认正在运行的是哪一次构建")
            Spacer()
            if model.settings != nil {
                if RTCBuild.enabled {
                    Picker("画质", selection: $rtcQuality) {
                        Text("自动").tag(0)
                        Text("720p").tag(1)
                        Text("1080p").tag(2)
                        Text("4K").tag(3)
                    }
                    .fixedSize()
                    .disabled(model.activeLease != nil || model.busy)
                    .help("最高 60 FPS。连接后可在播放窗口切换，自动模式按网络在 720p 和 1080p 间调整。")
                } else {
                    Picker("画质", selection: $quality) {
                        ForEach(StreamQuality.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .fixedSize()
                    .disabled(model.activeLease != nil || model.busy)
                }
                if model.activeLease != nil { Button("断开远控", action: model.disconnect) }
            }
            Button { panel = .support } label: {
                Label("帮助与诊断", systemImage: "questionmark.circle").lineLimit(1)
            }.help("连接诊断、权限、更新、修复和卸载")
            Button { panel = .settings } label: {
                Label(
                    model.accountDisplayName ?? (model.settings == nil ? "登录 / 注册" : "账号设置"),
                    systemImage: model.settings == nil ? "person.crop.circle.badge.plus" : "person.crop.circle.fill"
                ).lineLimit(1).truncationMode(.middle)
            }
            .disabled(model.activeLease != nil || model.busy)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(.background)
    }

    private func updateBanner(_ update: DeskUpdateStatus) -> some View {
        HStack(spacing: 12) {
            Image(systemName: update.forceUpdate ? "exclamationmark.triangle.fill" : "arrow.down.circle.fill")
                .foregroundStyle(update.forceUpdate ? Color.red : Self.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text(update.forceUpdate
                     ? "需要升级客户端：最低兼容版本 \(update.minVersion)，最新版本 \(update.latestVersion)"
                     : "发现新版本 Desk Remote \(update.latestVersion)")
                    .font(.callout.weight(.semibold))
                if let notes = update.notes, !notes.isEmpty {
                    Text(notes).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if let url = model.updateDownloadURL {
                Button(update.forceUpdate ? "立即下载升级" : "下载更新") { openURL(url) }
                    .buttonStyle(DeskPrimaryButton())
            } else if update.forceUpdate {
                Text("请联系管理员获取新版安装包。").font(.callout)
                Button("重新检查") { Task { await model.checkUpdate(serverHint: hostMonitor.hostServer) } }
            }
        }
        .padding(12)
        .background((update.forceUpdate ? Color.red : Self.accent).opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
    }

    private func pendingConsentBanner(_ pending: DeskHostSession) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "bell.badge.fill").foregroundStyle(Self.accent).font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("远程连接请求：\(pending.displayCaller)").font(.callout.weight(.semibold))
                    if pending.external {
                        Text("跨组织协助")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.orange.opacity(0.2), in: Capsule())
                    }
                }
                Text(RTCBuild.enabled ? "允许后对方可观看主屏幕。键鼠控制需要你另行允许。" : "允许后对方才能查看画面并控制这台 Mac，你可以随时断开连接。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("拒绝") {
                Task { await hostMonitor.decide(lease: pending.lease, approve: false) { model.sessionError = $0 } }
            }
            .disabled(hostMonitor.actionBusy)
            Button("允许连接") {
                Task { await hostMonitor.decide(lease: pending.lease, approve: true) { model.sessionError = $0 } }
            }
            .buttonStyle(DeskPrimaryButton())
            .disabled(hostMonitor.actionBusy)
        }
        .padding(12)
        .background(Self.accent.opacity(0.11), in: RoundedRectangle(cornerRadius: 10))
    }

    private func activeHostBanner(_ active: DeskHostSession) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "bolt.horizontal.circle.fill").foregroundStyle(.green).font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                Text(RTCBuild.enabled ? "正在共享屏幕给 \(active.displayCaller)" : "这台 Mac 正在被远程控制：\(active.displayCaller)")
                    .font(.callout.weight(.semibold))
                Text(RTCBuild.enabled ? "点菜单栏共享图标可更换屏幕、共享声音或允许本次控制。" : (active.external ? "跨组织临时协助进行中" : "远程会话进行中"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if !RTCBuild.enabled {
                Button("发送文件给对方…") {
                    let picker = NSOpenPanel()
                    picker.canChooseFiles = true
                    picker.canChooseDirectories = false
                    picker.allowsMultipleSelection = false
                    if picker.runModal() == .OK, let url = picker.url {
                        Task {
                            do {
                                // Bind this request to the selected lease so a subsequent visitor cannot receive it.
                                _ = try await HostAgentClient.hostCommand(["send-file", active.lease, url.path])
                                statusBanner = "已提交发送「\(url.lastPathComponent)」，等待对方直连接收。"
                            } catch { model.sessionError = error.localizedDescription }
                        }
                    }
                }
                .buttonStyle(.bordered)
                .disabled(active.transfer == nil || active.controllerAddress == nil || active.directOnly != true)
            }
            Button("立即断开") {
                Task { await hostMonitor.disconnectHost(lease: active.lease) { model.sessionError = $0 } }
            }
            .buttonStyle(DeskPrimaryButton(destructive: true))
            .disabled(hostMonitor.actionBusy)
        }
        .padding(12)
        .background(Color.green.opacity(0.11), in: RoundedRectangle(cornerRadius: 10))
    }

    private var activeControllerToolbar: some View {
        HStack(spacing: 10) {
            Label("远控工具栏", systemImage: "slider.horizontal.3")
                .font(.callout.weight(.semibold))
            if model.activeDisplays.count > 1 {
                Picker("显示器", selection: $selectedDisplay) {
                    ForEach(model.activeDisplays) { disp in
                        Text(disp.displayName).tag(disp.index)
                    }
                }
                .fixedSize()
                .onAppear { selectedDisplay = model.selectedDisplayIndex }
                .onChange(of: model.selectedDisplayIndex) { _, updated in
                    if selectedDisplay != updated { selectedDisplay = updated }
                }
                .onChange(of: selectedDisplay) { _, chosen in
                    if chosen != model.selectedDisplayIndex {
                        Task { await model.switchRemoteDisplay(chosen) }
                    }
                }
            }
            if RTCBuild.enabled {
                Text(model.videoState == .rendering ? "正在观看 · P2P 直连" : "正在建立视频直连…")
            } else if let profile = model.activeProfile, let path = model.activePath {
                Text("\(model.videoLoss ? "网络丢帧" : model.videoState.label) · 目标 \(profile.height)p\(profile.fps) · \(path.summary)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let transfer = model.transfer {
                ProgressView(value: transfer.fraction) {
                    Text("发送 \(transfer.name)").lineLimit(1)
                } currentValueLabel: {
                    Text("\(Int(transfer.fraction * 100))%")
                }
                .frame(width: 160)
                .font(.caption)
            }
            if let receiving = model.receiving {
                ProgressView(value: receiving.fraction) {
                    Text("接收 \(receiving.name)").lineLimit(1)
                } currentValueLabel: {
                    Text("\(Int(receiving.fraction * 100))%")
                }
                .frame(width: 160)
                .font(.caption)
            }
            Spacer()
            if model.activeCapabilities?.fileTransfer == true {
                Button("发送文件…") {
                    let picker = NSOpenPanel()
                    picker.canChooseFiles = true
                    picker.canChooseDirectories = false
                    picker.allowsMultipleSelection = false
                    if picker.runModal() == .OK, let url = picker.url {
                        Task {
                            do {
                                let sent = try await model.sendFileToRemote(url)
                                statusBanner = "已发送文件「\(sent.name)」（SHA-256 已校验）。"
                            } catch { model.sessionError = error.localizedDescription }
                        }
                    }
                }
            }
        }
        .controlSize(.small)
        .padding(12)
        .background(Self.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }

    private func infoBanner(_ text: String) -> some View {
        HStack(spacing: 10) {
            Label(text, systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
            Spacer()
            Button { statusBanner = nil } label: { Label("关闭", systemImage: "xmark").labelStyle(.iconOnly) }
                .buttonStyle(.borderless)
        }
        .font(.callout)
        .padding(12)
        .background(Color.green.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
    }

    private var devicePanel: some View {
        VStack(spacing: 0) {
            HStack {
                Text("我可控制的设备").font(.title3.weight(.semibold))
                Spacer()
                if model.settings != nil {
                    Button { Task { await model.refresh() } } label: {
                        Label("刷新设备", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                    }
                }
            }
            .padding(16)
            Divider()
            if registering {
                ProgressView("正在登记本机").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.settings == nil {
                VStack(alignment: .leading, spacing: 18) {
                    Image(systemName: "rectangle.connected.to.line.below")
                        .font(.system(size: 36)).foregroundStyle(Self.accent)
                    Text("从这台 Mac 远程工作").font(.title.bold())
                    Text("在两台电脑上打开 Desk Remote。登录同一账号，在另一台电脑上绑定设备，就能从这里直接连接。")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Button("登录或注册") { connectingOnly = true; panel = .settings }
                        .controlSize(.large).buttonStyle(DeskPrimaryButton())
                    Divider()
                    Label("临时协助其他人", systemImage: "person.2")
                        .font(.headline)
                    Text("在右侧输入对方的 9 位设备码。登录后输入对方提供的临时密码，无需绑定这台 Mac。")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(28)
                .frame(maxWidth: 480, maxHeight: .infinity, alignment: .leading)
            } else {
                DeviceList(
                    devices: model.devices, search: $search, history: $history, localCode: hostMonitor.hostServer == model.settings?.server ? hostMonitor.localDevice?.code : nil, monitorUnavailable: model.monitorError != nil,
                    loading: !model.loaded && model.loading, activeDevice: model.activeDevice,
                    busy: model.busy || model.forceUpdateRequired,
                    connect: { device in Task { await model.connect(device, quality: RTCBuild.enabled ? .auto : quality) } },
                    disconnect: model.disconnect
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .deskCard()
    }

    private var localPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("这台 Mac").font(.title3.weight(.semibold))
                Spacer()
                if hostMonitor.hostServer != nil && hostMonitor.identityIssue == nil && hostMonitor.loginIssue == nil {
                    Toggle("允许连接", isOn: Binding(get: { hostMonitor.receiving }, set: { enabled in
                        if !enabled && (hostMonitor.localDevice?.activeSession != nil || hostMonitor.localDevice?.pendingSession != nil) {
                            confirmingPause = true
                        } else { setReceiving(enabled) }
                    }))
                    .toggleStyle(.switch).controlSize(.small)
                    .disabled(registering || hostMonitor.actionBusy || hostMonitor.maintaining ||
                              (!hostMonitor.receiving && !HostCapability.canHost))
                    .alert("关闭接收并断开当前连接？", isPresented: $confirmingPause) {
                        Button("关闭接收", role: .destructive) { setReceiving(false) }
                        Button("取消", role: .cancel) {}
                    } message: { Text("这台 Mac 将拒绝新的连接。重新启动后仍会保持关闭。") }
                }
            }
            if let copied { Text(copied).font(.caption).foregroundStyle(Self.accent) }
            if !HostCapability.canHost {
                Label(HostCapability.unsupportedHostMessage, systemImage: "cpu")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let issue = hostMonitor.monitorIssue {
                Label(issue, systemImage: "wifi.exclamationmark").foregroundStyle(.orange).font(.callout)
                Button("重新检查") { Task { await hostMonitor.reload(recheck: true) } }
            }
            if !hostMonitor.receiving && hostMonitor.hostServer != nil {
                Label("已关闭接收，仍可控制其他设备。", systemImage: "lock.fill")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if let issue = hostMonitor.loginIssue {
                Label(issue, systemImage: "pause.circle").font(.callout).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("打开登录项") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    Button("重新检查") { Task { await hostMonitor.reload(recheck: true) } }
                }
            } else if let localDevice = hostMonitor.localDevice {
                Text("设备码").font(.caption).foregroundStyle(.secondary)
                HStack {
                    Text(localDevice.code).font(.system(size: 25, weight: .semibold, design: .monospaced))
                        .textSelection(.enabled)
                    Spacer()
                    Button {
                        copy(localDevice.code, label: "设备码")
                    } label: {
                        Label("复制设备码", systemImage: "document.on.document").labelStyle(.iconOnly)
                    }
                    .help("复制设备码")
                }
                if RTCBuild.enabled, let origin = hostMonitor.hostServer, origin.hasPrefix("https://") {
                    // Opens the browser viewer with this code filled in. The password is never part of the link.
                    Button("复制网页远控链接") {
                        copy("\(origin)/mobile#code=\(localDevice.code)", label: "网页链接")
                    }
                    .buttonStyle(.link)
                    .help("在手机、平板或其他电脑的浏览器中打开，无需安装软件")
                }

                if hostMonitor.receiving, hostMonitor.monitorIssue == nil {
                    receivingControls(localDevice)
                }
            } else if hostMonitor.identityIssue != nil {
                HostIdentityRecoveryView(monitor: hostMonitor)
            } else if !hostMonitor.checked || hostMonitor.actionBusy {
                ProgressView("正在检查本机…").controlSize(.small)
            } else if hostMonitor.hostServer != nil {
                if hostMonitor.receiving {
                    Text("已登记，正在核对设备码与接收状态。").foregroundStyle(.secondary)
                }
                Button("打开诊断") { panel = .support }
            } else {
                Text(registering ? "正在登记并获取设备码…" : "本机尚未登记为被控设备").foregroundStyle(.secondary)
                if !registering && HostCapability.canHost {
                    if let deploymentProfile, localDeviceID == nil {
                        Button("重新登记") { Task { await registerLocalDevice(deploymentProfile) } }
                            .buttonStyle(DeskPrimaryButton())
                    } else {
                        Text("绑定后即可获得设备码。仅控制其他设备可跳过此步。")
                            .font(.callout).foregroundStyle(.secondary)
                        HStack {
                            Button(model.settings == nil ? "登录并绑定" : "验证账号并绑定") { panel = .settings }
                                .buttonStyle(DeskPrimaryButton())
                                .disabled(model.busy || model.activeLease != nil)
                            Button("企业登记…") { panel = .setup }
                        }
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .deskCard()
    }

    private func setReceiving(_ enabled: Bool) {
        showLocalPassword = false
        Task {
            do { try await hostMonitor.changeReception(enabled) }
            catch { model.sessionError = error.localizedDescription }
            await hostMonitor.reload()
        }
    }

    @ViewBuilder private func receivingControls(_ device: DeskLocalDevice) -> some View {
        if let detail = device.statusDetail {
            Label(detail, systemImage: device.healthReason == nil ? "desktopcomputer" : "exclamationmark.circle")
                .font(.callout).foregroundStyle(device.healthReason == nil ? Color.secondary : .orange)
        }
        // A "ready" host can still fail remote input silently when Sunshine lacks Accessibility.
        if RTCBuild.enabled {
            Button("设置屏幕录制权限") {
                if !CGPreflightScreenCaptureAccess() { _ = CGRequestScreenCaptureAccess() }
                if !CGPreflightScreenCaptureAccess() { HostPermissions.open("Privacy_ScreenCapture") }
            }
            Text("仅被控时需要录屏权限。共享时可从菜单栏开启系统声音和键鼠控制。")
                .font(.caption).foregroundStyle(.secondary)
        } else { HostPermissionChecklist() }
        if let reason = device.healthReason {
            if ["capture-permission", "accessibility-permission", "capture", "stream"].contains(reason) {
                PermissionHelp(reason: reason, model: model, monitor: hostMonitor)
            } else {
                Button("检查连接") { panel = .support }
            }
        }
        Text("连接密码").font(.caption).foregroundStyle(.secondary)
        HStack {
            if let pwd = hostMonitor.localConnectionPassword, !pwd.isEmpty {
                Text(showLocalPassword ? pwd : "••••••••")
                    .font(.system(.title3, design: .monospaced).weight(.semibold))
                    .textSelection(.enabled)
                Spacer()
                Button { showLocalPassword.toggle() } label: {
                    Label(showLocalPassword ? "隐藏密码" : "显示密码 20 秒", systemImage: showLocalPassword ? "eye.slash" : "eye")
                        .labelStyle(.iconOnly)
                }
                Button { copy(pwd, label: "密码", sensitive: true) } label: {
                    Label("复制连接密码", systemImage: "doc.on.doc").labelStyle(.iconOnly)
                }.help("复制密码，60 秒后自动清除")
            } else {
                Text("暂未取得密码").foregroundStyle(.secondary)
                Button("重试") { Task { await hostMonitor.reload(recheck: true) } }
            }
        }
        HStack {
            Button("修改密码…") { panel = .password }
            Button("临时协助…") { panel = .assistance }
        }
    }

    private var selfTarget: Bool {
        hostMonitor.localDevice?.code == directCode && hostMonitor.hostServer == model.settings?.server
    }

    private var directConnect: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("连接其他设备").font(.title3.weight(.semibold))
            TextField("对方的 9 位设备码", text: $directCode)
                .monospacedDigit()
                .onChange(of: directCode) { old, value in
                    let normalized = DeskEntry.formattedInput(value)
                    if normalized != old { directPassword = "" }
                    if normalized != value { directCode = normalized }
                }
            if selfTarget {
                Text("这是本机设备码，请输入另一台设备的号码。").font(.caption).foregroundStyle(.orange)
            } else if !directCode.isEmpty && !DeskEntry.validCode(directCode) {
                Text("请输入完整的 9 位数字。").font(.caption).foregroundStyle(.secondary)
            }
            if model.settings != nil {
                SecureField("连接密码或临时密码", text: $directPassword)
            }
            Button {
                if model.settings == nil {
                    connectingOnly = true
                    panel = .settings
                    return
                }
                let code = directCode
                let password = directPassword.trimmingCharacters(in: .whitespacesAndNewlines)
                directPassword = ""
                Task { await model.connect(code: code, password: password, quality: RTCBuild.enabled ? .auto : quality) }
            } label: {
                Label(model.settings == nil ? "登录后连接" : "连接", systemImage: "arrow.right")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(DeskPrimaryButton())
            .keyboardShortcut(.defaultAction)
            .disabled(!DeskEntry.validCode(directCode) || selfTarget ||
                (model.settings != nil && directPassword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
        }
        .textFieldStyle(.roundedBorder)
        .controlSize(.large)
        .padding(16)
        .deskCard()
        .disabled(model.busy || model.activeLease != nil || model.monitorError != nil || model.forceUpdateRequired)
    }

    private func feedback(_ text: String, symbol: String, dismiss: (() -> Void)? = nil) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Label(text, systemImage: symbol)
            Spacer(minLength: 8)
            if let dismiss {
                Button(action: dismiss) { Label("关闭", systemImage: "xmark").labelStyle(.iconOnly) }
                    .buttonStyle(.borderless)
            }
        }
        .font(.callout)
        .foregroundStyle(.orange)
        .padding(12)
        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .contain)
    }

    private var passwordSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("设置本机连接密码").font(.title2.bold())
            Text("连接密码由你在此 Mac 本地自定义或随机生成，服务端仅存储不可逆哈希，后台无法查看或生成。修改密码会立即断开旧密码发起的连接。")
                .font(.callout)
                .foregroundStyle(.secondary)

            if let copied { Text(copied).foregroundStyle(Self.accent).font(.caption) }
            if let current = generatedPassword ?? hostMonitor.localConnectionPassword, !current.isEmpty {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("当前本机连接密码").font(.caption).foregroundStyle(.secondary)
                        Text(showLocalPassword ? current : "••••••••").font(.title3.monospaced().bold()).textSelection(.enabled)
                        Button(showLocalPassword ? "隐藏" : "显示 20 秒") { showLocalPassword.toggle() }.buttonStyle(.link)
                    }
                    Spacer()
                    Button("复制密码") {
                        copy(current, label: "密码", sensitive: true)
                    }
                    Button("随机更换") {
                        Task {
                            generating = true
                            passwordError = nil
                            defer { generating = false }
                            do {
                                let fresh = try await HostAgentClient.localValue("connection-password")
                                generatedPassword = fresh
                                showLocalPassword = true
                                hostMonitor.localConnectionPassword = fresh
                            } catch {
                                passwordError = error.localizedDescription
                            }
                        }
                    }
                    .disabled(generating)
                }
                .padding(10)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("自定义专属连接密码（6～64 位）").font(.subheadline.weight(.medium))
                HStack {
                    SecureField("输入你自己的连接密码", text: $customPasswordInput)
                        .textFieldStyle(.roundedBorder)
                    Button("保存自定义密码") {
                        let candidate = customPasswordInput.trimmingCharacters(in: .whitespacesAndNewlines)
                        Task {
                            generating = true
                            passwordError = nil
                            defer { generating = false }
                            do {
                                let saved = try await HostAgentClient.setLocalConnectionPassword(candidate)
                                generatedPassword = saved
                                statusBanner = "已保存新的连接密码。"
                                panel = nil
                                hostMonitor.localConnectionPassword = saved
                                customPasswordInput = ""
                            } catch {
                                passwordError = error.localizedDescription
                            }
                        }
                    }
                    .buttonStyle(DeskPrimaryButton())
                    .disabled(generating || !(6...64).contains(customPasswordInput.trimmingCharacters(in: .whitespacesAndNewlines).count))
                }
            }

            if let passwordError { Text(passwordError).foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button("完成") { panel = nil }.disabled(generating)
            }
        }
        .padding(24)
        .frame(width: 440)
        .interactiveDismissDisabled(generating)
    }

    private var assistanceSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("临时协助").font(.title2.bold())
            Text("临时密码 10 分钟内只能用于建立一次连接。若协助方来自外部组织，连接时还需你在本机点击允许。").foregroundStyle(.secondary)
            if let assistance {
                let expires = Date(timeIntervalSince1970: assistance.expires / 1000)
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let seconds = Int(ceil(expires.timeIntervalSince(context.date)))
                    if seconds > 0 {
                        Text("设备码  \(assistance.code)").monospacedDigit()
                        Text(assistance.password).font(.title2.monospaced().bold()).textSelection(.enabled)
                        Text(String(format: "剩余 %d 分 %02d 秒，使用后失效", seconds / 60, seconds % 60))
                            .font(.callout).monospacedDigit().foregroundStyle(.secondary)
                        Button("复制设备码和临时密码") {
                            guard Date() < expires else { return }
                            let time = expires.formatted(date: .omitted, time: .shortened)
                            copy("Desk Remote\n设备码 \(assistance.code)\n临时密码 \(assistance.password)\n有效至 \(time)",
                                 label: "协助信息", sensitive: true)
                        }
                    } else {
                        Text("临时密码已过期，请重新生成。").foregroundStyle(.secondary)
                    }
                }
                if let copied { Text(copied).foregroundStyle(Self.accent).font(.caption) }
            }
            if let passwordError { Text(passwordError).foregroundStyle(.orange) }
            HStack {
                Button("关闭") { panel = nil }.disabled(generating)
                Spacer()
                Button(assistance == nil ? "生成临时密码" : "重新生成") {
                    Task {
                        generating = true
                        passwordError = nil
                        defer { generating = false }
                        do {
                            let value = try await HostAgentClient.localValue("assistance-password")
                            assistance = try JSONDecoder().decode(DeskAssistance.self, from: Data(value.utf8))
                        } catch { passwordError = error.localizedDescription }
                    }
                }.disabled(generating)
            }
        }
        .padding(24)
        .frame(width: 410)
        .interactiveDismissDisabled(generating)
    }
}

private extension View {
    func deskCard() -> some View {
        background(.background, in: RoundedRectangle(cornerRadius: 14))
            .overlay {
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(Color(nsColor: .separatorColor).opacity(0.55))
                    .allowsHitTesting(false)
            }
    }
}

private struct DeviceList: View {
    let devices: [DeskDevice]
    @Binding var search: String
    @Binding var history: DeskDeviceHistory
    let localCode: String?
    @State private var filter: DeskDeviceHistory.Filter = .all
    let monitorUnavailable: Bool
    let loading: Bool
    let activeDevice: String?
    let busy: Bool
    let connect: (DeskDevice) -> Void
    let disconnect: () -> Void

    var filtered: [DeskDevice] {
        history.devices(devices, filter: filter, query: search)
    }

    private func canConnect(_ device: DeskDevice) -> Bool {
        !busy && !monitorUnavailable && activeDevice == nil && !device.occupied &&
        device.status == .ready && (localCode == nil || device.code != localCode)
    }

    var body: some View {
        VStack(spacing: 0) {
            if !devices.isEmpty {
                HStack {
                    Picker("筛选设备", selection: $filter) {
                        ForEach(DeskDeviceHistory.Filter.allCases) { Text($0.rawValue).tag($0) }
                    }.pickerStyle(.segmented).labelsHidden()
                    if filter == .recent && !history.recent.isEmpty {
                        Button("清空") { history.clearRecent() }.help("仅清空此账号在本机的最近连接记录")
                    }
                }.padding(.horizontal, 20).padding(.top, 12)
                TextField("按名称或设备码搜索", text: $search)
                    .textFieldStyle(.roundedBorder)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
            }
            if filtered.isEmpty {
                if loading && devices.isEmpty {
                    ProgressView("正在获取设备").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView(
                        monitorUnavailable ? "无法获取设备" : (search.isEmpty && filter == .all ? "暂无设备" : "没有匹配的设备"),
                        systemImage: "macmini",
                        description: Text(devices.isEmpty && !monitorUnavailable ? "在其他电脑登录同一账号并勾选绑定本机后，设备会自动出现在这里。" : "")
                    )
                }
            } else {
                List(filtered) { device in
                    HStack(spacing: 12) {
                        let favorite = history.favorites.contains(device.id)
                        Button { history.toggle(device.id) } label: {
                            Label(favorite ? "取消收藏" : "收藏", systemImage: favorite ? "star.fill" : "star")
                                .labelStyle(.iconOnly).foregroundStyle(favorite ? Color.orange : .secondary)
                        }.buttonStyle(.borderless).help(favorite ? "取消收藏" : "收藏")

                        VStack(alignment: .leading, spacing: 4) {
                            Text(device.name).font(.headline).lineLimit(1)
                            if let code = device.code { Text(code).monospacedDigit().font(.callout) }
                            HStack(spacing: 8) {
                                Text(status(for: device))
                                    .foregroundStyle(device.status == .ready && !monitorUnavailable ? Color.green : .secondary)
                                if let seen = device.lastSeen {
                                    Text(Date(timeIntervalSince1970: seen / 1000), style: .relative)
                                        .monospacedDigit()
                                }
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) { if canConnect(device) { connect(device) } }
                        Spacer()
                        if device.id == activeDevice {
                            Button("断开", action: disconnect).buttonStyle(.bordered)
                        } else {
                            Button("连接") { connect(device) }
                                .buttonStyle(DeskPrimaryButton())
                                .disabled(!canConnect(device))
                        }
                    }
                    .padding(.vertical, 6)
                    .listRowSeparator(.visible)
                    .listRowBackground(Color.clear)
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
        }
    }

    private func status(for device: DeskDevice) -> String {
        if let localCode, device.code == localCode { return "这台 Mac" }
        if monitorUnavailable { return "状态未知" }
        if device.id == activeDevice { return "已启动远控" }
        switch device.status {
        case .ready: return device.occupied ? "正在使用" : "可接收连接"
        case .unavailable:
            return device.statusDetail ?? (device.networkReady == false ? "在线 · 等待组网" : "在线 · 串流服务不可用")
        case .offline: return "失联"
        }
    }
}
