import AppKit
import QuartzCore

// Identical moving workload for SCK window capture and the legacy desktop benchmark.
@MainActor final class Pattern {
  let window = NSWindow(
    contentRect: NSRect(x: 0, y: 0, width: 720, height: 450),
    styleMask: [.borderless], backing: .buffered, defer: false)
  init() {
    window.hasShadow = false
    window.isReleasedWhenClosed = false
    window.title = "Desk RTC Motion"
    window.contentView!.wantsLayer = true
    let root = window.contentView!.layer!
    root.backgroundColor = NSColor(calibratedRed: 0.05, green: 0.09, blue: 0.14, alpha: 1).cgColor
    let panel = CALayer()
    panel.frame = CGRect(x: 0, y: 0, width: 720, height: 960)
    root.addSublayer(panel)
    for i in 0..<40 {
      let text = CATextLayer()
      text.contentsScale = 2
      text.fontSize = 15
      text.string = String(
        format: "%02d    Desk Remote   ·   Metal    1440 × 900    60 Hz    ABCDEFG    0123456789",
        i % 20)
      text.foregroundColor =
        NSColor(calibratedHue: CGFloat(i % 20) / 20, saturation: 0.45, brightness: 1, alpha: 1)
        .cgColor
      text.frame = CGRect(x: 24, y: i * 24, width: 690, height: 22)
      panel.addSublayer(text)
    }
    let motion = CABasicAnimation(keyPath: "transform.translation.y")
    motion.fromValue = 0
    motion.toValue = -480
    motion.duration = 2.0
    motion.repeatCount = .infinity
    panel.add(motion, forKey: "scroll")
    window.center()
    window.orderFrontRegardless()
    if CommandLine.arguments[1] == "pattern" { NSApp.activate(ignoringOtherApps: true) }
  }
}
