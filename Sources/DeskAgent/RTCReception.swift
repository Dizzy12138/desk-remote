import DeskCore
import Foundation

/// The authorization watchdog owns this process even if the signaling request stalls.
actor RTCReception {
    /// Asks the media program about the screen permission. A new process each time: the answer never changes within one.
    /// `request` lets macOS ask the user, once. `test` takes one small picture, because macOS 15 asks a second time when
    /// the screen is first captured; better now, with somebody at this Mac, than when a remote user connects.
    @discardableResult static func permission(_ action: String) async -> Bool {
        let process = Process()
        process.executableURL = RTCBuild.executable
        process.arguments = ["permission", action]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return await withCheckedContinuation { done in
            process.terminationHandler = { done.resume(returning: $0.terminationStatus == 0) }
            do { try process.run() } catch {
                process.terminationHandler = nil
                done.resume(returning: false)
            }
        }
    }

    private var fence: UInt64 = 0
    private var active: String?
    private var worker: Task<Void, Never>?
    private var media: RTCSession?

    func stop(at generation: UInt64) async {
        fence = max(fence, generation)
        worker?.cancel()
        worker = nil
        let old = media
        media = nil
        active = nil
        await old?.stop()
    }

    func observe(_ session: DeskHostSession?, generation: UInt64, api: DeskAPI) async {
        guard generation >= fence, active != session?.lease else { return }
        await stop(at: generation)
        guard fence == generation, let session, session.directOnly == true, session.rtc == true,
              let expiry = session.expires, expiry > Date().timeIntervalSince1970 * 1000 else { return }
        let channel = RTCSession()
        active = session.lease
        media = channel
        worker = Task {
            do { 
                try await channel.run(api: api, lease: session.lease, host: true, fileMB: session.rtcFileMB,
                                      stun: session.stun, trustable: session.trustableController)
            }
            catch { if !Task.isCancelled { FileHandle.standardError.write(Data("视频直连已结束。\n".utf8)) } }
            guard !Task.isCancelled, active == session.lease else { return }
            try? await api.disconnectHostSession(lease: session.lease)
        }
    }
}
