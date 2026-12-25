#if DESK_RTC2 && DEBUG && os(macOS)
import Foundation
import Testing
@testable import DeskCore

private actor Receipt {
    var received = false
    func mark() { received = true }
}

// Run only with the temporary loopback fixture. No desktop or personal credentials are used.
@Test(.enabled(if: ProcessInfo.processInfo.environment["DESK_RTC_FIXTURE"] != nil))
func rtcApprovedVideoAndReconnect() async throws {
    let env = ProcessInfo.processInfo.environment
    let server = try #require(env["DESK_RTC_FIXTURE"])
    try #require(URL(string: server)?.host == "127.0.0.1")
    let helper = URL(fileURLWithPath: try #require(env["DESK_RTC_TEST_HELPER"]))
    let host = try DeskAPI(server: server, key: #require(env["DESK_RTC_HOST"]))
    let viewer = try DeskAPI(server: server, key: #require(env["DESK_RTC_VIEW"]))
    let password = UUID().uuidString
    try await host.heartbeat(ready: true, address: nil, encoders: ["h264"])
    try await host.setConnectionPassword(password: password)
    let code = try await host.localDeviceCode()
    try #require(code.count == 9)
    for _ in 0..<2 {
        let start = ContinuousClock.now
        try await viewer.requireRTCServer()
        let pending = try await viewer.acquire(code: code, password: password)
        try #require(pending.isPending)
        let lease = pending.lease
        try await host.decideHostSession(lease: lease, approve: true)
        let active = try await viewer.sessionStatus(lease: lease)
        try active.requireDirectPolicy()
        try #require(active.rtc == true)
        let local = try await host.localDevice()
        try #require(local.activeSession?.rtc == true)
        #expect(active.rtcFileMB == 10)
        #expect(local.activeSession?.rtcFileMB == 10)
        let receipt = Receipt()
        let sender = RTCSession(testWindowHelper: helper)
        let receiver = RTCSession(testWindowHelper: helper)
        let sending = Task { try await sender.run(api: host, lease: lease, host: true, fileMB: local.activeSession?.rtcFileMB) }
        let viewing = Task {
            try await receiver.run(api: viewer, lease: lease, host: false, fileMB: active.rtcFileMB) { await receipt.mark() }
        }
        while await !receipt.received && start.duration(to: .now) < .seconds(15) {
            try await Task.sleep(for: .milliseconds(20))
        }
        let rendered = await receipt.received
        print("RTC test first presentation including consent: \(start.duration(to: .now))")
        let deadline = ContinuousClock.now + .seconds(3)
        while await !receiver.inputReady && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        let connected = await receiver.inputReady
        #expect(connected)
        await receiver.stop()
        await sender.stop()
        try await viewer.release(lease)
        try await sending.value
        try await viewing.value
        #expect(rendered)
        let released = try await host.localDevice()
        #expect(released.activeSession == nil)
    }
}
#endif
