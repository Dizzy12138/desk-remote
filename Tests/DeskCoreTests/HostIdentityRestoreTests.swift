#if os(macOS)
import Darwin
import Foundation
import Testing
@testable import DeskCore

struct HostIdentityRestoreTests {
    private typealias Restore = HostIdentityRestore

    private struct Fixture {
        let directory = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appending(path: "desk-restore-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        var state: URL { directory.appending(path: "agent.json") }
        var backup: URL { directory.appending(path: "prior.json") }
        let server = RTCBuild.lab ? DeskAPI.defaultServer : "https://desk.example.invalid:9443"
        let id = UUID().uuidString.lowercased()
        var approved: Restore.Authority {
            .init(device: { _, _ in .init(state: .approved, id: self.id) },
                  controller: { _, _ in UUID(uuidString: self.id) })
        }

        var original: [String: Any] {
            ["server": server, "id": id, "name": "Fixture", "deploymentRegistered": true,
             "hostOnlyDeployment": true, "localConnectionPassword": "original-only", "future": ["example": 27]]
        }
        func write(_ changes: [String: Any], to target: URL? = nil) throws {
            let data = try JSONSerialization.data(withJSONObject: original.merging(changes) { _, next in next })
            try data.write(to: target ?? state, options: .atomic)
        }
        func read() throws -> [String: Any] {
            try #require(JSONSerialization.jsonObject(with: Data(contentsOf: state)) as? [String: Any])
        }
    }

    private func fixture(_ test: (Fixture) async throws -> Void) async throws {
        let f = Fixture()
        try FileManager.default.createDirectory(at: f.directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: f.directory) }
        try await test(f)
        let files = try FileManager.default.contentsOfDirectory(atPath: f.directory.path)
        #expect(!files.contains { $0.hasPrefix(".restore-") })
    }

    @Test func backupsSupplyOnlyMissingFields() async throws {
        try await fixture { f in
            try f.write(["credential": NSNull()])
            try f.write(["name": "Other", "id": f.id.uppercased(), "credential": "restored",
                         "controllerKey": "do-not-import", "localConnectionPassword": "do-not-import",
                         "unknown": true], to: f.backup)
            let prior = try Data(contentsOf: f.backup)
            try await Restore.fromBackup(f.backup, serviceURL: f.server, stateFile: f.state, authority: f.approved)
            let result = try f.read()
            #expect(result["credential"] as? String == "restored")
            #expect(result["controllerKey"] == nil)
            #expect(result["unknown"] == nil)
            #expect(result["name"] as? String == "Fixture")
            #expect(result["localConnectionPassword"] as? String == "original-only")
            #expect(result["future"] as? [String: Int] == ["example": 27])
            #expect(try Data(contentsOf: f.backup) == prior)
            var info = stat()
            #expect(lstat(f.state.path, &info) == 0)
            #expect(info.st_mode & 0o7777 == 0o600)
            #expect(info.st_nlink == 1)
            await #expect(throws: Restore.Failure.complete) { try await Restore.fromBackup(f.backup, serviceURL: f.server, stateFile: f.state, authority: f.approved) }
        }
    }

    @Test func existingControllerOrDeviceKeyIsNeverReplaced() async throws {
        try await fixture { f in
            try f.write(["credential": "old-device", "controllerKey": "old-controller"], to: f.backup)
            try f.write(["credential": "current-device", "hostOnlyDeployment": false])
            try await Restore.fromBackup(f.backup, serviceURL: f.server, stateFile: f.state, authority: f.approved)
            var value = try f.read()
            #expect(value["credential"] as? String == "current-device")
            #expect(value["controllerKey"] as? String == "old-controller")
            try f.write(["controllerKey": "current-controller", "hostOnlyDeployment": false])
            try await Restore.fromBackup(f.backup, serviceURL: f.server, stateFile: f.state, authority: f.approved)
            value = try f.read()
            #expect(value["credential"] as? String == "old-device")
            #expect(value["controllerKey"] as? String == "current-controller")
        }
    }

    @Test func unrelatedOrIncompleteBackupsLeaveOriginalUntouched() async throws {
        try await fixture { f in
            try f.write(["hostOnlyDeployment": false])
            let original = try Data(contentsOf: f.state)
            let cases: [[String: Any]] = [
                ["id": UUID().uuidString], ["id": "not-a-uuid"], ["server": "https://elsewhere.example.invalid"],
                ["pendingInvitation": "pending"], ["awaitingApproval": true], ["credential": "  "],
                ["controllerKey": NSNull()], ["credential": "bad\r\nvalue"]
            ]
            for changes in cases {
                try f.write(changes.merging(["credential": "device", "controllerKey": "controller"]) { old, _ in old },
                            to: f.backup)
                await #expect(throws: Restore.Failure.self) { try await Restore.fromBackup(f.backup, serviceURL: f.server, stateFile: f.state, authority: f.approved) }
                #expect(try Data(contentsOf: f.state) == original)
            }
            try Data(count: 65_537).write(to: f.backup)
            await #expect(throws: Restore.Failure.invalid) { try await Restore.fromBackup(f.backup, serviceURL: f.server, stateFile: f.state, authority: f.approved) }
            #expect(try Data(contentsOf: f.state) == original)
        }
    }

    @Test func legacyLookupUsesOnlyRequiredAccountNames() async throws {
        try await fixture { f in
            var requests = [String]()
            func recover(_ account: String) throws -> String { requests.append(account); return "fixture-value" }
            try f.write(["hostOnlyDeployment": false, "credential": "existing"])
            let path = f.state.standardizedFileURL.path
            try await Restore.fromLegacy(serviceURL: f.server, stateFile: f.state, authority: f.approved, recover: recover)
            #expect(requests == ["controller:\(path)"])
            #expect(try f.read()["credential"] as? String == "existing")
            requests.removeAll()
            try f.write(["deploymentRegistered": false, "hostOnlyDeployment": false])
            try await Restore.fromLegacy(serviceURL: f.server, stateFile: f.state, authority: f.approved, recover: recover)
            #expect(requests == ["device:\(path)"])
            requests.removeAll()
            try f.write(["hostOnlyDeployment": false])
            try await Restore.fromLegacy(serviceURL: f.server, stateFile: f.state, authority: f.approved, recover: recover)
            #expect(requests == ["device:\(path)", "controller:\(path)"])
        }
    }

    @Test func invalidOriginalNeverRequestsKeys() async throws {
        try await fixture { f in
            var requests = 0
            func restore(_ server: String) async throws {
                try await Restore.fromLegacy(serviceURL: server, stateFile: f.state, authority: f.approved) { _ in requests += 1; return "unused" }
            }
            await #expect(throws: Restore.Failure.unsafe) { try await restore(f.server) }
            #expect(!FileManager.default.fileExists(atPath: f.state.path))
            try f.write([:])
            await #expect(throws: Restore.Failure.mismatch) { try await restore(f.server + "/") }
            let invalid: [[String: Any]] = [
                ["id": "x"], ["name": NSNull()], ["server": "https://user:password@example.invalid"],
                ["awaitingApproval": true], ["pendingInvitation": "x"], ["credential": 9], ["credential": "current"]
            ]
            for changes in invalid {
                try f.write(changes)
                let original = try Data(contentsOf: f.state)
                await #expect(throws: Restore.Failure.self) { try await restore(f.server) }
                #expect(try Data(contentsOf: f.state) == original)
            }
            #expect(requests == 0)
        }
    }

    @Test func cancellationAndPostSwapFailureAreLossless() async throws {
        try await fixture { f in
            try f.write(["hostOnlyDeployment": false])
            let original = try Data(contentsOf: f.state)
            await #expect(throws: CancellationError.self) {
                try await Restore.fromLegacy(serviceURL: f.server, stateFile: f.state, authority: f.approved) { account in
                    if account.hasPrefix("controller:") { throw CancellationError() }
                    return "first-key"
                }
            }
            #expect(try Data(contentsOf: f.state) == original)
            await #expect(throws: CancellationError.self) {
                try await Restore.fromLegacy(serviceURL: f.server, stateFile: f.state, authority: f.approved, afterSwap: {
                    throw CancellationError()
                }) { _ in "key" }
            }
            #expect(try Data(contentsOf: f.state) == original)
        }
    }

    @Test func concurrentlyChangedFilesAreNeverReplaced() async throws {
        try await fixture { f in
            for atomic in [true, false] {
                try f.write([:])
                let newer = Data("newer registration".utf8)
                await #expect(throws: Restore.Failure.changed) {
                    try await Restore.fromLegacy(serviceURL: f.server, stateFile: f.state, authority: f.approved) { _ in
                        try newer.write(to: f.state, options: atomic ? .atomic : [])
                        return "obsolete"
                    }
                }
                #expect(try Data(contentsOf: f.state) == newer)
            }
            try f.write([:])
            let lock = open(f.directory.appending(path: "state.lock").path, O_WRONLY | O_CREAT, 0o600)
            try #require(lock >= 0)
            defer { close(lock) }
            try #require(flock(lock, LOCK_EX | LOCK_NB) == 0)
            await #expect(throws: Restore.Failure.changed) {
                try await Restore.fromLegacy(serviceURL: f.server, stateFile: f.state, authority: f.approved) { _ in "unused" }
            }
            #expect(try f.read()["credential"] == nil)
        }
    }

    @Test func authorityMustApproveDeviceAndMatchingControllerBeforeCommit() async throws {
        try await fixture { f in
            try f.write(["credential": "keep-device", "hostOnlyDeployment": false])
            try f.write(["credential": "obsolete", "controllerKey": "from-backup"], to: f.backup)
            let original = try Data(contentsOf: f.state)
            for scenario in ["offline", "pending", "other", "no-controller", "wrong-controller", "unknown"] {
                var queried = [String]()
                let checker = Restore.Authority(device: { url, key in
                    #expect(url == f.server && key == "keep-device")
                    queried.append("device")
                    if scenario == "offline" { throw URLError(.notConnectedToInternet) }
                    if scenario == "unknown" { throw DeskError.response("untrusted") }
                    return .init(state: scenario == "pending" ? .pending : .approved,
                                 id: scenario == "other" ? UUID().uuidString : f.id)
                }, controller: { url, key in
                    #expect(url == f.server && key == "from-backup")
                    queried.append("controller")
                    return scenario == "no-controller" ? nil : UUID()
                })
                let failure: Restore.Failure = scenario == "offline" ? .offline : scenario == "unknown" ? .unverified : .denied
                await #expect(throws: failure) {
                    try await Restore.fromBackup(f.backup, serviceURL: f.server, stateFile: f.state, authority: checker)
                }
                let calls = scenario.hasSuffix("controller") ? ["device", "controller"] : ["device"]
                #expect(queried == calls)
                #expect(try Data(contentsOf: f.state) == original)
            }
        }
    }

    @Test func existingControllerRequiresValidationAndHostOnlySkipsIt() async throws {
        try await fixture { f in
            var requests = [String]()
            let checker = Restore.Authority(device: { _, key in
                requests.append(key)
                return .init(state: .approved, id: f.id)
            }, controller: { _, key in requests.append(key); return nil })
            try f.write(["controllerKey": "existing", "hostOnlyDeployment": false])
            await #expect(throws: Restore.Failure.denied) {
                try await Restore.fromLegacy(serviceURL: f.server, stateFile: f.state, authority: checker) { _ in "device" }
            }
            #expect(requests == ["device", "existing"])
            #expect(try f.read()["credential"] == nil)
            try f.write([:])
            try await Restore.fromLegacy(serviceURL: f.server, stateFile: f.state, authority: checker) { _ in "device" }
            #expect(requests == ["device", "existing", "device"])
        }
    }

    @Test func rejectsSoftHardAndDirectoryLinksOnBothSides() async throws {
        try await fixture { f in
            let real = f.directory.appending(path: "real.json")
            try f.write(["credential": "not-to-be-read"], to: real)
            try f.write([:])
            let fm = FileManager.default
            for hard in [false, true] {
                for item in [f.backup, f.state] {
                    if item == f.state { try fm.removeItem(at: item) }
                    if hard { try fm.linkItem(at: real, to: item) }
                    else { try fm.createSymbolicLink(at: item, withDestinationURL: real) }
                    await #expect(throws: Restore.Failure.unsafe) { try await Restore.fromBackup(f.backup, serviceURL: f.server, stateFile: f.state, authority: f.approved) }
                    try fm.removeItem(at: item)
                    if item == f.state { try f.write([:]) }
                }
            }
            let alias = f.directory.appending(path: "alias")
            try fm.createSymbolicLink(at: alias, withDestinationURL: f.directory)
            await #expect(throws: Restore.Failure.unsafe) {
                try await Restore.fromBackup(alias.appending(path: "real.json"), serviceURL: f.server, stateFile: f.state, authority: f.approved)
            }
            await #expect(throws: Restore.Failure.unsafe) {
                try await Restore.fromBackup(real, serviceURL: f.server, stateFile: alias.appending(path: "agent.json"), authority: f.approved)
            }
            #expect(try f.read()["credential"] == nil)
        }
    }
}
#endif
