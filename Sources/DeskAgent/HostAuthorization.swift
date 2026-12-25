import DeskCore
import Foundation

/// Only a fresh authenticated GET may extend access. SSE can withdraw it immediately or
/// wake an early poll, but an open TCP connection (including keepalives) proves nothing.
actor HostAuthorization {
    struct Snapshot: Sendable {
        let generation: UInt64
        let session: DeskHostSession?
    }

    struct Time: Sendable {
        var monotonic = ContinuousClock.now
        var milliseconds = Date().timeIntervalSince1970 * 1_000
    }

    private let device: @Sendable () async throws -> DeskLocalDevice
    private let pairing: @Sendable () async throws -> PairingJob?
    private let close: @Sendable (UInt64, String?) async -> Void
    private let clock: @Sendable () -> Time
    private var generation: UInt64 = 0
    private var pollRevision: UInt64 = 0
    private var closing = false
    private var receiving = true
    private var snapshot: Snapshot?
    private var deadline: ContinuousClock.Instant?
    private var nextCheck: ContinuousClock.Instant?
    private var jobRevision: UInt64 = 0
    private var job: PairingJob?
    private var jobDeadline: ContinuousClock.Instant?

    init(device: @escaping @Sendable () async throws -> DeskLocalDevice,
         pairing: @escaping @Sendable () async throws -> PairingJob?,
         clock: @escaping @Sendable () -> Time = { Time() },
         close: @escaping @Sendable (UInt64, String?) async -> Void) {
        self.device = device
        self.pairing = pairing
        self.clock = clock
        self.close = close
    }

    var current: Snapshot? {
        let time = clock()
        guard receiving, let deadline, time.monotonic < deadline,
              snapshot?.session?.expires.map({ $0 > time.milliseconds }) ?? true else { return nil }
        return snapshot
    }

    func setReceiving(_ enabled: Bool) async {
        guard receiving != enabled else { return }
        receiving = enabled
        // Fence any in-flight snapshot even if no player has been launched yet.
        if !enabled { await revoke() }
        else { nextCheck = nil }
    }

    /// The independent timer can still revoke files and video while a GET, direct probe,
    /// enrollment or local PIN request is stalled. Never allow a late response to reopen it.
    func expireIfNeeded() async {
        if snapshot != nil && current == nil { await revoke() }
    }

    func revoke() async {
        generation &+= 1
        let previous = snapshot
        snapshot = nil
        nextCheck = nil
        deadline = nil
        replaceJob(nil)
        guard let previous, !closing else { return }
        closing = true
        await close(generation, previous.session?.lease)
        closing = false
    }

    @discardableResult
    func failed(_ error: any Error) async -> Bool {
        switch error {
        case DeskError.unauthorized, DeskError.response(_, status: 401), DeskError.response(_, status: 403):
            let alreadyDenied = snapshot == nil
            await revoke()
            if alreadyDenied { nextCheck = clock().monotonic + .seconds(10) }
            return true
        default:
            // Connectivity failures may retry, but never move the deadline.
            await expireIfNeeded()
            return false
        }
    }

    func observe(_ event: DeskHostEventPayload) async {
        guard receiving else { return }
        let incoming = event.localDevice.activeSession
        let previous = snapshot?.session
        if let previous, incoming?.lease != previous.lease ||
            incoming?.controllerAddress != previous.controllerAddress || incoming?.directOnly != true ||
            (incoming?.expires ?? .infinity) <= clock().milliseconds {
            await revoke()
            return
        }
        if incoming == nil || incoming?.lease != previous?.lease {
            // Drop a stale in-flight GET, without restarting the idle host or forcing another
            // heartbeat on every empty SSE snapshot.
            pollRevision &+= 1
        }
        if incoming != previous { nextCheck = nil }
        replaceJob(event.pairingJob)
    }

    func refreshIfDue(connected: Bool) async {
        let start = clock().monotonic
        guard receiving, !closing, nextCheck.map({ start >= $0 }) ?? true else { return }
        let version = generation
        let poll = pollRevision
        nextCheck = start + .seconds(2)
        do {
            let fresh = try await device().activeSession
            guard version == generation, poll == pollRevision, !Task.isCancelled else { return }
            if let old = snapshot?.session, fresh?.lease != old.lease ||
                fresh?.controllerAddress != old.controllerAddress || fresh?.directOnly != true {
                await revoke()
                return
            }
            // Older servers omit expires. They still require a successful GET within 30 s.
            // Bound the window from request start, and check both clocks across sleep/clock changes.
            let now = clock()
            var limit = start + .seconds(30)
            if let expires = fresh?.expires {
                let remaining = min(30_000, expires - now.milliseconds)
                guard remaining > 0 else { await revoke(); return }
                limit = min(limit, now.monotonic + .milliseconds(remaining))
            }
            guard now.monotonic < limit else { await revoke(); return }
            let changed = fresh?.lease != snapshot?.session?.lease
            if changed { generation &+= 1 }
            snapshot = Snapshot(generation: generation, session: fresh)
            deadline = limit
            nextCheck = min(start + .seconds(connected ? 10 : 2), limit - .seconds(4))
            guard let fresh, fresh.rtc != true else { replaceJob(nil); return }
            // A live SSE connection can still miss the first PIN, or a mobile client's new PIN.
            let sessionVersion = generation
            let revision = jobRevision
            let pending = try await pairing()
            guard sessionVersion == generation, revision == jobRevision, current?.session?.lease == fresh.lease else { return }
            replaceJob(pending)
        } catch {
            await failed(error)
        }
    }

    var pendingJob: PairingJob? {
        let time = clock()
        guard let job, let active = current?.session, active.directOnly == true,
              job.lease == active.lease, job.source == active.controllerAddress, isTailnetIPv4(job.source),
              let jobDeadline, time.monotonic < jobDeadline, (job.expires ?? .infinity) > time.milliseconds
        else { return nil }
        return job
    }

    private func replaceJob(_ pending: PairingJob?) {
        jobRevision &+= 1
        if pending != job { jobDeadline = pending == nil ? nil : clock().monotonic + .seconds(120) }
        job = pending
    }

    /// Check the server's live job after Sunshine has a matching request, just before POST /api/pin.
    /// The server joins that job to a live lease. Null, a replacement PIN/source or a concurrent
    /// revocation cancels the old request. A temporary GET failure never permits submission.
    func confirm(_ candidate: PairingJob, generation expected: UInt64) async -> Bool {
        guard generation == expected, candidate == pendingJob else { return false }
        let revision = jobRevision
        do {
            let live = try await pairing()
            guard generation == expected, revision == jobRevision, candidate == pendingJob else { return false }
            replaceJob(live)
            return candidate == pendingJob
        } catch {
            await failed(error)
            return false
        }
    }

    func consumed(_ candidate: PairingJob) {
        if job == candidate { replaceJob(nil) }
    }
}
