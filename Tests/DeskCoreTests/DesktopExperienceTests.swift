#if os(macOS)
import Darwin
import Foundation
import DeskCore
import Testing

@Test func deviceCodePasteNeverChangesTheTargetByTruncation() {
    #expect(DeskEntry.formattedInput(" ００１ ２３４-５６７ \n") == "001234567")
    #expect(DeskEntry.validCode("001234567"))
    for invalid in ["1234567890", "123456789\n987654321", "1234a56789", "abcdefghj", "", "1234"] {
        #expect(!DeskEntry.validCode(DeskEntry.formattedInput(invalid)))
    }
}

@Test func onlyWebDownloadsAreOffered() {
    #expect(DeskEntry.downloadURL("https://updates.example.org/release.pkg?v=1") != nil)
    for value in ["file:///tmp/desk", "deskremote://enroll", "https://user:password@host", "http://host",
                  "javascript:alert(1)", "https://host:0/", "https://host/#foo"] {
        #expect(DeskEntry.downloadURL(value) == nil)
    }
}

@Test func localHistoryNeverReintroducesRevokedDevices() throws {
    var items = DeskDeviceHistory()
    let list = (1...15).map { DeskDevice(id: String($0), name: "Computer \($0)", lastSeen: nil, status: .ready, occupied: false) }
    for device in list { items.record(device.id) }
    items.record("9")
    items.toggle("12")
    #expect(items.devices(list, filter: .recent, query: "").first?.id == "9")
    #expect(items.recent.count == 12)
    #expect(items.devices(list, filter: .favorites, query: "computer").count == 1)
    #expect(items.devices([list[2]], filter: .favorites, query: "").isEmpty)
    #expect(!String(decoding: try JSONEncoder().encode(items), as: UTF8.self).contains("Computer"))
    items.clearRecent()
    #expect(items.recent.isEmpty)
    #expect(items.favorites == ["12"])
}

@Test func loginAgentProbeDistinguishesAStaleFileFromALiveLock() throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let reception = DeskReception(directory: dir)
    #expect(!reception.agentRunning)
    let fd = open(dir.appending(path: "agent-run.lock").path, O_WRONLY | O_CREAT | O_CLOEXEC, 0o600)
    try #require(fd >= 0)
    defer { close(fd) }
    #expect(!reception.agentRunning)
    try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
    #expect(reception.agentRunning)
    try #require(flock(fd, LOCK_UN) == 0)
    #expect(!reception.agentRunning)
}

@Test func pauseSurvivesRestartsWithoutChangingIdentity() throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appending(path: "agent.json")
    let registration = Data("fixture-only".utf8)
    try registration.write(to: file)
    let reception = DeskReception(directory: dir)
    #expect(reception.enabled)
    try reception.pause()
    try reception.pause()
    #expect(!DeskReception(directory: dir).enabled)
    try reception.resume()
    #expect(reception.enabled)
    try FileManager.default.createSymbolicLink(at: dir.appending(path: "receive-disabled"), withDestinationURL: file)
    #expect(!reception.enabled)
    #expect(throws: DeskError.self) { try reception.resume() }
    #expect(try Data(contentsOf: file) == registration)
}
#endif
