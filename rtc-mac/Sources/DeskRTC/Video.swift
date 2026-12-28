import AppKit
import CoreImage
import QuartzCore
import ScreenCaptureKit
import TransportPolicy
import WebRTC

final class Capture: NSObject, SCStreamOutput, SCStreamDelegate {
  let source: RTCVideoSource
  lazy var capturer = RTCVideoCapturer(delegate: source)
  let queue = DispatchQueue(label: "desk.capture", qos: .userInteractive)
  var stream: SCStream?
  var generator: DispatchSourceTimer?
  init(_ source: RTCVideoSource) { self.source = source }
  var displays = [SCDisplay]()
  var audio: Sound?
  var current = Quality.fullHD
  var sharingSound = false
  var busy = true
  var menu: NSMenu?
  weak var link: InputLink?
  func configuration() -> SCStreamConfiguration {
    let config = SCStreamConfiguration()
    // Leave timing margin for WindowServer jitter on 60 Hz displays. WebRTC caps output at 60.
    let hz = CGDisplayCopyDisplayMode(link?.displayID ?? CGMainDisplayID())?.refreshRate ?? 0
    config.minimumFrameInterval = CMTime(value: 1, timescale: hz > 0 && hz <= 60 ? 120 : 75)
    // One more than capture needs, because the newest picture is kept for repeating.
    config.queueDepth = current == .ultra ? 6 : 4
    config.width = current.height * 16 / 9
    config.height = current.height
    config.preservesAspectRatio = true
    config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    config.showsCursor = !displays.isEmpty
    config.capturesAudio = sharingSound
    config.excludesCurrentProcessAudio = true
    config.sampleRate = 48000
    config.channelCount = 2
    return config
  }
  func refresh() {
    guard !busy, let stream else { return }
    busy = true
    let before = current
    let config = configuration()
    stream.updateConfiguration(config) { error in
      DispatchQueue.main.async {
        self.busy = false
        if error != nil { fail("capture configuration failed") }
        if before != self.current { self.refresh() }
      }
    }
  }
  @objc func sound(_ item: NSMenuItem) {
    guard !busy, stream != nil else { return }
    sharingSound.toggle()
    item.state = sharingSound ? .on : .off
    refresh()
  }
  @objc func selectScreen(_ item: NSMenuItem) {
    guard !busy, displays.indices.contains(item.tag), let stream else { return }
    let id = displays[item.tag].displayID
    guard id != link?.displayID, CGDisplayIsActive(id) != 0 else { return }
    busy = true
    link?.revoke()
    link?.displayID = 0
    stream.updateContentFilter(SCContentFilter(display: displays[item.tag], excludingWindows: [])) {
      error in
      DispatchQueue.main.async {
        if error != nil { fail("display unavailable") }
        self.link?.displayID = id
        self.busy = false
        for entry in item.menu?.items ?? [] where entry.action == #selector(self.selectScreen(_:)) {
          entry.state = entry === item ? .on : .off
        }
        self.refresh()
      }
    }
  }
  @MainActor func start(window: Int?) async throws {
    let captureStart = CACurrentMediaTime()
    let filter: SCContentFilter
    if let window {
      guard #available(macOS 14.4, *) else { fail("window mode requires 14.4") }
      let content = try await SCShareableContent.currentProcess
      guard let own = content.windows.first(where: { $0.windowID == window }) else {
        fail("test window unavailable")
      }
      filter = SCContentFilter(desktopIndependentWindow: own)
    } else {
      let content = try await SCShareableContent.excludingDesktopWindows(
        false, onScreenWindowsOnly: true)
      guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() })
      else { fail("no display") }
      displays = content.displays
      filter = SCContentFilter(display: display, excludingWindows: [])
      if let menu {
        let soundItem = NSMenuItem(title: "共享系统声音", action: #selector(sound(_:)), keyEquivalent: "")
        soundItem.target = self
        menu.insertItem(soundItem, at: 1)
        for (i, screen) in displays.enumerated() {
          let title =
            "共享屏幕 " + String(i + 1) + " · " + String(screen.width) + " × " + String(screen.height)
          let item = NSMenuItem(
            title: title, action: #selector(selectScreen(_:)), keyEquivalent: "")
          item.target = self
          item.tag = i
          item.state = screen.displayID == display.displayID ? .on : .off
          menu.insertItem(item, at: 2 + i)
        }
      }
    }
    let initial = current
    let s = SCStream(filter: filter, configuration: configuration(), delegate: self)
    stream = s
    try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
    if window == nil {
      try s.addStreamOutput(
        self, type: .audio, sampleHandlerQueue: DispatchQueue(label: "desk.audio"))
    }
    try await s.startCapture()
    busy = false
    repeatIdle()
    logLine("capture_ready_ms=\(Int((CACurrentMediaTime()-captureStart)*1000))")
    if initial != current { refresh() }
  }
  func stream(_ stream: SCStream, didStopWithError error: Error) {
    fail("capture stopped \(error)")
  }
  private var captures = 0
  // The newest picture. Only used on `queue`.
  private var latest: CVPixelBuffer?
  private var latestTime: Int64 = 0
  /// macOS sends nothing while the screen does not change. Pictures sent before the connection is up are lost, and so
  /// may be the last one of a movement, so an unchanged screen is sent again a few times per second.
  private func repeatIdle() {
    let timer = DispatchSource.makeTimerSource(queue: queue)
    generator = timer
    timer.setEventHandler { [weak self] in
      guard let self, let latest else { return }
      let now = Int64(DispatchTime.now().uptimeNanoseconds)
      if now - latestTime >= 200_000_000 { deliver(latest, timestamp: now) }
    }
    timer.schedule(deadline: .now(), repeating: .milliseconds(250))
    timer.resume()
  }
  func stream(
    _ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType
  ) {
    if type == .audio {
      audio?.push(sample)
      return
    }
    guard type == .screen, sample.isValid, let buffer = sample.imageBuffer,
      let info =
        (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
        as? [[SCStreamFrameInfo: Any]])?.first,
      info[.status] as? Int == SCFrameStatus.complete.rawValue
    else { return }
    captures += 1
    if captures == 1 || captures % 60 == 0 {
      logLine("captured=\(captures) pts_ms=\(Int(sample.presentationTimeStamp.seconds*1000))")
    }
    latest = buffer
    deliver(
      buffer,
      timestamp: sample.presentationTimeStamp.convertScale(1_000_000_000, method: .default).value)
  }
  func deliver(
    _ buffer: CVPixelBuffer, timestamp: Int64 = Int64(DispatchTime.now().uptimeNanoseconds)
  ) {
    // A repeated picture can be newer than the capture time of the one after it. WebRTC drops time going backwards.
    let timestamp = max(timestamp, latestTime + 1)
    latestTime = timestamp
    source.capturer(
      capturer,
      didCapture: RTCVideoFrame(
        buffer: RTCCVPixelBuffer(pixelBuffer: buffer),
        rotation: ._0, timeStampNs: timestamp))
  }
  // No screen access in self-test.
  func synthetic() {
    let timer = DispatchSource.makeTimerSource(queue: queue)
    generator = timer
    var n = 0
    timer.setEventHandler { [weak self] in
      var out: CVPixelBuffer?
      guard
        CVPixelBufferCreate(
          nil, 1440, 900, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
          [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &out) == 0, let b = out
      else { return }
      CVPixelBufferLockBaseAddress(b, [])
      for plane in 0...1 {
        let stride = CVPixelBufferGetBytesPerRowOfPlane(b, plane)
        let ptr = CVPixelBufferGetBaseAddressOfPlane(b, plane)!
        memset(ptr, plane == 0 ? 45 : 128, stride * CVPixelBufferGetHeightOfPlane(b, plane))
        if plane == 0 { memset(ptr + n % 850 * stride, 200, 50 * stride) }
      }
      CVPixelBufferUnlockBaseAddress(b, [])
      n += 7
      self?.deliver(b)
    }
    timer.schedule(deadline: .now(), repeating: .nanoseconds(16_666_667))
    timer.resume()
  }
}

final class Display: NSObject, RTCVideoRenderer {
  let surface = Surface()
  let layer = CAMetalLayer()
  let window = NSWindow(
    contentRect: NSRect(x: 0, y: 0, width: 960, height: 600),
    styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
  let device = MTLCreateSystemDefaultDevice()!
  lazy var context = CIContext(
    mtlDevice: device, options: [.cacheIntermediates: false, .workingColorSpace: NSNull()])
  lazy var commands = device.makeCommandQueue()!
  let render = DispatchQueue(label: "desk.metal", qos: .userInteractive)
  // Keep one pending frame while the GPU is busy, always replacing it with the newest.
  private let frameLock = NSLock()
  private var pendingImage: CVPixelBuffer?
  private var rendering = false
  private var replaced = 0
  private let rgb = CGColorSpaceCreateDeviceRGB()
  func takeReplacements() -> Int {
    frameLock.lock()
    defer { frameLock.unlock() }
    let count = replaced
    replaced = 0
    return count
  }
  let started: Double
  var last = 0.0, worst = 0.0, count = 0, total = 0
  init(start: Double) {
    started = start
    super.init()
    render.async { [self] in
      _ = commands
      _ = context
    }
    layer.device = device
    layer.framebufferOnly = false
    layer.pixelFormat = .bgra8Unorm
    layer.drawableSize = CGSize(width: 1920, height: 1080)
    layer.contentsGravity = .resizeAspect
    window.title = "Desk Remote 2.0 · P2P"
    window.contentView = surface
    window.acceptsMouseMovedEvents = true
    window.makeFirstResponder(surface)
    window.contentView!.wantsLayer = true
    window.contentView!.layer = layer
    surface.resizeVideo = { [weak self] in self?.resizeVideo() }
    window.center()
    // This helper is launched from a background agent or controller. AppKit may
    // ignore pre-run activation and leave the Metal surface behind a full window.
    window.collectionBehavior.insert(.moveToActiveSpace)
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      NSApp.activate(ignoringOtherApps: true)
      self.window.makeKeyAndOrderFront(nil)
      self.window.orderFrontRegardless()
    }
  }
  private(set) var videoSize = CGSize(width: 1920, height: 1080)
  private func resizeVideo() {
    let pixels = surface.convertToBacking(surface.bounds)
    let scale = min(1, pixels.width / videoSize.width, pixels.height / videoSize.height)
    guard scale > 0 else { return }
    layer.drawableSize = CGSize(
      width: (videoSize.width * scale).rounded(), height: (videoSize.height * scale).rounded())
  }
  func setSize(_ size: CGSize) {
    guard size.width > 0, size.height > 0, size.width <= 4096, size.height <= 4096 else { return }
    DispatchQueue.main.async {
      self.surface.aspect = size.width / size.height
      self.videoSize = size
      self.resizeVideo()
    }
  }
  func controls(_ link: InputLink) {
    let bar = NSTitlebarAccessoryViewController()
    let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 100, height: 26))
    picker.addItems(withTitles: Quality.allCases.map { $0.title })
    picker.target = self
    picker.action = #selector(change(_:))
    picker.toolTip = "选择清晰度，最高 60 FPS"
    let saved = Int(ProcessInfo.processInfo.environment["DESK_QUALITY"] ?? "") ?? 0
    picker.selectItem(at: Quality(rawValue: saved)?.rawValue ?? 0)
    link.onReady = { [weak self] in self?.change(picker) }
    bar.view = picker
    bar.layoutAttribute = .right
    window.addTitlebarAccessoryViewController(bar)
    window.collectionBehavior.insert(.fullScreenPrimary)
  }
  @objc func change(_ picker: NSPopUpButton) {
    surface.link?.send(Action(kind: .quality, code: picker.indexOfSelectedItem))
  }
  func renderFrame(_ frame: RTCVideoFrame?) {
    guard let image = (frame?.buffer as? RTCCVPixelBuffer)?.pixelBuffer else { return }
    frameLock.lock()
    if pendingImage != nil { replaced += 1 }
    pendingImage = image
    let schedule = !rendering
    rendering = true
    frameLock.unlock()
    if schedule { render.async { self.drawLatest() } }
  }
  private func drawLatest() {
    // Acquire the drawable before selecting the image. A blocked display must not
    // queue stale frames or stall WebRTC's decoder callback.
    guard let drawable = layer.nextDrawable(), let cmd = commands.makeCommandBuffer() else {
      frameLock.lock()
      pendingImage = nil
      rendering = false
      frameLock.unlock()
      return
    }
    frameLock.lock()
    let image = pendingImage
    pendingImage = nil
    rendering = false
    frameLock.unlock()
    guard let image else { return }
    autoreleasepool {
      let input = CIImage(cvPixelBuffer: image)
      let bounds = CGRect(
        x: 0, y: 0, width: drawable.texture.width, height: drawable.texture.height)
      let scaled = input.transformed(
        by: CGAffineTransform(
          scaleX: bounds.width / input.extent.width, y: bounds.height / input.extent.height))
      context.render(
        scaled, to: drawable.texture, commandBuffer: cmd, bounds: bounds,
        colorSpace: rgb)
      drawable.addPresentedHandler { d in
        let t = d.presentedTime
        DispatchQueue.main.async { self.presented(t) }
      }
      cmd.addCompletedHandler { [weak self] cmd in
        guard cmd.status == .completed else { return }
        DispatchQueue.main.async { self?.drawn(CACurrentMediaTime()) }
      }
      cmd.present(drawable)
      cmd.commit()
    }
  }
  private var dated = false
  private var firstDrawn = 0.0
  /// Virtual displays never report when a picture was shown (the time is always 0). After a second without any such
  /// time the drawn pictures count instead. Otherwise the application ends a working connection for want of a picture.
  private func drawn(_ now: Double) {
    if firstDrawn == 0 { firstDrawn = now }
    guard !dated, now - firstDrawn > 1 else { return }
    shown(now)
  }
  func presented(_ t: Double) {
    guard t > 0 else { return }
    dated = true
    shown(t)
  }
  private func shown(_ t: Double) {
    guard t > max(started, last) else { return }
    if last == 0 {
      logLine("first_present_ms=\(Int((t-started)*1000))")
    } else {
      worst = max(worst, t - last)
    }
    last = t
    count += 1
    total += 1
  }
}
