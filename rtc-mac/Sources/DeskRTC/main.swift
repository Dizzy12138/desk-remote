import AppKit
import Egress
import ScreenCaptureKit
import WebRTC

func logLine(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }
func fail(_ s: String) -> Never {
  logLine(s)
  exit(1)
}
let start = CACurrentMediaTime()
let args = CommandLine.arguments
if args.count == 3, args[1] == "permission" {
  if args[2] == "test" {
    // The question macOS 15 asks on the first capture stays open for as long as this waits.
    DispatchQueue.global().asyncAfter(deadline: .now() + 300) { exit(2) }
    // Capturing needs a connection to the window server.
    _ = CGMainDisplayID()
    Task {
      do {
        let content = try await SCShareableContent.excludingDesktopWindows(
          false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else { exit(1) }
        let small = SCStreamConfiguration()
        small.width = 64
        small.height = 36
        _ = try await SCScreenshotManager.captureImage(
          contentFilter: SCContentFilter(display: display, excludingWindows: []),
          configuration: small)
        exit(0)
      } catch { exit(1) }
    }
    dispatchMain()
  }
  if CGPreflightScreenCaptureAccess() { exit(0) }
  if args[2] == "request" { _ = CGRequestScreenCaptureAccess() }
  exit(3)
}
guard args.count == 3,
  ["loop", "screen", "host", "view", "test-host", "window", "pattern"].contains(args[1]),
  let duration = Int(args[2])
    ?? (args[2] == "session" && ["host", "view"].contains(args[1]) ? 0 : nil),
  (5...3600).contains(duration) || (duration == 0 && args[2] == "session")
else { fail("mode seconds") }
// "screen" is "loop" with this Mac's real screen, and WebRTC's own messages.
let loop = args[1] == "loop" || args[1] == "screen"
let activity = ProcessInfo.processInfo.beginActivity(
  options: [.userInitiated, .latencyCritical], reason: "Desk Remote 实时直连视频")
let app = NSApplication.shared
app.setActivationPolicy(args[1] == "host" ? .accessory : .regular)
let pattern =
  ["window", "pattern"].contains(args[1]) ? MainActor.assumeIsolated { Pattern() } : nil
if args[1] == "pattern" {
  DispatchQueue.main.asyncAfter(deadline: .now() + Double(duration)) { exit(0) }
  app.run()
}
RTCInitializeSSL()
// Must come before the first socket. Without it a proxy's virtual network card swallows the direct connection.
if desk_egress_install("/WebRTC") == 0 { logLine("egress_unavailable") }
if loop || ProcessInfo.processInfo.environment["DESK_RTC_LOG"] == "1" {
  RTCSetMinDebugLogLevel(args[1] == "loop" ? .warning : .info)
}
let factory = RTCPeerConnectionFactory(encoderFactory: Encoder(), decoderFactory: Decoder())
let opts = RTCPeerConnectionFactoryOptions()
opts.ignoreVPNNetworkAdapter = true
factory.setOptions(opts)
let view = loop || args[1] == "view" ? Display(start: start) : nil
let viewer = view.map { Peer(factory: factory, display: $0, local: loop) }
let host = args[1] == "view" ? nil : Peer(factory: factory, display: nil, local: loop)
let peers = [host, viewer].compactMap { $0 }
func finish() {
  ProcessInfo.processInfo.endActivity(activity)
  let ok = peers.allSatisfy { $0.verified } && (view?.total ?? 1) > 0
  host?.capture?.generator?.cancel()
  for peer in peers {
    peer.files?.stop()
    peer.control?.revoke()
    peer.pc.close()
  }
  logLine("presented_total=\(view?.total ?? 0) verified=\(ok)")
  exit(ok ? 0 : 2)
}
// Drop held keys and buttons on normal shutdown. A blocked UI must still terminate on revocation.
signal(SIGTERM, SIG_IGN)
let termination = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
termination.setEventHandler {
  DispatchQueue.main.async { finish() }
  DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { _exit(0) }
}
termination.resume()
_ = NotificationCenter.default.addObserver(
  forName: NSApplication.willTerminateNotification, object: nil, queue: .main
) { _ in
  host?.files?.stop()
  host?.control?.revoke()
}
let sharing =
  args[1] == "host" ? NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength) : nil
if let sharing {
  sharing.button?.title = "正在共享屏幕"
  let menu = NSMenu()
  let item = NSMenuItem(
    title: "停止共享", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
  item.target = app
  menu.addItem(item)
  sharing.menu = menu
  host?.control?.install(sharing)
  host?.capture?.menu = menu
  host?.files?.install(menu)
}
if let view {
  _ = NotificationCenter.default.addObserver(
    forName: NSWindow.didResignKeyNotification, object: view.window, queue: .main
  ) { _ in
    viewer?.control?.send(Action(kind: .reset))
  }
  view.window.title = "Desk Remote 2.0 · 正在建立视频直连"
  _ = NotificationCenter.default.addObserver(
    forName: NSWindow.willCloseNotification, object: view.window, queue: .main
  ) { _ in finish() }
}
if loop {
  host!.send = viewer!.receive
  viewer!.send = host!.receive
} else {
  peers[0].send = { signal in
    guard let data = try? JSONEncoder().encode(signal) else { fail("encoding") }
    FileHandle.standardOutput.write(data + Data([10]))
  }
  DispatchQueue.global().async {
    while let line = readLine() {
      guard line.utf8.count <= 65536,
        let signal = try? JSONDecoder().decode(Signal.self, from: Data(line.utf8))
      else { fail("bad signal") }
      DispatchQueue.main.async { peers[0].receive(signal) }
    }
    DispatchQueue.main.async { finish() }
  }
}
if let host {
  if ["host", "window", "screen"].contains(args[1]) {
    Task {
      do { try await host.capture!.start(window: pattern?.window.windowNumber) } catch {
        fail("capture: \(error)")
      }
    }
  } else {
    host.capture!.synthetic()
  }
  host.pc.offer(for: host.constraints, completionHandler: host.publish)
}
var previous = start
let timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
  let now = CACurrentMediaTime()
  if let v = view {
    logLine(
      "t_ms=\(Int((now-start)*1000)) presented=\(v.count) fps=\(Double(v.count)/(now-previous)) gap_ms=\(Int(1000*max(v.worst,v.last==0 ? 0 : now-v.last))) replaced=\(v.takeReplacements())"
    )
    if v.total > 0 {
      v.window.title =
        "Desk Remote 2.0 · " + (viewer?.control?.enabled == true ? "可控制" : "仅观看") + " · P2P · "
        + String(format: "%.1f FPS", Double(v.count) / (now - previous))
        + " · " + String(Int(v.videoSize.height)) + "p"
    }
    v.count = 0
    v.worst = 0
  }
  previous = now
  for peer in peers {
    peer.pc.statistics { report in DispatchQueue.main.async { peer.stats(report) } }
  }
  if duration > 0 && now - start >= Double(duration) { finish() }
}
app.run()
