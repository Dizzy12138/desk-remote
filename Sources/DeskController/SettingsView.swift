import DeskCore
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    private struct PendingController {
        let settings: ControllerSettings
        let api: DeskAPI
        let request: DeskControllerRequest

        var approvalURL: URL { api.approvalURL(code: request.code) }
    }

    let model: ControllerModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var server = ""
    @State private var key = ""
    @State private var error: String?
    @State private var saving = false
    @State private var importing = false
    @State private var pending: PendingController?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("连接设置").font(.title2.bold())
            if let pending {
                approvalPanel(pending)
            } else {
                connectionFields
            }
            if let error { Text(error).foregroundStyle(.orange) }
        }
        .textFieldStyle(.roundedBorder)
        .padding(22)
        .frame(width: 480)
        .onAppear {
            server = model.settings?.server ?? "http://127.0.0.1:8787"
            key = model.settings?.key ?? ""
        }
        .task(id: pending?.request.code) {
            if let pending { await waitForApproval(pending) }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json], onCompletion: importProfile)
    }

    private var connectionFields: some View {
        Group {
            TextField("管理地址", text: $server, prompt: Text("http://127.0.0.1:8787"))
            HStack {
                Button("创建控制端密钥") { Task { await createController() } }
                    .disabled(saving || trimmedServer.isEmpty)
                Button("导入控制端配置") { importing = true }.disabled(saving)
            }
            SecureField("已有控制端密钥", text: $key)
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
                Button(saving ? "正在验证…" : "连接") {
                    let settings = ControllerSettings(server: trimmedServer, key: key.trimmingCharacters(in: .whitespacesAndNewlines))
                    Task { await connect(settings) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(saving || trimmedServer.isEmpty || key.isEmpty)
            }
        }
    }

    private func approvalPanel(_ pending: PendingController) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("等待管理员批准").font(.headline)
            Text("请在网页后台核对并批准此申请。批准后，这台控制端会自动连接管理服务。")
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
                Button("打开网页后台") { openURL(pending.approvalURL) }
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    private var trimmedServer: String {
        server.trimmingCharacters(in: .whitespacesAndNewlines)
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
