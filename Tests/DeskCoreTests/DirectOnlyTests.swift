@testable import DeskCore
import Foundation
import Testing

@Test func directProbeChecksRequestedPeerAndLastPong() throws {
    let peer = "100.64.0.5"
    let direct = "pong from studio (100.64.0.5) via 203.0.113.9:41641 in 0s"
    let ipv6 = "pong from studio (100.64.0.5, 46201) via [2001:db8::1234]:41641 in 1.25s"
    try DeskNetworkPath.parse(direct, target: peer).requireDirect()
    let second = DeskNetworkPath.parse(ipv6, target: peer)
    try second.requireDirect()
    #expect(second.latencyMs == 1250)
    let invalid = [
        DeskNetworkPath.parse(direct, target: "100.64.0.6"),
        DeskNetworkPath.parse(direct, target: peer, exitStatus: 1),
        DeskNetworkPath.parse(direct + "\nping timed out", target: peer),
        DeskNetworkPath.parse(direct + "\npong from studio (100.64.0.5) via DERP(sfo) in 25ms", target: peer)
    ]
    for path in invalid {
        #expect(throws: DeskError.self) { try path.requireDirect() }
    }
    for via in ["peer-relay(ams)", "DERP(lax)", "unknown", "TSMP", "host:443", "[::]:1",
                "0.0.0.0:1", "2001:db8::1:41641", "127.0.0.1:0", "192.0.2.4:70000"] {
        let path = DeskNetworkPath.parse("pong from studio (100.64.0.5) via \(via) in 3ms", target: peer)
        #expect(!path.direct)
    }
}

#if os(macOS)
@Test func requiresBothPrivateDirectOnlyComponents() {
    let version = "1.106.4-deskremote-direct-only"
    let old = "1.106.4-deskremote"
    func supported(_ cli: String, _ daemon: String) -> Bool {
        let json = #"{"long":"\#(cli)","daemonLong":"\#(daemon)"}"#
        return ManagedNetwork.supportsDirectOnly(Data(json.utf8))
    }
    #expect(supported(version, version))
    #expect(!supported(old, version))
    #expect(!supported(version, old))
    #expect(!supported(version, "1.105.0-deskremote-direct-only"))
    #expect(!ManagedNetwork.supportsDirectOnly(Data("{}".utf8)))
}

@Test func enrollmentOnlyReauthorizesThisDeployment() throws {
    let tag = "tag:desk-host-test"
    #expect(ManagedNetwork.admission(backend: "NeedsLogin", tags: [tag], expected: tag) == .reauthorize)
    #expect(ManagedNetwork.admission(backend: "NeedsLogin", tags: [], expected: tag) == .enroll)
    #expect(ManagedNetwork.admission(backend: "Stopped", tags: [tag], expected: tag) == .restore)
    #expect(ManagedNetwork.admission(backend: "Running", tags: [], expected: tag) == .reject)
    #expect(ManagedNetwork.admission(backend: "NeedsLogin", tags: [tag, "other"], expected: tag) == .reject)
    #expect(ManagedNetwork.admission(backend: "Starting", tags: [tag], expected: tag) == .wait)
    #expect(ManagedNetwork.admission(backend: "NeedsMachineAuth", tags: [], expected: tag) == .wait)
    let data = Data(#"{"ControlURL":"https://Mesh.example:443/"}"#.utf8)
    #if DESK_RTC_LAB
    #expect(!ManagedNetwork.sameOrigin(data, expected: "https://mesh.example"))
    let lab = try JSONSerialization.data(withJSONObject: ["ControlURL": DeskAPI.defaultServer])
    #expect(ManagedNetwork.sameOrigin(lab, expected: DeskAPI.defaultServer))
    #expect(!ManagedNetwork.sameOrigin(data, expected: DeskAPI.defaultServer))
    #else
    #expect(ManagedNetwork.sameOrigin(data, expected: "https://mesh.example"))
    #endif
    for bad in ["http://mesh.example", "https://mesh.example:444", "https://other.example", "https://mesh.example/other"] {
        #expect(!ManagedNetwork.sameOrigin(data, expected: bad))
    }
    #expect(!ManagedNetwork.sameOrigin(Data("{}".utf8), expected: "https://mesh.example"))
}
#endif

@Test func requiresExplicitDirectPolicyOnEveryLease() throws {
    let response = """
    { "lease":"lease", "address":"100.64.0.4",
      "capabilities":{"directOnly":true,"relayAllowed":false,"clipboard":false,"fileTransfer":true},
      "stream":{"quality":"auto","codec":"hevc","directOnly":true,
        "direct":{"tier":"1080p60","width":1920,"height":1080,"fps":60,"codec":"hevc","bitrateKbps":12000},
        "relay":{"disabled":true,"tier":"disabled","width":0,"height":0,"fps":0,"codec":"hevc","bitrateKbps":0}} }
    """
    let decode = { (value: String) in try JSONDecoder().decode(DeskLease.self, from: Data(value.utf8)) }
    try decode(response).requireDirectPolicy()
    for data in [response.replacingOccurrences(of: #""relayAllowed":false"#, with: #""relayAllowed":true"#),
                 response.replacingOccurrences(of: #""directOnly":true"#, with: #""directOnly":false"#),
                 #"{"lease":"legacy"}"#] {
        let lease = try decode(data)
        #expect(throws: DeskError.self) { try lease.requireDirectPolicy() }
    }
}

@Test func hostSnapshotIncludesVerifiedControllerAddress() throws {
    let response = """
    { "code":"123456789", "activeSession":{"lease":"test","method":"assigned","external":false,
    "controllerName":"Laptop","controllerOrgName":"Org","directOnly":true,"controllerAddress":"100.64.0.5"} }
    """
    let device = try JSONDecoder().decode(DeskLocalDevice.self, from: Data(response.utf8))
    #expect(device.activeSession?.directOnly == true)
    #expect(device.activeSession?.controllerAddress == "100.64.0.5")
}

@Test func supportsOptionalEmailCodePolicy() throws {
    for flag in [true, false] {
        let response = """
        {"emailCodeRequired":\(flag),"smsEnabled":false,"allowSelfSignup":true,"emailPassword":true,"phonePassword":true}
        """
        let options = try JSONDecoder().decode(DeskAuthOptions.self, from: Data(response.utf8))
        #expect(options.emailCodeRequired == flag)
    }
}

@Test func missingPeerFailsLocallyEvenIfRelayWasRequested() async throws {
    let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try Data("test".utf8).write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    let api = try DeskAPI(server: RTCBuild.lab ? DeskAPI.defaultServer : "http://127.0.0.1:1")
    let lease = UUID().uuidString
    for resumable in [true, false] {
        do {
            _ = try await DeskFileTransfer.sendToHost(api: api, lease: lease, peer: nil, fileURL: file,
                                                       resumableRelay: resumable)
            Issue.record("Missing peer must block the upload")
        } catch let error as DeskError {
            #expect(error.localizedDescription.contains("文件直连不可用"))
        }
    }
    await #expect(throws: DeskError.self) { try await api.pushClipboard(lease: lease, text: "test") }
    await #expect(throws: DeskError.self) { try await api.pullClipboard(lease: lease) }
    await #expect(throws: DeskError.self) {
        try await api.downloadSessionFileResumable(lease: lease, fileId: UUID().uuidString, destination: file)
    }
}

#if os(macOS)
@Test func onlyInitialPeerMapMissIsRetried() {
    let miss = "no matching peer\n"
    #expect(ManagedNetwork.awaitingPeer(establishing: true, attempt: 5, status: 1, output: miss))
    #expect(!ManagedNetwork.awaitingPeer(establishing: true, attempt: 6, status: 1, output: miss))
    #expect(!ManagedNetwork.awaitingPeer(establishing: false, attempt: 0, status: 1, output: miss))
    #expect(!ManagedNetwork.awaitingPeer(establishing: true, attempt: 0, status: 1, output: "DERP\n" + miss))
    #expect(!ManagedNetwork.awaitingPeer(establishing: true, attempt: 0, status: 0, output: miss))
}
#endif

@Test func sessionAcquisitionRetriesOnlyExplicitStartupRejections() {
    #expect(ServerMessage.recoveryDelays.reduce(Duration.zero, +) == .seconds(60))
    #expect(ServerMessage.recoveryDelays.prefix(5).allSatisfy { $0 == .seconds(1) })
    #expect(ServerMessage.recoveryDelays.prefix(9).reduce(Duration.zero, +) == .seconds(15))
    for reason in ["stream", "starting"] {
        let message = ServerMessage(code: "DEVICE_UNAVAILABLE", message: "", reason: reason)
        #expect(message.retryAcquisition(status: 409, attempt: 19))
        #expect(!message.retryAcquisition(status: 409, attempt: 20))
        #expect(!message.retryAcquisition(status: 403, attempt: 0))
    }
    for reason in ["offline", "network", "capture-permission"] {
        let message = ServerMessage(code: "DEVICE_UNAVAILABLE", message: "", reason: reason)
        #expect(!message.retryAcquisition(status: 409, attempt: 0))
    }
}
