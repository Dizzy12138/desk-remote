import AppKit
import CryptoKit
import TransportPolicy
import WebRTC

// One user-selected file per transfer. No path received over the wire is used for file IO.
final class Files: NSObject, RTCDataChannelDelegate {
  struct Message: Codable {
    let kind: String
    let id: UUID
    var name: String?
    var size: Int?
    var digest: Data?
  }
  private let channel: RTCDataChannel
  private let limit: Int
  private weak var input: InputLink?
  private var id: UUID?
  private var sending = false
  private var accepted = false
  private var file: FileHandle?
  private var incoming: IncomingFile?
  private var size = 0
  private var count = 0
  private var checksum = SHA256()
  private var update: ((String) -> Void)?
  private var panel: NSSavePanel?
  private var last = CACurrentMediaTime()
  private var timer: Timer?
  init(_ channel: RTCDataChannel, limit: Int, input: InputLink?) {
    self.channel = channel
    self.limit = limit
    self.input = input
    super.init()
    channel.delegate = self
    timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
      guard let self, self.id != nil else { return }
      if CACurrentMediaTime() - self.last > 90 { self.abort() }
    }
  }
  func install(_ menu: NSMenu) {
    let item = NSMenuItem(title: "发送文件…", action: #selector(choose), keyEquivalent: "")
    item.target = self
    menu.insertItem(item, at: 1)
    update = { [weak item] in item?.title = $0 }
  }
  func install(_ window: NSWindow) {
    let bar = NSTitlebarAccessoryViewController()
    let button = NSButton(title: "发送文件…", target: self, action: #selector(choose))
    button.frame = NSRect(x: 0, y: 0, width: 138, height: 26)
    bar.view = button
    bar.layoutAttribute = .right
    window.addTitlebarAccessoryViewController(bar)
    update = { [weak button] in button?.title = $0 }
  }
  private func end(_ label: String) {
    id = nil
    panel?.cancel(nil)
    panel = nil
    try? file?.close()
    file = nil
    incoming = nil
    checksum = SHA256()
    accepted = false
    count = 0
    update?(label)
    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
      if self?.id == nil { self?.update?("发送文件…") }
    }
  }
  func stop() {
    timer?.invalidate()
    end("已断开")
  }
  private func abort() {
    if let id { send(Message(kind: "cancel", id: id)) }
    end("传输已取消")
  }
  private func send(_ message: Message) {
    guard let bytes = try? JSONEncoder().encode(message),
      channel.sendData(RTCDataBuffer(data: bytes, isBinary: false))
    else {
      end("发送失败")
      return
    }
  }
  @objc private func choose() {
    guard panel == nil else { return }
    guard id == nil else {
      abort()
      return
    }
    guard channel.readyState == .open else { return }
    input?.revokeHost()
    let chooser = NSOpenPanel()
    chooser.message = "选择要发送的文件，上限 " + String(limit / 1_048_576) + " MB"
    chooser.canChooseDirectories = false
    panel = chooser
    chooser.begin { [weak self] result in
      guard let self, self.panel === chooser else { return }
      self.panel = nil
      guard result == .OK, let url = chooser.url, self.channel.readyState == .open else { return }
      do {
        let attrs = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard attrs.isRegularFile == true, let size = attrs.fileSize, size <= self.limit else {
          self.end("超出限制")
          return
        }
        self.file = try FileHandle(forReadingFrom: url)
        self.size = size
        self.sending = true
        let id = UUID()
        self.id = id
        self.last = CACurrentMediaTime()
        self.update?("等待接收 · 取消")
        self.send(Message(kind: "offer", id: id, name: url.lastPathComponent, size: size))
      } catch { self.end("读取失败") }
    }
  }
  private func progress() {
    last = CACurrentMediaTime()
    update?(String(count * 100 / max(1, size)) + "% · 取消")
  }
  private func pump(_ token: UUID) {
    guard id == token, sending, accepted, let file else { return }
    do {
      // Small bursts keep SCTP available for input.
      for _ in 0..<2 where channel.bufferedAmount < 32768 {
        if count == size {
          accepted = false
          send(Message(kind: "end", id: token, digest: Data(checksum.finalize())))
          return
        }
        guard let bytes = try file.read(upToCount: min(16384, size - count)), !bytes.isEmpty,
          channel.sendData(RTCDataBuffer(data: bytes, isBinary: true))
        else {
          abort()
          return
        }
        checksum.update(data: bytes)
        count += bytes.count
        progress()
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.012) { [weak self] in self?.pump(token) }
    } catch { abort() }
  }
  private func receive(_ m: Message) {
    if m.kind == "offer" {
      guard id == nil, panel == nil, let size = m.size, (0...limit).contains(size),
        let name = m.name, name.utf8.count <= 255, !name.contains("/"), !name.contains(":"),
        !name.hasPrefix("."), !name.isEmpty, name.rangeOfCharacter(from: .controlCharacters) == nil
      else {
        send(Message(kind: "cancel", id: m.id))
        return
      }
      input?.revokeHost()
      self.size = size
      id = m.id
      sending = false
      last = CACurrentMediaTime()
      let save = NSSavePanel()
      panel = save
      save.nameFieldStringValue = name
      save.message =
        "接收远程文件（" + ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
        + "）。请选择新文件名，不覆盖已有文件。"
      save.isExtensionHidden = false
      NSApp.activate(ignoringOtherApps: true)
      save.begin { [weak self] result in
        guard let self, self.id == m.id else { return }
        self.panel = nil
        guard result == .OK, let url = save.url, !FileManager.default.fileExists(atPath: url.path)
        else {
          self.abort()
          return
        }
        do {
          self.incoming = try IncomingFile(destination: url, expected: size, limit: self.limit)
        } catch {
          self.abort()
          return
        }
        self.accepted = true
        self.progress()
        self.send(Message(kind: "accept", id: m.id))
      }
      return
    }
    guard id == m.id else { return }
    switch m.kind {
    case "accept" where sending && !accepted && count == 0:
      accepted = true
      pump(m.id)
    case "end" where !sending && accepted:
      guard let incoming else {
        abort()
        return
      }
      do {
        try incoming.complete(m.digest)
        send(Message(kind: "done", id: m.id))
        end("接收完成")
      } catch { abort() }
    case "done" where sending && count == size && !accepted: end("发送完成")
    case "cancel": end("传输已取消")
    default: abort()
    }
  }
  func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
    if dataChannel.readyState == .closed { DispatchQueue.main.async { self.stop() } }
  }
  func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
    guard buffer.data.count <= 16384 else {
      dataChannel.close()
      return
    }
    DispatchQueue.main.async { [self] in
      guard channel.readyState == .open else { return }
      let bytes = buffer.data
      if !buffer.isBinary {
        if bytes.count <= 2048, let m = try? JSONDecoder().decode(Message.self, from: bytes) {
          receive(m)
        }
        return
      }
      guard !sending, accepted, let incoming else {
        abort()
        return
      }
      do {
        try incoming.append(bytes)
        count = incoming.count
        progress()
      } catch { abort() }
    }
  }
}
