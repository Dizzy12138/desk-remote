#if os(macOS)
import Darwin
import DeskCore
import Foundation
import Testing
@testable import DeskAgent

@Test func streamRecoveryLimitsFastChecksAndResetsAfterSuccess() {
    var schedule = StreamRecoverySchedule()
    func retry(_ issue: DeskHostIssue?) -> Bool { schedule.retrySoon(after: issue) }
    for _ in 0..<3 {
        #expect(retry(.stream))
        #expect(retry(.starting))
    }
    #expect(!retry(.stream))
    #expect(!retry(.starting))
    #expect(!retry(nil))
    #expect(retry(.starting))
    for issue: DeskHostIssue in [.network, .capture, .capturePermission, .accessibilityPermission, .receiveDisabled] {
        #expect(!retry(issue))
    }
}

private func event(_ expires: Int? = 45_000, lease: String = "first", source: String = "100.64.0.3",
                   pin: String? = "1234", active: Bool = true) throws -> DeskHostEventPayload {
    let expiry = expires.map { ",\"expires\":\($0)" } ?? ""
    let job = pin.map { #"{"lease":"\#(lease)","source":"\#(source)","pin":"\#($0)"}"# } ?? "null"
    let session = active ? """
    {"lease":"\(lease)","controllerName":"test","controllerOrgName":"org","controllerAddress":"\(source)",
     "external":false,"method":"direct","directOnly":true,"transfer":{"token":"test","maxFileTransferMb":2}\(expiry)}
    """ : "null"
    let data = #"{"localDevice":{"code":"123456789","activeSession":\#(session)},"pairingJob":\#(job)}"#
    let decoded = try DeskHostEventPayload.decodeEvent("snapshot", payload: data)
    return try #require(decoded)
}

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = HostAuthorization.Time(milliseconds: 0)
    func read() -> HostAuthorization.Time { lock.withLock { value } }
    func advance(_ seconds: Int, wall: Bool = true) {
        lock.withLock {
            value.monotonic += .seconds(seconds)
            if wall { value.milliseconds += Double(seconds) * 1000 }
        }
    }
}

private actor Server {
    private var event: DeskHostEventPayload
    private(set) var requests = 0
    private(set) var closed: [String?] = []
    private var offline = false
    private var delayedPairing: (AsyncStream<Void>, AsyncStream<Void>.Continuation)?
    init(_ initial: DeskHostEventPayload) { event = initial }
    func update(_ incoming: DeskHostEventPayload) { event = incoming }
    func disconnect() { offline = true }
    func device() throws -> DeskLocalDevice {
        requests += 1
        if offline { throw URLError(.timedOut) }
        return event.localDevice
    }
    func holdPairing(until gate: AsyncStream<Void>, entered: AsyncStream<Void>.Continuation) {
        delayedPairing = (gate, entered)
    }
    func pairing() async -> PairingJob? {
        let result = event.pairingJob
        if let (gate, entered) = delayedPairing {
            delayedPairing = nil
            entered.yield()
            for await _ in gate { break }
        }
        return result
    }
    func close(_ lease: String?) { closed.append(lease) }
    nonisolated func authorization(_ clock: Clock) -> HostAuthorization {
        HostAuthorization(device: { try await self.device() }, pairing: { await self.pairing() },
                          clock: clock.read) { _, lease in await self.close(lease) }
    }
}

struct HostAuthorizationTests {
    @Test func pausedHostIgnoresEventsAndRequiresANewPoll() async throws {
        let clock = Clock(), payload = try event()
        let server = Server(payload), access = server.authorization(clock)
        await access.refreshIfDue(connected: true)
        let previous = try #require(await access.current?.generation)
        await access.setReceiving(false)
        await access.observe(payload)
        await access.refreshIfDue(connected: false)
        #expect(await server.requests == 1)
        #expect(await server.closed == ["first"])
        #expect(await access.current == nil)
        #expect(await access.pendingJob == nil)
        await server.update(try event(lease: "second"))
        await access.setReceiving(true)
        #expect(await access.current == nil)
        await access.refreshIfDue(connected: true)
        #expect(await access.current?.session?.lease == "second")
        #expect(await access.current?.generation != previous)
    }

    @Test func keepalivesAndRepeatedSSEDoNotRenewAuthorization() async throws {
        let clock = Clock(), payload = try event(nil)
        let server = Server(payload), access = server.authorization(clock)
        await access.observe(payload)
        #expect(await access.current == nil)
        await access.refreshIfDue(connected: true)
        await server.disconnect()
        clock.advance(9)
        await access.refreshIfDue(connected: true)
        #expect(await server.requests == 1)
        clock.advance(1)
        await access.refreshIfDue(connected: true)
        #expect(await server.requests == 2)
        clock.advance(19)
        await access.observe(payload)
        await access.expireIfNeeded()
        #expect(await access.current?.session?.lease == "first")
        clock.advance(1)
        await access.expireIfNeeded()
        #expect(await access.current == nil)
        #expect(await access.pendingJob == nil)
        #expect(await server.closed == ["first"])
    }

    @Test func serverExpiryCanBeRenewedButOnlyByAnAuthenticatedPoll() async throws {
        let clock = Clock(), server = Server(try event(14_000))
        let access = server.authorization(clock)
        await access.refreshIfDue(connected: true)
        clock.advance(10)
        let renewal = try event(24_000)
        await server.update(renewal)
        await access.refreshIfDue(connected: true)
        clock.advance(5)
        #expect(await access.current?.session?.expires == 24_000)
        await access.observe(try event(600_000))
        clock.advance(9, wall: false)
        await access.expireIfNeeded()
        #expect(await access.current == nil)
        #expect(await server.closed == ["first"])
    }

    @Test func revokedEventsAndHttpDenialsEndImmediately() async throws {
        let clock = Clock(), server = Server(try event())
        let access = server.authorization(clock)
        let denial: DeskError
        do {
            _ = try DeskHostEventPayload.decodeEvent("ended", payload: #"{"status":401}"#)
            Issue.record("ended was ignored")
            return
        } catch let error as DeskError {
            denial = error
        }
        for error in [denial, .response("forbidden", status: 403), .response("unauthorized", status: 401)] {
            await access.refreshIfDue(connected: true)
            #expect(await access.pendingJob != nil)
            #expect(await access.failed(error))
            #expect(await access.current == nil)
            #expect(await access.pendingJob == nil)
        }
        await access.refreshIfDue(connected: true)
        await access.observe(try event(pin: nil, active: false))
        #expect(await access.current == nil)
        #expect(await server.closed.count == 4)
    }

    @Test func missingPushRecoversPinAndCancellationWhileSSEIsConnected() async throws {
        let clock = Clock(), server = Server(try event(pin: nil))
        let access = server.authorization(clock)
        await access.refreshIfDue(connected: true)
        #expect(await access.pendingJob == nil)
        await server.update(try event(pin: "4321"))
        clock.advance(10)
        await access.refreshIfDue(connected: true)
        #expect(await access.pendingJob?.pin == "4321")
        await server.update(try event(pin: nil))
        clock.advance(10)
        await access.refreshIfDue(connected: true)
        #expect(await access.pendingJob == nil)
    }

    @Test func nullOrReplacedPinAndMismatchedSourceCannotBeSubmitted() async throws {
        let clock = Clock(), original = try event(), server = Server(original)
        let access = server.authorization(clock)
        await access.refreshIfDue(connected: false)
        let candidate = try #require(await access.pendingJob)
        let generation = try #require(await access.current?.generation)
        #expect(await access.confirm(candidate, generation: generation))
        await access.observe(try event(pin: nil))
        #expect(await access.pendingJob == nil)
        #expect(await !access.confirm(candidate, generation: generation))
        await access.observe(original)
        await server.update(try event(pin: "4321"))
        #expect(await !access.confirm(candidate, generation: generation))
        #expect(await access.pendingJob?.pin == "4321")
        await access.observe(original)
        await server.update(try event(source: "100.64.0.9"))
        #expect(await !access.confirm(candidate, generation: generation))
        #expect(await access.pendingJob == nil)
        await access.observe(try event(lease: "next"))
        #expect(await access.current == nil)
    }

    @Test func latePollCannotUndoRevocation() async throws {
        let original = try event(), clock = Clock()
        let (stream, gate) = AsyncStream<Void>.makeStream()
        let (started, enter) = AsyncStream<Void>.makeStream()
        let access = HostAuthorization(device: {
            enter.yield()
            for await _ in stream { break }
            return original.localDevice
        }, pairing: { original.pairingJob }, clock: clock.read) { _, _ in }
        let request = Task { await access.refreshIfDue(connected: true) }
        for await _ in started { break }
        await access.observe(try event(pin: nil, active: false))
        gate.finish()
        await request.value
        #expect(await access.current == nil)
        #expect(await access.pendingJob == nil)
    }

    @Test func pinWithdrawalWinsOverInFlightConfirmation() async throws {
        let clock = Clock(), server = Server(try event())
        let access = server.authorization(clock)
        await access.refreshIfDue(connected: true)
        let candidate = try #require(await access.pendingJob)
        let generation = try #require(await access.current?.generation)
        let (stream, gate) = AsyncStream<Void>.makeStream()
        let (started, entered) = AsyncStream<Void>.makeStream()
        await server.holdPairing(until: stream, entered: entered)
        let pending = Task { await access.confirm(candidate, generation: generation) }
        for await _ in started { break }
        await access.observe(try event(pin: nil))
        gate.finish()
        let approved = await pending.value
        #expect(!approved)
        #expect(await access.pendingJob == nil)
        #expect(await access.current?.generation == generation)
    }

    @Test func idleEventsDoNotForceAHeartbeatOrExtendTheDeadline() async throws {
        let clock = Clock(), idle = try event(pin: nil, active: false)
        let server = Server(idle), access = server.authorization(clock)
        await access.refreshIfDue(connected: true)
        let generation = try #require(await access.current?.generation)
        clock.advance(29)
        await access.observe(idle)
        #expect(await access.current?.generation == generation)
        clock.advance(1)
        await access.expireIfNeeded()
        #expect(await access.current == nil)
    }

    @Test func staleTransferCannotRestoreAuthorizationAfterRevocation() async throws {
        let temp = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let files = PeerFileHost(api: try DeskAPI(server: RTCBuild.lab ? DeskAPI.defaultServer : "http://127.0.0.1:1"), incomingDirectory: temp)
        let session = try event().localDevice.activeSession
        await files.observe(session: session, generation: 1)
        let epoch = await files.transferEpoch
        let part = temp.appending(path: "incomplete.part")
        try Data([1]).write(to: part)
        await files.observe(session: nil, generation: 2)
        await files.observe(session: session, generation: 1)
        if case .forbidden = await files.authorize("Bearer test", epoch: epoch) {} else { Issue.record("stale file token accepted") }
        #expect(!FileManager.default.fileExists(atPath: part.path))
        let original = temp.appending(path: "user.txt")
        try Data([1]).write(to: original)
        try HostFileOutbox.enqueue(original, lease: "first", stateDirectory: temp)
        try HostFileOutbox.enqueue(original, lease: "next", stateDirectory: temp)
        HostFileOutbox.discard(lease: "first", stateDirectory: temp)
        #expect(HostFileOutbox.drain(stateDirectory: temp, lease: "next").count == 1)
        #expect(FileManager.default.fileExists(atPath: original.path))
    }
}
/// Exercise the real Process lifecycle, with no real media binary, port probe or network listener.
private struct SleepHost {
    let directory: URL
    let script: URL
    let address = "100.64.0.2"
    var config: URL { directory.appending(path: "sunshine.conf") }
    var marker: URL { directory.appending(path: "sunshine.conf.pid") }

    init() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "host-stop-\(UUID().uuidString)")
        script = directory.appending(path: "fixture")
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: false,
                                  attributes: [.posixPermissions: 0o700])
        // Skip credential creation altogether. The script writes only its own PID then execs sleep at the same PID.
        try Data("{}".utf8).write(to: directory.appending(path: "credentials.json"))
        try Data("test".utf8).write(to: directory.appending(path: "local-password"))
        let bytes = Data("#!/bin/sh\nset -eu\nprintf '%s' \"$$\" > \"$1.pid\"\nexec /bin/sleep 10\n".utf8)
        try bytes.write(to: script)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
    }

    func processID(of host: ManagedSunshine) async throws -> pid_t {
        // Wait for the child itself to signal readiness. The test clock for
        // expiry is advanced only after this handshake, never during startup.
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if let text = try? String(contentsOf: marker, encoding: .utf8), let pid = pid_t(text), pid > 1 {
                return pid
            }
            guard await host.running else {
                throw DeskError.response("Isolated host is not running before the PID handshake.")
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw DeskError.response("Isolated child did not signal readiness within 5 seconds.")
    }
}

extension HostAuthorizationTests {
    enum End: CaseIterable, Sendable { case denied, emptySnapshot, expired }

    @Test(arguments: End.allCases)
    func revocationStopsRunningChildAndFencesOldStarts(_ reason: End) async throws {
        let fixture = try SleepHost()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let media = ManagedSunshine(directory: fixture.directory, executable: { fixture.script }, portReady: { ip in
            #expect(ip == fixture.address)
            return false
        })
        let clock = Clock(), initial = try event(5_000)
        let access = HostAuthorization(device: { initial.localDevice }, pairing: { initial.pairingJob },
                                       clock: clock.read) { generation, _ in
            await media.stop(revokedAt: generation)
        }
        await access.refreshIfDue(connected: true)
        let generation = try #require(await access.current?.generation)
        do {
            try await media.start(address: fixture.address, generation: generation)
            let pid = try await fixture.processID(of: media)
            #expect(await media.running)
            #expect(kill(pid, 0) == 0)
            let lines = try String(contentsOf: fixture.config, encoding: .utf8).split(separator: "\n")
            #expect(lines.filter { $0.hasPrefix("bind_address") } == ["bind_address = 100.64.0.2"])
            #expect(lines.filter { $0.hasPrefix("address_family") } == ["address_family = ipv4"])
            switch reason {
            case .denied: await access.failed(DeskError.response("denied", status: 403))
            case .emptySnapshot: await access.observe(try event(pin: nil, active: false))
            case .expired:
                clock.advance(5)
                await access.expireIfNeeded()
            }
            let exited = kill(pid, 0) == -1 && errno == ESRCH
            #expect(exited)
            #expect(await !media.running)
            #expect(await access.current == nil)
            #expect(await access.pendingJob == nil)
            try FileManager.default.removeItem(at: fixture.marker)
            try? await media.start(address: fixture.address, generation: generation)
            #expect(await !media.running)
            #expect(!FileManager.default.fileExists(atPath: fixture.marker.path))
        } catch {
            await media.stop()
            throw error
        }
        await media.stop()
    }

    @Test func nonMeshAddressNeverLaunchesChild() async throws {
        let fixture = try SleepHost()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let media = ManagedSunshine(directory: fixture.directory, executable: { fixture.script }, portReady: { _ in false })
        for ip in ["0.0.0.0", "127.0.0.1", "192.168.1.5", "100.128.0.1"] {
            do {
                try await media.start(address: ip, generation: 1)
                Issue.record("Non-mesh input was accepted.")
            } catch DeskError.response { /* Expected rejection before touching the process. */ }
            #expect(await !media.running)
            await media.stop()
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.marker.path))
    }

    @Test func startupInterruptedByRevocationCannotResume() async throws {
        let fixture = try SleepHost()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let (resume, gate) = AsyncStream<Void>.makeStream()
        let (started, entered) = AsyncStream<Void>.makeStream()
        let media = ManagedSunshine(directory: fixture.directory, executable: { fixture.script }, portReady: { _ in
            entered.yield()
            for await _ in resume { break }
            return false
        })
        let clock = Clock(), initial = try event()
        let access = HostAuthorization(device: { initial.localDevice }, pairing: { nil },
                                       clock: clock.read) { generation, _ in
            await media.stop(revokedAt: generation)
        }
        await access.refreshIfDue(connected: true)
        let generation = try #require(await access.current?.generation)
        let startup = Task {
            defer { entered.finish() }
            try? await media.start(address: fixture.address, generation: generation)
        }
        var paused = false
        for await _ in started { paused = true; break }
        await access.revoke()
        gate.finish()
        await startup.value
        #expect(paused)
        #expect(await !media.running)
        await media.stop()
        #expect(!FileManager.default.fileExists(atPath: fixture.marker.path))
    }
}
#endif
