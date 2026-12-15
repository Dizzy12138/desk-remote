import DeskCore
import DeskStreamC
import Foundation

// Safe Swift wrapper over the Desk Stream C ABI (stream/crates/desk-stream-ffi/include/desk_stream.h).
//
// Threading and ownership
// - C handles (ds_identity, ds_pair_op, ds_session) are owned by one final class each and freed exactly once in
//   its deinit. The classes are `@unchecked Sendable`: the handles are immutable after init and every C function
//   they call is documented thread-safe, so sharing them across tasks is sound.
// - Blocking C calls never run on the caller's executor: pairing waits on a dedicated thread, session stop runs on
//   a global queue.
// - Session callbacks arrive on core threads through `@convention(c)` functions with a retained context box
//   (`user_data`). The box is released in `on_terminated`, which the core calls exactly once and last. Events are
//   forwarded into an AsyncStream; video access units are copied (the C buffer lives only for the callback) and
//   handed to a `@Sendable` sink that must not block (StreamVideoRenderer hops to its own queue).

/// Library information.
public enum DeskStream {
    /// ABI version of the linked library.
    public static var abiVersion: UInt32 { ds_abi_version() }
    /// ABI version of the header this wrapper was compiled against.
    public static var headerABIVersion: UInt32 { UInt32(DS_ABI_VERSION) }
    /// The linked library implements at least the header's ABI.
    public static var isCompatible: Bool { abiVersion >= headerABIVersion }
    /// The core's monotonic clock (ns); stage and AU timestamps use it.
    public static func clockNowNs() -> UInt64 { ds_clock_now_ns() }

    /// Converts a core-clock timestamp to a ContinuousClock instant (exact for recent events).
    public static func instant(ofCoreNs ns: UInt64) -> ContinuousClock.Instant {
        let now = ContinuousClock.now
        let core = ds_clock_now_ns()
        return core >= ns ? now - .nanoseconds(Int64(clamping: core - ns)) : now
    }
}

// MARK: - Errors

/// A failed core call. `errorDescription` is the user-facing Chinese message; `detail` is the library's English
/// message for diagnostics (never shown as the main text).
public struct DeskStreamError: LocalizedError, Sendable, Equatable {
    public enum Code: UInt32, Sendable {
        case invalidArgument = 1, malformed, tooLarge, unsupported, crypto, io, timeout, tls, certificateMismatch
        case notPaired, pairingRejected, busy, host, rtsp, control, terminated, internalError, cancelled, pending
        case unknown = 0xFFFF
    }

    public let code: Code
    public let detail: String

    public init(code: Code, detail: String = "") {
        self.code = code
        self.detail = detail
    }

    /// Builds the error for `status`, reading the thread-local message. Call on the thread that made the call.
    init(status: ds_status) {
        code = Code(rawValue: UInt32(status.rawValue)) ?? .unknown
        detail = ds_last_error_message().map { String(cString: $0) } ?? ""
    }

    static func check(_ status: ds_status) throws {
        if status != DS_OK { throw DeskStreamError(status: status) }
    }

    public var errorDescription: String? { Self.message(for: code) }

    public static func message(for code: Code) -> String {
        switch code {
        case .invalidArgument: "串流参数无效。"
        case .malformed: "被控端返回了无法识别的串流数据。"
        case .tooLarge: "被控端返回的串流数据过大。"
        case .unsupported: "被控端不支持所请求的画质或编码。"
        case .crypto: "串流加密处理失败。"
        case .io: "无法连接被控端的串流服务，请检查两端的直连网络。"
        case .timeout: "连接被控端的串流服务超时。"
        case .tls: "与被控端建立安全连接失败。"
        case .certificateMismatch: "被控端的串流证书与配对时不一致，请重新连接以重新配对。"
        case .notPaired: "本机尚未与被控端配对，请重新连接以完成配对。"
        case .pairingRejected: "配对未通过：PIN 不正确，或被控端取消了配对。"
        case .busy: "被控端正忙（有未完成的配对或其他串流），请稍后再试。"
        case .host: "被控端串流服务返回错误。"
        case .rtsp: "与被控端协商串流失败。"
        case .control: "串流控制通道中断。"
        case .terminated: "串流已结束。"
        case .internalError: "串流组件内部错误。"
        case .cancelled: "操作已取消。"
        case .pending: "操作仍在进行中。"
        case .unknown: "串流组件返回了未知错误。"
        }
    }
}

/// Owns a raw pointer that is only used through thread-safe C functions.
struct UncheckedHandle: @unchecked Sendable {
    let pointer: OpaquePointer
}

// MARK: - Identity

/// The client certificate and RSA key the host pairs with. Generate once, export the PEM and store it privately.
public final class StreamIdentity: @unchecked Sendable {
    // @unchecked Sendable: `handle` is immutable and ds_identity is read-only and thread-safe in the core.
    let handle: OpaquePointer

    private init(handle: OpaquePointer) {
        self.handle = handle
    }

    deinit { ds_identity_free(handle) }

    /// Generates a fresh RSA-2048 identity (0.1–2 s: call off the main actor).
    public static func generate(commonName: String = "Desk Remote") throws -> StreamIdentity {
        var out: OpaquePointer?
        let status = commonName.withCString { ds_identity_generate($0, &out) }
        try DeskStreamError.check(status)
        guard let out else { throw DeskStreamError(code: .internalError) }
        return StreamIdentity(handle: out)
    }

    /// Loads an identity from a PEM certificate and a PEM PKCS#8 private key.
    public convenience init(certificatePEM: Data, privateKeyPEM: Data) throws {
        var out: OpaquePointer?
        let status = certificatePEM.withUnsafeBytes { cert in
            privateKeyPEM.withUnsafeBytes { key in
                ds_identity_from_pem(cert.bindMemory(to: UInt8.self).baseAddress, cert.count,
                                     key.bindMemory(to: UInt8.self).baseAddress, key.count, &out)
            }
        }
        try DeskStreamError.check(status)
        guard let out else { throw DeskStreamError(code: .internalError) }
        self.init(handle: out)
    }

    /// The certificate and private key as PEM.
    public func exportPEM() throws -> (certificate: Data, privateKey: Data) {
        var cert = ds_buffer()
        var key = ds_buffer()
        try DeskStreamError.check(ds_identity_export_pem(handle, &cert, &key))
        defer {
            ds_buffer_free(&cert)
            ds_buffer_free(&key)
        }
        return (Data(dsBuffer: cert), Data(dsBuffer: key))
    }
}

extension Data {
    init(dsBuffer buffer: ds_buffer) {
        if let data = buffer.data, buffer.len > 0 { self.init(bytes: data, count: buffer.len) } else { self.init() }
    }
}

// MARK: - Pairing

/// The result of pairing: persist both per host and pin later sessions with either.
public struct PairedHost: Sendable, Equatable {
    /// SHA-256 of the host certificate (32 bytes).
    public let fingerprint: Data
    /// The host certificate as PEM.
    public let certificatePEM: Data
    public let httpsPort: UInt16
}

public enum StreamPairing {
    /// PIN pairing with a host. The caller chose `pin` and arranges for the host to enter it (Desk Remote: the
    /// coordinator's pairing job, approved by the host agent). Waits up to ~5 minutes for the host. Honours Task
    /// cancellation: cancelling interrupts the pairing at once and throws `CancellationError`.
    public static func pair(identity: StreamIdentity, host: String, httpPort: UInt16 = 0, pin: String,
                            deviceName: String) async throws -> PairedHost {
        try Task.checkCancellation()
        let operation = try PairOperation(identity: identity, host: host, httpPort: httpPort, pin: pin,
                                          deviceName: deviceName)
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Result<PairedHost, DeskStreamError>, Never>) in
                // A dedicated thread: the wait can block for minutes and must not hold a cooperative-pool thread.
                let thread = Thread { continuation.resume(returning: operation.waitUntilDone()) }
                thread.name = "desk-stream-pair-wait"
                thread.start()
            }
        } onCancel: {
            operation.cancel()
        }
        switch result {
        case .success(let host):
            return host
        case .failure(let error):
            if error.code == .cancelled || Task.isCancelled { throw CancellationError() }
            throw error
        }
    }
}

/// One `ds_pair_op`.
final class PairOperation: @unchecked Sendable {
    // @unchecked Sendable: ds_pair_wait and ds_pair_cancel may race from different threads (documented in the
    // header); ds_pair_free runs only in deinit, after the waiting thread and the cancellation handler released
    // their references.
    private let handle: OpaquePointer

    init(identity: StreamIdentity, host: String, httpPort: UInt16, pin: String, deviceName: String) throws {
        var out: OpaquePointer?
        let status = host.withCString { hostPtr in
            pin.withCString { pinPtr in
                deviceName.withCString { namePtr in
                    var params = ds_pair_params()
                    params.size = UInt32(MemoryLayout<ds_pair_params>.size)
                    params.host = hostPtr
                    params.http_port = httpPort
                    params.pin = pinPtr
                    params.device_name = namePtr
                    return ds_pair_begin(identity.handle, &params, &out)
                }
            }
        }
        try DeskStreamError.check(status)
        guard let out else { throw DeskStreamError(code: .internalError) }
        handle = out
    }

    deinit { ds_pair_free(handle) }

    func cancel() { _ = ds_pair_cancel(handle) }

    /// Blocks until the pairing finished (or was cancelled).
    func waitUntilDone() -> Result<PairedHost, DeskStreamError> {
        var result = ds_pair_result()
        result.size = UInt32(MemoryLayout<ds_pair_result>.size)
        var status = ds_pair_wait(handle, UInt32.max, &result)
        while status == DS_ERR_PENDING { status = ds_pair_wait(handle, UInt32.max, &result) }
        guard status == DS_OK else { return .failure(DeskStreamError(status: status)) }
        defer { ds_buffer_free(&result.server_cert_pem) }
        let fingerprint = withUnsafeBytes(of: result.server_fingerprint) { Data($0) }
        return .success(PairedHost(fingerprint: fingerprint, certificatePEM: Data(dsBuffer: result.server_cert_pem),
                                   httpsPort: result.https_port))
    }
}

// MARK: - Session

public enum StreamCodec: UInt8, Sendable {
    case h264 = 1, hevc = 2, av1 = 3

    /// The bitstream helpers' codec; nil for AV1 (not decoded by the phase-0 player).
    public var bitstream: VideoBitstreamCodec? {
        switch self {
        case .h264: .h264
        case .hevc: .hevc
        case .av1: nil
        }
    }
}

public struct StreamSessionConfig: Sendable {
    public var host: String
    public var httpPort: UInt16 = 0
    /// Pinned host certificate: the PEM, the SHA-256 fingerprint (32 bytes), or both.
    public var serverCertificatePEM: Data?
    public var serverFingerprint: Data?
    public var width: UInt32
    public var height: UInt32
    public var fps: UInt32
    public var bitrateKbps: UInt32
    /// Preference, best first (at most 4).
    public var codecs: [StreamCodec] = [.hevc, .h264]
    /// 0 = the host's first app (Desktop).
    public var appID: UInt32 = 0
    public var hostDisplayMode = false

    public init(host: String, width: UInt32, height: UInt32, fps: UInt32, bitrateKbps: UInt32) {
        self.host = host
        self.width = width
        self.height = height
        self.fps = fps
        self.bitrateKbps = bitrateKbps
    }
}

/// Connection stages (once each, in order).
public enum StreamStage: UInt32, Sendable {
    case network = 1, paired, launched, rtsp, control, firstPacket, firstAccessUnit
}

public struct StreamStats: Sendable, Equatable {
    public var elapsedMicros: UInt64 = 0
    public var packetsReceived: UInt64 = 0
    public var packetsInvalid: UInt64 = 0
    public var packetsRecovered: UInt64 = 0
    public var packetsLost: UInt64 = 0
    public var framesDelivered: UInt64 = 0
    public var framesLost: UInt64 = 0
    public var framesDropped: UInt64 = 0
    public var idrRequests: UInt64 = 0
    public var rfiRequests: UInt64 = 0
    public var accessUnitBytes: UInt64 = 0
    public var videoBytes: UInt64 = 0
    public var fps: Double = 0
    public var bitrateKbps: Double = 0
    public var rttMs: UInt32 = 0
    public var decodeFailures: UInt64 = 0

    public init() {}

    init(_ s: ds_stats) {
        elapsedMicros = s.elapsed_us
        packetsReceived = s.packets_received
        packetsInvalid = s.packets_invalid
        packetsRecovered = s.packets_recovered
        packetsLost = s.packets_lost
        framesDelivered = s.frames_delivered
        framesLost = s.frames_lost
        framesDropped = s.frames_dropped
        idrRequests = s.idr_requests
        rfiRequests = s.rfi_requests
        accessUnitBytes = s.au_bytes
        videoBytes = s.video_bytes
        fps = s.fps
        bitrateKbps = s.bitrate_kbps
        rttMs = s.rtt_ms
        // v2 field: present when the library's struct covers it.
        if Int(s.size) >= MemoryLayout<ds_stats>.offset(of: \.decode_failures)! + 8 { decodeFailures = s.decode_failures }
    }
}

public enum StreamTermination: Sendable, Equatable {
    case stopped
    case hostEnded(code: UInt32)
    case connectionLost
    case videoTimeout
    case failed(DeskStreamError)

    /// What to tell the user, or nil for a requested stop.
    public var userMessage: String? {
        switch self {
        case .stopped: nil
        case .hostEnded: "被控端结束了串流。"
        case .connectionLost: "与被控端的串流连接中断，请检查两端的直连网络。"
        case .videoTimeout: "长时间未收到被控端画面，请检查两端的直连路径和 UDP 网络。"
        case .failed(let error): error.errorDescription
        }
    }
}

public enum StreamEvent: Sendable {
    /// `instant` is when the core reached the stage, converted from the core clock.
    case stage(StreamStage, elapsedMicros: UInt64, instant: ContinuousClock.Instant)
    case stats(StreamStats)
    /// Always the last event.
    case terminated(StreamTermination)
}

/// One complete access unit, copied out of the core's buffer.
public struct VideoAccessUnit: Sendable {
    public let codec: StreamCodec
    public let frameIndex: UInt32
    public let isIDR: Bool
    public let frameType: UInt8
    public let rtpTimestamp: UInt32
    /// When the core completed it (core clock, ns).
    public let receivedNs: UInt64
    /// Annex-B bytes.
    public let data: Data

    public init(codec: StreamCodec, frameIndex: UInt32, isIDR: Bool, frameType: UInt8 = 0, rtpTimestamp: UInt32 = 0,
                receivedNs: UInt64 = 0, data: Data) {
        self.codec = codec
        self.frameIndex = frameIndex
        self.isIDR = isIDR
        self.frameType = frameType
        self.rtpTimestamp = rtpTimestamp
        self.receivedNs = receivedNs
        self.data = data
    }
}

/// Context passed to the C callbacks as `user_data`; retained until `on_terminated`.
private final class CallbackContext: @unchecked Sendable {
    // @unchecked Sendable: immutable after init; the continuation is Sendable and `onVideo` is @Sendable.
    let continuation: AsyncStream<StreamEvent>.Continuation
    let onVideo: @Sendable (VideoAccessUnit) -> Void

    init(continuation: AsyncStream<StreamEvent>.Continuation, onVideo: @escaping @Sendable (VideoAccessUnit) -> Void) {
        self.continuation = continuation
        self.onVideo = onVideo
    }
}

private func context(_ user: UnsafeMutableRawPointer?) -> CallbackContext? {
    user.map { Unmanaged<CallbackContext>.fromOpaque($0).takeUnretainedValue() }
}

// The C callbacks are global functions (converted to C function pointers; they capture nothing).

private func dsOnVideoAU(_ user: UnsafeMutableRawPointer?, _ au: UnsafePointer<ds_video_au>?) {
    guard let ctx = context(user), let au = au?.pointee, let bytes = au.data, au.len > 0,
          let codec = StreamCodec(rawValue: UInt8(truncatingIfNeeded: au.codec.rawValue)) else { return }
    let receivedNs = Int(au.size) >= MemoryLayout<ds_video_au>.offset(of: \.received_ns)! + 8 ? au.received_ns : 0
    // The buffer is valid only during this call: copy it, then hand off without blocking the core thread.
    ctx.onVideo(VideoAccessUnit(codec: codec, frameIndex: au.frame_index, isIDR: au.is_idr != 0,
                                frameType: au.frame_type, rtpTimestamp: au.rtp_timestamp, receivedNs: receivedNs,
                                data: Data(bytes: bytes, count: au.len)))
}

private func dsOnStage(_ user: UnsafeMutableRawPointer?, _ event: UnsafePointer<ds_stage_event>?) {
    guard let ctx = context(user), let event = event?.pointee,
          let stage = StreamStage(rawValue: UInt32(event.stage.rawValue)) else { return }
    let hasClock = Int(event.size) >= MemoryLayout<ds_stage_event>.offset(of: \.at_ns)! + 8
    let instant = hasClock ? DeskStream.instant(ofCoreNs: event.at_ns) : ContinuousClock.now
    ctx.continuation.yield(.stage(stage, elapsedMicros: event.elapsed_us, instant: instant))
}

private func dsOnStats(_ user: UnsafeMutableRawPointer?, _ stats: UnsafePointer<ds_stats>?) {
    guard let ctx = context(user), let stats = stats?.pointee else { return }
    ctx.continuation.yield(.stats(StreamStats(stats)))
}

private func dsOnTerminated(_ user: UnsafeMutableRawPointer?, _ reason: ds_termination, _ status: ds_status,
                            _ hostReason: UInt32, _ message: UnsafePointer<CChar>?) {
    guard let user else { return }
    // Last callback: take back the reference retained in StreamSession.init.
    let ctx = Unmanaged<CallbackContext>.fromOpaque(user).takeRetainedValue()
    let detail = message.map { String(cString: $0) } ?? ""
    let termination: StreamTermination = switch reason {
    case DS_TERM_STOPPED: .stopped
    case DS_TERM_HOST_ENDED: .hostEnded(code: hostReason)
    case DS_TERM_CONNECTION_LOST: .connectionLost
    case DS_TERM_VIDEO_TIMEOUT: .videoTimeout
    default: .failed(DeskStreamError(code: DeskStreamError.Code(rawValue: UInt32(status.rawValue)) ?? .unknown,
                                     detail: detail))
    }
    ctx.continuation.yield(.terminated(termination))
    ctx.continuation.finish()
}

/// A running stream.
public final class StreamSession: @unchecked Sendable {
    // @unchecked Sendable: `handle` is set once and freed once (deinit); every ds_session_* call used here is
    // thread-safe, and stop/free never run on a core thread.
    private let handle: UncheckedHandle
    /// Stage, stats and termination events; finishes after `.terminated`.
    public let events: AsyncStream<StreamEvent>

    /// Starts the session and returns at once. `onVideo` runs on the core's video thread for every AU, in order;
    /// it must return quickly (enqueue elsewhere).
    public init(identity: StreamIdentity, config: StreamSessionConfig,
                onVideo: @escaping @Sendable (VideoAccessUnit) -> Void) throws {
        guard DeskStream.isCompatible else {
            throw DeskStreamError(code: .unsupported, detail: "library ABI \(DeskStream.abiVersion) < \(DeskStream.headerABIVersion)")
        }
        let (stream, continuation) = AsyncStream<StreamEvent>.makeStream()
        let ctx = Unmanaged.passRetained(CallbackContext(continuation: continuation, onVideo: onVideo))
        var callbacks = ds_callbacks()
        callbacks.size = UInt32(MemoryLayout<ds_callbacks>.size)
        callbacks.user_data = ctx.toOpaque()
        callbacks.on_video_au = dsOnVideoAU
        callbacks.on_stage = dsOnStage
        callbacks.on_stats = dsOnStats
        callbacks.on_terminated = dsOnTerminated

        var cfg = ds_session_config()
        cfg.size = UInt32(MemoryLayout<ds_session_config>.size)
        cfg.http_port = config.httpPort
        cfg.app_id = config.appID
        cfg.width = config.width
        cfg.height = config.height
        cfg.fps = config.fps
        cfg.bitrate_kbps = config.bitrateKbps
        cfg.flags = config.hostDisplayMode ? UInt32(DS_FLAG_HOST_DISPLAY_MODE) : 0
        let codecs = Array(config.codecs.prefix(4).map(\.rawValue)) + [0, 0, 0, 0]
        cfg.codecs = (codecs[0], codecs[1], codecs[2], codecs[3])
        if let fingerprint = config.serverFingerprint {
            guard fingerprint.count == 32 else {
                ctx.release()
                throw DeskStreamError(code: .invalidArgument, detail: "fingerprint must be 32 bytes")
            }
            withUnsafeMutableBytes(of: &cfg.server_fingerprint) { $0.copyBytes(from: fingerprint) }
        }
        let pem = config.serverCertificatePEM ?? Data()
        var out: OpaquePointer?
        let status = config.host.withCString { host in
            pem.withUnsafeBytes { pemBytes in
                cfg.host = host
                cfg.server_cert_pem = pemBytes.bindMemory(to: UInt8.self).baseAddress
                cfg.server_cert_pem_len = pemBytes.count
                return ds_session_start(identity.handle, &cfg, &callbacks, &out)
            }
        }
        guard status == DS_OK, let out else {
            let error = DeskStreamError(status: status == DS_OK ? DS_ERR_INTERNAL : status)
            ctx.release() // no callback will ever run
            continuation.finish()
            throw error
        }
        handle = UncheckedHandle(pointer: out)
        events = stream
    }

    deinit {
        // ds_session_free joins the core threads if the session still runs; never do that on the caller's thread.
        let handle = handle
        DispatchQueue.global(qos: .utility).async { ds_session_free(handle.pointer) }
    }

    /// Live statistics (rates over the last second).
    public func stats() -> StreamStats? {
        var stats = ds_stats()
        stats.size = UInt32(MemoryLayout<ds_stats>.size)
        guard ds_session_get_stats(handle.pointer, &stats) == DS_OK else { return nil }
        return StreamStats(stats)
    }

    /// Asks the host for an IDR frame.
    public func requestIDR() { _ = ds_session_request_idr(handle.pointer) }

    /// The decoder failed on `frameIndex`: the core requests recovery (RFI or IDR) and withholds undecodable AUs.
    public func reportDecodeFailure(frameIndex: UInt32) {
        _ = ds_session_report_decode_failure(handle.pointer, frameIndex)
    }

    /// Stops the stream (a few hundred ms) without blocking the caller; `.terminated(.stopped)` follows unless the
    /// session already ended. `quitApp` also quits the app on the host (ends every client's stream).
    public func stop(quitApp: Bool = false) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                _ = ds_session_stop(handle.pointer, quitApp ? 1 : 0)
                continuation.resume()
            }
        }
    }
}
