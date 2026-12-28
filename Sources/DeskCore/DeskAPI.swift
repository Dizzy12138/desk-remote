import CryptoKit
import Foundation
import Security

public enum DeskClientInfo {
    #if DESK_RTC2 && os(macOS)
    public static let version = "2.0.0"
    #else
    public static let version = "1.0.1"
    #endif
    #if os(iOS)
    public static let platform = "ios"
    #else
    public static let platform = "macos"
    #endif
    public static let bundleIdentifier = "com.deskremote.app"
}

public struct DeskDisplayInfo: Codable, Equatable, Identifiable, Sendable {
    public let index: Int
    public let name: String?
    public let width: Int
    public let height: Int
    public let primary: Bool?

    public var id: Int { index }

    public init(index: Int, name: String? = nil, width: Int, height: Int, primary: Bool? = nil) {
        self.index = index
        self.name = name
        self.width = width
        self.height = height
        self.primary = primary
    }

    public var displayName: String {
        let base = (name?.isEmpty == false) ? name! : "显示器 \(index + 1)"
        return "\(base) (\(width)×\(height)\(primary == true ? " · 主屏" : ""))"
    }
}

public struct DeskSessionCapabilities: Codable, Equatable, Sendable {
    public let clipboard: Bool
    public let fileTransfer: Bool
    public let maxFileTransferMb: Int
    /// Organization allows the host privacy screen and local input blocking. Older servers omit the key and do
    /// not implement session controls at all, so a missing key means "unavailable".
    public let privacyScreen: Bool
    /// Organization allows lock-now and lock-on-disconnect (missing on older servers: unavailable).
    public let remoteLock: Bool
    /// Server-advertised capabilities. The client never falls back to server payload transfers.
    public let directOnly: Bool
    public let relayAllowed: Bool
    public let resumableUpload: Bool

    public init(clipboard: Bool, fileTransfer: Bool, maxFileTransferMb: Int, privacyScreen: Bool = false,
                remoteLock: Bool = false, resumableUpload: Bool = false) {
        self.directOnly = true
        self.relayAllowed = false
        self.clipboard = clipboard
        self.fileTransfer = fileTransfer
        self.maxFileTransferMb = maxFileTransferMb
        self.privacyScreen = privacyScreen
        self.remoteLock = remoteLock
        self.resumableUpload = resumableUpload
    }

    private enum CodingKeys: String, CodingKey {
        case clipboard, fileTransfer, maxFileTransferMb, privacyScreen, remoteLock, resumableUpload, directOnly, relayAllowed
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        directOnly = try container.decodeIfPresent(Bool.self, forKey: .directOnly) ?? false
        relayAllowed = try container.decodeIfPresent(Bool.self, forKey: .relayAllowed) ?? true
        clipboard = try container.decodeIfPresent(Bool.self, forKey: .clipboard) ?? false
        fileTransfer = try container.decodeIfPresent(Bool.self, forKey: .fileTransfer) ?? false
        maxFileTransferMb = try container.decodeIfPresent(Int.self, forKey: .maxFileTransferMb) ?? 50
        privacyScreen = try container.decodeIfPresent(Bool.self, forKey: .privacyScreen) ?? false
        remoteLock = try container.decodeIfPresent(Bool.self, forKey: .remoteLock) ?? false
        resumableUpload = try container.decodeIfPresent(Bool.self, forKey: .resumableUpload) ?? false
    }
}

public struct DeskClipboardState: Decodable, Sendable {
    public let sequence: Int
    public let direction: String?
    public let text: String?
    public let unchanged: Bool?
}

public struct DeskTransferredFile: Decodable, Identifiable, Sendable {
    public let id: String
    public let direction: String
    public let name: String
    public let size: Int
    public let sha256: String
    public let createdAt: Double
}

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
    public let unattended: Bool?
    public let displays: [DeskDisplayInfo]?

    public init(id: String, name: String, lastSeen: Double?, status: Status, occupied: Bool) {
        self.id = id
        self.name = name
        self.code = nil
        self.lastSeen = lastSeen
        self.status = status
        self.occupied = occupied
        self.networkReady = nil
        self.statusDetail = nil
        self.unattended = nil
        self.displays = nil
    }
}

public struct DeskHostSession: Codable, Equatable, Sendable {
    public let rtc: Bool?
    /// Address discovery servers chosen by the coordinator (2.0 sessions).
    public let stun: [String]?
    public let controllerID: String?
    public let rtcFileMB: Int?
    public let lease: String
    public let controllerName: String
    public let controllerOrgName: String
    public let controllerAddress: String?
    public let directOnly: Bool?
    public let external: Bool
    public let method: String
    public let expires: Double?
    public let startedAt: Double?
    public let displayIndex: Int?
    /// Privacy screen / input blocking / lock-on-end state; always complete on servers with session controls.
    public let controls: DeskSessionControls?
    /// Token the controller presents to this host's mesh file port; nil refuses every peer-to-peer request.
    public let transfer: DeskHostTransfer?

    /// Controller this Mac's user may choose to always allow. One-time assistance and other organizations never qualify.
    public var trustableController: String? {
        guard !external, method == "assigned" || method == "password",
              let controllerID, !controllerID.isEmpty else { return nil }
        return controllerID
    }

    public var displayCaller: String {
        if controllerOrgName.isEmpty { return controllerName }
        return "\(controllerOrgName) · \(controllerName)"
    }
}

public struct DeskLocalDevice: Codable, Equatable, Sendable {
    public let code: String
    public let statusDetail: String?
    public let healthReason: String?
    public let pendingSession: DeskHostSession?
    public let activeSession: DeskHostSession?
}

public struct DeskAssistance: Codable, Sendable {
    public let code: String
    public let password: String
    public let expires: Double
}

public enum DeskHostIssue: String, Sendable {
    case network, capture, starting, stream
    case receiveDisabled = "receive-disabled"
    case capturePermission = "capture-permission"
    case accessibilityPermission = "accessibility-permission"
}

public struct DeskEnrollmentProfile: Codable, Sendable {
    public let server: String
    public let invitation: String
    public let expires: Double
    public var deployment: Bool? = nil
    public var hostOnly: Bool? = nil

    public init(server: String, invitation: String, expires: Double, deployment: Bool? = nil, hostOnly: Bool? = nil) {
        self.server = server
        self.invitation = invitation
        self.expires = expires
        self.deployment = deployment
        self.hostOnly = hostOnly
    }
}

public struct DeskEnrollmentLink: Equatable, Sendable {
    public enum Mode: String, Codable, Sendable {
        case invite, deploy, controller
    }

    public let server: String
    public let ticket: String
    public let mode: Mode

    public init(server: String, ticket: String, mode: Mode = .invite) throws {
        _ = try DeskAPI(server: server)
        guard Self.isValidTicket(ticket) else {
            throw DeskError.response("登记链接中的票据无效。")
        }
        self.server = server.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        self.ticket = ticket
        self.mode = mode
    }

    public init(url: URL) throws {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "deskremote",
              components.host?.lowercased() == "enroll" else {
            throw DeskError.response("无法识别的 Desk Remote 登记链接。")
        }
        let items = components.queryItems ?? []
        func value(_ name: String) -> String? { items.first(where: { $0.name == name })?.value }
        guard let rawServer = value("server"), let rawTicket = value("ticket") else {
            throw DeskError.response("登记链接缺少服务地址或票据。")
        }
        let mode = Mode(rawValue: value("mode") ?? "invite") ?? .invite
        try self.init(server: rawServer, ticket: rawTicket, mode: mode)
    }

    public init(string: String) throws {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed) else {
            throw DeskError.response("请输入有效的 deskremote://enroll 登记链接。")
        }
        try self.init(url: url)
    }

    public var url: URL {
        var components = URLComponents()
        components.scheme = "deskremote"
        components.host = "enroll"
        components.queryItems = [
            URLQueryItem(name: "server", value: server),
            URLQueryItem(name: "ticket", value: ticket),
            URLQueryItem(name: "mode", value: mode.rawValue),
        ]
        return components.url!
    }

    public var profile: DeskEnrollmentProfile {
        DeskEnrollmentProfile(
            server: server,
            invitation: ticket,
            expires: Date().timeIntervalSince1970 * 1000 + 3_600_000,
            deployment: mode == .deploy ? true : nil,
            hostOnly: mode == .deploy ? true : nil
        )
    }

    private static func isValidTicket(_ value: String) -> Bool {
        guard (32...128).contains(value.utf8.count) else { return false }
        return value.utf8.allSatisfy { byte in
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || byte == 45 || byte == 95
        }
    }
}

public struct DeskManagedPolicy: Equatable, Sendable {
    public let server: String?
    public let ticket: String?
    public let mode: DeskEnrollmentLink.Mode
    public let updateURL: String?
    public let disableAutoUpdate: Bool

    public static func current() -> Self {
        #if DESK_RTC_LAB
        return Self(server: nil, ticket: nil, mode: .deploy, updateURL: nil, disableAutoUpdate: true)
        #else
        var values: [String: Any] = [:]
        let managedPlist = URL(fileURLWithPath: "/Library/Managed Preferences/com.deskremote.plist")
        if let dict = NSDictionary(contentsOf: managedPlist) as? [String: Any] {
            values.merge(dict) { _, new in new }
        }
        if let defaults = UserDefaults(suiteName: "com.deskremote") {
            for key in ["Server", "Ticket", "Mode", "UpdateURL", "DisableAutoUpdate"] {
                if let object = defaults.object(forKey: key) { values[key] = object }
            }
        }
        let systemProfile = URL(fileURLWithPath: "/Library/Application Support/DeskRemote/enrollment.json")
        if values["Ticket"] == nil,
           let data = try? Data(contentsOf: systemProfile),
           let profile = try? JSONDecoder().decode(DeskEnrollmentProfile.self, from: data) {
            values["Server"] = values["Server"] ?? profile.server
            values["Ticket"] = profile.invitation
            values["Mode"] = profile.deployment == true ? "deploy" : "invite"
        }
        let mode = (values["Mode"] as? String).flatMap(DeskEnrollmentLink.Mode.init(rawValue:)) ?? .deploy
        return Self(
            server: (values["Server"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            ticket: (values["Ticket"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            mode: mode,
            updateURL: (values["UpdateURL"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            disableAutoUpdate: (values["DisableAutoUpdate"] as? Bool) == true
        )
        #endif
    }

    public var enrollmentLink: DeskEnrollmentLink? {
        guard let server, !server.isEmpty, let ticket, !ticket.isEmpty else { return nil }
        return try? DeskEnrollmentLink(server: server, ticket: ticket, mode: mode)
    }
}

public struct DeskUpdateStatus: Decodable, Equatable, Sendable {
    public let enabled: Bool
    public let latestVersion: String
    public let minVersion: String
    public let updateAvailable: Bool
    public let forceUpdate: Bool
    public let downloadUrl: String?
    public let feedUrl: String?
    public let notes: String?
}

public struct DeskLease: Decodable, Sendable {
    public let rtc: Bool?
    /// Address discovery servers chosen by the coordinator (2.0 sessions).
    public let stun: [String]?
    public let rtcFileMB: Int?
    public let lease: String
    public let state: String?
    public let address: String?
    public let pin: String?
    public let deviceID: String?
    public let expires: Double?
    public let displayIndex: Int?
    public let displays: [DeskDisplayInfo]?
    public let capabilities: DeskSessionCapabilities?
    /// Server-negotiated stream profiles (absent on older servers).
    public let stream: DeskStreamNegotiation?
    /// Current session controls (active sessions on servers with session controls).
    public let controls: DeskSessionControls?
    /// Last mesh path the controller reported: `direct`, `relay` or `local`.
    public let streamPath: String?
    /// Host mesh file port for peer-to-peer session files; nil disables file transfer.
    public let p2p: DeskPeerEndpoint?

    public var isPending: Bool { state == "pending" }

    /// Fail closed on old deployments which may silently allow relays.
    public func requireDirectPolicy() throws {
        guard capabilities?.directOnly == true, capabilities?.relayAllowed == false, stream?.directOnly == true else {
            throw DeskError.response("协调服务尚未启用仅直连模式，请升级服务后再连接。")
        }
    }
}

/// One rung of the stream quality ladder negotiated by the server.
public struct DeskStreamProfile: Codable, Equatable, Sendable {
    public let tier: String
    public let width: Int
    public let height: Int
    public let fps: Int
    public let codec: String
    public let bitrateKbps: Int

    public init(tier: String, width: Int, height: Int, fps: Int, codec: String, bitrateKbps: Int) {
        self.tier = tier
        self.width = width
        self.height = height
        self.fps = fps
        self.codec = codec
        self.bitrateKbps = bitrateKbps
    }
}

/// Profiles for a direct (peer-to-peer) path and for a relayed (DERP) path.
public struct DeskStreamNegotiation: Codable, Equatable, Sendable {
    public struct Ladder: Codable, Equatable, Sendable {
        public let direct: [DeskStreamProfile]
        public init(direct: [DeskStreamProfile]) { self.direct = direct }
    }
    public let quality: String
    public let codec: String
    public let directOnly: Bool?
    public let direct: DeskStreamProfile
    public let relay: DeskStreamProfile
    public let ladder: Ladder?

    public init(quality: String, codec: String, direct: DeskStreamProfile, relay: DeskStreamProfile,
                ladder: Ladder? = nil) {
        self.quality = quality
        self.codec = codec
        self.directOnly = true
        self.direct = direct
        self.relay = relay
        self.ladder = ladder
    }

    /// Only follow an adjacent, strictly cheaper step on the current server's direct ladder.
    /// A changed display or codec invalidates a recommendation from the previous stream.
    public func lowerDirectProfile(after current: DeskStreamProfile) -> DeskStreamProfile? {
        let tiers = ["2160p60", "1440p60", "1080p60", "1080p30"]
        guard quality == "auto", directOnly == true, let steps = ladder?.direct,
              steps.count <= tiers.count, steps.first == direct, current.codec == codec,
              let index = steps.firstIndex(of: current), steps.indices.contains(index + 1),
              let rank = tiers.firstIndex(of: current.tier) else { return nil }
        let next = steps[index + 1]
        guard tiers.firstIndex(of: next.tier) == rank + 1,
              next.codec == codec, next.width > 0, next.height > 0,
              next.width <= current.width, next.height <= current.height,
              next.fps == (next.tier == "1080p30" ? 30 : 60), next.fps <= current.fps,
              next.height < current.height || next.fps < current.fps,
              next.bitrateKbps > 0, next.bitrateKbps < current.bitrateKbps else { return nil }
        return next
    }
}

/// Result of `tailscale ping`: whether traffic flows peer-to-peer, the DERP region when relayed, and latency.
public struct DeskNetworkPath: Equatable, Sendable {
    public let direct: Bool
    public let relay: String?
    public let latencyMs: Int?

    public init(direct: Bool, relay: String?, latencyMs: Int?) {
        self.direct = direct
        self.relay = relay
        self.latencyMs = latencyMs
    }

    /// Parses lines such as `pong from host (100.64.0.5) via DERP(sha) in 48ms` or
    /// `pong from host (100.64.0.5) via 203.0.113.9:41641 in 7ms`; the last pong wins.
    public static func parse(_ output: String, target: String? = nil, exitStatus: Int32 = 0) -> DeskNetworkPath {
        let unknown = DeskNetworkPath(direct: false, relay: nil, latencyMs: nil)
        guard let pong = output.split(whereSeparator: \.isNewline).last, pong.hasPrefix("pong from "),
              let separator = pong.range(of: " via ", options: .backwards) else { return unknown }
        let source = pong[..<separator.lowerBound]
        if let target, source != "pong from \(target)" {
            guard let start = source.lastIndex(of: "("), source.hasSuffix(")") else { return unknown }
            let identity = source[source.index(after: start)...].dropLast().split(separator: ",")
            guard identity.first == Substring(target) else { return unknown }
        }
        let route = pong[separator.upperBound...].split(separator: " ")
        guard route.count == 3, route[1] == "in", route[2].hasSuffix("s") else { return unknown }
        // The Go client formats a rounded duration as 0s, 7ms, 1.2s, etc.
        let milliseconds = route[2].hasSuffix("ms")
        guard let number = Double(route[2].dropLast(milliseconds ? 2 : 1)),
              (0...60000).contains(number * (milliseconds ? 1 : 1000)) else { return unknown }
        let latency = Int((number * (milliseconds ? 1 : 1000)).rounded())
        let via = route[0]
        if via.hasPrefix("DERP("), via.hasSuffix(")") {
            return DeskNetworkPath(direct: false, relay: String(via.dropFirst(5).dropLast()), latencyMs: latency)
        }
        // Only a successful ping to a numeric UDP endpoint proves a peer path. Peer relays,
        // version-dependent labels and partial output must never be interpreted as direct.
        guard exitStatus == 0, let split = via.lastIndex(of: ":"),
              let port = UInt16(via[via.index(after: split)...]), port > 0 else { return unknown }
        let host = via[..<split]
        if host.hasPrefix("["), host.hasSuffix("]") {
            var ip = in6_addr()
            guard inet_pton(AF_INET6, String(host.dropFirst().dropLast()), &ip) == 1,
                  withUnsafeBytes(of: ip, { $0.contains { $0 != 0 } }) else { return unknown }
        } else {
            var ip = in_addr()
            guard inet_pton(AF_INET, String(host), &ip) == 1, ip.s_addr != 0 else { return unknown }
        }
        return DeskNetworkPath(direct: true, relay: nil, latencyMs: latency)
    }

    public func requireDirect() throws {
        guard direct, relay == nil else {
            throw DeskError.directPathRequired("无法确认两台设备之间的直连路径（\(summary)）。本版本不使用中继，请检查两端的网络和 UDP 连通性后重试。")
        }
    }

    public var summary: String {
        let route = direct ? "直连" : relay.map { "中继 \($0)" } ?? "路径未知"
        return latencyMs.map { "\(route) \($0) ms" } ?? route
    }
}

public struct DeskDeployResult: Decodable, Sendable {
    public let id: String
    public let hostOnly: Bool?
}

public struct NetworkIdentity: Decodable, Sendable {
    public let server: String
    public let tag: String
}

public struct NetworkTicket: Decodable, Sendable {
    public let server: String
    public let key: String
}

public struct PairingJob: Decodable, Equatable, Sendable {
    public let lease: String
    public let source: String
    public let pin: String
    public let expires: Double?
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

public struct DeskAuthOptions: Decodable, Equatable, Sendable {
    public let allowSelfSignup: Bool
    public let emailPassword: Bool
    public let phonePassword: Bool
    public let smsEnabled: Bool
    public let emailCodeRequired: Bool?
    public let smsProvider: String?
}

public struct DeskDirectUser: Decodable, Equatable, Sendable {
    public let id: String
    public let email: String?
    public let phone: String?
    public let name: String
    public let role: String

    public var displayAccount: String {
        if let phone, !phone.isEmpty { return phone }
        if let email, !email.isEmpty { return email }
        return name
    }
}

public struct DeskDirectOrganization: Decodable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let slug: String
}

public struct DeskProvisionedController: Decodable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let key: String
    public let server: String
}

public struct DeskHostEnrollmentTicket: Decodable, Equatable, Sendable {
    public let ticket: String
    public let link: String
    public let expires: Double
    public let server: String
}

public struct DeskDirectAuthResult: Decodable, Sendable {
    public let restricted: Bool?
    public let user: DeskDirectUser
    public let organization: DeskDirectOrganization
    public let controller: DeskProvisionedController?
    public let hostEnrollment: DeskHostEnrollmentTicket?
}

public enum DeskError: LocalizedError {
    case invalidServer
    case invalidAddress
    case unauthorized(String)
    case totpRequired(String)
    case multipleOrganizations(String)
    case upgradeRequired(String)
    case response(String, status: Int? = nil)
    /// No direct path between the two devices: the server answered 409 DIRECT_REQUIRED, or the local
    /// direct-path probe failed. Clients offer a network check (see `DirectPathDiagnosis`).
    case directPathRequired(String)

    public var errorDescription: String? {
        switch self {
        case .invalidServer: "请输入 HTTPS 管理地址。本机调试可以使用 http://127.0.0.1:8787。"
        case .invalidAddress: "设备没有可用的私网 IPv4 地址。"
        case .unauthorized(let message),
             .totpRequired(let message),
             .multipleOrganizations(let message),
             .upgradeRequired(let message),
             .response(let message, _),
             .directPathRequired(let message):
            message
        }
    }

    /// True for errors that mean "no direct path could be established".
    public var isDirectPathFailure: Bool {
        if case .directPathRequired = self { return true }
        return false
    }
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        evaluateChallenge(challenge, completionHandler: completionHandler)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        evaluateChallenge(challenge, completionHandler: completionHandler)
    }

    private func evaluateChallenge(
        _ challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust,
              DeskAPI.pinnedBootstrapHosts.contains(challenge.protectionSpace.host.lowercased()),
              let chain = SecTrustCopyCertificateChain(trust),
              CFArrayGetCount(chain) > 0,
              let rawLeaf = CFArrayGetValueAtIndex(chain, 0) else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        let leaf = Unmanaged<SecCertificate>.fromOpaque(rawLeaf).takeUnretainedValue()
        let der = SecCertificateCopyData(leaf) as Data
        let certDigest = SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
        var pubKeyMatches = false
        if let pubKey = SecCertificateCopyKey(leaf),
           let pubData = SecKeyCopyExternalRepresentation(pubKey, nil) as Data? {
            let keyDigest = SHA256.hash(data: pubData).map { String(format: "%02x", $0) }.joined()
            pubKeyMatches = (keyDigest == DeskAPI.pinnedBootstrapPublicKeySHA256)
        }
        if certDigest == DeskAPI.pinnedBootstrapCertSHA256 || pubKeyMatches {
            SecTrustSetAnchorCertificates(trust, ([leaf] as NSArray) as CFArray)
            SecTrustSetAnchorCertificatesOnly(trust, true)
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}

public struct DeskHostEventPayload: Decodable, Sendable {
    public let type: String?
    public let lease: String?
    public let displayIndex: Int?
    public let sequence: Int?
    public let direction: String?
    public let fileId: String?
    public let name: String?
    public let size: Int?
    public let sha256: String?
    /// Full controls carried by `controls-changed` events (the snapshot's active session has them too).
    public let controls: DeskSessionControls?
    public let localDevice: DeskLocalDevice
    public let pairingJob: PairingJob?

    public static func decodeEvent(_ event: String, payload: String) throws -> Self? {
        // A host "ended" event contains only a reason, not a device snapshot. Do not discard it
        // as a malformed snapshot and keep using the last authorization until the next poll.
        if event == "ended" { throw DeskError.unauthorized("被控端授权已失效。") }
        guard event == "snapshot" || event == "update" else { return nil }
        return try JSONDecoder().decode(Self.self, from: Data(payload.utf8))
    }
}

public struct DeskAPI: Sendable {
    #if DESK_RTC_LAB
    public static let defaultServer = "https://desk2-test.dizzyma.com:44206"
    #else
    public static let defaultServer = "https://183.195.251.174:44205"
    #endif
    public static let pinnedBootstrapCertSHA256 = "f66d8380de5c03468c3ccc7ac32f9398d64cb7ca4031b731c194e07719c50ef8"
    public static let pinnedBootstrapPublicKeySHA256 = "fabf4ce9c9ee1b172a8fb5e4e5bff68ef8736c589c832f99c500c25d38884215"
    public static let pinnedBootstrapHosts: Set<String> = [
        "183.195.251.174",
        "remote.aifansuper.com",
        "mesh.remote.aifansuper.com",
        "derp.remote.aifansuper.com",
    ]

    private static let session: URLSession = {
        let settings = URLSessionConfiguration.ephemeral
        settings.urlCache = nil
        settings.requestCachePolicy = .reloadIgnoringLocalCacheData
        settings.timeoutIntervalForRequest = 12
        settings.timeoutIntervalForResource = 20
        return URLSession(configuration: settings, delegate: NoRedirects(), delegateQueue: nil)
    }()

    static let streamSession: URLSession = {
        let settings = URLSessionConfiguration.ephemeral
        settings.urlCache = nil
        settings.requestCachePolicy = .reloadIgnoringLocalCacheData
        settings.timeoutIntervalForRequest = 60
        settings.timeoutIntervalForResource = 86_400
        return URLSession(configuration: settings, delegate: NoRedirects(), delegateQueue: nil)
    }()

    let baseURL: URL
    let key: String

    private let onRecovery: (@MainActor @Sendable (Int) throws -> Void)?

    public init(server: String, key: String = "",
                onRecovery: (@MainActor @Sendable (Int) throws -> Void)? = nil) throws {
        #if DESK_RTC_LAB
        guard server == Self.defaultServer else { throw DeskError.invalidServer }
        #endif
        self.onRecovery = onRecovery
        guard let parts = URLComponents(string: server), let host = parts.host, !host.isEmpty,
              parts.scheme == "https" || (parts.scheme == "http" && host == "127.0.0.1"),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              (1...65535).contains(parts.port ?? 443),
              parts.path.isEmpty || parts.path == "/", let baseURL = parts.url else {
            throw DeskError.invalidServer
        }
        self.baseURL = baseURL
        self.key = key
    }

    public func authOptions() async throws -> DeskAuthOptions {
        try await request("v1/auth/options")
    }

    public func sendSmsCode(phone: String, purpose: String) async throws {
        let _: OK = try await request("v1/auth/sms/send", method: "POST", body: [
            "phone": phone,
            "purpose": purpose,
        ])
    }

    public func sendEmailCode(email: String) async throws {
        let _: OK = try await request("v1/auth/email/send", method: "POST", body: [
            "email": email, "purpose": "register",
        ])
    }

    public func directRegister(
        account: String,
        password: String,
        name: String? = nil,
        smsCode: String? = nil,
        emailCode: String? = nil,
        controllerName: String,
        bindHost: Bool
    ) async throws -> DeskDirectAuthResult {
        var body: [String: any Sendable] = [
            "account": account,
            "password": password,
            "controllerName": controllerName,
            "bindHost": bindHost,
        ]
        if let name, !name.isEmpty { body["name"] = name }
        if let smsCode, !smsCode.isEmpty { body["smsCode"] = smsCode }
        if let emailCode, !emailCode.isEmpty { body["emailCode"] = emailCode }
        return try await request("v1/auth/direct/register", method: "POST", body: body)
    }

    public func directLogin(
        account: String,
        password: String? = nil,
        smsCode: String? = nil,
        totp: String? = nil,
        organization: String? = nil,
        controllerName: String,
        bindHost: Bool
    ) async throws -> DeskDirectAuthResult {
        var body: [String: any Sendable] = [
            "account": account,
            "controllerName": controllerName,
            "bindHost": bindHost,
        ]
        if let password, !password.isEmpty { body["password"] = password }
        if let smsCode, !smsCode.isEmpty { body["smsCode"] = smsCode }
        if let totp, !totp.isEmpty { body["totp"] = totp }
        if let organization, !organization.isEmpty { body["organization"] = organization }
        return try await request("v1/auth/direct/login", method: "POST", body: body)
    }

    public func devices() async throws -> [DeskDevice] {
        try await request("v1/devices")
    }

    public func clientVersion() async throws -> DeskUpdateStatus {
        var components = URLComponents(url: baseURL.appending(path: "v1/client/version"), resolvingAgainstBaseURL: false)
        components?.queryItems = [
            URLQueryItem(name: "platform", value: DeskClientInfo.platform),
            URLQueryItem(name: "version", value: DeskClientInfo.version),
        ]
        guard let url = components?.url else { throw DeskError.invalidServer }
        return try await requestURL(url)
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

    public func bindControllerHost(deviceCredential: String) async throws -> NetworkIdentity {
        struct Bound: Decodable { let server: String?; let tag: String }
        let bound: Bound = try await request("v1/network/controller/bind-host", method: "POST", body: ["deviceCredential": deviceCredential])
        return NetworkIdentity(server: bound.server ?? "", tag: bound.tag)
    }

    public func redeemControllerInvitation(_ invitation: String) async throws {
        let _: Enrollment = try await request("v1/controller-enroll", method: "POST", body: ["invitation": invitation])
    }

    public func networkTicket(role: NetworkRole) async throws -> NetworkTicket {
        try await request("v1/network/\(role.rawValue)", method: "POST")
    }

    public func pendingPairing() async throws -> PairingJob? {
        let response: PairingQueue = try await requestURL(baseURL.appending(path: "v1/pairing"), timeout: 4)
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

    public func deploy(invitation: String, credential: String, controllerKey: String? = nil, id: String, name: String) async throws -> DeskDeployResult {
        var fields: [String: any Sendable] = [
            "invitation": invitation, "credential": credential, "id": id, "name": name,
        ]
        if let controllerKey { fields["controllerKey"] = controllerKey }
        return try await request("v1/deploy", method: "POST", body: fields)
    }

    public func requestDeviceRegistration(id: String, name: String) async throws -> DeskDeviceRegistration {
        try await request("v1/device-request", method: "POST", body: ["id": id, "name": name])
    }

    /// Older coordinators only returned approval. Approval alone is never proof that
    /// the saved controller belonged to this particular dual-role deployment.
    public func verifiedControllerRegistrationID() async throws -> UUID? {
        let status: DeskDeviceRegistration = try await request("v1/controller-request")
        guard status.state == .approved, let id = status.id else { return nil }
        return UUID(uuidString: id)
    }

    public func deviceRegistration() async throws -> DeskDeviceRegistration {
        try await request("v1/device-request")
    }

    public func heartbeat(
        ready: Bool,
        address: String?,
        issue: DeskHostIssue? = nil,
        unattended: Bool? = nil,
        displays: [DeskDisplayInfo]? = nil,
        encoders: [String]? = nil,
        p2pFilePort: Int? = nil,
        reportsP2PFilePort: Bool = false
    ) async throws {
        let value: any Sendable = address.map { $0 as any Sendable } ?? NSNull()
        var body: [String: any Sendable] = [
            "ready": ready,
            "address": value,
            "platform": DeskClientInfo.platform,
            "clientVersion": DeskClientInfo.version,
        ]
        #if DESK_RTC2 && os(macOS)
        body["rtc"] = true
        #endif
        if let issue { body["healthReason"] = issue.rawValue }
        if let unattended { body["unattended"] = unattended }
        if let displays {
            body["displays"] = displays.map { item -> [String: any Sendable] in
                var entry: [String: any Sendable] = [
                    "index": item.index,
                    "width": item.width,
                    "height": item.height,
                ]
                if let name = item.name { entry["name"] = name }
                if let primary = item.primary { entry["primary"] = primary }
                return entry
            }
        }
        if let encoders, !encoders.isEmpty {
            // Hardware encoders Sunshine found; the server negotiates codec and bitrate from them.
            body["media"] = ["encoders": encoders, "maxFps": 60] as [String: any Sendable]
        }
        if reportsP2PFilePort {
            // Sent only by agents that run the mesh file listener: the server keeps the last reported value, so a
            // stopped listener must report null explicitly (older servers never see the key).
            body["p2pFilePort"] = p2pFilePort.map { $0 as any Sendable } ?? NSNull()
        }
        let _: OK = try await request("v1/heartbeat", method: "POST", body: body)
    }

    public func acquire(deviceID: String, displayIndex: Int = 0, quality: StreamQuality = .auto) async throws -> DeskLease {
        guard let uuid = UUID(uuidString: deviceID) else { throw DeskError.response("设备标识无效。") }
        return try await request("v1/devices/\(uuid.uuidString.lowercased())/session", method: "POST",
                                 body: ["displayIndex": displayIndex, "quality": quality.tier])
    }

    public func switchDisplay(lease: String, displayIndex: Int) async throws {
        guard let uuid = UUID(uuidString: lease) else { throw DeskError.response("会话标识无效。") }
        let _: OK = try await request("v1/sessions/\(uuid.uuidString.lowercased())/display", method: "PATCH", body: ["displayIndex": displayIndex])
    }

    // Compatibility for previous mobile callers. Reject locally even on servers still accepting relays.
    public func pushClipboard(lease: String, text: String) async throws -> Int {
        throw DeskError.response("直连模式已停用服务器剪贴板。")
    }

    public func pullClipboard(lease: String, after: Int = 0) async throws -> DeskClipboardState {
        throw DeskError.response("直连模式已停用服务器剪贴板。")
    }

    public func sessionStatus(lease: String) async throws -> DeskLease {
        guard let uuid = UUID(uuidString: lease) else { throw DeskError.response("会话标识无效。") }
        return try await request("v1/sessions/\(uuid.uuidString.lowercased())")
    }

    public func decideHostSession(lease: String, approve: Bool) async throws {
        guard let uuid = UUID(uuidString: lease) else { throw DeskError.response("会话标识无效。") }
        let _: OK = try await request("v1/host/sessions/\(uuid.uuidString.lowercased())/decision", method: "POST", body: ["approve": approve])
    }

    public func disconnectHostSession(lease: String) async throws {
        guard let uuid = UUID(uuidString: lease) else { throw DeskError.response("会话标识无效。") }
        let _: OK = try await request("v1/host/sessions/\(uuid.uuidString.lowercased())", method: "DELETE")
    }

    public func localDeviceCode() async throws -> String {
        try await localDevice().code
    }

    public func localDevice() async throws -> DeskLocalDevice {
        try await requestURL(baseURL.appending(path: "v1/local-device"), timeout: 4)
    }

    public static func sha256Hex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public func setConnectionPassword(password: String) async throws {
        let trimmed = password.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (6...64).contains(trimmed.count) else {
            throw DeskError.response("本机连接密码长度需为 6 至 64 位字符。")
        }
        let _: OK = try await request("v1/connection-password", method: "POST", body: [
            "passwordHash": Self.sha256Hex(trimmed),
        ])
    }

    public func generateAssistance() async throws -> DeskAssistance {
        try await request("v1/assistance-password", method: "POST")
    }

    public func acquire(code: String, password: String, quality: StreamQuality = .auto) async throws -> DeskLease {
        // Normalized exactly like `setConnectionPassword`, so a pasted password with a stray newline still matches.
        try await request("v1/direct-session", method: "POST", body: [
            "code": code,
            "passwordHash": Self.sha256Hex(password.trimmingCharacters(in: .whitespacesAndNewlines)),
            "quality": quality.tier,
        ])
    }

    /// Renews the lease. `holdSeconds` (45–600) keeps it alive while a mobile controller is suspended
    /// behind Moonlight and cannot renew; a later plain renew never shortens the hold.
    public func renew(_ lease: String, holdSeconds: Int? = nil) async throws {
        guard let uuid = UUID(uuidString: lease) else { throw DeskError.response("会话标识无效。") }
        let body: [String: any Sendable]? = holdSeconds.map { ["holdSeconds": min(max($0, 45), 600)] }
        let _: OK = try await request("v1/sessions/\(uuid.uuidString.lowercased())", method: "PATCH", body: body)
    }

    public func release(_ lease: String, timeout: TimeInterval? = nil) async throws {
        guard let uuid = UUID(uuidString: lease) else { throw DeskError.response("会话标识无效。") }
        let url = baseURL.appending(path: "v1/sessions/\(uuid.uuidString.lowercased())")
        let _: OK = try await requestURL(url, method: "DELETE", timeout: timeout)
    }

    public func streamHostEvents(
        onConnected: (@Sendable () async -> Void)? = nil,
        onEvent: @Sendable (DeskHostEventPayload) async -> Void
    ) async throws {
        let url = baseURL.appending(path: "v1/host/events")
        let _: Never? = try await readServerSentEvents(url: url, onConnected: onConnected) { (event, payload) -> Never? in
            guard let decoded = try DeskHostEventPayload.decodeEvent(event, payload: payload) else { return nil }
            await onEvent(decoded)
            return nil
        }
    }

    public func awaitSessionConsent(lease: String) async throws -> DeskLease {
        guard let uuid = UUID(uuidString: lease) else { throw DeskError.response("会话标识无效。") }
        var components = URLComponents(url: baseURL.appending(path: "v1/controller/events"), resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "lease", value: uuid.uuidString.lowercased())]
        guard let url = components?.url else { throw DeskError.invalidServer }
        struct EndedPayload: Decodable { let status: Int?; let message: String }
        let resolved: DeskLease? = try await readServerSentEvents(url: url, onConnected: nil) { (event, payload) -> DeskLease? in
            guard let data = payload.data(using: .utf8) else { return nil }
            if event == "session", let status = try? JSONDecoder().decode(DeskLease.self, from: data), !status.isPending {
                return status
            }
            if event == "ended", let ended = try? JSONDecoder().decode(EndedPayload.self, from: data) {
                throw DeskError.response(ended.message, status: ended.status ?? 409)
            }
            return nil
        }
        if let resolved { return resolved }
        throw URLError(.networkConnectionLost)
    }

    func readServerSentEvents<R>(
        url: URL,
        onConnected: (@Sendable () async -> Void)?,
        handle: (String, String) async throws -> R?
    ) async throws -> R? {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("no-cache, no-store", forHTTPHeaderField: "Cache-Control")
        request.setValue(DeskClientInfo.platform, forHTTPHeaderField: "X-Desk-Client-Platform")
        request.setValue(DeskClientInfo.version, forHTTPHeaderField: "X-Desk-Client-Version")
        if !key.isEmpty { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        let (bytes, response) = try await Self.streamSession.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw DeskError.response("无法读取事件流响应。") }
        guard http.statusCode == 200 else {
            if http.statusCode == 401 { throw DeskError.unauthorized("鉴权已失效。") }
            throw DeskError.response("事件流请求失败（\(http.statusCode)）。", status: http.statusCode)
        }
        await onConnected?()
        var parser = DeskEventParser()
        for try await byte in bytes {
            try Task.checkCancellation()
            if let event = try parser.consume(byte), let result = try await handle(event.name, event.data) {
                return result
            }
        }
        return nil
    }

    public static func sunshineReady(address: String = "127.0.0.1") async -> Bool {
        guard address == "127.0.0.1" || isTailnetIPv4(address),
              let url = URL(string: "http://\(address):47989/serverinfo") else { return false }
        var request = URLRequest(url: url)
        request.timeoutInterval = 2
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        let local = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
        defer { local.finishTasksAndInvalidate() }
        guard let (data, response) = try? await local.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let xml = String(data: data, encoding: .utf8) else { return false }
        return xml.contains("<hostname>") && xml.contains("<appversion>")
    }

    func request<T: Decodable>(
        _ path: String, method: String = "GET", body: [String: any Sendable]? = nil
    ) async throws -> T {
        try await requestURL(baseURL.appending(path: path), method: method, body: body)
    }

    func requestURL<T: Decodable>(
        _ url: URL, method: String = "GET", body: [String: any Sendable]? = nil, timeout: TimeInterval? = nil
    ) async throws -> T {
        var request = URLRequest(url: url)
        if let timeout { request.timeoutInterval = timeout }
        #if DESK_RTC2 && os(macOS)
        if method == "POST", ["session", "direct-session"].contains(url.lastPathComponent) {
            request.setValue("rtc2", forHTTPHeaderField: "X-Desk-Transport")
        }
        #endif
        request.httpMethod = method
        request.setValue("no-cache, no-store", forHTTPHeaderField: "Cache-Control")
        request.setValue(DeskClientInfo.platform, forHTTPHeaderField: "X-Desk-Client-Platform")
        request.setValue(DeskClientInfo.version, forHTTPHeaderField: "X-Desk-Client-Version")
        if !key.isEmpty { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        var attempt = 0
        let started = ContinuousClock.now
        while true {
            let (data, response) = try await Self.session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw DeskError.response("无法读取服务响应。") }
            let decoder = JSONDecoder()
            guard (200..<300).contains(http.statusCode) else {
                let decoded = try? decoder.decode(ServerMessage.self, from: data)
                // Never repeat an ambiguous POST or retry authentication failures.
                if method == "POST", url.lastPathComponent == "direct-session" || url.lastPathComponent == "session",
                   decoded?.retryAcquisition(status: http.statusCode, attempt: attempt) == true {
                    // Only desktop callers with cancellable progress wait through a cold encoder start.
                    let delay = onRecovery == nil ? Duration.milliseconds(1500) : ServerMessage.recoveryDelays[attempt]
                    if onRecovery == nil && attempt >= 5 || ContinuousClock.now + delay > started + .seconds(61) {
                        throw DeskError.response("远端串流服务仍在启动，请稍后重试。", status: 409)
                    }
                    attempt += 1
                    let wake = ContinuousClock.now + delay
                    repeat {
                        try await onRecovery?(Int((ContinuousClock.now - started).components.seconds))
                        try await Task.sleep(for: min(.milliseconds(200), max(.zero, wake - .now)))
                    } while ContinuousClock.now < wake
                    try await onRecovery?(Int((ContinuousClock.now - started).components.seconds))
                    try Task.checkCancellation()
                    guard ContinuousClock.now <= started + .seconds(61) else {
                        throw DeskError.response("远端串流服务仍在启动，请稍后重试。", status: 409)
                    }
                    continue
                }
                let message = decoded?.message ?? "服务请求失败（\(http.statusCode)）。"
                if decoded?.code == "TOTP_REQUIRED" { throw DeskError.totpRequired(message) }
                if decoded?.code == "MULTIPLE_ORGANIZATIONS" { throw DeskError.multipleOrganizations(message) }
                if http.statusCode == 409 && decoded?.code == "DIRECT_REQUIRED" { throw DeskError.directPathRequired(message) }
                if http.statusCode == 401 { throw DeskError.unauthorized(message) }
                if http.statusCode == 426 { throw DeskError.upgradeRequired(message) }
                throw DeskError.response(message, status: http.statusCode)
            }
            return try decoder.decode(T.self, from: data)
        }
    }
}

private struct Enrollment: Decodable { let id: String }
private struct NetworkStatus: Decodable { let managed: Bool }
private struct PairingQueue: Decodable { let job: PairingJob? }
private struct ControllerStatus: Decodable { let state: String }
struct OK: Decodable { let ok: Bool }
struct ServerMessage: Decodable {
    let code: String?
    let message: String
    let reason: String?

    // Probe once a second in the measured Windows startup window. Budget
    // 20 retries over 60 s, below the 30/min direct-session limit for a single attempt.
    static let recoveryDelays: [Duration] = [1,1,1,1,1,2,2,3,3,1,1,3,5,5,5,5,5,5,5,5].map { .seconds($0) }

    func retryAcquisition(status: Int, attempt: Int) -> Bool {
        status == 409 && code == "DEVICE_UNAVAILABLE" && (reason == "starting" || reason == "stream") && Self.recoveryDelays.indices.contains(attempt)
    }
}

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
    case auto = "自动（最高 4K 60）"
    case ultra = "4K 60 FPS"
    case high = "1440p 60 FPS"
    case standard = "1080p 60 FPS"

    public var id: Self { self }

    /// Tier identifier understood by the server's stream negotiation.
    public var tier: String {
        switch self {
        case .auto: "auto"
        case .ultra: "2160p60"
        case .high: "1440p60"
        case .standard: "1080p60"
        }
    }

    /// A non-direct path is never given a playable profile, even if an old server advertises one.
    public func profile(negotiated: DeskStreamNegotiation?, direct: Bool) -> DeskStreamProfile {
        guard direct else { return .disabled }
        if let negotiated { return negotiated.direct }
        return switch self {
        case .auto, .ultra: DeskStreamProfile(tier: "2160p60", width: 3840, height: 2160, fps: 60, codec: "h264", bitrateKbps: 80_000)
        case .high: DeskStreamProfile(tier: "1440p60", width: 2560, height: 1440, fps: 60, codec: "h264", bitrateKbps: 40_000)
        case .standard: DeskStreamProfile(tier: "1080p60", width: 1920, height: 1080, fps: 60, codec: "h264", bitrateKbps: 20_000)
        }
    }

    /// Moonlight arguments for `profile`. The codec is left to Moonlight ("auto") so it uses the best codec both
    /// ends decode in hardware; the bitrate was sized for the best codec the host can encode.
    public static func arguments(address: String, profile: DeskStreamProfile,
                                 synchronize4K: Bool = false, paceMetal: Bool = false) throws -> [String] {
        guard isPrivateIPv4(address) else { throw DeskError.invalidAddress }
        guard profile.width > 0, profile.height > 0, profile.fps > 0, profile.bitrateKbps > 0,
              profile.tier != "disabled" else {
            throw DeskError.response("未取得有效的直连串流参数，已停止连接。")
        }
        var arguments = ["stream", address, "Desktop", "--resolution", "\(profile.width)x\(profile.height)",
                         "--fps", String(profile.fps), "--bitrate", String(profile.bitrateKbps), "--video-codec", "auto",
                         "--display-mode", "windowed", "--absolute-mouse", "--no-game-optimization"]
        #if os(macOS)
        // Match the negotiated output, including auto quality. These flags
        // apply to this stream only and leave Moonlight preferences untouched.
        if paceMetal && profile.fps == 60 && profile.width <= 1920 && profile.height <= 1080 {
            arguments += ["--vsync", "--frame-pacing"]
        } else if profile.fps == 60 && ((profile.width, profile.height) == (3840, 2160)
                                || (profile.width, profile.height) == (2560, 1440)
                                || (profile.width, profile.height) == (1920, 1080)) {
            arguments += [synchronize4K ? "--vsync" : "--no-vsync", "--no-frame-pacing"]
        }
        #endif
        return arguments
    }

    public func arguments(address: String) throws -> [String] {
        try Self.arguments(address: address, profile: profile(negotiated: nil, direct: true))
    }
}

/// SSE uses *empty* lines to dispatch messages. AsyncBytes.lines can discard those separators.
/// Split on the wire so CR, LF and CRLF also work when split across URLSession buffers.
struct DeskEventParser {
    private var line = [UInt8]()
    private var data = [UInt8]()
    private var name = "message"
    private var previousCR = false
    private var firstLine = true
    private static let limit = 1_048_576

    mutating func consume(_ byte: UInt8) throws -> (name: String, data: String)? {
        if previousCR {
            previousCR = false
            if byte == 10 { return nil }
        }
        if byte != 10 && byte != 13 {
            guard line.count < Self.limit else { throw DeskError.response("事件流单行过长。") }
            line.append(byte)
            return nil
        }
        previousCR = byte == 13
        defer { line.removeAll(keepingCapacity: true) }
        if firstLine {
            firstLine = false
            if line.starts(with: [0xef, 0xbb, 0xbf]) { line.removeFirst(3) }
        }
        if line.isEmpty {
            defer { name = "message"; data.removeAll(keepingCapacity: true) }
            guard !data.isEmpty else { return nil }
            return (name, String(decoding: data.dropLast(), as: UTF8.self))
        }
        if line.first == 58 { return nil } // keepalive comment
        let colon = line.firstIndex(of: 58) ?? line.endIndex
        var value = line.dropFirst(colon + 1)
        if value.first == 32 { value = value.dropFirst() }
        switch String(decoding: line[..<colon], as: UTF8.self) {
        case "event": name = value.isEmpty ? "message" : String(decoding: value, as: UTF8.self)
        case "data":
            guard data.count + value.count < Self.limit else { throw DeskError.response("事件流消息过长。") }
            data.append(contentsOf: value)
            data.append(10)
        default: break
        }
        return nil
    }
}
