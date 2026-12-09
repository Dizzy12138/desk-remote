import DeskCore
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    private enum AuthTab: String, CaseIterable, Identifiable {
        case login = "账号登录"
        case register = "免费注册"
        var id: Self { self }
    }

    private struct PendingController {
        let settings: ControllerSettings
        let api: DeskAPI
        let request: DeskControllerRequest

        var approvalURL: URL { api.approvalURL(code: request.code) }
    }

    let model: ControllerModel
    var suggestedServer: String? = nil
    var onHostBound: ((String) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    @State private var tab: AuthTab = .login
    @State private var account = ""
    @State private var password = ""
    @State private var displayName = ""
    @State private var smsCode = ""
    @State private var totp = ""
    @State private var organization = ""
    @State private var bindThisMac = true
    @State private var showTotpField = false
    @State private var showOrgField = false
    @State private var smsEnabled = false
    @State private var smsCooldown = 0

    @State private var server = ""
    @State private var key = ""
    @State private var showAdvanced = false
    @State private var showKeyInput = false
    @State private var error: String?
    @State private var saving = false
    @State private var importing = false
    @State private var pending: PendingController?
    @State private var suggestedTab: AuthTab?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(model.settings == nil ? "登录或注册 Desk Remote" : "账号与连接设置")
                    .font(.title2.bold())
                Spacer()
                if trimmedServer != DeskAPI.defaultServer {
                    Text("自定义服务")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.accentColor.opacity(0.12), in: Capsule())
                }
            }

            if let pending {
                approvalPanel(pending)
            } else {
                directAuthFields
            }

            if let error {
                HStack(spacing: 10) {
                    Label(error, systemImage: "exclamationmark.circle")
                        .font(.callout)
                        .foregroundStyle(.orange)
                    Spacer(minLength: 4)
                    if let targetTab = suggestedTab, targetTab != tab {
                        Button(targetTab == .register ? "去免费注册" : "去账号登录") {
                            tab = targetTab
                            suggestedTab = nil
                            self.error = nil
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(22)
        .frame(width: 470)
        .onAppear {
            server = model.settings?.server
                ?? HostDeployment.presetServer
                ?? HostDeployment.nonLocal(suggestedServer)
                ?? DeskAPI.defaultServer
            key = model.settings?.key ?? ""
        }
        .task(id: trimmedServer) {
            await refreshAuthOptions()
        }
        .task(id: pending?.request.code) {
            if let pending { await waitForApproval(pending) }
        }
        .task(id: smsCooldown > 0) {
            guard smsCooldown > 0 else { return }
            while smsCooldown > 0 && !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                if smsCooldown > 0 { smsCooldown -= 1 }
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json], onCompletion: importProfile)
    }

    private var directAuthFields: some View {
        VStack(alignment: .leading, spacing: 12) {
            if model.settings != nil {
                HStack(spacing: 10) {
                    Image(systemName: "person.crop.circle.fill")
                        .font(.title3)
                        .foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.accountDisplayName ?? "已登录控制端")
                            .font(.callout.weight(.semibold))
                        Text(model.settings?.server == DeskAPI.defaultServer ? "官方云端协调服务" : (model.settings?.server ?? ""))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("退出登录") {
                        model.signOutController()
                        key = ""
                        dismiss()
                    }
                    .disabled(saving)
                }
                .padding(10)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
            }

            Picker("认证方式", selection: $tab) {
                ForEach(AuthTab.allCases) { item in
                    Text(item.rawValue).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .onChange(of: tab) { _, _ in
                error = nil
                suggestedTab = nil
            }

            TextField("手机号或邮箱", text: $account)
                .controlSize(.large)

            SecureField(tab == .register ? "设置登录密码（至少 8 位）" : "登录密码", text: $password)
                .controlSize(.large)

            if tab == .register && !password.isEmpty && password.count < 8 {
                Text("登录密码至少需要 8 位字符（当前 \(password.count) 位）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if tab == .register {
                TextField("昵称（选填）", text: $displayName)
            }

            if smsEnabled && !trimmedAccount.contains("@") {
                HStack(spacing: 8) {
                    TextField(tab == .register ? "6 位短信验证码" : "短信验证码（免密登录选填）", text: $smsCode)
                    Button(smsCooldown > 0 ? "\(smsCooldown) 秒后重发" : "获取验证码") {
                        Task { await sendSms() }
                    }
                    .disabled(saving || smsCooldown > 0 || trimmedAccount.isEmpty)
                }
            }

            if tab == .login && showTotpField {
                TextField("两步验证码（6 位数字）", text: $totp)
            }

            if tab == .login && showOrgField {
                TextField("企业组织标识（多组织重名账号必填）", text: $organization)
            }

            Toggle("同时将这台 Mac 绑定到我的设备列表", isOn: $bindThisMac)
                .font(.callout)

            Button {
                Task { await submitDirectAuth() }
            } label: {
                HStack(spacing: 8) {
                    if saving { ProgressView().controlSize(.small) }
                    Text(saving ? "正在登录…" : (tab == .register ? "注册并登录" : "立即登录"))
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
            .disabled(!canSubmitDirect)

            Divider().padding(.vertical, 2)

            DisclosureGroup("自定义服务器 / 企业 SSO / 访问密钥", isExpanded: $showAdvanced) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        TextField("管理服务地址", text: $server, prompt: Text(DeskAPI.defaultServer))
                        if trimmedServer != DeskAPI.defaultServer {
                            Button("恢复官方服务") {
                                server = DeskAPI.defaultServer
                            }
                            .disabled(saving)
                        }
                    }
                    HStack {
                        Button("网页 SSO 登录并绑定") { Task { await createController() } }
                            .disabled(saving || trimmedServer.isEmpty)
                        Button("导入控制端配置…") { importing = true }
                            .disabled(saving)
                    }
                    DisclosureGroup("使用已有控制端密钥", isExpanded: $showKeyInput) {
                        VStack(alignment: .leading, spacing: 8) {
                            SecureField("控制端密钥", text: $key)
                            HStack {
                                Spacer()
                                Button(saving ? "正在验证…" : "使用密钥连接") {
                                    let settings = ControllerSettings(
                                        server: trimmedServer,
                                        key: key.trimmingCharacters(in: .whitespacesAndNewlines)
                                    )
                                    Task { await connect(settings) }
                                }
                                .disabled(saving || trimmedServer.isEmpty || key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            }
                        }
                        .padding(.top, 6)
                    }
                }
                .padding(.top, 8)
            }
            .font(.callout)

            HStack {
                Spacer()
                Button("关闭") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(saving)
            }
        }
    }

    private func approvalPanel(_ pending: PendingController) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("请在浏览器中登录并确认绑定").font(.headline)
            Text("核对下方八位审批码，选择「添加为我的个人控制端」即可完成登录绑定。")
                .foregroundStyle(.secondary)
            Text(pending.request.code)
                .font(.system(.title2, design: .monospaced).bold())
                .textSelection(.enabled)
                .accessibilityLabel("审批码 \(pending.request.code)")
            Text("有效至 \(Date(timeIntervalSince1970: pending.request.expires / 1000), style: .time)")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Button("返回") {
                    self.pending = nil
                    error = nil
                }
                .keyboardShortcut(.cancelAction)
                .disabled(saving)
                Spacer()
                Button("打开浏览器登录") { openURL(pending.approvalURL) }
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    private var trimmedServer: String {
        server.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedAccount: String {
        account.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canSubmitDirect: Bool {
        guard !saving, !trimmedServer.isEmpty, !trimmedAccount.isEmpty else { return false }
        if tab == .register {
            return !password.isEmpty
        }
        return !password.isEmpty || !smsCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func refreshAuthOptions() async {
        guard let api = try? DeskAPI(server: trimmedServer),
              let options = try? await api.authOptions() else {
            smsEnabled = false
            return
        }
        smsEnabled = options.smsEnabled
    }

    private func sendSms() async {
        error = nil
        do {
            let api = try DeskAPI(server: trimmedServer)
            try await api.sendSmsCode(phone: trimmedAccount, purpose: tab == .register ? "register" : "login")
            smsCooldown = 60
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func submitDirectAuth() async {
        saving = true
        error = nil
        suggestedTab = nil
        defer { saving = false }
        do {
            let outcome = try await model.authenticateDirect(
                register: tab == .register,
                server: trimmedServer,
                account: trimmedAccount,
                password: password.isEmpty ? nil : password,
                name: displayName.trimmingCharacters(in: .whitespacesAndNewlines),
                smsCode: smsCode.trimmingCharacters(in: .whitespacesAndNewlines),
                totp: totp.trimmingCharacters(in: .whitespacesAndNewlines),
                organization: organization.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                bindHost: bindThisMac
            )
            if let bound = outcome.hostBoundServer {
                onHostBound?(bound)
            }
            dismiss()
        } catch let deskError as DeskError {
            switch deskError {
            case .totpRequired(let message):
                showTotpField = true
                self.error = message
            case .multipleOrganizations(let message):
                showOrgField = true
                self.error = message
            case .response(let message, let status):
                self.error = message
                if tab == .login && status == 404 {
                    suggestedTab = .register
                } else if tab == .register && status == 409 {
                    suggestedTab = .login
                }
            default:
                self.error = deskError.localizedDescription
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func createController() async {
        saving = true
        error = nil
        defer { saving = false }
        do {
            let key = [UUID(), UUID()].map(\.uuidString).joined()
            let settings = ControllerSettings(server: trimmedServer, key: key)
            let api = try DeskAPI(server: settings.server, key: settings.key)
            let host = Host.current().localizedName ?? "Mac"
            let request = try await api.requestController(name: String(host.prefix(100)))
            let enrollment = PendingController(settings: settings, api: api, request: request)
            pending = enrollment
            openURL(enrollment.approvalURL)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func waitForApproval(_ enrollment: PendingController) async {
        while !Task.isCancelled {
            do {
                if try await enrollment.api.isControllerApproved() {
                    try Task.checkCancellation()
                    self.key = enrollment.settings.key
                    await connect(enrollment.settings)
                    if error != nil {
                        self.pending = nil
                    }
                    return
                }
                error = nil
            } catch let requestError as DeskError {
                guard !Task.isCancelled else { return }
                error = requestError.localizedDescription
                if case .response(_, status: 410) = requestError {
                    self.pending = nil
                    return
                }
                if case .response(_, status: 403) = requestError {
                    self.pending = nil
                    return
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
        }
    }

    private func importProfile(_ selected: Result<URL, Error>) {
        do {
            let url = try selected.get()
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            guard let data = try file.read(upToCount: 4_097), data.count <= 4_096,
                  let profile = try? JSONDecoder().decode(DeskControllerProfile.self, from: data),
                  !profile.key.isEmpty else {
                throw DeskError.response("请选择网页后台下载的控制端配置。")
            }
            server = profile.server
            key = profile.key
            Task { await connect(.init(server: profile.server, key: profile.key)) }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func connect(_ settings: ControllerSettings) async {
        saving = true
        error = nil
        defer { saving = false }
        do {
            try await model.configure(settings)
            dismiss()
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
    }
}
