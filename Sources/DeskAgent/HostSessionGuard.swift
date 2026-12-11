import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import DeskCore
import Foundation

// MARK: - Physical input filter

/// Tells local (physical) keyboard/mouse events apart from injected ones. Hardware events come from the HID
/// system state with no posting process; Sunshine injects with `CGEventPost`, which stamps its own process id
/// (and usually a combined-session or private source state), so those pass.
enum SessionGuardFilter {
    static func isPhysical(sourceStateID: Int64, sourcePID: Int64) -> Bool {
        sourceStateID == Int64(CGEventSourceStateID.hidSystemState.rawValue) && sourcePID == 0
    }
}

private nonisolated(unsafe) var inputBlockerPort: CFMachPort?

private func inputBlockerCallback(
    proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let port = inputBlockerPort { CGEvent.tapEnable(tap: port, enable: true) }
        return Unmanaged.passUnretained(event)
    }
    let state = event.getIntegerValueField(.eventSourceStateID)
    let pid = event.getIntegerValueField(.eventSourceUnixProcessID)
    if SessionGuardFilter.isPhysical(sourceStateID: state, sourcePID: pid) { return nil }
    return Unmanaged.passUnretained(event)
}

// MARK: - Helper process (`desk-agent session-guard [--privacy] [--block-input]`)

/// Runs in a child process of the agent with a real NSApplication run loop: black overlays excluded from screen
/// capture on every display, and/or a session event tap that drops physical input. Killing the process removes
/// both at once, so the agent can always restore the local console; it also exits when the agent goes away.
@MainActor
enum SessionGuardHelper {
    private static var overlays: [NSWindow] = []

    static func run(privacy: Bool, blockInput: Bool) -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        if privacy {
            rebuildOverlays()
            NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
            ) { _ in
                MainActor.assumeIsolated { rebuildOverlays() }
            }
        }
        if blockInput { installInputBlocker() }
        let parent = getppid()
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            // The agent exited or was killed: never leave the console blacked out or blocked.
            if getppid() != parent { exit(0) }
        }
        app.run()
        exit(0)
    }

    private static func rebuildOverlays() {
        for window in overlays { window.orderOut(nil) }
        overlays.removeAll()
        for screen in NSScreen.screens {
            let window = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered,
                                  defer: false, screen: screen)
            window.isReleasedWhenClosed = false
            window.backgroundColor = .black
            window.isOpaque = true
            window.hasShadow = false
            window.level = .screenSaver
            window.sharingType = .none
            window.ignoresMouseEvents = true
            window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
            let content = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
            let label = NSTextField(labelWithString: "此电脑正在被远程协助，屏幕内容已隐藏")
            label.textColor = NSColor(white: 0.55, alpha: 1)
            label.font = NSFont.systemFont(ofSize: 22, weight: .medium)
            label.sizeToFit()
            label.frame.origin = NSPoint(x: (content.bounds.width - label.frame.width) / 2,
                                         y: (content.bounds.height - label.frame.height) / 2)
            label.autoresizingMask = [.minXMargin, .maxXMargin, .minYMargin, .maxYMargin]
            content.addSubview(label)
            window.contentView = content
            window.setFrame(screen.frame, display: true)
            window.orderFrontRegardless()
            overlays.append(window)
        }
    }

    private static func installInputBlocker() {
        let types: [CGEventType] = [
            .keyDown, .keyUp, .flagsChanged,
            .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp,
            .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel,
        ]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << CGEventMask($1.rawValue)) }
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: mask, callback: inputBlockerCallback, userInfo: nil
        ) else {
            FileHandle.standardError.write(Data("无法屏蔽本地键鼠：需要在“系统设置 > 隐私与安全性 > 辅助功能”中允许 desk-agent。\n".utf8))
            return
        }
        inputBlockerPort = port
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
    }
}

// MARK: - Screen lock

enum ScreenLocker {
    static func lockNow() {
        typealias LockFunction = @convention(c) () -> Int32
        if let handle = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_NOW),
           let symbol = dlsym(handle, "SACLockScreenImmediate") {
            let lock = unsafeBitCast(symbol, to: LockFunction.self)
            if lock() == 0 { return }
        }
        // Fallback: sleeping the display locks when "require password immediately" is enabled.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = ["displaysleepnow"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
    }
}

// MARK: - Agent-side session state

/// Follows `localDevice.activeSession` from host events and keeps the guard helper in the state the controller
/// asked for. When the session ends (released, expired or disconnected) the helper is always stopped, and the
/// screen is locked if the last known `lockOnEnd` was on.
actor HostSessionControls {
    private var lease: String?
    private var controls = DeskSessionControls.off
    private var helper: Process?
    private var helperPrivacy = false
    private var helperBlock = false
    private var lastContact = ContinuousClock.now

    var hasActiveSession: Bool { lease != nil }

    func noteContact() {
        lastContact = .now
    }

    func observe(activeSession: DeskHostSession?, eventLease: String?, eventControls: DeskSessionControls?) {
        lastContact = .now
        guard let active = activeSession else {
            if lease != nil { endSession() }
            return
        }
        if let lease, lease != active.lease { endSession() }
        lease = active.lease
        if let current = active.controls {
            controls = current
        } else if let eventControls, eventLease == nil || eventLease == active.lease {
            controls = eventControls
        }
        maintain()
    }

    func lockRequested() {
        ScreenLocker.lockNow()
    }

    /// Without any contact with the server for `limit`, the lease has certainly expired there: restore the
    /// console locally rather than leave it blacked out while offline.
    func expireIfStale(after limit: Duration) {
        guard lease != nil, ContinuousClock.now - lastContact > limit else { return }
        endSession()
    }

    /// Starts, restarts (after a crash or a change) or stops the helper to match the current controls.
    func maintain() {
        let wantPrivacy = lease != nil && controls.privacyScreen
        let wantBlock = lease != nil && controls.blockInput
        let running = helper?.isRunning == true
        if wantPrivacy == helperPrivacy, wantBlock == helperBlock, running == (wantPrivacy || wantBlock) { return }
        if let helper, helper.isRunning {
            // Bounded: `waitUntilExit` would block this actor (and so the end-of-session restore) forever if the
            // helper hung; escalate to SIGKILL so the overlay and the event tap always go away.
            helper.terminate()
            var waited = 0
            while helper.isRunning && waited < 100 {
                usleep(20_000)
                waited += 1
            }
            if helper.isRunning {
                kill(helper.processIdentifier, SIGKILL)
                waited = 0
                while helper.isRunning && waited < 50 {
                    usleep(20_000)
                    waited += 1
                }
            }
        }
        helper = nil
        helperPrivacy = wantPrivacy
        helperBlock = wantBlock
        guard wantPrivacy || wantBlock else { return }
        let process = Process()
        let executablePath = ProcessInfo.processInfo.arguments.first ?? ""
        process.executableURL = Bundle.main.executableURL ?? URL(fileURLWithPath: executablePath)
        process.arguments = ["session-guard"] + (wantPrivacy ? ["--privacy"] : []) + (wantBlock ? ["--block-input"] : [])
        process.environment = MacTools.cleanEnvironment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.standardError
        do {
            try process.run()
            helper = process
        } catch {
            FileHandle.standardError.write(Data("无法启动隐私屏/输入屏蔽组件：\(error.localizedDescription)\n".utf8))
        }
    }

    private func endSession() {
        let lock = controls.lockOnEnd
        lease = nil
        controls = .off
        maintain()
        if lock { ScreenLocker.lockNow() }
    }
}
