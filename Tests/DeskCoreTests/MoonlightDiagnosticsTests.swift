#if os(macOS)
import DeskCore
import Foundation
import Testing

@Test func lossyReconnectReservesHeadroomWithoutReducingFPS() throws {
    let diagnostics = try MoonlightDiagnostics()
    let log = diagnostics.directory.appending(path: "Moonlight-1.log")
    let profile = DeskStreamProfile(tier: "1080p60", width: 1440, height: 900, fps: 60,
                                    codec: "hevc", bitrateKbps: 12000)
    for (value, expected) in [("18.86", 6000), ("3", 9000), ("0.39", 12000), ("nan", 12000), ("101", 12000)] {
        try Data("Frames dropped by your network connection: \(value)%\n".utf8).write(to: log)
        let result = profile.reconnectBudget(lossPercent: diagnostics.sample(after: .packet).networkLossPercent)
        #expect(result.bitrateKbps == expected)
        #expect(result.fps == 60 && result.width == 1440 && result.height == 900)
        #expect(try StreamQuality.arguments(address: "100.64.0.1", profile: result, paceMetal: true).contains("--frame-pacing"))
    }
}

@Test func componentExitWakesProbeAndTimeoutStillStopsIt() async throws {
    for _ in 0..<8 {
        let result = try await MacTools.run(URL(fileURLWithPath: "/bin/echo"), ["ready"], timeout: 2)
        #expect(result.status == 0)
        #expect(String(decoding: result.data, as: UTF8.self) == "ready\n")
    }
    await #expect(throws: DeskError.self) {
        try await MacTools.run(URL(fileURLWithPath: "/bin/sleep"), ["5"], timeout: 0)
    }
}

@Test func playerLaunchNeedsVideoEvidence() {
    var state = MoonlightVideoState.waiting
    #expect(state.exitMessage(failed: false, early: true) != nil)
    #expect(state.exitMessage(failed: false, early: false) != nil)
    #expect(state.reading("Test decode\nRendering frame rate: 60.00 FPS") == .waiting)
    #expect(state.reading("No video traffic was ever received from the host!") == .noTraffic)
    #expect(state.reading("Decoder failed to initialize after successful test") == .waiting)
    state = state.reading("Connected\nRendering frame rate: 0.00 FPS")
    #expect(state == .waiting)
    state = state.reading("Received first video packet after 75 ms")
    #expect(state == .packet)
    #expect(state.exitMessage(failed: false, early: false) != nil)
    #expect(state.reading("Global video stats\nRendering frame rate: 0.00 FPS") == .noFrame)
    for invalid in ["NaN FPS", "inf FPS", "-1 FPS", "60", "0.00 FPS", "60 FPS demo", "1e2 FPS"] {
        #expect(state.reading("Rendering frame rate: \(invalid)") == .packet)
    }
    state = state.reading("Rendering frame rate: 59.94 FPS\n")
    #expect(state == .rendering)
    #expect(state.exitMessage(failed: false, early: true) == nil)
    #expect(state.reading("Terminating connection due to lack of a successful video frame") == .noFrame)
}

@Test func playerReadsOnlyOwnLogsAndRemovesThem() throws {
    let manager = FileManager.default
    let other = try MoonlightDiagnostics()
    let otherLog = other.directory.appending(path: "Moonlight-1.log")
    try Data("Global video stats\nRendering frame rate: 60.0 FPS".utf8).write(to: otherLog)
    var path: String = ""
    do {
        let current = try MoonlightDiagnostics()
        path = current.directory.path
        try manager.createSymbolicLink(at: current.directory.appending(path: "Moonlight-test.log"),
                                       withDestinationURL: otherLog)
        try Data("Rendering frame rate: 60.0 FPS".utf8).write(to: current.directory.appending(path: "other.log"))
        #expect(current.read(after: .waiting) == .waiting)
        let log = current.directory.appending(path: "Moonlight-2.log")
        var text = Data("Received first video packet after 44 ms\n".utf8)
        text.append(Data(repeating: 65, count: 180_000))
        text.append(Data("\nFailed to initialize video capture/encoding. (Error 503)".utf8))
        try text.write(to: log)
        let evidence = current.read(after: .waiting)
        #expect(evidence == .captureFailed)
        #expect(evidence.exitMessage(failed: false, early: true)?.contains("503") == true)
    }
    #expect(!manager.fileExists(atPath: path))
    #expect(other.read(after: .waiting) == .rendering)
}

@Test func cancelledHelperCannotStartNewPairing() async throws {
    let dir = try MoonlightDiagnostics()
    let flag = dir.directory.appending(path: "started")
    let task = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try await MacTools.run(URL(fileURLWithPath: "/usr/bin/touch"), [flag.path])
    }
    await #expect(throws: CancellationError.self) { _ = try await task.value }
    #expect(!FileManager.default.fileExists(atPath: flag.path))
}

@Test func metalOverrideIsScopedToPlayback() throws {
    let root = try MoonlightDiagnostics()
    let profile = root.directory.appending(path: "operator")
    let original = profile.appending(path: "Moonlight.ini")
    let shared = try MoonlightDiagnostics(profile: profile)
    let seed = "[General]\r\nrenderer=0\r\nmdns=false\r\n[hosts]\r\nrenderer=1\r\n"
    try Data(seed.utf8).write(to: original)
    let stream = try MoonlightDiagnostics(profile: profile, metal: true)
    let path = "moonlight-stream.com/Moonlight.ini"
    #expect(try String(contentsOf: stream.directory.appending(path: path), encoding: .utf8)
        == "[General]\nrenderer=2\nmdns=false\n[hosts]\nrenderer=1\n")
    #expect(try String(contentsOf: shared.directory.appending(path: path), encoding: .utf8) == seed)
}

@Test func portablePlayersShareOnlyTheirScopedIdentity() throws {
    let root = try MoonlightDiagnostics()
    let profile = root.directory.appending(path: "operator")
    let writer = try MoonlightDiagnostics(profile: profile)
    let settings = "moonlight-stream.com/Moonlight.ini"
    let seed = try String(contentsOf: writer.directory.appending(path: settings), encoding: .utf8)
    #expect(seed.contains("confwarnings=false"))
    #expect(!seed.contains("connwarnings=false"))
    #expect(seed.contains("mdns=false"))
    #expect(FileManager.default.fileExists(atPath: writer.directory.appending(path: "portable.dat").path))
    try Data("test-only".utf8).write(to: writer.directory.appending(path: settings))
    try Data("Failed to initialize video capture/encoding".utf8)
        .write(to: writer.directory.appending(path: "Moonlight-1.log"))
    let reader = try MoonlightDiagnostics(profile: profile)
    #expect(try String(contentsOf: reader.directory.appending(path: settings), encoding: .utf8) == "test-only")
    #expect(reader.read(after: .waiting) == .waiting)
    let separate = try MoonlightDiagnostics(profile: root.directory.appending(path: "other"))
    #expect(try String(contentsOf: separate.directory.appending(path: settings), encoding: .utf8) == seed)
    let fake = root.directory.appending(path: "linked")
    try FileManager.default.createSymbolicLink(at: fake, withDestinationURL: profile)
    #expect(throws: (any Error).self) { _ = try MoonlightDiagnostics(profile: fake) }
}

@Test func pairingCheckWaitsForThePrivateProfileToBeSaved() throws {
    let root = try MoonlightDiagnostics()
    let ini = root.directory.appending(path: "Moonlight.ini")
    func ready(host: Bool = true) -> Bool {
        MoonlightDiagnostics.canCheckPairing(in: root.directory, requireHost: host)
    }
    #expect(!ready(host: false))
    let general = "[General]\r\ncertificate=a\r\nkey=b\r\nuniqueid=c\r\n"
    try Data(general.utf8).write(to: ini)
    #expect(ready(host: false))
    #expect(!ready())
    try Data((general + "[hosts]\n1\\srvcert=@ByteArray()\n").utf8).write(to: ini)
    #expect(!ready())
    try Data((general + "[hosts]\n1\\srvcert=@ByteArray(example)\n").utf8).write(to: ini)
    #expect(ready())
    let now = ContinuousClock.now
    let player = URL(fileURLWithPath: "/test/Moonlight")
    let hint = try #require(RecentDesktop(device: "a", address: "100.64.0.1", profile: root.directory,
                                          executable: player, now: now))
    func warm(_ device: String = "a", _ address: String = "100.64.0.1", _ seconds: Int = 1) -> Bool {
        hint.matches(device: device, address: address, profile: root.directory,
                     executable: player, now: now + .seconds(seconds))
    }
    #expect(warm())
    let samePath = URL(fileURLWithPath: root.directory.path, isDirectory: false)
    #expect(hint.matches(device: "a", address: "100.64.0.1", profile: samePath, executable: player))
    #expect(!hint.matches(device: "a", address: "100.64.0.1", profile: samePath,
                          executable: URL(fileURLWithPath: "/other/Moonlight")))
    #expect(!warm("b"))
    #expect(!warm("a", "100.64.0.2"))
    #expect(warm("a", "100.64.0.1", 59))
    #expect(!warm("a", "100.64.0.1", 60))
    try Data(contentsOf: ini).write(to: ini, options: .atomic)
    #expect(!warm())
    let link = root.directory.appending(path: "backup")
    try FileManager.default.moveItem(at: ini, to: link)
    try FileManager.default.createSymbolicLink(at: ini, withDestinationURL: link)
    #expect(!ready(host: false))
}

@Test func lossNeedsLiveVideoAndOneUninterruptedPoorInterval() throws {
    let reader = try MoonlightDiagnostics()
    let log = reader.directory.appending(path: "Moonlight-1.log")
    let packet = "00:00:12 - SDL Info (0): Received first video packet after 700 ms\n"
    let poor = "00:00:14 - SDL Info (0): Connection status update: 1\n"
    let okay = "00:00:18 - SDL Info (0): Connection status update: 0\n"
    var window = MoonlightSample.LossWindow()
    func sustained(_ sample: MoonlightSample, at now: ContinuousClock.Instant) -> Bool {
        window.sustained(sample, at: now)
    }
    let start = ContinuousClock.now
    func read(_ contents: String) throws -> MoonlightSample {
        try Data(contents.utf8).write(to: log)
        return reader.sample(after: .waiting)
    }
    let waiting = try read(poor)
    #expect(!sustained(waiting, at: start))
    #expect(!sustained(waiting, at: start + .seconds(11)))
    let first = try read(packet + poor)
    #expect(!sustained(first, at: start + .seconds(12)))
    #expect(!sustained(first, at: start + .seconds(21)))
    let recovered = try read(packet + poor + okay + poor)
    #expect(!sustained(recovered, at: start + .seconds(22)))
    #expect(sustained(recovered, at: start + .seconds(32)))
    let good = try read(packet + poor + okay)
    #expect(!sustained(good, at: start + .seconds(33)))
    for suffix in ["", "10\n", "1", "2\n", "1x\n", "1\nStopping video stream...\n"] {
        let invalid = try read(packet + "00:00:11 - SDL Info (0): Connection status update: " + suffix)
        #expect(!sustained(invalid, at: start + .seconds(40)))
        #expect(!sustained(invalid, at: start + .seconds(55)))
    }
    let hiddenRecovery = try read(packet + poor + okay + String(repeating: "x", count: 140000))
    #expect(!sustained(hiddenRecovery, at: start + .seconds(56)))
    #expect(!sustained(hiddenRecovery, at: start + .seconds(69)))
    let terminal = "00:00:16 - SDL Error (0): Failed to recreate decoder after reset\n"
    #expect(try read(packet + terminal).canRetryDecoder)
    for message in ["Failed to initialize video capture/encoding", "No video traffic was ever received from the host!"] {
        #expect(try !read(terminal + message).canRetryDecoder)
    }
}

@Test func automaticStepRequiresServerDirectLadder() throws {
    let hi = StreamQuality.ultra.profile(negotiated: nil, direct: true)
    let mid = StreamQuality.high.profile(negotiated: nil, direct: true)
    let lo = StreamQuality.standard.profile(negotiated: nil, direct: true)
    let slow = DeskStreamProfile(tier: "1080p30", width: 1920, height: 1080, fps: 30, codec: "h264", bitrateKbps: 10000)
    func stream(_ steps: [DeskStreamProfile], quality: String = "auto") -> DeskStreamNegotiation {
        DeskStreamNegotiation(quality: quality, codec: "h264", direct: hi, relay: mid, ladder: .init(direct: steps))
    }
    let valid = stream([hi, mid, lo, slow])
    #expect(valid.lowerDirectProfile(after: hi) == mid)
    #expect(valid.lowerDirectProfile(after: mid) == lo)
    #expect(valid.lowerDirectProfile(after: lo) == slow)
    #expect(valid.lowerDirectProfile(after: slow) == nil)
    #expect(stream([hi, mid], quality: "2160p60").lowerDirectProfile(after: hi) == nil)
    for bad in [[], [mid], [mid, hi], [hi, lo], [hi, hi], [hi, mid, lo, slow, slow],
                [hi, .init(tier: "1440p60", width: 2560, height: 1440, fps: 60, codec: "h264", bitrateKbps: 90000)]] {
        #expect(stream(bad).lowerDirectProfile(after: hi) == nil)
    }
}

@Test func liveLogPreservesTransitionsAcrossBurstsAndSplitLines() throws {
    let reader = try MoonlightDiagnostics()
    var cursor = MoonlightDiagnostics.Cursor()
    let log = reader.directory.appending(path: "Moonlight-2.log")
    let status = "00:00:01 - SDL Info (0): Connection status update: "
    try Data(("Received first video packet after 60 ms\n" + status).utf8).write(to: log)
    let writer = try FileHandle(forWritingTo: log)
    defer { try? writer.close() }
    try writer.seekToEnd()
    #expect(reader.poll(&cursor).state == .packet)
    try writer.write(contentsOf: Data("1\n".utf8))
    #expect(reader.poll(&cursor).poorConnection)
    for _ in 0..<3 {
        try writer.write(contentsOf: Data(String(repeating: "Network dropped 1 frame\n", count: 4000).utf8))
        #expect(reader.poll(&cursor).poorConnection)
    }
    try writer.write(contentsOf: Data((status + "0\n").utf8))
    #expect(!reader.poll(&cursor).poorConnection)
    try writer.write(contentsOf: Data((status + "1\n").utf8))
    #expect(reader.poll(&cursor).poorConnection)
    try writer.write(contentsOf: Data(repeating: 65, count: 270000))
    #expect(!reader.poll(&cursor).poorConnection)
}
#endif
