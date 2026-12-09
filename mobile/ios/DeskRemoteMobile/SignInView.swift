import DeskCore
import SwiftUI

struct SignInView: View {
    @Environment(MobileModel.self) private var model
    @AppStorage("lastServer") private var server = DeskAPI.defaultServer
    @AppStorage("lastAccount") private var account = ""
    @State private var password = ""
    @State private var totp = ""
    @State private var organization = ""
    @State private var showAdvanced = false

    private var canSubmit: Bool {
        !server.isEmpty && account.trimmingCharacters(in: .whitespaces).count >= 3 && !password.isEmpty && !model.busy
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("手机号或邮箱", text: $account)
                        .textContentType(.username)
                        .keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("登录密码", text: $password)
                        .textContentType(.password)
                    if model.totpRequired {
                        TextField("两步验证码", text: $totp)
                            .keyboardType(.numberPad)
                            .textContentType(.oneTimeCode)
                    }
                } header: {
                    Text("账号")
                } footer: {
                    Text("登录后会为这台手机创建个人控制端凭据，并保存在系统钥匙串中。")
                }

                Section {
                    DisclosureGroup("高级选项", isExpanded: $showAdvanced) {
                        TextField("管理服务地址", text: $server)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        TextField("组织标识（账号属于多个组织时填写）", text: $organization)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                }

                Section {
                    Button {
                        let secret = password
                        Task {
                            if await model.signIn(server: server, account: account, password: secret,
                                                  totp: totp, organization: organization) {
                                password = ""
                                totp = ""
                            }
                        }
                    } label: {
                        HStack {
                            Spacer()
                            if model.busy { ProgressView() } else { Text("登录").bold() }
                            Spacer()
                        }
                    }
                    .disabled(!canSubmit)
                }
            }
            .navigationTitle("Desk Remote")
        }
    }
}
