import DeskCore
import SwiftUI
import UIKit

@main
struct DeskRemoteMobileApp: App {
    @State private var model = MobileModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .tint(Color(red: 35 / 255, green: 87 / 255, blue: 222 / 255))
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background:
                model.didEnterBackground()
            case .active:
                Task { await model.willEnterForeground() }
            default:
                break
            }
        }
    }
}

struct RootView: View {
    @Environment(MobileModel.self) private var model

    var body: some View {
        Group {
            if model.credentials == nil {
                SignInView()
            } else if model.session != nil {
                SessionView()
            } else {
                HomeView()
            }
        }
        .alert("出错了", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )) {
            Button("好", role: .cancel) { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
        .alert("提示", isPresented: Binding(
            get: { model.infoMessage != nil && model.errorMessage == nil },
            set: { if !$0 { model.infoMessage = nil } }
        )) {
            Button("好", role: .cancel) { model.infoMessage = nil }
        } message: {
            Text(model.infoMessage ?? "")
        }
    }
}

/// Opens Moonlight / Tailscale when installed (needs LSApplicationQueriesSchemes), otherwise their App Store page.
@MainActor
enum ExternalApps {
    static let moonlight = URL(string: "moonlight://")!
    static let moonlightStore = URL(string: "https://apps.apple.com/app/id1000551566")!
    static let tailscale = URL(string: "tailscale://")!
    static let tailscaleStore = URL(string: "https://apps.apple.com/app/id1470499037")!

    static func isInstalled(_ scheme: URL) -> Bool {
        UIApplication.shared.canOpenURL(scheme)
    }

    static func open(_ scheme: URL, fallback: URL) {
        UIApplication.shared.open(isInstalled(scheme) ? scheme : fallback)
    }

    static func copy(_ text: String) {
        UIPasteboard.general.string = text
    }
}

/// A value with a copy button, used for the login server, the one-time key and the host address.
struct CopyRow: View {
    let title: String
    let value: String
    var monospaced = true

    @State private var copied = false

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.caption).foregroundStyle(.secondary)
                Text(value)
                    .font(monospaced ? .callout.monospaced() : .callout)
                    .textSelection(.enabled)
                    .lineLimit(3)
            }
            Spacer()
            Button {
                ExternalApps.copy(value)
                copied = true
            } label: {
                Label(copied ? "已复制" : "复制", systemImage: copied ? "checkmark" : "doc.on.doc")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }
}

/// Step (a): join the Headscale mesh with the Tailscale app using a custom coordination server.
struct MeshSection: View {
    @Environment(MobileModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Section {
            if model.managedNetwork == false {
                Text("此管理服务未启用自动组网，请确认手机与被控电脑处于同一私网（例如同一 Tailscale/Headscale 网络或局域网）。")
                    .font(.callout).foregroundStyle(.secondary)
            } else if let mesh = model.mesh {
                CopyRow(title: "登录服务器（自定义协调服务器）", value: mesh.loginServer)
                if let key = mesh.key {
                    CopyRow(title: "一次性入网密钥（几分钟内有效，仅可使用一次）", value: key)
                } else {
                    Label("此账号的移动控制端已入网；如需在新手机上入网，请联系管理员移除旧节点。", systemImage: "checkmark.seal")
                        .font(.callout)
                }
                Text("在 Tailscale 中：账户菜单 → 使用自定义协调服务器（Use custom coordination server），填入上面的登录服务器；登录方式选择使用 Auth Key，粘贴一次性密钥。")
                    .font(.footnote).foregroundStyle(.secondary)
                Button {
                    ExternalApps.open(ExternalApps.tailscale, fallback: ExternalApps.tailscaleStore)
                } label: {
                    Label(ExternalApps.isInstalled(ExternalApps.tailscale) ? "打开 Tailscale" : "安装 Tailscale",
                          systemImage: "network")
                }
                Toggle("我已在 Tailscale 中连接成功", isOn: $model.meshJoined)
            } else {
                Button {
                    Task { await model.loadMeshEnrollment() }
                } label: {
                    if model.meshLoading {
                        ProgressView()
                    } else {
                        Label("获取入网信息", systemImage: "key.horizontal")
                    }
                }
                .disabled(model.meshLoading)
            }
        } header: {
            Text("① 加入私网")
        } footer: {
            Text("画面通过 Moonlight 在私网内串流，手机需先用 Tailscale App 加入 Desk Remote 私网。")
        }
    }
}
