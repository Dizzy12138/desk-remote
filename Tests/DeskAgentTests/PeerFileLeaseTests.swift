#if os(macOS)
import DeskCore
import Foundation
import Testing
@testable import DeskAgent

struct PeerFileLeaseTests {
    private func session(_ lease: String, token: String) throws -> DeskHostSession {
        let json = """
        {"lease":"\(lease)","controllerName":"Test","controllerOrgName":"Org","controllerAddress":"100.64.0.5",
         "external":false,"method":"direct","directOnly":true,"transfer":{"token":"\(token)","maxFileTransferMb":2}}
        """
        return try JSONDecoder().decode(DeskHostSession.self, from: Data(json.utf8))
    }

    // An aborted request can complete its read or hash after a rapid reconnect
    // reuses the same file ID. Neither its path nor callbacks may touch the new file.
    @Test(arguments: ["lease", "token", "revoke"])
    func lateUploadCallbacksCannotChangeANewTransfer(_ change: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = PeerFileHost(api: try DeskAPI(server: RTCBuild.lab ? DeskAPI.defaultServer : "http://127.0.0.1:1"), incomingDirectory: directory)
        let file = UUID().uuidString.lowercased()
        let digest = String(repeating: "a", count: 64)
        func reserve(_ epoch: UInt64, offset: Int = 0) async -> PeerFileHost.UploadStart {
            await host.beginUpload(fileId: file, epoch: epoch, name: "fixture", size: 4, sha256: digest,
                                   offset: offset, bodyLength: 4 - offset, maxBytes: 1024)
        }
        let first = try session("first", token: "initial")
        await host.observe(session: first, generation: 1)
        let old = await host.transferEpoch
        guard case .ready(let original) = await reserve(old) else { Issue.record("Initial reservation failed"); return }
        try Data([1]).write(to: original)
        await host.observe(session: first, generation: 1)
        #expect(await host.transferEpoch == old)
        if change == "revoke" { await host.observe(session: nil, generation: 2) }
        let next = try session(change == "lease" ? "second" : "first", token: change == "revoke" ? "initial" : "next")
        await host.observe(session: next, generation: change == "token" ? 1 : 3)
        let current = await host.transferEpoch
        #expect(current != old)
        #expect(!FileManager.default.fileExists(atPath: original.path))
        let nextToken = try #require(next.transfer?.token)
        if case .forbidden = await host.authorize("Bearer \(nextToken)", epoch: old) {} else {
            Issue.record("Retired connection was accepted under the replacement grant")
        }
        guard case .ready(let replacement) = await reserve(current) else { Issue.record("New reservation failed"); return }
        #expect(original != replacement)
        try Data([4, 5]).write(to: replacement)
        await host.pauseUpload(fileId: file, epoch: old)
        await host.discardUpload(fileId: file, epoch: old)
        #expect(await host.finishUpload(fileId: file, epoch: old, name: "fixture", size: 4, sha256: digest) == nil)
        if case .invalid = await reserve(old) {} else { Issue.record("Old reservation was restored") }
        #expect(await host.uploadedOffset(fileId: file, epoch: old) == nil)
        #expect(await host.uploadedOffset(fileId: file, epoch: current) == 2)
        #expect(try Data(contentsOf: replacement) == Data([4, 5]))
        if case .mismatch(current: 2) = await reserve(current, offset: 2) {} else {
            Issue.record("Stale cleanup released the active reservation")
        }
        await host.pauseUpload(fileId: file, epoch: current)
        if case .ready(let resumed) = await reserve(current, offset: 2) {
            #expect(resumed == replacement)
        } else { Issue.record("Resumption within the same lease failed") }
        await host.shutdown()
        #expect(!FileManager.default.fileExists(atPath: replacement.path))
    }
}
#endif
