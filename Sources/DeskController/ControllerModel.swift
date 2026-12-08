import DeskCore
import Foundation
import Security
import SwiftUI

struct ControllerSettings: Equatable {
    let server: String
    let key: String

    static func load() -> Self? {
        let environment = ProcessInfo.processInfo.environment
        if let server = environment["DESK_SERVER"], let key = environment["DESK_OPERATOR_KEY"] {
            return Self(server: server, key: key)
        }
        guard let server = UserDefaults.standard.string(forKey: "server") else { return nil }
        var query: [String: Any] = keychainQuery
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data, let key = String(data: data, encoding: .utf8) else { return nil }
        return Self(server: server, key: key)
    }

    func save() throws {
        let data = Data(key.utf8)
        let query = Self.keychainQuery
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item: [String: Any] = query
            item[kSecValueData as String] = data
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw Self.keychainError }
        } else if status != errSecSuccess {
            throw Self.keychainError
        }
        UserDefaults.standard.set(server, forKey: "server")
    }

    private static let keychainQuery: [String: String] = [
        kSecClass as String: kSecClassGenericPassword as String,
        kSecAttrService as String: "DeskRemote.Controller",
        kSecAttrAccount as String: "operator",
    ]

    private static let keychainError = DeskError.response("无法把访问密钥保存到 macOS 钥匙串。")
}

@MainActor
@Observable
final class ControllerModel {
    private(set) var settings: ControllerSettings?
    private(set) var devices: [DeskDevice] = []
    private(set) var monitorError: String?
    private(set) var loading = false
    private(set) var loaded = false
    private(set) var activeDevice: String?
    private(set) var busy = false
    private(set) var connectionStage: String?
    var sessionError: String?

    @ObservationIgnored private var player: Process?
    @ObservationIgnored private var renewal: Task<Void, Never>?

    init(settings: ControllerSettings? = ControllerSettings.load()) {
        self.settings = settings
    }

    func installControllerProfile(_ url: URL) async {
        let marker = "provisioningController"
        do {
            let profile = try JSONDecoder().decode(DeskEnrollmentProfile.self, from: Data(contentsOf: url))
            let settings: ControllerSettings
            if let saved = self.settings ?? ControllerSettings.load() {
                guard saved.server == profile.server, UserDefaults.standard.bool(forKey: marker) else { return }
                settings = saved
            } else {
                settings = ControllerSettings(server: profile.server, key: [UUID(), UUID()].map(\.uuidString).joined())
                try settings.save()
                UserDefaults.standard.set(true, forKey: marker)
            }
            let api = try DeskAPI(server: settings.server, key: settings.key)
            try await api.redeemControllerInvitation(profile.invitation)
            try await configure(settings)
            UserDefaults.standard.removeObject(forKey: marker)
            if try await api.usesManagedNetwork() { _ = try await ManagedNetwork.connect(api: api, role: .controller) }
        } catch {
            guard !Task.isCancelled else { return }
            sessionError = error.localizedDescription
        }
    }

    func activateLocalIdentity(_ settings: ControllerSettings) async throws {
        guard self.settings != settings else { return }
        try Task.checkCancellation()
        try settings.save()
        self.settings = settings
        devices = []
        loaded = false
        monitorError = nil
        await refresh()
    }

    func configure(_ settings: ControllerSettings) async throws {
        let api = try DeskAPI(server: settings.server, key: settings.key)
        let initialDevices = try await api.devices()
        try Task.checkCancellation()
        try settings.save()
        self.settings = settings
        devices = initialDevices
        loaded = true
        monitorError = nil
    }

    func refresh() async {
        guard !loading, let settings else { return }
        loading = true
        defer { loading = false }
        do {
            let api = try DeskAPI(server: settings.server, key: settings.key)
            let latest = try await api.devices()
            guard !Task.isCancelled, self.settings == settings else { return }
            devices = latest
            loaded = true
            monitorError = nil
        } catch {
            guard !Task.isCancelled, self.settings == settings else { return }
            monitorError = error.localizedDescription
        }
    }

    func connect(_ device: DeskDevice, quality: StreamQuality) async {
        await startConnection(quality: quality, deviceID: device.id) { api in
            try await api.acquire(deviceID: device.id)
        }
    }

    func connect(code: String, password: String, quality: StreamQuality) async {
        await startConnection(quality: quality) { api in
            try await api.acquire(code: code, password: password)
        }
    }

    private func startConnection(quality: StreamQuality, deviceID: String? = nil,
                                 acquire: (DeskAPI) async throws -> DeskLease) async {
        guard !busy, activeDevice == nil, monitorError == nil, let settings else { return }
        busy = true
        sessionError = nil
        connectionStage = "准备连接"
        defer {
            connectionStage = nil
            busy = false
        }
        do {
            let executable = try findPlayer()
            let api = try DeskAPI(server: settings.server, key: settings.key)
            if try await api.usesManagedNetwork() {
                connectionStage = "建立组网通道"
                _ = try await ManagedNetwork.connect(api: api, role: .controller)
            }
            connectionStage = "验证设备访问权限"
            let session = try await acquire(api)
            do {
                if let pin = session.pin {
                    connectionStage = "正在配对"
                    try await pair(executable: executable, address: session.address, pin: pin)
                    try await api.completePairing(lease: session.lease)
                }
                connectionStage = "正在打开远程画面"
                let process = Process()
                process.executableURL = executable
                process.arguments = try quality.arguments(address: session.address)
                process.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DESK_") }
                process.terminationHandler = { [weak self] finished in
                    let failed = finished.terminationReason == .exit && finished.terminationStatus != 0
                    Task { @MainActor in
                        await self?.finished(api: api, lease: session.lease, failed: failed)
                    }
                }
                try process.run()
                player = process
                activeDevice = session.deviceID ?? deviceID
                keepAlive(api: api, lease: session.lease)
            } catch {
                try? await api.release(session.lease)
                throw error
            }
        } catch {
            sessionError = error.localizedDescription
            await refresh()
        }
    }

    private func pair(executable: URL, address: String, pin: String) async throws {
        guard isTailnetIPv4(address), pin.utf8.count == 4, pin.utf8.allSatisfy({ (48...57).contains($0) }) else {
            throw DeskError.response("管理服务返回了无效的配对信息。")
        }
        if (try? await MacTools.run(executable, ["list", address], timeout: 10))?.status == 0 { return }
        let result = try await MacTools.run(executable, ["pair", address, "--pin", pin], timeout: 25)
        if result.status == 0 { return }
        guard (try? await MacTools.run(executable, ["list", address], timeout: 6))?.status == 0 else {
            throw DeskError.response("自动配对失败。请确认被控 Mac 的串流权限和组网状态。")
        }
    }

    func disconnect() {
        if let player, player.isRunning { player.terminate() }
    }

    private func keepAlive(api: DeskAPI, lease: String) {
        renewal = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(12))
                    try await api.renew(lease)
                } catch {
                    guard !Task.isCancelled else { return }
                    self?.sessionError = "无法续订远控会话，已断开。\(error.localizedDescription)"
                    self?.disconnect()
                    return
                }
            }
        }
    }

    private func finished(api: DeskAPI, lease: String, failed: Bool) async {
        renewal?.cancel()
        renewal = nil
        if failed {
            sessionError = "远控画面已退出。请检查被控设备状态后重试。"
        }
        try? await api.release(lease)
        player = nil
        activeDevice = nil
        await refresh()
    }

    private func findPlayer() throws -> URL {
        guard let executable = MacTools.application("Moonlight") else {
            throw DeskError.response("缺少串流播放器，请使用包含 Moonlight 的 Desk Remote 安装包。")
        }
        return executable
    }
}
