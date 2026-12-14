import DeskCore
import Foundation
import Testing

private func summary(_ line: String) throws -> [String: Any] {
    #expect(line.hasPrefix(ConnectPhases.prefix))
    #expect(!line.contains("\n"))
    let data = Data(line.dropFirst(ConnectPhases.prefix.count).utf8)
    return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
}

@Test func controllerTimelineKeepsFirstMarksAndWritesOneSummary() throws {
    let origin = ContinuousClock.now
    var timeline = ConnectTimeline(origin: origin)
    let r1 = timeline.mark("network", at: origin + .milliseconds(150))
    #expect(r1)
    let r2 = timeline.mark("lease", at: origin + .milliseconds(420))
    #expect(r2)
    let r3 = timeline.mark("lease", at: origin + .milliseconds(900))
    #expect(!r3)
    let r4 = timeline.mark("sunshine", at: origin)
    #expect(!r4)
    let r5 = timeline.mark("unknown", at: origin)
    #expect(!r5)
    let r6 = timeline.mark("player", at: origin + .milliseconds(1500))
    #expect(r6)
    let r7 = timeline.mark("direct", at: origin + .milliseconds(700))
    #expect(r7)
    timeline.note("pairing", "skipped")
    timeline.note("pairing2", "100.64.0.1:47989")
    timeline.note("bad key", "pin")
    timeline.bind(lease: "3F2504E0-4F89-11D3-9A0C-0305E82C3301")
    timeline.bind(lease: "another")
    #expect(timeline["lease"] == 420)
    let finished = timeline.finish("packet", at: origin + .milliseconds(2000))
    let line = try #require(finished)
    let r8 = timeline.finish("failed")
    #expect(r8 == nil)
    let r9 = timeline.mark("frame")
    #expect(!r9)
    let json = try summary(line)
    #expect(json["v"] as? Int == 1)
    #expect(json["role"] as? String == "controller")
    #expect(json["os"] as? String == "mac")
    #expect(json["outcome"] as? String == "packet")
    #expect(json["totalMs"] as? Int == 2000)
    #expect(json["session"] as? String == ConnectPhases.sessionTag("3f2504e0-4f89-11d3-9a0c-0305e82c3301"))
    let phases = try #require(json["phases"] as? [String: Int])
    #expect(phases == ["network": 150, "lease": 420, "direct": 700, "player": 1500])
    // Schema order, not insertion order.
    #expect(line.range(of: "\"direct\"")!.lowerBound < line.range(of: "\"player\"")!.lowerBound)
    #expect(json["notes"] as? [String: String] == ["pairing": "skipped"])
    #expect(!line.lowercased().contains("3f2504e0-"))
}

@Test func sessionTagMatchesTheWindowsClient() {
    // SHA-256("lease-a") starts with cfdd1a8f. The C# and Python tests pin the same value.
    #expect(ConnectPhases.sessionTag("lease-a") == "cfdd1a8f")
    #expect(ConnectPhases.sessionTag(" LEASE-A ") == ConnectPhases.sessionTag("lease-a"))
    #expect(ConnectPhases.sessionTag(nil) == "")
    #expect(ConnectPhases.controller.first == "network")
    #expect(ConnectPhases.host == ["event", "sunshine", "pin", "reprobe", "launch", "rtsp", "connected", "encoder"])
}

@Test func playerMilestonesIgnoreTheTestDecoderAndFinalStatistics() {
    var reader = PlayerMilestones()
    let phases = reader.read(text: """
    00:00:01 - SDL Info (0): Test decode successful
    00:00:01 - SDL Info (0): Rendering frame rate: 142.00 FPS
    00:00:06 - SDL Info (0): Starting RTSP handshake...
    00:00:06 - SDL Info (0): Starting video stream...
    00:00:06 - SDL Info (0): Starting input stream...
    00:00:07 - SDL Info (0): Received first video packet after 200 ms
    00:00:08 - SDL Info (0): Rendering frame rate: 0.00 FPS
    00:00:08 - SDL Info (0): Rendering frame rate: NaN FPS
    00:00:09 - SDL Info (0): Rendering frame rate: 59.94 FPS
    """)
    #expect(phases == ["rtsp", "input", "packet", "frame"])
    var final = PlayerMilestones()
    let finalPhases = final.read(text: "Received first video packet after 9 ms\nGlobal video stats\nRendering frame rate: 59.94 FPS")
    #expect(finalPhases == ["packet"])
}

@Test func timingLogKeepsTheNewestSummaries() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "desk-timing-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(path: "connect-timing.log")
    #expect(ConnectTimingLog.tail(url, count: 3).isEmpty)
    for index in 0..<6 { try ConnectTimingLog.append(ConnectPhases.prefix + "{\"n\":\(index)}", to: url, keep: 4) }
    try ConnectTimingLog.append("not a summary", to: url)
    try ConnectTimingLog.append(ConnectPhases.prefix + "{}\ninjected", to: url)
    let lines = ConnectTimingLog.tail(url, count: 10)
    #expect(lines.count == 4)
    #expect(lines.last == ConnectPhases.prefix + "{\"n\":5}")
    #expect(ConnectTimingLog.tail(url, count: 1) == [ConnectPhases.prefix + "{\"n\":5}"])
}

#if os(macOS)
@Test func pollingCursorReportsPlayerPhasesOncePerLaunch() throws {
    let diagnostics = try MoonlightDiagnostics()
    let log = diagnostics.directory.appending(path: "Moonlight-1.log")
    try Data("Starting RTSP handshake...\nReceived first video".utf8).write(to: log)
    var cursor = MoonlightDiagnostics.Cursor()
    _ = diagnostics.poll(&cursor)
    #expect(cursor.reached == ["rtsp"])
    let handle = try FileHandle(forWritingTo: log)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(" packet after 3 ms\nStarting input stream...\nStarting RTSP handshake...\n".utf8))
    try handle.close()
    _ = diagnostics.poll(&cursor)
    #expect(cursor.reached == ["rtsp", "packet", "input"])
}
#endif
