// Mac counterpart of DeskMotionProbe.cs for fps-soak.py: a full-screen window that changes on every
// display-link callback, so the host encoder has 60 distinct frames per second to send.
// Writes one CSV row per 5 s window: callbacks with a new target timestamp, their rate and the
// largest interval. These are app callbacks, not proof that WindowServer composited each one.
// Usage: mac-motion <seconds> <new csv path>. Esc closes early. No capture, network or input.
import AppKit
import QuartzCore

final class MotionView: NSView {
    private var link: CADisplayLink?
    private let out: FileHandle
    private let limit: CFTimeInterval
    private var origin: CFTimeInterval = -1, windowStart: CFTimeInterval = 0, last: CFTimeInterval = -1
    private var frames = 0, total = 0, worst = 0.0
    private var utcOrigin = 0.0
    private var phase: CFTimeInterval = 0

    init(frame: NSRect, out: FileHandle, seconds: Int) {
        self.out = out
        limit = CFTimeInterval(seconds)
        super.init(frame: frame)
        out.write(Data("utc_start_ms,start_ms,window_ms,unique_frames,fps,max_interval_ms\n".utf8))
    }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { stop() } else { super.keyDown(with: event) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, link == nil else { return }
        let link = displayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    private func flush(until: CFTimeInterval) {
        let span = (until - windowStart) * 1000
        guard span > 0 else { return }
        let row = String(format: "%.0f,%.0f,%.0f,%d,%.3f,%.3f\n", utcOrigin + windowStart * 1000,
                         windowStart * 1000, span, frames, Double(frames) * 1000 / span, worst * 1000)
        out.write(Data(row.utf8))
        windowStart = until
        frames = 0
        worst = 0
    }

    @objc private func tick(_ link: CADisplayLink) {
        let now = link.targetTimestamp
        if origin < 0 {
            origin = now
            utcOrigin = Date().timeIntervalSince1970 * 1000
        }
        let t = now - origin
        if t >= limit { return stop() }
        while windowStart + 5 <= t { flush(until: windowStart + 5) }
        guard now > last else { return }
        if last >= 0 { worst = max(worst, now - last) }
        last = now
        frames += 1
        total += 1
        phase = t
        needsDisplay = true
    }

    func stop() {
        link?.invalidate()
        link = nil
        if origin >= 0, last > origin { flush(until: last - origin) }
        try? out.close()
        NSApp.terminate(nil)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.setFill()
        bounds.fill()
        let dx = CGFloat(phase * 420).truncatingRemainder(dividingBy: 480)
        let dy = CGFloat(phase * 120).truncatingRemainder(dividingBy: 288)
        let font = NSFont.monospacedSystemFont(ofSize: 25, weight: .regular)
        var y = -288 + dy
        while y < bounds.height {
            var x = -480 + dx
            while x < bounds.width {
                for i in 0..<12 {
                    let cell = NSRect(x: x + CGFloat(i % 3 * 160), y: y + CGFloat(i / 3 * 72), width: 160, height: 72)
                    (i % 2 == 0 ? NSColor.systemIndigo : NSColor.systemBlue).setFill()
                    cell.fill()
                    ("DESK \(100 + i)" as NSString).draw(at: NSPoint(x: cell.minX + 18, y: cell.minY + 20),
                                                         withAttributes: [.font: font, .foregroundColor: NSColor.white])
                }
                x += 480
            }
            y += 288
        }
        let label = String(format: "  MAC  %8.3f s   FRAME %06d   ESC  ", phase, total) as NSString
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 36, weight: .bold),
            .foregroundColor: NSColor.systemYellow, .backgroundColor: NSColor.black]
        let size = label.size(withAttributes: attrs)
        label.draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2), withAttributes: attrs)
    }
}

let args = CommandLine.arguments
guard args.count == 3, let seconds = Int(args[1]), (5...3600).contains(seconds),
      FileManager.default.createFile(atPath: args[2], contents: nil, attributes: [.posixPermissions: 0o600]),
      let out = FileHandle(forWritingAtPath: args[2]) else {
    FileHandle.standardError.write(Data("usage: mac-motion <5-3600 seconds> <new csv path>\n".utf8))
    exit(2)
}
let app = NSApplication.shared
app.setActivationPolicy(.regular)
let screen = NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1920, height: 1080)
let window = NSWindow(contentRect: screen, styleMask: [.borderless], backing: .buffered, defer: false)
let view = MotionView(frame: NSRect(origin: .zero, size: screen.size), out: out, seconds: seconds)
window.contentView = view
window.title = "Desk Remote - Mac motion test - Esc to close"
window.makeKeyAndOrderFront(nil)
window.makeFirstResponder(view)
app.activate(ignoringOtherApps: true)
print(args[2])
app.run()
