import AppKit
import TransportPolicy
import WebRTC

// Key codes only. No system-wide event taps, text logging or clipboard access.
struct Action: Codable {
  enum Kind: String, Codable {
    case quality, allowed, viewOnly, move, down, up, scroll, keyDown, keyUp, reset
  }
  let kind: Kind
  var x = 0.0
  var y = 0.0
  var code = 0
  var flags: UInt64 = 0
  var delta = 0
}

final class Surface: NSView {
  var resizeVideo: (() -> Void)?
  override func layout() {
    super.layout()
    resizeVideo?()
  }
  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    resizeVideo?()
  }
  var aspect = 16.0 / 9
  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    guard link?.enabled == true, event.modifierFlags.contains(.command),
      ![12, 13, 4, 48, 49].contains(event.keyCode)
    else { return super.performKeyEquivalent(with: event) }
    key(event, .keyDown)
    key(event, .keyUp)
    return true
  }
  override func flagsChanged(with e: NSEvent) {
    let masks: [UInt16: NSEvent.ModifierFlags] = [
      55: .command, 54: .command, 56: .shift, 60: .shift, 58: .option, 61: .option, 59: .control,
      62: .control,
    ]
    if let mask = masks[e.keyCode] { key(e, e.modifierFlags.contains(mask) ? .keyDown : .keyUp) }
  }
  weak var link: InputLink?
  override var acceptsFirstResponder: Bool { true }
  override func keyDown(with event: NSEvent) { key(event, .keyDown) }
  override func keyUp(with event: NSEvent) { key(event, .keyUp) }
  private func key(_ e: NSEvent, _ kind: Action.Kind) {
    guard window?.isKeyWindow == true, link?.enabled == true else { return }
    link?.send(Action(kind: kind, code: Int(e.keyCode), flags: UInt64(e.modifierFlags.rawValue)))
  }
  override func mouseMoved(with e: NSEvent) { pointer(e, .move) }
  override func mouseDragged(with e: NSEvent) { pointer(e, .move) }
  override func rightMouseDragged(with e: NSEvent) { pointer(e, .move) }
  override func mouseDown(with e: NSEvent) { pointer(e, .down) }
  override func rightMouseDown(with e: NSEvent) { pointer(e, .down) }
  override func mouseUp(with e: NSEvent) { pointer(e, .up) }
  override func rightMouseUp(with e: NSEvent) { pointer(e, .up) }
  override func scrollWheel(with e: NSEvent) { pointer(e, .scroll) }
  private func pointer(_ e: NSEvent, _ kind: Action.Kind) {
    guard window?.isKeyWindow == true, link?.enabled == true else { return }
    let p = convert(e.locationInWindow, from: nil)
    let scale = min(bounds.width / aspect, bounds.height)
    guard scale > 0 else { return }
    let x = 0.5 + (p.x - bounds.midX) / (aspect * scale)
    let y = 0.5 - (p.y - bounds.midY) / scale
    guard (0...1).contains(x), (0...1).contains(y) else {
      if kind == .up { link?.send(Action(kind: .reset)) }
      return
    }
    link?.send(
      Action(
        kind: kind, x: x, y: y, code: e.buttonNumber == 1 ? 1 : 0,
        flags: UInt64(e.modifierFlags.rawValue), delta: Int(min(500, max(-500, e.scrollingDeltaY))))
    )
  }
}

final class InputLink: NSObject, RTCDataChannelDelegate {
  private let channel: RTCDataChannel
  private let host: Bool
  private let canGrant: Bool
  private var keys = Set<Int>()
  private var buttons = Set<Int>()
  private var point = CGPoint.zero
  private var clicks = Clicks()
  private(set) var enabled = false
  private var asking = false
  private var waiting = false
  // Set by the agent only for this organization's own controllers, never for one-time assistance.
  private let controller = ProcessInfo.processInfo.environment["DESK_TRUSTABLE"]
  // This organization's own controllers and the device password control at once, as an unattended Mac needs.
  // The person at this Mac can turn that off for one controller; the list holds those.
  private static let refusedKey = "rtcNeverAutoAllowedControllers"
  private weak var forget: NSMenuItem?
  private var trusted: Bool {
    get {
      guard canGrant, host, let controller else { return false }
      return !(UserDefaults.standard.stringArray(forKey: Self.refusedKey) ?? []).contains(controller)
    }
    set {
      guard canGrant, host, let controller else { return }
      var list = UserDefaults.standard.stringArray(forKey: Self.refusedKey) ?? []
      list.removeAll { $0 == controller }
      if !newValue { list.append(controller) }
      UserDefaults.standard.set(Array(list.suffix(256)), forKey: Self.refusedKey)
      forget?.isHidden = !newValue
    }
  }
  var displayID = CGMainDisplayID()
  var qualityChanged: ((Quality) -> Void)?
  var onReady: (() -> Void)?
  private var lastQuality = -10.0
  private var nextQuality: Quality?
  weak var status: NSStatusItem?
  weak var toggle: NSMenuItem?
  init(_ channel: RTCDataChannel, host: Bool, canGrant: Bool) {
    self.channel = channel
    self.host = host
    self.canGrant = canGrant
    super.init()
    channel.delegate = self
  }
  func install(_ item: NSStatusItem) {
    status = item
    let button = NSMenuItem(title: "允许本次键鼠控制…", action: #selector(change), keyEquivalent: "")
    button.target = self
    item.menu?.insertItem(button, at: 0)
    toggle = button
    let entry = NSMenuItem(
      title: "以后先询问此控制端", action: #selector(distrust), keyEquivalent: "")
    entry.target = self
    entry.isHidden = !trusted
    item.menu?.insertItem(entry, at: 1)
    forget = entry
  }
  @objc private func distrust() {
    trusted = false
    revoke()
  }
  private func grant() {
    enabled = true
    status?.button?.title = "正在被控制"
    toggle?.title = "停止键鼠控制"
    send(Action(kind: .allowed))
  }
  @objc private func change() {
    guard canGrant, host, displayID != 0, channel.readyState == .open else { return }
    if enabled {
      revoke()
      return
    }
    ask()
  }
  // Asked as soon as the other side is watching: the menu bar item is easily hidden behind the notch or other items.
  private func ask() {
    guard canGrant, host, !enabled, !asking, displayID != 0, channel.readyState == .open else { return }
    asking = true
    defer { asking = false }
    let alert = NSAlert()
    alert.window.level = .floating
    alert.messageText = "允许当前观看者控制此 Mac？"
    alert.informativeText = "对方将能操作鼠标和键盘。可随时在屏幕顶部停止控制，默认断开后授权失效。"
    alert.addButton(withTitle: "仅观看")
    alert.addButton(withTitle: "允许本次控制")
    if controller != nil {
      alert.showsSuppressionButton = true
      alert.suppressionButton?.title = "以后自动允许这个控制端（无人值守时也能操作）"
      alert.suppressionButton?.state = trusted ? .on : .off
    }
    NSApp.activate(ignoringOtherApps: true)
    guard alert.runModal() == .alertSecondButtonReturn, channel.readyState == .open else { return }
    if controller != nil { trusted = alert.suppressionButton?.state == .on }
    allow()
  }
  // The person agreed, or this controller needs no question. macOS may still have to be told, and it takes a
  // moment to learn of it: control starts by itself once the switch in System Settings is on.
  private func allow() {
    if AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary) { return grant() }
    status?.button?.title = "请在系统设置中打开辅助功能"
    guard !waiting else { return }
    waiting = true
    wait()
  }
  private func wait() {
    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
      guard let self, self.waiting else { return }
      guard self.channel.readyState == .open, !self.enabled else { return self.waiting = false }
      if AXIsProcessTrusted() {
        self.waiting = false
        self.grant()
      } else {
        self.wait()
      }
    }
  }
  func revokeHost() { if host { revoke() } }
  func revoke() {
    if host {
      reset()
      if enabled { send(Action(kind: .viewOnly)) }
      waiting = false
      status?.button?.title = "正在共享屏幕"
      toggle?.title = "允许本次键鼠控制…"
    }
    enabled = false
  }
  func send(_ action: Action) {
    guard channel.readyState == .open else { return }
    if action.kind == .move && channel.bufferedAmount > 4096 { return }
    guard channel.bufferedAmount < 65536, let data = try? JSONEncoder().encode(action),
      channel.sendData(RTCDataBuffer(data: data, isBinary: true))
    else {
      channel.close()
      return
    }
  }
  func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
    DispatchQueue.main.async {
      if dataChannel.readyState != .open {
        if self.asking { NSApp.abortModal() }
        self.revoke()
      } else if self.host {
        self.send(Action(kind: .viewOnly))
        if self.trusted { self.allow() } else { self.ask() }
      }
    }
  }
  func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
    guard buffer.isBinary, buffer.data.count <= 512,
      let action = try? JSONDecoder().decode(Action.self, from: buffer.data)
    else { return }
    DispatchQueue.main.async {
      guard self.channel.readyState == .open else { return }
      if self.host {
        if action.kind == .quality, let q = Quality(rawValue: action.code) {
          let now = CACurrentMediaTime()
          if self.nextQuality != nil {
            self.nextQuality = q
          } else if now - self.lastQuality >= 0.5 {
            self.lastQuality = now
            self.qualityChanged?(q)
          } else {
            self.nextQuality = q
            DispatchQueue.main.asyncAfter(deadline: .now() + (0.5 - now + self.lastQuality)) {
              defer { self.nextQuality = nil }
              guard self.channel.readyState == .open, let last = self.nextQuality else { return }
              self.lastQuality = CACurrentMediaTime()
              self.qualityChanged?(last)
            }
          }
          return
        }
        guard self.canGrant, self.enabled else { return }
        if AXIsProcessTrusted() { self.apply(action) } else { self.revoke() }
      } else if action.kind == .allowed || action.kind == .viewOnly {
        self.enabled = action.kind == .allowed
        self.onReady?()
        self.onReady = nil
        logLine("input_channel_ready")
      }
    }
  }
  func reset() {
    for code in keys {
      CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: false)?.post(
        tap: .cghidEventTap)
    }
    for code in buttons {
      CGEvent(
        mouseEventSource: nil, mouseType: code == 1 ? .rightMouseUp : .leftMouseUp,
        mouseCursorPosition: point, mouseButton: code == 1 ? .right : .left)?.post(
          tap: .cghidEventTap)
    }
    keys.removeAll()
    buttons.removeAll()
  }
  private func apply(_ a: Action) {
    let event: CGEvent?
    switch a.kind {
    case .reset:
      reset()
      return
    case .quality, .allowed, .viewOnly: return
    case .keyDown, .keyUp:
      guard (0...127).contains(a.code) else { return }
      if a.kind == .keyDown { keys.insert(a.code) } else if keys.remove(a.code) == nil { return }
      event = CGEvent(
        keyboardEventSource: nil, virtualKey: CGKeyCode(a.code), keyDown: a.kind == .keyDown)
    case .move, .down, .up, .scroll:
      guard (0...1).contains(a.x), (0...1).contains(a.y), (0...1).contains(a.code) else { return }
      guard CGDisplayIsActive(displayID) != 0,
        let next = Geometry.pointer(a.x, a.y, in: CGDisplayBounds(displayID), aspect: 16.0 / 9)
      else {
        if a.kind == .up { reset() }
        return
      }
      point = next
      let right = a.code == 1
      if a.kind == .scroll {
        guard (-500...500).contains(a.delta) else { return }
        event = CGEvent(
          scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: Int32(a.delta),
          wheel2: 0, wheel3: 0)
      } else {
        let type: CGEventType
        if a.kind == .up {
          guard buttons.remove(a.code) != nil else { return }
          type = right ? .rightMouseUp : .leftMouseUp
        } else if a.kind == .down {
          buttons.insert(a.code)
          type = right ? .rightMouseDown : .leftMouseDown
        } else {
          type =
            buttons.contains(1)
            ? .rightMouseDragged : buttons.contains(0) ? .leftMouseDragged : .mouseMoved
        }
        event = CGEvent(
          mouseEventSource: nil, mouseType: type, mouseCursorPosition: point,
          mouseButton: right ? .right : .left)
        if a.kind == .down {
          _ = clicks.press(
            a.code, at: point, time: CACurrentMediaTime(), interval: NSEvent.doubleClickInterval)
        }
        if type != .mouseMoved {
          event?.setIntegerValueField(.mouseEventClickState, value: Int64(clicks.count))
        }
      }
    }
    event?.flags = CGEventFlags(rawValue: a.flags).intersection([
      .maskShift, .maskControl, .maskAlternate, .maskCommand,
    ])
    event?.post(tap: .cghidEventTap)
  }
}
