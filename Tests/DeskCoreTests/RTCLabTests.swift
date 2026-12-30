#if DESK_RTC_LAB && os(macOS)
import Foundation
import Testing
@testable import DeskCore

@Test func labIsolation() throws {
    #expect(RTCBuild.lab && RTCBuild.enabled)
    #expect(RTCBuild.supportDirectory.lastPathComponent == "DeskRemoteRTC2Lab")
    #expect(RTCBuild.agentLabel == "local.deskremote.rtc2lab.agent")
    #expect(RTCBuild.application == "Desk Remote Lab.app")
    let policy = DeskManagedPolicy.current()
    #expect(policy.server == nil && policy.ticket == nil && policy.disableAutoUpdate)
    let base = try DeskAPI(server: DeskAPI.defaultServer).baseURL
    #expect(base.host == "desk2-test.dizzyma.com")
    #expect(base.scheme == "https" && base.port == 44206)
    for invalid in ["https://183.195.251.174:44205", "http://127.0.0.1:8787",
                    DeskAPI.defaultServer + ".invalid", DeskAPI.defaultServer + "/admin"] {
        #expect(throws: DeskError.self) { _ = try DeskAPI(server: invalid) }
    }
}

@Test func rtcPathProgress() {
    var state = RTCSession.Progress()
    let udp = "candidate:1 1 udp 34 192.0.2.1 4080 typ "
    #expect(state.failure(connected: false).contains("应答"))
    state.observe(kind: "offer", value: "", local: false)
    state.observe(kind: "ice", value: udp + "relay", local: false)
    state.observe(kind: "ice", value: udp + "host", local: true)
    #expect(state.failure(connected: false).contains("完整"))
    state.observe(kind: "ice", value: udp + "host", local: false)
    #expect(state.failure(connected: false).contains("双方"))
    state.observe(kind: "ice", value: udp + "srflx", local: true)
    #expect(state.failure(connected: false).contains("对方的公网映射"))
    state.observe(kind: "ice", value: udp + "srflx", local: false)
    #expect(state.failure(connected: false).contains("已交换"))
    #expect(state.failure(connected: true).contains("首帧"))
    #expect(!state.failure(connected: false).contains("192.0.2.1"))
}

@Test func rtcPathFactsNameTheCauseWithoutAddresses() {
    var state = RTCSession.Progress()
    let udp = "candidate:1 1 udp 34 192.0.2.1 4080 typ srflx"
    state.observe(kind: "offer", value: "", local: false)
    for local in [true, false] { state.observe(kind: "ice", value: udp, local: local) }
    var path = RTCSession.PathFacts()
    path.read("ice=host/host tunnel=1")
    #expect(path.values.isEmpty)
    #expect(state.failure(connected: false, path: path).contains("手机热点"))
    path.read("path held=0 tunnel=1 varies=0 sent=12 seen=0 address=192.0.2.1 answered=x")
    #expect(path.summary == "held=0 tunnel=1 varies=0 sent=12 seen=0")
    #expect(state.failure(connected: false, path: path).contains("TUN"))
    path.read("path held=2 tunnel=1 varies=1")
    #expect(state.failure(connected: false, path: path).contains("出口端口"))
}

@Test func rtcCaptureDiagnosticsKeepOnlyStageAndTiming() {
    var capture = RTCSession.CaptureDiagnostics()
    capture.read("capture_ready_ms=12 private")
    #expect(capture.summary == "capture=pending capture_ready_ms=-1")
    capture.read("capture: arbitrary private message")
    #expect(capture.summary == "capture=start_failed capture_ready_ms=-1")
    capture = .init()
    capture.read("capture_ready_ms=57")
    capture.read("capture stopped private")
    #expect(capture.summary == "capture=stopped capture_ready_ms=57")
    capture.read("no display")
    #expect(capture.state == "no_display")
}

@Test func rtcCountsOnlyCompletePresentationWindows() {
    var stats = RTCSession.Presentation()
    stats.read("t_ms=1000 presented=0 gap_ms=0")
    stats.read("first_present_ms=1500")
    stats.read("t_ms=2000 presented=30 gap_ms=34 replaced=6")
    stats.read("t_ms=3000 presented=60 gap_ms=17 replaced=0")
    stats.read("t_ms=4000 presented=0 gap_ms=1017 replaced=2")
    stats.read("t_ms=4000 presented=90 gap_ms=5 replaced=1")
    #expect(stats.summary == "first_ms=1500 sample_ms=2000 presented=60 max_gap_ms=1017 replaced=2")
}
#endif
