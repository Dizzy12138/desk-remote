import AppKit
import DeskCore
import Security
import SwiftUI
import UniformTypeIdentifiers

/// Recovery is a foreground owner action. No login item, URL handler, or polling task can initiate it.
struct HostIdentityRecoveryView: View {
    let monitor: HostSessionMonitor
    @State private var confirmingBackup = false
    @State private var selecting = false
    @State private var confirming = false
    @State private var operation: Task<Void, Never>?
    private var busy: Bool { operation != nil }
    @State private var feedback: String?

    // Never select the credential destination from a link, the editable settings or a damaged file.
    private var originalService: String {
        Bundle.main.object(forInfoDictionaryKey: "DeskDefaultServer") as? String ?? DeskAPI.defaultServer
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Label("恢复原设备码", systemImage: "key.horizontal").font(.headline)
            Text("原登记已保留。暂时无法确认后台接收状态。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let feedback {
                Text(feedback).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            if busy {
                HStack {
                    ProgressView("正在核对原登记…").controlSize(.small)
                    Button("取消") { operation?.cancel() }
                }
            } else {
                Button("从旧版钥匙串恢复") { confirming = true }.buttonStyle(DeskPrimaryButton())
                HStack {
                    Button("选择登记备份…") { confirmingBackup = true }
                    Button("重新检查") { Task { await monitor.reload(recheck: true) } }
                }
                HStack {
                    Button("打开登记目录") {
                        NSWorkspace.shared.open(URL.applicationSupportDirectory.appending(path: "DeskRemote"))
                    }
                    if monitor.receiving {
                        Button("关闭接收") {
                            do {
                                try monitor.pauseDuringRecovery()
                                feedback = "已保存关闭设置。旧版代理可能仍在运行。"
                            } catch { feedback = error.localizedDescription }
                        }
                    }
                }.buttonStyle(.link)
            }
        }
        .disabled(monitor.maintaining || (monitor.actionBusy && !busy))
        .onDisappear { operation?.cancel() }
        .alert("从本机备份恢复？", isPresented: $confirmingBackup) {
            Button("取消", role: .cancel) {}
            Button("选择备份…") { selecting = true }
        } message: {
            Text("请选择同一台 Mac 的 agent.json。应用会向 \(originalService) 验证原设备身份，只补齐缺失的登记凭据。完成后将按原设置恢复接收。")
        }
        .fileImporter(isPresented: $selecting, allowedContentTypes: [.json]) { result in
            switch result {
            case .success(let url): restore(backup: url)
            case .failure: feedback = "未能打开备份，请选择同一台 Mac 的 agent.json。"
            }
        }
        .alert("允许本次恢复使用旧版钥匙串？", isPresented: $confirming) {
            Button("取消", role: .cancel) {}
            Button("继续恢复") { restore(backup: nil) }
        } message: {
            Text("仅恢复这台 Mac 在 \(originalService) 的 Desk Remote 登记。系统可能要求授权。向该服务核对设备身份后，缺少的凭据将保存到当前用户专用的登记文件，旧钥匙串条目会保留。完成后将按原设置恢复接收。")
        }
    }

    private func restore(backup: URL?) {
        guard !busy, !monitor.maintaining, monitor.identityIssue != nil else { return }
        feedback = nil
        let service = originalService
        operation = Task {
            defer { operation = nil }
            do {
                try await monitor.restoreIdentity {
                    if let backup {
                        let scoped = backup.startAccessingSecurityScopedResource()
                        defer { if scoped { backup.stopAccessingSecurityScopedResource() } }
                        try await HostIdentityRestore.fromBackup(backup, serviceURL: service)
                    } else {
                        try await HostIdentityRestore.fromLegacy(serviceURL: service, recover: Self.readOriginalItem)
                    }
                }
                if monitor.identityIssue != nil { feedback = "请检查登记文件权限后重新检查。" }
            } catch is CancellationError {
                feedback = "已取消恢复。"
            } catch {
                feedback = error.localizedDescription
            }
        }
    }

    private nonisolated static func readOriginalItem(_ account: String) throws -> String {
        try Task.checkCancellation()
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword, kSecAttrService: "com.deskremote.agent",
            kSecAttrAccount: account, kSecMatchLimit: kSecMatchLimitOne, kSecReturnData: true
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecUserCanceled || status == errSecAuthFailed {
            throw DeskError.response("未授权恢复。原登记没有改变。")
        }
        guard status == errSecSuccess, let data = item as? Data, let value = String(data: data, encoding: .utf8) else {
            throw DeskError.response("未找到可用的旧登记凭据。请改用本机之前备份的 agent.json。")
        }
        return value
    }
}
