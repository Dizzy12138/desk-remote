import AppKit
import DeskCore
import SwiftUI

@MainActor
@Observable
final class HostSessionMonitor {
    var localDevice: DeskLocalDevice?
    var hostServer: String?
    var localConnectionPassword: String?
    var actionBusy = false
    private var lastAlertedLease: String?
    @ObservationIgnored private var embeddedAgent: Process?
    @ObservationIgnored private var lastAgentEnsure = Date.distantPast

    func reload() async {
        if hostServer == nil {
            hostServer = try? await HostSetupView.existingServer()
        }
        if hostServer != nil {
            ensureAgentRunning(forceImmediateHeartbeat: localDevice?.statusDetail == "设备离线")
            if localConnectionPassword == nil,
               let pwd = try? await HostSetupView.localValue("get-connection-password"),
               !pwd.isEmpty {
                localConnectionPassword = pwd
            }
        }
        guard let value = try? await HostSetupView.localValue("device-health"),
              let device = try? JSONDecoder().decode(DeskLocalDevice.self, from: Data(value.utf8)) else {
            return
        }
        if device.statusDetail == "设备离线" {
            _ = try? await HostSetupView.localValue("once")
            if let refreshed = try? await HostSetupView.localValue("device-health"),
               let updated = try? JSONDecoder().decode(DeskLocalDevice.self, from: Data(refreshed.utf8)) {
                localDevice = updated
            } else {
                localDevice = device
            }
        } else {
            localDevice = device
        }
        if let pending = localDevice?.pendingSession, pending.lease != lastAlertedLease {
            lastAlertedLease = pending.lease
            NSApplication.shared.activate(ignoringOtherApps: true)
        } else if localDevice?.pendingSession == nil {
            lastAlertedLease = nil
        }
    }

    private func ensureAgentRunning(forceImmediateHeartbeat: Bool) {
        if let embeddedAgent, embeddedAgent.isRunning { return }
        guard forceImmediateHeartbeat || Date().timeIntervalSince(lastAgentEnsure) > 15 else { return }
        lastAgentEnsure = Date()
        embeddedAgent = HostSetupView.spawnBackgroundAgent()
    }

    func stopEmbeddedAgent() {
        if let embeddedAgent, embeddedAgent.isRunning {
            embeddedAgent.terminate()
        }
        embeddedAgent = nil
    }

    func decide(lease: String, approve: Bool, onError: (String) -> Void) async {
        guard !actionBusy else { return }
        actionBusy = true
        defer { actionBusy = false }
        do {
            _ = try await HostSetupView.hostCommand([approve ? "approve-session" : "reject-session", lease])
            await reload()
        } catch {
            onError(error.localizedDescription)
        }
    }

    func disconnectHost(lease: String, onError: (String) -> Void) async {
        guard !actionBusy else { return }
        actionBusy = true
        defer { actionBusy = false }
        do {
            _ = try await HostSetupView.hostCommand(["disconnect-session", lease])
            await reload()
        } catch {
            onError(error.localizedDescription)
        }
    }
}

@main
struct DeskControllerApp: App {
    @State private var model = ControllerModel()
    @State private var hostMonitor = HostSessionMonitor()

    private var menuBarIcon: String {
        if hostMonitor.localDevice?.activeSession != nil { return "bolt.horizontal.circle.fill" }
        if hostMonitor.localDevice?.pendingSession != nil { return "bell.badge.fill" }
        return "rectangle.on.rectangle"
    }

    var body: some Scene {
        WindowGroup("Desk Remote") {
            ControllerView(model: model, hostMonitor: hostMonitor)
                .frame(minWidth: 760, minHeight: 545)
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    model.disconnect()
                    hostMonitor.stopEmbeddedAgent()
                }
        }
        .defaultSize(width: 960, height: 650)
        .handlesExternalEvents(matching: ["*"])

        MenuBarExtra("Desk Remote", systemImage: menuBarIcon) {
            HostMenuBarView(model: model, hostMonitor: hostMonitor)
        }
    }
}

private struct HostMenuBarView: View {
    let model: ControllerModel
    let hostMonitor: HostSessionMonitor

    var body: some View {
        if let pending = hostMonitor.localDevice?.pendingSession {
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
            Text("正在被远控：\(active.displayCaller)")
            Button("立即断开被控连接") {
                Task { await hostMonitor.disconnectHost(lease: active.lease) { model.sessionError = $0 } }
            }
            Divider()
        }
        if let code = hostMonitor.localDevice?.code {
            Text("本机设备码：\(code)")
            Button("复制设备码") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(code, forType: .string)
            }
            Divider()
        } else {
            Text("本机尚未登记")
            Divider()
        }
        if model.activeDevice != nil {
            Button("断开我发起的远控") { model.disconnect() }
            Divider()
        }
        Button("打开主窗口") {
            NSApplication.shared.activate(ignoringOtherApps: true)
            for window in NSApplication.shared.windows {
                window.makeKeyAndOrderFront(nil)
            }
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
        case settings, setup, password, assistance
        var id: Self { self }
    }

    let model: ControllerModel
    let hostMonitor: HostSessionMonitor
    @Environment(\.openURL) private var openURL
    @State private var panel: Panel?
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
            let identity = try await HostSetupView.loadLocalIdentity(profile)
            hostMonitor.hostServer = identity.server
            if let key = identity.key, !key.isEmpty {
                let settings = ControllerSettings(server: identity.server, key: key)
                try await model.activateLocalIdentity(settings)
            }
            localDeviceID = identity.id
            await hostMonitor.reload()
            await model.checkUpdate(serverHint: identity.server)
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
            existing = try? await HostSetupView.existingServer()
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
            let message = try await HostSetupView.enrollWithURL(link.url.absoluteString)
            hostMonitor.hostServer = link.server
            await hostMonitor.reload()
            await model.checkUpdate(serverHint: link.server)
            statusBanner = message
        } catch {
            model.sessionError = error.localizedDescription
        }
    }

    @AppStorage("streamQuality") private var quality = StreamQuality.auto

    private static let accent = Color(red: 35 / 255, green: 87 / 255, blue: 222 / 255)
    /// Short git commit stamped into Info.plist by scripts/build-mac.sh (absent in `swift run` builds).
    private static let buildCommit = Bundle.main.object(forInfoDictionaryKey: "DeskBuildCommit") as? String

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            VStack(spacing: 12) {
                if let update = model.updateStatus, (update.updateAvailable || update.forceUpdate) {
                    updateBanner(update)
                }
                if let pending = hostMonitor.localDevice?.pendingSession {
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
                if let error = model.monitorError {
                    feedback("监控不可用 · \(error)", symbol: "wifi.exclamationmark")
                }
                if let error = model.sessionError {
                    feedback(error, symbol: "exclamationmark.circle", dismiss: { model.sessionError = nil })
                }
                if let stage = model.connectionStage {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text(stage).font(.callout.weight(.medium))
                        Spacer()
                        if model.waitingConsentLease != nil {
                            Button("取消请求") { model.disconnect() }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                        }
                    }
                    .padding(12)
                    .background(Self.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                    .accessibilityElement(children: .combine)
                }
                HStack(alignment: .top, spacing: 16) {
                    devicePanel
                    ScrollView {
                        VStack(spacing: 14) {
                            if model.settings != nil && !registering { directConnect }
                            localPanel
                        }
                        .padding(1)
                    }
                    .frame(width: 326)
                }
            }
            .padding(18)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .tint(Self.accent)
        .overlay {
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
        .dropDestination(for: URL.self) { urls, _ in
            guard model.activeLease != nil, model.activeCapabilities?.fileTransfer != false, !urls.isEmpty else {
                if model.activeLease == nil { model.sessionError = "请先连接远端设备，再拖入文件发送。" }
                return false
            }
            Task {
                let sent = await model.sendFilesToRemote(urls)
                if !sent.isEmpty { statusBanner = "已发送：\(sent.joined(separator: "、"))（SHA-256 已校验）。" }
            }
            return true
        } isTargeted: { targeted in
            dropTargeted = targeted
        }
        .onOpenURL { url in
            Task { await handleIncomingURL(url) }
        }
        .onChange(of: model.sessionNotice) { _, notice in
            // Files received from the host (direct or relayed) are announced once, here.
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
        .sheet(item: $panel, onDismiss: {
            generatedPassword = nil
            assistance = nil
            passwordError = nil
            Task { await hostMonitor.reload() }
        }) { panel in
            switch panel {
            case .settings:
                SettingsView(model: model, suggestedServer: hostMonitor.hostServer) { srv in
                    hostMonitor.hostServer = srv
                    Task {
                        await hostMonitor.reload()
                        await model.refresh()
                    }
                }
            case .setup:
                HostSetupView(suggestedServer: model.settings?.server ?? hostMonitor.hostServer) { srv in
                    hostMonitor.hostServer = srv
                    Task {
                        await hostMonitor.reload()
                        await model.checkUpdate(serverHint: srv)
                    }
                }
            case .password: passwordSheet
            case .assistance: assistanceSheet
            }
        }
        .task {
            guard !checkedAutomaticRegistration else { return }
            checkedAutomaticRegistration = true
            if let deploymentProfile {
                await registerLocalDevice(deploymentProfile)
                return
            }
            await hostMonitor.reload()
            if hostMonitor.localDevice == nil,
               let managedLink = DeskManagedPolicy.current().enrollmentLink,
               managedLink.mode != .controller {
                registering = true
                if let _ = try? await HostSetupView.enrollManaged() {
                    hostMonitor.hostServer = managedLink.server
                    await hostMonitor.reload()
                }
                registering = false
            }
            await model.checkUpdate(serverHint: hostMonitor.hostServer)
            if let profile = Bundle.main.url(forResource: "controller-enrollment", withExtension: "json") {
                await model.installControllerProfile(profile)
                return
            }
            if HostDeployment.presetServer != nil, HostDeployment.enrollOnLaunch,
               hostMonitor.localDevice == nil,
               UserDefaults.standard.string(forKey: HostDeployment.completedServerKey) != HostDeployment.initialServer(suggested: model.settings?.server),
               panel == nil {
                panel = .setup
            }
        }
        .task(id: model.settings?.server) {
            guard model.settings != nil else { return }
            while !Task.isCancelled {
                await model.refresh()
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            }
        }
        .task {
            while !Task.isCancelled {
                await hostMonitor.reload()
                let interval = hostMonitor.localDevice != nil ? 2 : 10
                do { try await Task.sleep(for: .seconds(interval)) } catch { return }
            }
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
                Picker("画质", selection: $quality) {
                    ForEach(StreamQuality.allCases) { Text($0.rawValue).tag($0) }
                }
                .fixedSize()
                .disabled(model.activeDevice != nil || model.busy)
                if model.activeDevice != nil { Button("断开远控", action: model.disconnect) }
            }
            Button { panel = .settings } label: {
                Label(
                    model.accountDisplayName ?? (model.settings == nil ? "登录 / 注册" : "账号设置"),
                    systemImage: model.settings == nil ? "person.crop.circle.badge.plus" : "person.crop.circle.fill"
                )
            }
            .disabled(model.activeDevice != nil || (model.busy && model.waitingConsentLease == nil))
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
                    .buttonStyle(.borderedProminent)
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
                Text("允许后对方才能查看画面并控制这台 Mac，你可以随时断开连接。")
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
            .buttonStyle(.borderedProminent)
            .disabled(hostMonitor.actionBusy)
        }
        .padding(12)
        .background(Self.accent.opacity(0.11), in: RoundedRectangle(cornerRadius: 10))
    }

    private func activeHostBanner(_ active: DeskHostSession) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "bolt.horizontal.circle.fill").foregroundStyle(.green).font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                Text("这台 Mac 正在被远程控制：\(active.displayCaller)")
                    .font(.callout.weight(.semibold))
                Text(active.external ? "跨组织临时协助进行中" : "远程会话进行中")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("发送文件给对方…") {
                let picker = NSOpenPanel()
                picker.canChooseFiles = true
                picker.canChooseDirectories = false
                picker.allowsMultipleSelection = false
                if picker.runModal() == .OK, let url = picker.url {
                    Task {
                        do {
                            // The running agent offers it for direct download over the mesh, or relays it.
                            _ = try await HostSetupView.hostCommand(["send-file", url.path])
                            statusBanner = "已提交发送「\(url.lastPathComponent)」，控制端会自动接收。"
                        } catch { model.sessionError = error.localizedDescription }
                    }
                }
            }
            .buttonStyle(.bordered)
            Button("立即断开") {
                Task { await hostMonitor.disconnectHost(lease: active.lease) { model.sessionError = $0 } }
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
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
            if let profile = model.activeProfile, let path = model.activePath {
                // Actual output and path, so people can see whether they are on a direct or relayed connection.
                Text("\(profile.height)p\(profile.fps) · \(profile.codec.uppercased()) · \(path.summary)")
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
            sessionControlsMenu
            if model.activeCapabilities?.clipboard != false {
                Button("发送剪贴板") {
                    guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else {
                        model.sessionError = "本机剪贴板暂无可同步的文本。"
                        return
                    }
                    Task {
                        do {
                            try await model.pushLocalClipboard(text: text)
                            statusBanner = "已同步本机剪贴板到远端。"
                        } catch { model.sessionError = error.localizedDescription }
                    }
                }
                Button("拉取剪贴板") {
                    Task {
                        do {
                            if let remoteText = try await model.pullRemoteClipboard(), !remoteText.isEmpty {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(remoteText, forType: .string)
                                statusBanner = "已将远端剪贴板复制到本机。"
                            } else {
                                statusBanner = "远端剪贴板暂无新内容。"
                            }
                        } catch { model.sessionError = error.localizedDescription }
                    }
                }
            }
            if model.activeCapabilities?.fileTransfer != false {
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
                Button("接收远端文件") {
                    Task {
                        do {
                            let downloads = URL.homeDirectory.appending(path: "Downloads/DeskRemote")
                            if let saved = try await model.downloadLatestRemoteFile(into: downloads) {
                                statusBanner = "已保存远端文件至 \(saved.path)。"
                            } else {
                                statusBanner = "当前会话暂无可接收的远端文件。"
                            }
                        } catch { model.sessionError = error.localizedDescription }
                    }
                }
            }
        }
        .controlSize(.small)
        .padding(12)
        .background(Self.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }

    /// 隐私屏 / 屏蔽对方键鼠 / 断开后锁屏 / 立即锁屏, shown only when the organization allows them.
    @ViewBuilder
    private var sessionControlsMenu: some View {
        let capabilities = model.activeCapabilities
        if capabilities?.privacyScreen == true || capabilities?.remoteLock == true {
            Menu {
                if capabilities?.privacyScreen == true {
                    Toggle("隐私屏（对方显示器黑屏）", isOn: Binding(
                        get: { model.activeControls.privacyScreen },
                        set: { value in Task { await model.updateControls(privacyScreen: value) } }
                    ))
                    Toggle("屏蔽对方键鼠", isOn: Binding(
                        get: { model.activeControls.blockInput },
                        set: { value in Task { await model.updateControls(blockInput: value) } }
                    ))
                }
                if capabilities?.remoteLock == true {
                    Toggle("断开后锁屏", isOn: Binding(
                        get: { model.activeControls.lockOnEnd },
                        set: { value in Task { await model.updateControls(lockOnEnd: value) } }
                    ))
                    Divider()
                    Button("立即锁屏") {
                        Task {
                            await model.lockRemoteNow()
                            if model.sessionError == nil { statusBanner = "已请求对方电脑立即锁屏。" }
                        }
                    }
                }
            } label: {
                Label("会话控制", systemImage: model.activeControls.privacyScreen || model.activeControls.blockInput
                      ? "eye.slash.fill" : "lock.shield")
            }
            .fixedSize()
            .disabled(model.controlsBusy)
        }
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
                ContentUnavailableView {
                    Label("登录账号以开始远程控制", systemImage: "person.badge.key")
                } description: {
                    Text("支持使用手机号或邮箱直接注册登录，无需手动配置服务器；勾选绑定本机即可跨设备一键远控。")
                } actions: {
                    Button("手机号 / 邮箱登录") { panel = .settings }
                        .buttonStyle(.borderedProminent)
                }
            } else {
                DeviceList(
                    devices: model.devices, search: $search, monitorUnavailable: model.monitorError != nil,
                    loading: !model.loaded && model.loading, activeDevice: model.activeDevice,
                    busy: model.busy || model.forceUpdateRequired,
                    connect: { device in Task { await model.connect(device, quality: quality) } },
                    disconnect: model.disconnect
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .deskCard()
    }

    private var localPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("本机被控").font(.title3.weight(.semibold))
            if let localDevice = hostMonitor.localDevice {
                Text("设备码").font(.caption).foregroundStyle(.secondary)
                HStack {
                    Text(localDevice.code).font(.system(size: 25, weight: .semibold, design: .monospaced))
                        .textSelection(.enabled)
                    Spacer()
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(localDevice.code, forType: .string)
                    } label: {
                        Label("复制设备码", systemImage: "document.on.document").labelStyle(.iconOnly)
                    }
                    .help("复制设备码")
                }

                Text("本机连接密码").font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Text(showLocalPassword ? (hostMonitor.localConnectionPassword ?? "正在生成…") : "••••••••")
                        .font(.system(.title3, design: .monospaced).weight(.semibold))
                        .textSelection(.enabled)
                    Spacer()
                    Button {
                        showLocalPassword.toggle()
                    } label: {
                        Label(showLocalPassword ? "隐藏密码" : "显示密码", systemImage: showLocalPassword ? "eye.slash" : "eye")
                            .labelStyle(.iconOnly)
                    }
                    .help(showLocalPassword ? "隐藏连接密码" : "显示连接密码")
                    if let pwd = hostMonitor.localConnectionPassword, !pwd.isEmpty {
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(pwd, forType: .string)
                        } label: {
                            Label("复制连接密码", systemImage: "document.on.document").labelStyle(.iconOnly)
                        }
                        .help("复制本机连接密码")
                    }
                }

                if let detail = localDevice.statusDetail {
                    Label(detail, systemImage: localDevice.healthReason == nil && detail != "设备离线" ? "desktopcomputer" : "exclamationmark.circle")
                        .font(.callout)
                        .foregroundStyle(localDevice.healthReason == nil && detail != "设备离线" ? Color.secondary : .orange)
                }
                HStack {
                    Button("自定义密码") {
                        customPasswordInput = ""
                        generatedPassword = hostMonitor.localConnectionPassword
                        panel = .password
                    }
                    Button("临时协助") { panel = .assistance }
                }
                if let reason = localDevice.healthReason,
                   ["capture-permission", "accessibility-permission", "capture", "stream"].contains(reason) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            if reason == "capture-permission",
                               let settings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                                Button("打开录屏设置") { NSWorkspace.shared.open(settings) }
                            }
                            if reason == "accessibility-permission",
                               let settings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                                Button("打开辅助功能设置") { NSWorkspace.shared.open(settings) }
                            }
                            Button("重试检测") {
                                Task {
                                    do {
                                        _ = try await HostSetupView.localValue("retry-capture")
                                        await hostMonitor.reload()
                                    } catch { model.sessionError = error.localizedDescription }
                                }
                            }
                        }
                    }
                }
            } else {
                Text(registering ? "正在登记并获取设备码…" : "本机尚未登记为被控设备").foregroundStyle(.secondary)
                if !registering {
                    if let deploymentProfile, localDeviceID == nil {
                        Button("重新登记") { Task { await registerLocalDevice(deploymentProfile) } }
                            .buttonStyle(.borderedProminent)
                    } else {
                        Button("登记这台 Mac") { panel = .setup }
                            .buttonStyle(.borderedProminent)
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .deskCard()
    }

    private var directConnect: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("按设备码连接").font(.title3.weight(.semibold))
            TextField("9 位设备码", text: $directCode)
                .monospacedDigit()
                .onChange(of: directCode) { _, value in
                    directCode = String(value.filter { "0123456789".contains($0) }.prefix(9))
                }
            SecureField("连接密码 / 临时协助密码", text: $directPassword)
            Button {
                let code = directCode
                let password = directPassword.trimmingCharacters(in: .whitespacesAndNewlines)
                directPassword = ""
                Task { await model.connect(code: code, password: password, quality: quality) }
            } label: {
                Label("连接", systemImage: "arrow.right").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(directCode.count != 9 || directPassword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .textFieldStyle(.roundedBorder)
        .controlSize(.large)
        .padding(16)
        .deskCard()
        .disabled(model.busy || model.activeDevice != nil || model.monitorError != nil || model.forceUpdateRequired)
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
        .accessibilityElement(children: .combine)
    }

    private var passwordSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("设置本机连接密码").font(.title2.bold())
            Text("连接密码由你在此 Mac 本地自定义或随机生成，服务端仅存储不可逆哈希，后台无法查看或生成。修改密码会立即断开旧密码发起的连接。")
                .font(.callout)
                .foregroundStyle(.secondary)

            if let current = generatedPassword ?? hostMonitor.localConnectionPassword, !current.isEmpty {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("当前本机连接密码").font(.caption).foregroundStyle(.secondary)
                        Text(current).font(.title3.monospaced().bold()).textSelection(.enabled)
                    }
                    Spacer()
                    Button("复制密码") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(current, forType: .string)
                    }
                    Button("本机随机刷新") {
                        Task {
                            generating = true
                            passwordError = nil
                            defer { generating = false }
                            do {
                                let fresh = try await HostSetupView.localValue("connection-password")
                                generatedPassword = fresh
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
                Text("自定义专属连接密码（6～32 位）").font(.subheadline.weight(.medium))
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
                                let saved = try await HostSetupView.setLocalConnectionPassword(candidate)
                                generatedPassword = saved
                                hostMonitor.localConnectionPassword = saved
                                customPasswordInput = ""
                            } catch {
                                passwordError = error.localizedDescription
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(generating || customPasswordInput.trimmingCharacters(in: .whitespacesAndNewlines).count < 6)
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
                Text(assistance.password).monospaced().textSelection(.enabled)
                Button("复制设备码和临时密码") {
                    let time = expires.formatted(date: .omitted, time: .shortened)
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString("Desk Remote\n设备码 \(assistance.code)\n临时密码 \(assistance.password)\n有效至 \(time)", forType: .string)
                }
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
                            let value = try await HostSetupView.localValue("assistance-password")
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
    let monitorUnavailable: Bool
    let loading: Bool
    let activeDevice: String?
    let busy: Bool
    let connect: (DeskDevice) -> Void
    let disconnect: () -> Void

    var filtered: [DeskDevice] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let codeQuery = query.filter { !$0.isWhitespace }
        return devices.filter {
            query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) ||
                ($0.code?.contains(codeQuery) == true)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if !devices.isEmpty {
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
                        monitorUnavailable ? "无法获取设备" : (search.isEmpty ? "暂无设备" : "没有匹配的设备"),
                        systemImage: "macmini",
                        description: Text(search.isEmpty && !monitorUnavailable ? "在其他电脑登录同一账号并勾选绑定本机后，设备会自动出现在这里。" : "")
                    )
                }
            } else {
                List(filtered) { device in
                    HStack(spacing: 12) {
                        Image(systemName: "desktopcomputer").foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(device.name).font(.headline)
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
                        Spacer()
                        if device.id == activeDevice {
                            Button("断开", action: disconnect).buttonStyle(.bordered)
                        } else {
                            Button("连接") { connect(device) }
                                .buttonStyle(.borderedProminent)
                                .disabled(busy || monitorUnavailable || activeDevice != nil ||
                                          device.occupied || device.status != .ready)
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
