import Foundation

/// The fields Desk Remote reads from `tailscale netcheck --format=json` (tailscale v1.106 `net/netcheck.Report`).
/// Every field is optional: the CLI marks the JSON format as unstable, and `opt.Bool` fields encode "unknown"
/// as `null`. `GlobalV4`/`GlobalV6` are `netip.AddrPort` strings, empty when no mapping was observed.
public struct NetcheckReport: Decodable, Equatable, Sendable {
    public var udp: Bool?
    public var ipv4: Bool?
    public var ipv6: Bool?
    public var ipv4CanSend: Bool?
    public var ipv6CanSend: Bool?
    public var osHasIPv6: Bool?
    public var mappingVariesByDestIP: Bool?
    public var upnp: Bool?
    public var pmp: Bool?
    public var pcp: Bool?
    public var captivePortal: Bool?
    public var globalV4: String?
    public var globalV6: String?
    public var preferredDERP: Int?

    enum CodingKeys: String, CodingKey {
        case udp = "UDP", ipv4 = "IPv4", ipv6 = "IPv6", ipv4CanSend = "IPv4CanSend", ipv6CanSend = "IPv6CanSend"
        case osHasIPv6 = "OSHasIPv6", mappingVariesByDestIP = "MappingVariesByDestIP"
        case upnp = "UPnP", pmp = "PMP", pcp = "PCP", captivePortal = "CaptivePortal"
        case globalV4 = "GlobalV4", globalV6 = "GlobalV6", preferredDERP = "PreferredDERP"
    }

    public init(udp: Bool? = nil, ipv4: Bool? = nil, ipv6: Bool? = nil, ipv4CanSend: Bool? = nil,
                ipv6CanSend: Bool? = nil, osHasIPv6: Bool? = nil, mappingVariesByDestIP: Bool? = nil,
                upnp: Bool? = nil, pmp: Bool? = nil, pcp: Bool? = nil, captivePortal: Bool? = nil,
                globalV4: String? = nil, globalV6: String? = nil, preferredDERP: Int? = nil) {
        self.udp = udp
        self.ipv4 = ipv4
        self.ipv6 = ipv6
        self.ipv4CanSend = ipv4CanSend
        self.ipv6CanSend = ipv6CanSend
        self.osHasIPv6 = osHasIPv6
        self.mappingVariesByDestIP = mappingVariesByDestIP
        self.upnp = upnp
        self.pmp = pmp
        self.pcp = pcp
        self.captivePortal = captivePortal
        self.globalV4 = globalV4
        self.globalV6 = globalV6
        self.preferredDERP = preferredDERP
    }

    /// Parses CLI output. Tolerates text around the JSON object (the CLI writes warnings to stderr, but a
    /// wrapper may merge the streams).
    public static func parse(_ data: Data) -> NetcheckReport? {
        let text = String(decoding: data, as: UTF8.self)
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start < end else { return nil }
        return try? JSONDecoder().decode(NetcheckReport.self, from: Data(text[start...end].utf8))
    }

    var hasGlobalV4: Bool { !(globalV4 ?? "").isEmpty }
    var hasGlobalV6: Bool { !(globalV6 ?? "").isEmpty }
}

/// Plain-language interpretation of a local network check, shown when no direct path could be established.
public struct DirectPathDiagnosis: Equatable, Sendable {
    public enum Finding: String, Equatable, Sendable, CaseIterable {
        /// The check itself could not run (no network component, timeout, no output).
        case checkUnavailable
        /// A captive portal (hotel, airport Wi-Fi sign-in page) intercepts traffic.
        case captivePortal
        /// No UDP STUN round trip completed: outbound UDP is blocked or filtered.
        case udpBlocked
        /// The public mapping changes per destination (symmetric NAT). Hole punching usually fails
        /// unless the other side has an easy NAT or a public address.
        case symmetricNAT
        /// UDP works but no public IPv4 or IPv6 mapping was observed.
        case noGlobalAddress
        /// Neither IPv4 nor IPv6 packets could be sent: the Mac appears to be offline.
        case offline
    }

    public let findings: [Finding]
    /// One-sentence summary for the failure banner.
    public let summary: String
    /// Ordered, actionable steps.
    public let advice: [String]
    /// Positive notes (e.g. IPv6 or a port-mapping router is available).
    public let notes: [String]

    public var looksHealthy: Bool { findings.isEmpty }

    static let bothOnline = "确认两台设备都已开机、联网并运行 Desk Remote，然后重新连接。"
    static let switchNetwork = "换一个网络重试，例如让其中一台设备临时连接手机热点。"
    static let askIT = "公司或学校网络请联系网络管理员：放行出站 UDP（至少包括 STUN 使用的 UDP 3478 端口和 Desk Remote 的 UDP 41641 端口）。"
    static let peerCheck = "在另一台设备的 Desk Remote「帮助与诊断」中也运行一次网络检测。"

    public static func unavailable(_ reason: String) -> DirectPathDiagnosis {
        DirectPathDiagnosis(findings: [.checkUnavailable], summary: reason,
                            advice: [bothOnline, "在「帮助与诊断」中选择「修复组件」后重新检测。"], notes: [])
    }

    /// Maps a report to findings and Chinese guidance. Pure: no I/O.
    public static func interpret(_ report: NetcheckReport) -> DirectPathDiagnosis {
        var findings: [Finding] = []
        var notes: [String] = []
        let canSend = report.ipv4CanSend == true || report.ipv6CanSend == true || report.udp == true
        if report.ipv4CanSend == false && report.ipv6CanSend == false && report.udp != true {
            findings.append(.offline)
        }
        if report.captivePortal == true { findings.append(.captivePortal) }
        if canSend && report.udp != true { findings.append(.udpBlocked) }
        if report.udp == true && report.mappingVariesByDestIP == true { findings.append(.symmetricNAT) }
        if report.udp == true && !report.hasGlobalV4 && !report.hasGlobalV6 { findings.append(.noGlobalAddress) }

        if report.ipv6 == true || report.hasGlobalV6 {
            notes.append("本机有可用的公网 IPv6。若对方也有 IPv6，通常更容易直连。")
        }
        let portMapping = report.upnp == true || report.pmp == true || report.pcp == true
        if portMapping {
            notes.append("路由器支持自动端口映射（UPnP/NAT-PMP/PCP），有助于建立直连。")
        }

        var advice: [String] = []
        let summary: String
        switch findings.first {
        case .offline:
            summary = "这台 Mac 当前似乎没有可用的网络连接。"
            advice = ["检查 Wi-Fi 或网线连接，确认可以正常上网。", bothOnline]
        case .captivePortal:
            summary = "当前网络需要先在浏览器中登录或认证（如酒店、机场 Wi-Fi），认证前无法直连。"
            advice = ["打开浏览器完成网络认证后重新连接。", switchNetwork, bothOnline]
        case .udpBlocked:
            summary = "未能完成 UDP（STUN）探测：当前网络可能拦截了 UDP，Desk Remote 无法在两台设备之间打通直连。"
            advice = [switchNetwork, askIT, bothOnline]
        case .symmetricNAT:
            summary = "这台 Mac 位于对称 NAT 之后（公网映射随目标变化）。若对方网络也受限，通常无法打通直连。"
            advice = [switchNetwork, peerCheck,
                      "也可请网络管理员在路由器上开启 UPnP/NAT-PMP，或为设备提供公网 IPv6。", bothOnline]
        case .noGlobalAddress:
            summary = "UDP 可用，但没有检测到公网 IPv4/IPv6 映射地址，对方可能无法到达这台 Mac。"
            advice = [switchNetwork, askIT, bothOnline]
        case .checkUnavailable, nil:
            summary = "这台 Mac 的网络条件未见异常。问题可能在对方的网络，或对方当前不在线。"
            advice = [peerCheck, bothOnline, switchNetwork]
        }
        if findings.contains(.symmetricNAT) && portMapping {
            notes.append("尽管存在对称 NAT，端口映射可能仍能帮助直连，可以先重试一次。")
        }
        return DirectPathDiagnosis(findings: findings, summary: summary, advice: advice, notes: notes)
    }

    /// Interprets raw `tailscale netcheck --format=json` output.
    public static func interpret(netcheckOutput data: Data, exitStatus: Int32) -> DirectPathDiagnosis {
        guard let report = NetcheckReport.parse(data) else {
            return unavailable(exitStatus == 0 ? "网络检测没有返回可识别的结果。"
                                               : "无法完成网络检测：组网服务未就绪，或无法获取探测服务器列表。")
        }
        return interpret(report)
    }

    /// Multi-line text for copying into a support request. Contains no addresses.
    public var report: String {
        ([summary] + advice.map { "· " + $0 } + notes.map { "（\($0)）" }).joined(separator: "\n")
    }
}
