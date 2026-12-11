import DeskCore
import SwiftUI
import UniformTypeIdentifiers

struct LocalIdentity: Decodable {
    let id: String
    let server: String
    let key: String?
}

enum HostDeployment {
    static let localServer = "http://127.0.0.1:8787"
    static let completedServerKey = "completedHostRegistrationServer"

    static var presetServer: String? {
        if let managed = DeskManagedPolicy.current().server, (try? DeskAPI(server: managed)) != nil {
            return managed
        }
        guard let server = Bundle.main.object(forInfoDictionaryKey: "DeskDefaultServer") as? String,
              (try? DeskAPI(server: server)) != nil else { return nil }
        return server
    }

    static var enrollOnLaunch: Bool {
        Bundle.main.object(forInfoDictionaryKey: "DeskEnrollOnLaunch") as? Bool == true
    }

    static var enrollmentProfile: URL? {
        Bundle.main.url(forResource: "enrollment", withExtension: "json")
    }

    static func nonLocal(_ candidate: String?) -> String? {
        guard let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty, trimmed != localServer else { return nil }
        return trimmed
    }

    static func initialServer(suggested: String?) -> String {
        if let saved = nonLocal(UserDefaults.standard.string(forKey: "hostServer")) { return saved }
        return presetServer ?? nonLocal(suggested) ?? DeskAPI.defaultServer
    }
}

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

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("登记这台 Mac").font(.title2.bold())
            if let result {
                Text(result).textSelection(.enabled)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text("方式一：粘贴管理后台生成的登记链接").font(.subheadline.weight(.semibold))
                    HStack {
                        TextField("deskremote://enroll?server=...", text: $enrollLinkText)
                            .textFieldStyle(.roundedBorder)
                        Button("立即登记") { Task { await submitLink() } }
                            .buttonStyle(.borderedProminent)
                            .disabled(running || enrollLinkText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                Divider()
                if let pending {
                    Text("等待设备登记审批").font(.headline)
                    Text("核对这台 Mac 的名称和设备 ID 后完成审批，客户端会自动激活登记。")
                        .foregroundStyle(.secondary)
                    LabeledContent("审批码") {
                        Text(pending.id).monospaced().textSelection(.enabled)
                    }
                    if let deviceID = pending.deviceID {
                        LabeledContent("设备 ID") {
                            Text(deviceID).font(.callout.monospaced()).textSelection(.enabled)
                        }
                    }
                } else {
                    DisclosureGroup("高级：企业私有化部署申请或导入配置文件", isExpanded: $showAdvanced) {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                TextField("服务地址", text: $server, prompt: Text(DeskAPI.defaultServer))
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
            let registered = HostDeployment.nonLocal(try? await Self.existingServer())
            guard !Task.isCancelled else { return }
            server = registered ?? HostDeployment.initialServer(suggested: suggestedServer)
            if HostDeployment.enrollOnLaunch {
                await submit()
            }
        }
        .task(id: pending?.id) {
            if pending != nil { await waitForApproval() }
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.json]) { selection in
            switch selection {
            case .success(let file): Task { await importProfile(file) }
            case .failure(let error): failure = error.localizedDescription
            }
        }
    }

    private func submitLink() async {
        guard !running else { return }
        running = true
        failure = nil
        defer { running = false }
        do {
            let link = try DeskEnrollmentLink(string: enrollLinkText)
            result = try await Self.enrollWithURL(link.url.absoluteString)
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
                result = try await Self.runInstaller(arguments: [profile.path])
                markCompleted(server: address)
                onCompleted?(address)
                return
            }
            let progress = try await Self.registration(["request-registration", address])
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
                let progress = try await Self.registration(["registration-status"])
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
        result = try await Self.runInstaller(arguments: ["--finish-registration"])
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
            result = try await Self.runInstaller(arguments: [file.path])
            if let srv = try? await Self.existingServer() {
                markCompleted(server: srv)
                onCompleted?(srv)
            }
        } catch {
            failure = error.localizedDescription
        }
    }

    private static func registration(_ arguments: [String]) async throws -> DeskDeviceRegistration {
        let agent = try bundledAgent()
        let data = try await run(executable: agent, arguments: arguments)
        return try JSONDecoder().decode(DeskDeviceRegistration.self, from: data)
    }

    static func localValue(_ command: String) async throws -> String {
        let data = try await run(executable: bundledAgent(), arguments: [command])
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func setLocalConnectionPassword(_ password: String) async throws -> String {
        let data = try await run(
            executable: try bundledAgent(),
            arguments: ["set-connection-password"],
            environment: ["DESK_NEW_CONNECTION_PASSWORD": password]
        )
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func spawnBackgroundAgent() -> Process? {
        guard let agent = try? bundledAgent() else { return nil }
        let process = Process()
        process.executableURL = agent
        process.arguments = ["run"]
        process.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DESK_") }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            return process
        } catch {
            return nil
        }
    }

    /// `input` is fed to the agent's stdin (used for secrets such as the controller key, which must not appear in argv).
    static func hostCommand(_ arguments: [String], input: Data? = nil) async throws -> String {
        let data = try await run(executable: bundledAgent(), arguments: arguments, input: input)
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func enrollWithURL(_ link: String) async throws -> String {
        try await runInstaller(arguments: ["--url"], environment: ["DESK_SETUP_LINK": link])
    }

    static func rebindWithURL(_ link: String) async throws -> String {
        try await runInstaller(arguments: ["--rebind-url"], environment: ["DESK_SETUP_LINK": link])
    }

    static func enrollManaged() async throws -> String {
        try await runInstaller(arguments: ["--managed"])
    }

    static func loadLocalIdentity(_ profile: URL) async throws -> LocalIdentity {
        let agent = try bundledAgent()
        var data = try? await run(executable: agent, arguments: ["local-identity", "--show-secret"])
        if data == nil {
            _ = try await runInstaller(arguments: [profile.path])
            data = try await run(executable: agent, arguments: ["local-identity", "--show-secret"])
        }
        guard let data else { throw DeskError.response("本机尚未完成安装登记。") }
        let identity = try JSONDecoder().decode(LocalIdentity.self, from: data)
        let expected = try JSONDecoder().decode(DeskEnrollmentProfile.self, from: Data(contentsOf: profile)).server
        let slashes = CharacterSet(charactersIn: "/")
        guard identity.server.trimmingCharacters(in: slashes) == expected.trimmingCharacters(in: slashes) else {
            throw DeskError.response("这台 Mac 已登记到其他管理服务。")
        }
        return identity
    }

    static func existingServer() async throws -> String? {
        let output = try await run(executable: bundledAgent(), arguments: ["registered-server"])
        let server = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return (try? DeskAPI(server: server)) == nil ? nil : server
    }

    /// `environment` carries secrets such as the one-time enrollment link, which must not appear in argv.
    private static func runInstaller(arguments: [String], environment extra: [String: String] = [:]) async throws -> String {
        guard let script = Bundle.main.url(forResource: "install-agent", withExtension: "sh") else {
            throw DeskError.response("当前构建缺少安装脚本，请打开打包后的应用。")
        }
        let agent = try bundledAgent()
        let output = try await run(executable: URL(fileURLWithPath: "/bin/bash"), arguments: [script.path] + arguments,
                                   environment: extra.merging(["DESK_AGENT_BINARY": agent.path]) { _, new in new })
        let message = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return message.isEmpty ? "设备已注册。" : message
    }

    private static func bundledAgent() throws -> URL {
        guard let agent = Bundle.main.url(forResource: "desk-agent", withExtension: nil) else {
            throw DeskError.response("当前构建缺少代理，请打开打包后的应用。")
        }
        return agent
    }

    /// Runs a child process to completion. Output goes to a private temporary file instead of a Pipe so a
    /// chatty child can never fill the ~64 KB pipe buffer and deadlock while we wait for it to exit.
    private static func run(executable: URL, arguments: [String], environment: [String: String] = [:],
                            input: Data? = nil) async throws -> Data {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appending(path: "desk-run-\(UUID().uuidString)")
        try manager.createDirectory(at: directory, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: directory) }
        let outputURL = directory.appending(path: "output")
        guard manager.createFile(atPath: outputURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw DeskError.response("无法创建进程输出文件。")
        }
        let output = try FileHandle(forWritingTo: outputURL)
        defer { try? output.close() }

        // Stdin also comes from a file: writing to a Pipe would raise SIGPIPE if the child exits early.
        let standardInput: FileHandle
        if let input {
            let inputURL = directory.appending(path: "input")
            guard manager.createFile(atPath: inputURL.path, contents: input, attributes: [.posixPermissions: 0o600]) else {
                throw DeskError.response("无法创建进程输入文件。")
            }
            standardInput = try FileHandle(forReadingFrom: inputURL)
        } else {
            standardInput = FileHandle.nullDevice
        }
        defer { if input != nil { try? standardInput.close() } }

        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DESK_") }
            .merging(environment) { _, new in new }
        process.standardInput = standardInput
        process.standardOutput = output
        process.standardError = output
        let status: Int32 = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { child in
                continuation.resume(returning: child.terminationStatus)
            }
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                continuation.resume(throwing: error)
            }
        }

        let reader = try FileHandle(forReadingFrom: outputURL)
        defer { try? reader.close() }
        let data = try reader.readToEnd() ?? Data()
        if status == 0 { return data }
        let message = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        throw DeskError.response(message.isEmpty ? "操作失败，请重试。" : message)
    }
}
