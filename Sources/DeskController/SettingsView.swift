import DeskCore
import SwiftUI

struct SettingsView: View {
    private enum AuthTab: String, CaseIterable, Identifiable {
        case login = "账号登录"
        case register = "免费注册"
        var id: Self { self }
    }

    let model: ControllerModel
    var suggestedServer: String? = nil
    var bindByDefault = true
    var onHostBound: ((String) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @AppStorage(ControllerModel.synchronize4KKey) private var synchronize4K = false
    @AppStorage(ControllerModel.disableMetalPacingKey) private var disableMetalPacing = false

    @State private var tab: AuthTab = .login
    @State private var account = ""
    @State private var password = ""
    @State private var displayName = ""
    @State private var verificationCode = ""
    @State private var totp = ""
    @State private var organization = ""
    @State private var bindThisMac = true
    @State private var confirmingSignOut = false
    @State private var showTotpField = false
    @State private var showOrgField = false
    @State private var smsEnabled = false
    @State private var emailCodeRequired: Bool?
    @State private var sendingCode = false
    @State private var codeCooldown = 0

    @State private var server = ""
    @State private var showAdvanced = false
    @State private var error: String?
    @State private var saving = false
    @State private var suggestedTab: AuthTab?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(model.settings == nil ? "登录或注册 Desk Remote" : "账号与连接设置")
                    .font(.title2.bold())
                Spacer()
                if trimmedServer != (HostDeployment.presetServer ?? DeskAPI.defaultServer) {
                    Text("自定义服务")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.accentColor.opacity(0.12), in: Capsule())
                }
            }

            ScrollView {
                directAuthFields.padding(.trailing, 6)
            }.frame(height: 392)
             .disabled(saving)

            HStack {
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
                Spacer()
                Text("服务  \(trimmedServer)").lineLimit(1).truncationMode(.middle)
                    .font(.caption).foregroundStyle(.secondary).help(trimmedServer)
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
                        .buttonStyle(DeskPrimaryButton())
                        .controlSize(.small)
                    }
                }
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(22)
        .frame(width: 470)
        .interactiveDismissDisabled(saving)
        .alert("退出控制账号？", isPresented: $confirmingSignOut) {
            Button("退出登录", role: .destructive) {
                do { try model.signOutController(); dismiss() }
                catch { self.error = error.localizedDescription }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("退出后将清除本机保存的控制账号。已绑定设备仍按原设置接收连接，可在首页关闭。")
        }
        .onAppear {
            bindThisMac = bindByDefault
            server = model.settings?.server
                ?? HostDeployment.presetServer
                ?? HostDeployment.nonLocal(suggestedServer)
                ?? DeskAPI.defaultServer
            if RTCBuild.enabled && server.hasPrefix("http://127.0.0.1:") { showAdvanced = true }
        }
        .task(id: trimmedServer) {
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            await refreshAuthOptions()
        }
        .onChange(of: trimmedAccount) { _, _ in resetCode() }
        .onChange(of: trimmedServer) { _, _ in
            resetCode()
            password = ""
            totp = ""
            smsEnabled = false
            emailCodeRequired = nil
        }
        .task(id: codeCooldown > 0) {
            guard codeCooldown > 0 else { return }
            while codeCooldown > 0 && !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                if codeCooldown > 0 { codeCooldown -= 1 }
            }
        }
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
                        Text(model.settings?.server ?? "").lineLimit(1)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("退出登录") {
                        confirmingSignOut = true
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
                resetCode()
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

            if showCode {
                HStack(spacing: 8) {
                    TextField(codePlaceholder, text: $verificationCode)
                    Button(codeCooldown > 0 ? "\(codeCooldown) 秒后重发" : "获取验证码") {
                        Task { await sendVerificationCode() }
                    }
                    .disabled(saving || sendingCode || codeCooldown > 0 || trimmedAccount.isEmpty)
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
            Text(bindThisMac ? "绑定后可从其他设备连接这台 Mac，请只绑定自己的电脑。" : "此次登录仅用于控制其他设备，现有接收设置不变。")
                .font(.caption).foregroundStyle(.secondary)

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
            .buttonStyle(DeskPrimaryButton())
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
            .disabled(!canSubmitDirect)

            Divider().padding(.vertical, 2)

            if model.settings != nil && !RTCBuild.enabled {
                VStack(alignment: .leading, spacing: 4) {
                    #if arch(arm64)
                    Toggle("1080p60 Metal 帧同步", isOn: Binding(
                        get: { !disableMetalPacing }, set: { disableMetalPacing = !$0 }
                    ))
                    Text("默认同步显示刷新和视频帧。关闭后使用下方垂直同步设置。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    #endif
                    Toggle("其他 60 FPS 模式垂直同步", isOn: $synchronize4K)
                    Text("默认关闭以减少延迟。画面撕裂时可尝试开启，下次连接生效。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if RTCBuild.enabled && trimmedServer.hasPrefix("http://127.0.0.1:") {
                Label("当前仅连接本机测试服务。跨网使用时，请在两端填写同一个 2.0 服务的 HTTPS 地址。", systemImage: "info.circle")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if RTCBuild.lab {
                Label("独立测试环境 · 仅限直连，每次共享前需在本机确认。", systemImage: "lock.shield")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                DisclosureGroup(RTCBuild.enabled ? "2.0 协调服务" : "自定义服务器地址（私有部署选填）", isExpanded: $showAdvanced) {
                    HStack(spacing: 8) {
                        TextField("服务器地址", text: $server, prompt: Text(HostDeployment.presetServer ?? DeskAPI.defaultServer))
                        if trimmedServer != (HostDeployment.presetServer ?? DeskAPI.defaultServer) {
                            Button("恢复默认服务") {
                                server = HostDeployment.presetServer ?? DeskAPI.defaultServer
                            }
                            .disabled(saving)
                        }
                    }
                    .padding(.top, 8)
                }
                .font(.callout)
            }


        }
    }

    private var trimmedServer: String {
        server.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedAccount: String {
        account.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isEmail: Bool { trimmedAccount.contains("@") }
    private var showCode: Bool {
        isEmail ? tab == .register && emailCodeRequired != false : smsEnabled
    }
    private var codePlaceholder: String {
        if isEmail { return emailCodeRequired == true ? "6 位邮箱验证码" : "邮箱验证码（按需填写）" }
        return tab == .register ? "6 位短信验证码" : "短信验证码（免密登录选填）"
    }
    private var code: String {
        showCode ? verificationCode.trimmingCharacters(in: .whitespacesAndNewlines) : ""
    }
    private func resetCode() {
        verificationCode = ""
        codeCooldown = 0
    }

    private var canSubmitDirect: Bool {
        guard !saving, !sendingCode, !trimmedServer.isEmpty, !trimmedAccount.isEmpty else { return false }
        let valid = code.utf8.count == 6 && code.utf8.allSatisfy { (48...57).contains($0) }
        if !code.isEmpty && !valid { return false }
        if tab == .register {
            let required = isEmail ? emailCodeRequired == true : smsEnabled
            return password.count >= 8 && (!required || valid)
        }
        return !password.isEmpty || valid
    }

    private func refreshAuthOptions() async {
        smsEnabled = false
        emailCodeRequired = nil
        guard let api = try? DeskAPI(server: trimmedServer),
              let options = try? await api.authOptions(), !Task.isCancelled else { return }
        smsEnabled = options.smsEnabled
        emailCodeRequired = options.emailCodeRequired
    }

    private func sendVerificationCode() async {
        guard !sendingCode else { return }
        sendingCode = true
        defer { sendingCode = false }
        error = nil
        let target = trimmedAccount, origin = trimmedServer, purpose = tab
        do {
            let api = try DeskAPI(server: origin)
            if isEmail {
                try await api.sendEmailCode(email: target)
            } else {
                try await api.sendSmsCode(phone: target, purpose: purpose == .register ? "register" : "login")
            }
            guard target == trimmedAccount, origin == trimmedServer, purpose == tab else { return }
            codeCooldown = 60
        } catch {
            if target == trimmedAccount, origin == trimmedServer, purpose == tab {
                self.error = error.localizedDescription
            }
        }
    }

    private func submitDirectAuth() async {
        guard canSubmitDirect else { return }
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
                smsCode: isEmail ? nil : code,
                emailCode: isEmail ? code : nil,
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
}
