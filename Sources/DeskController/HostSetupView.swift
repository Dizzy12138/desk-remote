import DeskCore
import SwiftUI
import UniformTypeIdentifiers

struct HostSetupView: View {
    private struct Pending: Identifiable {
        let id: String
        let approvalURL: URL
        let deviceID: String?
    }

    let suggestedServer: String?
    var onCompleted: ((String) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @AppStorage("hostServer") private var savedServer = ""
    @State private var server = ""
    @State private var enrollLinkText = ""
    @State private var showAdvanced = false
    @State private var choosing = false
    @State private var running = false
    @State private var result: String?
    @State private var failure: String?
    @State private var pending: Pending?
    @State private var confirmedLink: DeskEnrollmentLink?
    @State private var confirming = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("登记这台 Mac").font(.title2.bold())
            if let result {
                Text(result).textSelection(.enabled)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text("粘贴企业管理员提供的登记链接").font(.subheadline.weight(.semibold))
                    HStack {
                        SecureField("deskremote://enroll?server=...", text: $enrollLinkText)
                            .textFieldStyle(.roundedBorder)
                        Button("核对并登记") {
                            do {
                                let link = try DeskEnrollmentLink(string: enrollLinkText.trimmingCharacters(in: .whitespacesAndNewlines))
                                guard link.mode != .controller else {
                                    throw DeskError.response("此链接用于控制端，请用浏览器打开该链接。")
                                }
                                confirmedLink = link
                                confirming = true
                            } catch { failure = error.localizedDescription }
                        }
                            .buttonStyle(.borderedProminent)
                            .disabled(running || pending != nil || enrollLinkText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                Divider()
                if let pending {
                    Text("等待设备登记审批").font(.headline)
                    Text("核对这台 Mac 的名称和设备 ID 后完成审批，客户端会自动激活登记。")
                        .foregroundStyle(.secondary)
                    LabeledContent("审批码") {
                        Text(pending.id).monospaced().textSelection(.enabled)
                        Button("复制") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(pending.id, forType: .string)
                        }
                    }
                    Button("打开管理后台审批") { openURL(pending.approvalURL) }
                    Text("如果你没有管理员权限，请将审批码提供给管理员。").font(.caption).foregroundStyle(.secondary)
                    if let deviceID = pending.deviceID {
                        LabeledContent("设备 ID") {
                            Text(deviceID).font(.callout.monospaced()).textSelection(.enabled)
                        }
                    }
                } else {
                    DisclosureGroup("高级：企业私有化部署申请或导入配置文件", isExpanded: $showAdvanced) {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                TextField("服务地址", text: $server, prompt: Text(HostDeployment.presetServer ?? DeskAPI.defaultServer))
                                    .textFieldStyle(.roundedBorder)
                                Button("提交申请") { Task { await submit() } }
                                    .disabled(running || server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            }
                            Button("导入 JSON 登记文件…") { choosing = true }
                        }
                        .padding(.top, 8)
                    }
                    .disabled(running)
                }
                if running {
                    ProgressView("正在登记本机…")
                }
            }
            if let failure {
                Label(failure, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.orange)
            }
            HStack {
                Button(result == nil ? "关闭" : "完成") { dismiss() }.disabled(running)
                Spacer()
            }
        }
        .padding(24)
        .frame(width: 510)
        .interactiveDismissDisabled(running)
        .task {
            let registered: String?
            do { registered = HostDeployment.nonLocal(try await HostAgentClient.existingServer()) }
            catch { failure = error.localizedDescription; return }
            guard !Task.isCancelled else { return }
            server = registered ?? HostDeployment.initialServer(suggested: suggestedServer)
            if HostDeployment.enrollOnLaunch {
                await submit()
            }
        }
        .task(id: pending?.id) {
            if pending != nil { await waitForApproval() }
        }
        .alert("确认将这台 Mac 登记到该服务？", isPresented: $confirming, presenting: confirmedLink) { link in
            Button("确认登记") { Task { await submitLink(link) } }
            Button("取消", role: .cancel) { confirmedLink = nil }
        } message: { link in
            Text("管理服务 \(link.server)\n登记后，组织可以为这台 Mac 分配远程访问权限。请先核实链接来源。")
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.json]) { selection in
            switch selection {
            case .success(let file): Task { await importProfile(file) }
            case .failure(let error): failure = error.localizedDescription
            }
        }
    }

    private func submitLink(_ link: DeskEnrollmentLink) async {
        guard !running else { return }
        running = true
        failure = nil
        defer { running = false }
        do {
            result = try await HostAgentClient.enrollWithURL(link.url.absoluteString)
            confirmedLink = nil
            enrollLinkText = ""
            markCompleted(server: link.server)
            onCompleted?(link.server)
        } catch {
            if !Task.isCancelled { failure = error.localizedDescription }
        }
    }

    private func submit() async {
        guard !running else { return }
        running = true
        failure = nil
        defer { running = false }
        do {
            let address = server.trimmingCharacters(in: .whitespacesAndNewlines)
            let api = try DeskAPI(server: address)
            if let profile = HostDeployment.enrollmentProfile, address == HostDeployment.presetServer {
                result = try await HostAgentClient.runInstaller(arguments: [profile.path])
                markCompleted(server: address)
                onCompleted?(address)
                return
            }
            let progress = try await HostAgentClient.registration(["request-registration", address])
            try Task.checkCancellation()
            savedServer = address
            if progress.state == .approved {
                try await finishRegistration()
            } else if let code = progress.code {
                let url = api.deviceApprovalURL(code: code)
                pending = Pending(id: code, approvalURL: url, deviceID: progress.id)
            } else {
                throw DeskError.response("未收到审批码，请重新提交。")
            }
        } catch {
            guard !Task.isCancelled else { return }
            failure = error.localizedDescription
        }
    }

    private func waitForApproval() async {
        while !Task.isCancelled {
            do {
                let progress = try await HostAgentClient.registration(["registration-status"])
                try Task.checkCancellation()
                switch progress.state {
                case .approved:
                    running = true
                    defer { running = false }
                    do {
                        try await finishRegistration()
                    } catch {
                        failure = error.localizedDescription
                    }
                    pending = nil
                    return
                case .expired:
                    failure = "申请已过期，请重新提交。"
                    pending = nil
                    return
                case .pending:
                    failure = nil
                }
            } catch {
                guard !Task.isCancelled else { return }
                failure = error.localizedDescription
            }
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
        }
    }

    private func finishRegistration() async throws {
        result = try await HostAgentClient.runInstaller(arguments: ["--finish-registration"])
        failure = nil
        markCompleted(server: savedServer)
        onCompleted?(savedServer)
    }

    private func markCompleted(server: String) {
        savedServer = server
        UserDefaults.standard.set(server, forKey: HostDeployment.completedServerKey)
    }

    private func importProfile(_ file: URL) async {
        running = true
        failure = nil
        defer { running = false }
        let hasAccess = file.startAccessingSecurityScopedResource()
        defer { if hasAccess { file.stopAccessingSecurityScopedResource() } }
        do {
            result = try await HostAgentClient.runInstaller(arguments: [file.path])
            if let srv = try? await HostAgentClient.existingServer() {
                markCompleted(server: srv)
                onCompleted?(srv)
            }
        } catch {
            failure = error.localizedDescription
        }
    }
}
