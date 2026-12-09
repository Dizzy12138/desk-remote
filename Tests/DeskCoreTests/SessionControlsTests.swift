import DeskCore
import Foundation
import Testing

@Test func decodesSessionControlsFromSnapshotAndLease() throws {
    let snapshot = """
    {
      "code": "123456789",
      "activeSession": {
        "lease": "6f1c2a8e-58b4-4a52-9a52-0b0f0f6f1c2a", "controllerName": "iPhone", "controllerOrgName": "",
        "external": false, "method": "assigned", "expires": 1700000000000, "startedAt": 1699999990000,
        "displayIndex": 0, "controls": { "privacyScreen": true, "blockInput": false, "lockOnEnd": true }
      }
    }
    """
    let device = try JSONDecoder().decode(DeskLocalDevice.self, from: Data(snapshot.utf8))
    #expect(device.activeSession?.controls == DeskSessionControls(privacyScreen: true, blockInput: false, lockOnEnd: true))
    #expect(device.activeSession?.controls?.needsHostGuard == true)

    let lease = """
    {
      "lease": "6f1c2a8e-58b4-4a52-9a52-0b0f0f6f1c2a", "state": "active", "address": "100.64.0.9",
      "capabilities": { "clipboard": true, "fileTransfer": true, "maxFileTransferMb": 1024,
                        "privacyScreen": true, "remoteLock": false, "resumableUpload": true },
      "controls": { "blockInput": true }, "streamPath": "relay"
    }
    """
    let decoded = try JSONDecoder().decode(DeskLease.self, from: Data(lease.utf8))
    #expect(decoded.controls == DeskSessionControls(privacyScreen: false, blockInput: true, lockOnEnd: false))
    #expect(decoded.streamPath == "relay")
    #expect(decoded.capabilities?.privacyScreen == true)
    #expect(decoded.capabilities?.remoteLock == false)
    #expect(decoded.capabilities?.resumableUpload == true)
}

@Test func olderServersDecodeWithControlsUnavailable() throws {
    let legacy = """
    { "lease": "6f1c2a8e-58b4-4a52-9a52-0b0f0f6f1c2a", "state": "active",
      "capabilities": { "clipboard": true, "fileTransfer": false, "maxFileTransferMb": 50 } }
    """
    let decoded = try JSONDecoder().decode(DeskLease.self, from: Data(legacy.utf8))
    #expect(decoded.controls == nil)
    #expect(decoded.capabilities?.fileTransfer == false)
    #expect(decoded.capabilities?.privacyScreen == false)
    #expect(decoded.capabilities?.remoteLock == false)
    #expect(decoded.capabilities?.resumableUpload == false)

    let empty = try JSONDecoder().decode(DeskSessionControls.self, from: Data("{}".utf8))
    #expect(empty == .off)
    #expect(!empty.needsHostGuard)

    let session = """
    { "lease": "6f1c2a8e-58b4-4a52-9a52-0b0f0f6f1c2a", "controllerName": "Mac", "controllerOrgName": "Org",
      "external": true, "method": "password" }
    """
    #expect(try JSONDecoder().decode(DeskHostSession.self, from: Data(session.utf8)).controls == nil)
}

@Test func plansUploadChunksAndClampsToServerLimit() {
    let mib = 1024 * 1024
    #expect(DeskTransferPlan.chunkSize(serverLimit: 64 * mib) == 8 * mib)
    #expect(DeskTransferPlan.chunkSize(serverLimit: 4 * mib) == 4 * mib)
    #expect(DeskTransferPlan.chunkSize(serverLimit: nil) == 8 * mib)
    #expect(DeskTransferPlan.chunkSize(serverLimit: 0) == 8 * mib)

    let size = 20 * mib + 5
    #expect(DeskTransferPlan.nextChunk(offset: 0, size: size, chunkSize: 8 * mib) == 0..<(8 * mib))
    #expect(DeskTransferPlan.nextChunk(offset: 16 * mib, size: size, chunkSize: 8 * mib) == (16 * mib)..<size)
    // Resuming from a server-reported offset that is not chunk aligned.
    #expect(DeskTransferPlan.nextChunk(offset: 3, size: size, chunkSize: 8 * mib) == 3..<(8 * mib + 3))
    #expect(DeskTransferPlan.nextChunk(offset: size, size: size, chunkSize: 8 * mib) == nil)
    #expect(DeskTransferPlan.nextChunk(offset: -1, size: size, chunkSize: 8 * mib) == nil)
}

@Test func plansRangeResumeForDownloads() {
    #expect(DeskTransferPlan.rangeHeader(existingBytes: 0) == nil)
    #expect(DeskTransferPlan.rangeHeader(existingBytes: 1_048_576) == "bytes=1048576-")

    #expect(DeskTransferPlan.parseContentRange("bytes 100-199/1000") ==
        DeskTransferPlan.ContentRange(start: 100, end: 199, total: 1000))
    #expect(DeskTransferPlan.parseContentRange("bytes */1000") ==
        DeskTransferPlan.ContentRange(start: nil, end: nil, total: 1000))
    #expect(DeskTransferPlan.parseContentRange("bytes 5-4/10") == nil)
    #expect(DeskTransferPlan.parseContentRange("items 0-1/2") == nil)
    #expect(DeskTransferPlan.parseContentRange(nil) == nil)

    #expect(DeskTransferPlan.downloadAction(status: 206, contentRange: "bytes 100-999/1000", existingBytes: 100) == .append)
    #expect(DeskTransferPlan.downloadAction(status: 206, contentRange: "bytes 0-999/1000", existingBytes: 100) == .restart)
    #expect(DeskTransferPlan.downloadAction(status: 200, contentRange: nil, existingBytes: 100) == .overwrite)
    #expect(DeskTransferPlan.downloadAction(status: 416, contentRange: "bytes */1000", existingBytes: 2000) == .restart)
    #expect(DeskTransferPlan.downloadAction(status: 404, contentRange: nil, existingBytes: 0) == .fail)

    let destination = URL(fileURLWithPath: "/tmp/DeskRemote/report.pdf")
    #expect(DeskTransferPlan.partURL(for: destination).lastPathComponent == "report.pdf.part")
    let taken: Set<String> = ["report.pdf", "report (1).pdf"]
    let unique = DeskTransferPlan.uniqueDestination(destination) { taken.contains($0.lastPathComponent) }
    #expect(unique.lastPathComponent == "report (2).pdf")
}

@Test func backsOffExponentiallyAndRetriesOnlyTransientStatuses() {
    #expect(DeskTransferPlan.retryDelay(attempt: 0) == .seconds(1))
    #expect(DeskTransferPlan.retryDelay(attempt: 3) == .seconds(8))
    #expect(DeskTransferPlan.retryDelay(attempt: 9) == .seconds(30))
    #expect(DeskTransferPlan.isRetryable(status: 503))
    #expect(DeskTransferPlan.isRetryable(status: 429))
    #expect(!DeskTransferPlan.isRetryable(status: 409))
    #expect(!DeskTransferPlan.isRetryable(status: 403))
}

@Test func switchesPathOnlyAfterTwoConsecutiveProbes() {
    var hysteresis = DeskPathHysteresis(current: .direct)
    #expect(hysteresis.observe(.relay) == nil)
    #expect(hysteresis.observe(.direct) == nil)
    #expect(hysteresis.observe(.relay) == nil)
    #expect(hysteresis.observe(nil) == nil)   // an unknown probe breaks the streak
    #expect(hysteresis.observe(.relay) == nil)
    #expect(hysteresis.observe(.relay) == .relay)
    #expect(hysteresis.current == .relay)
    #expect(hysteresis.observe(.relay) == nil)
    #expect(hysteresis.observe(.direct) == nil)
    #expect(hysteresis.observe(.direct) == .direct)

    #expect(DeskNetworkPath(direct: true, relay: nil, latencyMs: 4).pathClass == .direct)
    #expect(DeskNetworkPath(direct: false, relay: "sha", latencyMs: 40).pathClass == .relay)
    #expect(DeskNetworkPath(direct: false, relay: nil, latencyMs: nil).pathClass == nil)
}

@Test func neverExceedsUserChosenQuality() {
    let fourK = DeskStreamProfile(tier: "2160p60", width: 3840, height: 2160, fps: 60, codec: "hevc", bitrateKbps: 50_000)
    let relay = DeskStreamProfile(tier: "1080p60", width: 1920, height: 1080, fps: 60, codec: "hevc", bitrateKbps: 12_000)
    #expect(StreamQuality.auto.capped(fourK, direct: true) == fourK)
    #expect(StreamQuality.high.capped(fourK, direct: true).height == 1440)
    #expect(StreamQuality.standard.capped(fourK, direct: false).bitrateKbps == 12_000)
    #expect(StreamQuality.high.capped(relay, direct: false) == relay)
}
