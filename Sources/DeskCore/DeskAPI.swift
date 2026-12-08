import Foundation

public struct DeskDevice: Decodable, Identifiable, Sendable {
    public enum Status: String, Decodable, Sendable {
        case ready, unavailable, offline
    }

    public let id: String
    public let name: String
    public let code: String?
    public let lastSeen: Double?
    public let status: Status
    public let occupied: Bool
    public let networkReady: Bool?
    public let statusDetail: String?

    public init(id: String, name: String, lastSeen: Double?, status: Status, occupied: Bool) {
        self.id = id
        self.name = name
        self.code = nil
        self.lastSeen = lastSeen
        self.status = status
        self.occupied = occupied
        self.networkReady = nil
        self.statusDetail = nil
    }
}

public struct DeskLocalDevice: Codable, Sendable {
    public let code: String
    public let statusDetail: String?
    public let healthReason: String?
}

public struct DeskAssistance: Codable, Sendable {
    public let code: String
    public let password: String
    public let expires: Double
}

public enum DeskHostIssue: String, Sendable {
    case network, capture, starting, stream
    case capturePermission = "capture-permission"
}

public struct DeskEnrollmentProfile: Codable, Sendable {
    public let server: String
    public let invitation: String
    public let expires: Double
    public var deployment: Bool? = nil

    public init(server: String, invitation: String, expires: Double) {
        self.server = server
        self.invitation = invitation
        self.expires = expires
    }
}

public struct DeskLease: Decodable, Sendable {
    public let lease: String
    public let address: String
    public let pin: String?
    public let deviceID: String?
}

public struct NetworkIdentity: Decodable, Sendable {
    public let server: String
    public let tag: String
}

public struct NetworkTicket: Decodable, Sendable {
    public let server: String
    public let key: String
}

public struct PairingJob: Decodable, Sendable {
    public let lease: String
    public let source: String
    public let pin: String
}

public enum NetworkRole: String, Sendable { case controller, host }

public struct DeskControllerProfile: Decodable, Sendable {
    public let server: String
    public let key: String
}

public struct DeskControllerRequest: Decodable, Sendable {
    public let code: String
    public let expires: Double
}

public struct DeskDeviceRegistration: Codable, Sendable {
    public enum State: String, Codable, Sendable { case pending, approved, expired }

    public let state: State
    public let id: String?
    public let code: String?
    public let expires: Double?

    public init(state: State, id: String?) {
        self.state = state
        self.id = id
        code = nil
        expires = nil
    }
}

public enum DeskError: LocalizedError {
    case invalidServer
    case invalidAddress
    case unauthorized(String)
    case response(String, status: Int? = nil)

    public var errorDescription: String? {
        switch self {
        case .invalidServer: "请输入 HTTPS 管理地址。本机调试可以使用 http://127.0.0.1:8787。"
        case .invalidAddress: "设备没有可用的私网 IPv4 地址。"
        case .unauthorized(let message), .response(let message, _): message
        }
    }
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

public struct DeskAPI: Sendable {
    private static let session: URLSession = {
        let settings = URLSessionConfiguration.ephemeral
        settings.timeoutIntervalForRequest = 5
        settings.timeoutIntervalForResource = 8
        return URLSession(configuration: settings, delegate: NoRedirects(), delegateQueue: nil)
    }()

    private let baseURL: URL
    private let key: String

    public init(server: String, key: String = "") throws {
        guard let parts = URLComponents(string: server), let host = parts.host, !host.isEmpty,
              parts.scheme == "https" || (parts.scheme == "http" && host == "127.0.0.1"),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/", let baseURL = parts.url else {
            throw DeskError.invalidServer
        }
        self.baseURL = baseURL
        self.key = key
    }

    public func devices() async throws -> [DeskDevice] {
        try await request("v1/devices")
    }

    public func usesManagedNetwork() async throws -> Bool {
        do {
            let response: NetworkStatus = try await request("v1/network")
            return response.managed
        } catch DeskError.response(_, status: 404) {
            return false
        }
    }

    public func networkIdentity(role: NetworkRole) async throws -> NetworkIdentity {
        try await request("v1/network/\(role.rawValue)")
    }

    public func redeemControllerInvitation(_ invitation: String) async throws {
        let _: Enrollment = try await request("v1/controller-enroll", method: "POST", body: ["invitation": invitation])
    }

    public func networkTicket(role: NetworkRole) async throws -> NetworkTicket {
        try await request("v1/network/\(role.rawValue)", method: "POST")
    }

    public func pendingPairing() async throws -> PairingJob? {
        let response: PairingQueue = try await request("v1/pairing")
        return response.job
    }

    public func completePairing(lease: String) async throws {
        guard let id = UUID(uuidString: lease) else { throw DeskError.response("会话标识无效。") }
        let _: OK = try await request("v1/sessions/\(id.uuidString.lowercased())/pairing-complete", method: "POST")
    }

    public func checkHealth() async throws {
        let response: OK = try await request("healthz")
        if !response.ok { throw DeskError.response("管理服务尚未就绪。") }
    }

    public func requestController(name: String) async throws -> DeskControllerRequest {
        try await request("v1/controller-request", method: "POST", body: ["name": name])
    }

    public func isControllerApproved() async throws -> Bool {
        let result: ControllerStatus = try await request("v1/controller-request")
        return result.state == "approved"
    }

    public func approvalURL(code: String) -> URL {
        approvalPage(fragment: "approve=\(code)")
    }

    public func deviceApprovalURL(code: String) -> URL {
        approvalPage(fragment: "device-approve=\(code)")
    }

    private func approvalPage(fragment: String) -> URL {
        let page = baseURL.appending(path: "admin")
        var parts = URLComponents(url: page, resolvingAgainstBaseURL: false)
        parts?.fragment = fragment
        return parts?.url ?? page
    }

    public func enroll(invitation: String, credential: String, name: String, address: String?, id: String? = nil) async throws -> String {
        var fields = ["invitation": invitation, "credential": credential, "name": name]
        fields["address"] = address
        fields["id"] = id
        let result: Enrollment = try await request("v1/enroll", method: "POST", body: fields)
        return result.id
    }

    public func deploy(invitation: String, credential: String, controllerKey: String, id: String, name: String) async throws -> String {
        let response: Enrollment = try await request("v1/deploy", method: "POST", body: [
            "invitation": invitation, "credential": credential, "controllerKey": controllerKey, "id": id, "name": name,
        ])
        return response.id
    }

    public func requestDeviceRegistration(id: String, name: String) async throws -> DeskDeviceRegistration {
        try await request("v1/device-request", method: "POST", body: ["id": id, "name": name])
    }

    public func deviceRegistration() async throws -> DeskDeviceRegistration {
        try await request("v1/device-request")
    }

    public func heartbeat(ready: Bool, address: String?, issue: DeskHostIssue? = nil) async throws {
        let value: any Sendable = address.map { $0 as any Sendable } ?? NSNull()
        var body: [String: any Sendable] = ["ready": ready, "address": value]
        if let issue { body["healthReason"] = issue.rawValue }
        let _: OK = try await request("v1/heartbeat", method: "POST", body: body)
    }

    public func acquire(deviceID: String) async throws -> DeskLease {
        guard let uuid = UUID(uuidString: deviceID) else { throw DeskError.response("设备标识无效。") }
        return try await request("v1/devices/\(uuid.uuidString.lowercased())/session", method: "POST")
    }

    public func localDeviceCode() async throws -> String {
        try await localDevice().code
    }

    public func localDevice() async throws -> DeskLocalDevice {
        try await request("v1/local-device")
    }

    public func generateConnectionPassword() async throws -> String {
        struct Result: Decodable { let password: String }
        let result: Result = try await request("v1/connection-password", method: "POST")
        return result.password
    }

    public func generateAssistance() async throws -> DeskAssistance {
        try await request("v1/assistance-password", method: "POST")
    }

    public func acquire(code: String, password: String) async throws -> DeskLease {
        try await request("v1/direct-session", method: "POST", body: ["code": code, "password": password])
    }

    public func renew(_ lease: String) async throws {
        let _: OK = try await request("v1/sessions/\(lease)", method: "PATCH")
    }

    public func release(_ lease: String) async throws {
        let _: OK = try await request("v1/sessions/\(lease)", method: "DELETE")
    }

    public static func sunshineReady() async -> Bool {
        guard let url = URL(string: "http://127.0.0.1:47989/serverinfo") else { return false }
        var request = URLRequest(url: url)
        request.timeoutInterval = 2
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let xml = String(data: data, encoding: .utf8) else { return false }
        return xml.contains("<hostname>") && xml.contains("<appversion>")
    }

    private func request<T: Decodable>(
        _ path: String, method: String = "GET", body: [String: any Sendable]? = nil
    ) async throws -> T {
        var request = URLRequest(url: baseURL.appending(path: path))
        request.httpMethod = method
        if !key.isEmpty { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await Self.session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw DeskError.response("无法读取服务响应。") }
        let decoder = JSONDecoder()
        guard (200..<300).contains(http.statusCode) else {
            let message = (try? decoder.decode(ServerMessage.self, from: data))?.message
                ?? "服务请求失败（\(http.statusCode)）。"
            if http.statusCode == 401 { throw DeskError.unauthorized(message) }
            throw DeskError.response(message, status: http.statusCode)
        }
        return try decoder.decode(T.self, from: data)
    }
}

private struct Enrollment: Decodable { let id: String }
private struct NetworkStatus: Decodable { let managed: Bool }
private struct PairingQueue: Decodable { let job: PairingJob? }
private struct ControllerStatus: Decodable { let state: String }
private struct OK: Decodable { let ok: Bool }
private struct ServerMessage: Decodable { let message: String }

public func isPrivateIPv4(_ address: String) -> Bool {
    let parts = address.split(separator: ".", omittingEmptySubsequences: false)
    let octets = parts.compactMap { UInt8($0) }
    guard parts.count == 4, octets.count == 4,
          octets.map(String.init).joined(separator: ".") == address else { return false }
    return octets[0] == 10 ||
        (octets[0] == 100 && (64...127).contains(octets[1])) ||
        (octets[0] == 172 && (16...31).contains(octets[1])) ||
        (octets[0] == 192 && octets[1] == 168)
}

public func isTailnetIPv4(_ address: String) -> Bool {
    guard isPrivateIPv4(address), address.hasPrefix("100.") else { return false }
    return true
}

public enum StreamQuality: String, CaseIterable, Identifiable, Sendable {
    case ultra = "4K 60 FPS"
    case high = "1440p 60 FPS"
    case standard = "1080p 60 FPS"

    public var id: Self { self }

    public func arguments(address: String) throws -> [String] {
        guard isPrivateIPv4(address) else { throw DeskError.invalidAddress }
        let resolution: String
        let bitrate: String
        switch self {
        case .ultra: (resolution, bitrate) = ("3840x2160", "40000")
        case .high: (resolution, bitrate) = ("2560x1440", "25000")
        case .standard: (resolution, bitrate) = ("1920x1080", "15000")
        }
        return ["stream", address, "Desktop", "--resolution", resolution, "--fps", "60",
                "--bitrate", bitrate, "--display-mode", "windowed", "--absolute-mouse", "--no-game-optimization"]
    }
}
