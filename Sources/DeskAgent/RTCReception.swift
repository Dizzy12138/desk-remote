import DeskCore
import Foundation

/// The authorization watchdog owns this process even if the signaling request stalls.
actor RTCReception {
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
