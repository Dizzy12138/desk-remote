import DeskCore
import SwiftUI

@main
struct DeskControllerApp: App {
    @State private var model = ControllerModel()

    var body: some Scene {
        WindowGroup("Desk Remote") {
            ControllerView(model: model)
                .frame(minWidth: 760, minHeight: 535)
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    model.disconnect()
                }
        }
        .defaultSize(width: 940, height: 630)
    }
}

private struct ControllerView: View {
    private enum Panel: String, Identifiable {
        case settings, setup, password, assistance
        var id: Self { self }
    }

    let model: ControllerModel
    @State private var panel: Panel?
    @State private var checkedAutomaticRegistration = false
    @State private var search = ""
    @State private var localDeviceID: String?
    @State private var registering = false
    @State private var localDevice: DeskLocalDevice?
    @State private var directCode = ""
    @State private var directPassword = ""
    @State private var generatedPassword: String?
    @State private var assistance: DeskAssistance?
    @State private var generating = false
    @State private var passwordError: String?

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
            let settings = ControllerSettings(server: identity.server, key: identity.key)
            try await model.activateLocalIdentity(settings)
            localDeviceID = identity.id
            await loadLocalDevice()
        } catch {
            if !Task.isCancelled { model.sessionError = error.localizedDescription }
        }
    }
    private func loadLocalDevice() async {
        guard let value = try? await HostSetupView.localValue("device-health"),
              let device = try? JSONDecoder().decode(DeskLocalDevice.self, from: Data(value.utf8)) else { return }
        localDevice = device
    }

    @AppStorage("streamQuality") private var quality = StreamQuality.ultra

    private static let accent = Color(red: 35 / 255, green: 87 / 255, blue: 222 / 255)

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            VStack(spacing: 14) {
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
                    .frame(width: 322)
                }
            }
            .padding(18)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .tint(Self.accent)
        .sheet(item: $panel, onDismiss: {
            generatedPassword = nil
            assistance = nil
            passwordError = nil
        }) { panel in
            switch panel {
            case .settings: SettingsView(model: model)
            case .setup: HostSetupView(suggestedServer: model.settings?.server)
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
            await loadLocalDevice()
            if let profile = Bundle.main.url(forResource: "controller-enrollment", withExtension: "json") {
                await model.installControllerProfile(profile)
                return
            }
            if HostDeployment.presetServer != nil, HostDeployment.enrollOnLaunch,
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
        .task(id: model.settings?.server) {
            guard model.settings != nil else { return }
            while !Task.isCancelled {
                await loadLocalDevice()
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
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
                Label("连接设置", systemImage: "gearshape").labelStyle(.iconOnly)
            }
            .disabled(model.activeDevice != nil || model.busy)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(.background)
    }

    private var devicePanel: some View {
        VStack(spacing: 0) {
            HStack {
                Text("我的设备").font(.title3.weight(.semibold))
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
            } else if let deploymentProfile, localDeviceID == nil {
                ContentUnavailableView {
                    Label("本机尚未登记", systemImage: "macwindow")
                } actions: {
                    Button("重新登记") { Task { await registerLocalDevice(deploymentProfile) } }
                        .buttonStyle(.borderedProminent)
                }
            } else if model.settings == nil {
                ContentUnavailableView {
                    Label("连接管理服务", systemImage: "macwindow")
                } actions: {
                    Button("设置管理地址") { panel = .settings }
                        .buttonStyle(.borderedProminent)
                }
            } else {
                DeviceList(
                    devices: model.devices, search: $search, monitorUnavailable: model.monitorError != nil,
                    loading: !model.loaded && model.loading, activeDevice: model.activeDevice, busy: model.busy,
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
            Text("本机").font(.title3.weight(.semibold))
            if let localDevice {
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
                if let detail = localDevice.statusDetail {
                    Label(detail, systemImage: localDevice.healthReason == nil ? "desktopcomputer" : "exclamationmark.circle")
                        .font(.callout)
                        .foregroundStyle(localDevice.healthReason == nil ? Color.secondary : .orange)
                }
                HStack {
                    Button("临时协助") { panel = .assistance }
                    Button("连接密码") { panel = .password }
                }
                if let reason = localDevice.healthReason, ["capture-permission", "capture", "stream"].contains(reason) {
                    HStack {
                        if reason == "capture-permission",
                           let settings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                            Button("打开录屏设置") { NSWorkspace.shared.open(settings) }
                        }
                        Button("重试采集") {
                            Task {
                                do { _ = try await HostSetupView.localValue("retry-capture") }
                                catch { model.sessionError = error.localizedDescription }
                            }
                        }
                    }
                }
            } else {
                Text(registering ? "正在获取设备码" : "设备码暂不可用").foregroundStyle(.secondary)
                if !registering && deploymentProfile == nil {
                    Button("注册本机") { panel = .setup }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .deskCard()
    }

    private var directConnect: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("连接远程").font(.title3.weight(.semibold))
            TextField("9 位设备码", text: $directCode)
                .monospacedDigit()
                .onChange(of: directCode) { _, value in
                    directCode = String(value.filter { "0123456789".contains($0) }.prefix(9))
                }
            SecureField("连接密码", text: $directPassword)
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
        .disabled(model.busy || model.activeDevice != nil || model.monitorError != nil)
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
            Text("本机连接密码").font(.title2.bold())
            Text("生成新密码会替换旧密码，并结束由旧密码开启的连接。")
                .foregroundStyle(.secondary)
            if let generatedPassword {
                Text(generatedPassword).font(.title3.monospaced()).textSelection(.enabled)
                Button("复制密码") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(generatedPassword, forType: .string)
                }
            }
            if let passwordError { Text(passwordError).foregroundStyle(.orange) }
            HStack {
                Button("关闭") { panel = nil }.disabled(generating)
                Spacer()
                Button(generatedPassword == nil ? "生成连接密码" : "重新生成") {
                    Task {
                        generating = true
                        passwordError = nil
                        defer { generating = false }
                        do { generatedPassword = try await HostSetupView.localValue("connection-password") }
                        catch { passwordError = error.localizedDescription }
                    }
                }.disabled(generating)
            }
        }
        .padding(24)
        .frame(width: 385)
        .interactiveDismissDisabled(generating)
    }

    private var assistanceSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("临时协助").font(.title2.bold())
            Text("临时密码 10 分钟内只能用于建立一次连接。").foregroundStyle(.secondary)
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
        .frame(width: 385)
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
                        description: Text(search.isEmpty && !monitorUnavailable ? "管理员分配可访问的设备后，它们会出现在这里。" : "")
                    )
                }
            } else {
                List(filtered) { device in
                    HStack(spacing: 12) {
                        Image(systemName: "macmini.fill").foregroundStyle(.secondary)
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

#if DEBUG
private struct ControllerPreviews: PreviewProvider {
    static var previews: some View {
        Group {
            DeviceList(
                devices: [
                    .init(id: "1", name: "Studio Mac", lastSeen: nil, status: .ready, occupied: false),
                    .init(id: "2", name: "Render Mac", lastSeen: nil, status: .unavailable, occupied: false),
                ],
                search: .constant(""), monitorUnavailable: false, loading: false, activeDevice: nil, busy: false,
                connect: { _ in }, disconnect: {}
            )
            .previewDisplayName("设备状态")
            ControllerView(model: ControllerModel(settings: nil)).previewDisplayName("未登录")
        }
        .frame(width: 640, height: 440)
    }
}
#endif
