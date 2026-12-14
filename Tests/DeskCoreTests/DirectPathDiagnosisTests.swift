@testable import DeskCore
import Foundation
import Testing

/// Output shape of `tailscale netcheck --format=json` (v1.106, `json.MarshalIndent(report)`).
private func netcheckJSON(udp: Bool = true, ipv6: Bool = false, ipv4CanSend: Bool = true, ipv6CanSend: Bool = false,
                          mapping: String = "false", upnp: String = "false", captive: String = "false",
                          globalV4: String = "203.0.113.7:41641", globalV6: String = "") -> Data {
    Data("""
    {
    \t"Now": "2026-12-14T07:00:00Z",
    \t"UDP": \(udp),
    \t"IPv6": \(ipv6),
    \t"IPv4": \(udp),
    \t"IPv6CanSend": \(ipv6CanSend),
    \t"IPv4CanSend": \(ipv4CanSend),
    \t"OSHasIPv6": true,
    \t"ICMPv4": false,
    \t"MappingVariesByDestIP": \(mapping),
    \t"UPnP": \(upnp),
    \t"PMP": null,
    \t"PCP": false,
    \t"PreferredDERP": 900,
    \t"RegionLatency": {"900": 12000000},
    \t"RegionV4Latency": {"900": 12000000},
    \t"RegionV6Latency": {},
    \t"GlobalV4Counters": {"\(globalV4)": 2},
    \t"GlobalV6Counters": null,
    \t"GlobalV4": "\(globalV4)",
    \t"GlobalV6": "\(globalV6)",
    \t"CaptivePortal": \(captive)
    }
    """.utf8)
}

@Test func parsesTailscaleNetcheckReport() throws {
    let report = try #require(NetcheckReport.parse(netcheckJSON(mapping: "true", upnp: "null")))
    #expect(report.udp == true && report.ipv4 == true && report.ipv6 == false)
    #expect(report.mappingVariesByDestIP == true)
    #expect(report.upnp == nil && report.pmp == nil && report.pcp == false)
    #expect(report.globalV4 == "203.0.113.7:41641" && report.globalV6 == "")
    #expect(report.preferredDERP == 900)
    // A wrapper may merge stderr ("# Warning: this JSON format is not yet considered a stable interface").
    let noisy = Data("# Warning: unstable\n".utf8) + netcheckJSON() + Data("\n".utf8)
    #expect(NetcheckReport.parse(noisy) == NetcheckReport.parse(netcheckJSON()))
    #expect(NetcheckReport.parse(Data("netcheck: UDP test failure".utf8)) == nil)
}

@Test func healthyNetworkPointsAtThePeer() {
    let diagnosis = DirectPathDiagnosis.interpret(netcheckOutput: netcheckJSON(), exitStatus: 0)
    #expect(diagnosis.looksHealthy)
    #expect(diagnosis.summary.contains("对方"))
    #expect(diagnosis.advice.contains(DirectPathDiagnosis.bothOnline))
}

@Test func blockedUDPAsksForAnotherNetworkOrIT() {
    let diagnosis = DirectPathDiagnosis.interpret(netcheckOutput: netcheckJSON(udp: false, globalV4: ""), exitStatus: 0)
    #expect(diagnosis.findings == [.udpBlocked])
    #expect(diagnosis.summary.contains("UDP"))
    #expect(diagnosis.advice.first == DirectPathDiagnosis.switchNetwork)
    #expect(diagnosis.advice.contains { $0.contains("3478") })
    #expect(diagnosis.advice.contains(DirectPathDiagnosis.bothOnline))
}

@Test func symmetricNATIsNamedAndPortMappingNoted() {
    let plain = DirectPathDiagnosis.interpret(netcheckOutput: netcheckJSON(mapping: "true"), exitStatus: 0)
    #expect(plain.findings == [.symmetricNAT])
    #expect(plain.summary.contains("对称 NAT"))
    #expect(plain.advice.contains { $0.contains("热点") })
    let mapped = DirectPathDiagnosis.interpret(netcheckOutput: netcheckJSON(mapping: "true", upnp: "true"), exitStatus: 0)
    #expect(mapped.findings == [.symmetricNAT])
    #expect(mapped.notes.contains { $0.contains("UPnP") })
    // Unknown mapping behaviour (null) is not reported as symmetric NAT.
    #expect(DirectPathDiagnosis.interpret(netcheckOutput: netcheckJSON(mapping: "null"), exitStatus: 0).looksHealthy)
}

@Test func missingGlobalAddressAndIPv6Notes() {
    let none = DirectPathDiagnosis.interpret(netcheckOutput: netcheckJSON(globalV4: ""), exitStatus: 0)
    #expect(none.findings == [.noGlobalAddress])
    let v6 = DirectPathDiagnosis.interpret(
        netcheckOutput: netcheckJSON(ipv6: true, ipv6CanSend: true, globalV4: "", globalV6: "[2001:db8::7]:41641"),
        exitStatus: 0)
    #expect(v6.looksHealthy)
    #expect(v6.notes.contains { $0.contains("IPv6") })
}

@Test func offlineAndCaptivePortalComeFirst() {
    let offline = DirectPathDiagnosis.interpret(NetcheckReport(udp: false, ipv4CanSend: false, ipv6CanSend: false))
    #expect(offline.findings == [.offline])
    #expect(offline.summary.contains("网络连接"))
    let captive = DirectPathDiagnosis.interpret(netcheckOutput: netcheckJSON(udp: false, captive: "true", globalV4: ""),
                                                exitStatus: 0)
    #expect(captive.findings == [.captivePortal, .udpBlocked])
    #expect(captive.summary.contains("认证"))
}

@Test func unusableOutputIsReportedAsUnavailable() {
    let failed = DirectPathDiagnosis.interpret(netcheckOutput: Data(), exitStatus: 1)
    #expect(failed.findings == [.checkUnavailable])
    #expect(!failed.looksHealthy)
    #expect(!failed.advice.isEmpty)
    #expect(!failed.report.contains("203.0.113"))
}

@Test func failedProbeIsReportedAsDirectPathFailure() {
    let relayed = DeskNetworkPath(direct: false, relay: "DERP(lax)", latencyMs: nil)
    do {
        try relayed.requireDirect()
        Issue.record("A relayed path must not pass")
    } catch let error as DeskError {
        #expect(error.isDirectPathFailure)
    } catch {
        Issue.record("Unexpected error \(error)")
    }
    #expect(!DeskError.response("busy", status: 409).isDirectPathFailure)
    #expect(DeskError.directPathRequired("未能建立设备直连").localizedDescription == "未能建立设备直连")
}
