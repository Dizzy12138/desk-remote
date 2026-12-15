import AppKit
import DeskCore
import Foundation
#if DESK_NATIVE_PLAYER
import DeskStream
#endif

/// The native player (Rust stream core + AVSampleBufferDisplayLayer) is a preview behind a flag:
/// `DESK_NATIVE_PLAYER=1` in the environment, or the hidden setting
/// `defaults write <bundle id> DeskNativePlayer -bool YES`. Off by default; then the Moonlight path runs unchanged.
enum NativePlayerFlag {
    static let defaultsKey = "DeskNativePlayer"

    static var requested: Bool {
        ProcessInfo.processInfo.environment["DESK_NATIVE_PLAYER"] == "1"
            || UserDefaults.standard.bool(forKey: defaultsKey)
    }

    /// Built with the stream core (stream/build-apple.sh ran before `swift build`) and its ABI matches.
    static var available: Bool {
        #if DESK_NATIVE_PLAYER
        nativePlayerLibraryCompatible()
        #else
        false
        #endif
    }

    static func requireAvailable() throws {
        guard available else {
            throw DeskError.response("此版本未包含原生播放器（预览版），请关闭 DESK_NATIVE_PLAYER 后使用默认播放器。")
        }
    }
}

/// What ControllerModel needs from a running native player, independent of the stream core types.
@MainActor
protocol NativePlayback: AnyObject {
    /// Stops the stream; the session then reports termination. Never blocks.
    func stop()
    /// Closes the window (after termination).
    func close()
}

/// Private storage for the native player: the client identity and the pinned host certificates. Same policy as the
/// controller account (ControllerSettings): 0600 files in a 0700 directory under Application Support, permissions
/// re-checked on every read and write, no Keychain (ad-hoc signed builds cannot use it without prompts).
enum NativePlayerStore {
    static func directory(scope: String) -> URL {
        URL.applicationSupportDirectory.appending(path: "DeskRemote/NativePlayer").appending(path: scope)
    }

    /// File name for a host: a hash of its stable identity (device id), never the address itself.
    static func hostKey(_ hostIdentity: String) -> String {
        "host-" + String(DeskAPI.sha256Hex(hostIdentity).prefix(32))
    }

    static func certificateURL(scope: String, host: String) -> URL {
        directory(scope: scope).appending(path: "\(host).pem")
    }

    private static func ensureDirectory(_ url: URL) throws {
        let parent = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        guard LocalSecretStorage.restrictPermissions(atPath: parent.path, mode: 0o700),
              LocalSecretStorage.restrictPermissions(atPath: url.path, mode: 0o700) else {
            throw DeskError.response("无法安全保存原生播放器凭据，请检查 DeskRemote 目录权限。")
        }
    }

    /// Reads a private file: nil when missing; an error when it exists but is not a private regular file.
    static func readPrivate(_ url: URL) throws -> Data? {
        var info = stat()
        if lstat(url.path, &info) != 0 {
            if errno == ENOENT { return nil }
            throw DeskError.response("读取原生播放器凭据失败。")
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_uid == geteuid(),
              LocalSecretStorage.restrictPermissions(atPath: url.path, mode: 0o600) else {
            throw DeskError.response("原生播放器凭据文件权限异常，已停止连接。")
        }
        return try Data(contentsOf: url)
    }

    static func writePrivate(_ data: Data, to url: URL) throws {
        try ensureDirectory(url.deletingLastPathComponent())
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        guard LocalSecretStorage.restrictPermissions(atPath: url.path, mode: 0o600) else {
            throw DeskError.response("保存原生播放器凭据后无法核对文件权限。")
        }
    }

    static func pinnedCertificate(scope: String, host: String) throws -> Data? {
        try readPrivate(certificateURL(scope: scope, host: host))
    }

    static func savePinnedCertificate(_ pem: Data, scope: String, host: String) throws {
        try writePrivate(pem, to: certificateURL(scope: scope, host: host))
    }

    static func forgetPinnedCertificate(scope: String, host: String) {
        try? FileManager.default.removeItem(at: certificateURL(scope: scope, host: host))
    }
}

#if DESK_NATIVE_PLAYER
private func nativePlayerLibraryCompatible() -> Bool { DeskStream.isCompatible }

extension NativePlayerStore {
    /// Loads the client identity, generating and saving it on first use (RSA keygen: run off the main actor).
    static func loadOrCreateIdentity(scope: String) throws -> StreamIdentity {
        let dir = directory(scope: scope)
        let certURL = dir.appending(path: "client-cert.pem")
        let keyURL = dir.appending(path: "client-key.pem")
        if let cert = try readPrivate(certURL), let key = try readPrivate(keyURL),
           let identity = try? StreamIdentity(certificatePEM: cert, privateKeyPEM: key) {
            return identity
        }
        let identity = try StreamIdentity.generate(commonName: "Desk Remote")
        let pem = try identity.exportPEM()
        // Key first: a certificate without its key is never left behind as a usable pair.
        try writePrivate(pem.privateKey, to: keyURL)
        try writePrivate(pem.certificate, to: certURL)
        return identity
    }
}

/// Lets the renderer reach the session that is created after it, without a retain cycle that outlives the stream.
private final class SessionLink: @unchecked Sendable {
    // @unchecked Sendable: `session` is guarded by `lock`.
    private let lock = NSLock()
    private var session: StreamSession?

    func set(_ session: StreamSession?) { lock.withLock { self.session = session } }

    func decodeFailed(lastFrame: UInt32) {
        guard let session = lock.withLock({ self.session }) else { return }
        // The layer was flushed, so its decoder lost its references: report the failure (stats + the core's
        // recovery policy withholds undecodable frames) and ask for an IDR explicitly.
        session.reportDecodeFailure(frameIndex: lastFrame)
        session.requestIDR()
    }
}

/// An NSView hosting the renderer's AVSampleBufferDisplayLayer.
final class NativeStreamView: NSView {
    init(layer displayLayer: CALayer) {
        super.init(frame: .zero)
        // Layer-hosting view: set the layer before wantsLayer.
        layer = displayLayer
        wantsLayer = true
        autoresizingMask = [.width, .height]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isOpaque: Bool { true }
}

/// The stream window: the video, and a small preview banner (phase 0 has no input or audio).
@MainActor
private final class NativePlayerWindow: NSObject, NSWindowDelegate {
    let window: NSWindow
    private let onClose: @MainActor @Sendable () -> Void
    private var closing = false

    init(title: String, size: CGSize, videoLayer: CALayer, onClose: @escaping @MainActor @Sendable () -> Void) {
        self.onClose = onClose
        let screen = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1440, height: 900)
        let scale = min(1, screen.width * 0.85 / max(size.width, 1), screen.height * 0.85 / max(size.height, 1))
        let content = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
        window = NSWindow(contentRect: CGRect(origin: .zero, size: content),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init()
        window.title = title
        window.isReleasedWhenClosed = false
        window.contentAspectRatio = size
        window.backgroundColor = .black
        window.collectionBehavior.insert(.fullScreenPrimary)
        let container = NSView(frame: CGRect(origin: .zero, size: content))
        container.autoresizingMask = [.width, .height]
        let video = NativeStreamView(layer: videoLayer)
        video.frame = container.bounds
        container.addSubview(video)
        let banner = NSTextField(labelWithString: "预览版：暂不支持键鼠和声音")
        banner.font = .systemFont(ofSize: 12, weight: .medium)
        banner.textColor = .white
        banner.drawsBackground = true
        banner.backgroundColor = NSColor.black.withAlphaComponent(0.55)
        banner.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(banner)
        NSLayoutConstraint.activate([
            banner.topAnchor.constraint(equalTo: container.topAnchor, constant: 8),
            banner.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
        ])
        window.contentView = container
        window.delegate = self
        window.center()
    }

    func show() {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    /// Closes without reporting a user close.
    func close() {
        closing = true
        window.close()
    }

    func windowWillClose(_ notification: Notification) {
        guard !closing else { return }
        closing = true
        onClose()
    }
}

/// One native stream: session + renderer + window.
@MainActor
final class NativeStreamPlayer: NativePlayback {
    let session: StreamSession
    private let renderer: StreamVideoRenderer
    private let link: SessionLink
    private let window: NativePlayerWindow
    private var stopping = false

    /// Starts the session at once. `onFirstFrame` gets the instant the first AU was enqueued for display;
    /// `onUserClose` runs when the user closes the window.
    init(identity: StreamIdentity, config: StreamSessionConfig, title: String,
         onFirstFrame: @escaping @MainActor @Sendable (ContinuousClock.Instant) -> Void,
         onUserClose: @escaping @MainActor @Sendable () -> Void) throws {
        let link = SessionLink()
        let renderer = StreamVideoRenderer(callbacks: .init(
            firstFrame: { instant in Task { @MainActor in onFirstFrame(instant) } },
            decodeFailure: { frame in link.decodeFailed(lastFrame: frame) }))
        let session = try StreamSession(identity: identity, config: config) { unit in renderer.submit(unit) }
        link.set(session)
        self.link = link
        self.renderer = renderer
        self.session = session
        window = NativePlayerWindow(title: title, size: CGSize(width: Int(config.width), height: Int(config.height)),
                                    videoLayer: renderer.displayLayer, onClose: onUserClose)
        window.show()
    }

    func stop() {
        guard !stopping else { return }
        stopping = true
        let session = session
        Task.detached(priority: .userInitiated) { await session.stop() }
    }

    func close() {
        renderer.stop()
        link.set(nil)
        window.close()
    }
}

extension StreamCodec {
    /// Codec preference for the negotiated profile's codec name. The bitrate was sized for that codec; H.264 is
    /// always acceptable as a fallback. AV1 is not decoded by the phase-0 player.
    static func preference(for codec: String) -> [StreamCodec] {
        switch codec.lowercased() {
        case "hevc", "h265", "h.265": [.hevc, .h264]
        default: [.h264]
        }
    }
}
#endif
