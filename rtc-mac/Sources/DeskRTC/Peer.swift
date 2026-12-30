import Egress
import Foundation
import TransportPolicy
import WebRTC

struct Signal: Codable {
  let kind: String
  let value: String
}

final class Peer: NSObject, RTCPeerConnectionDelegate {
  let factory: RTCPeerConnectionFactory
  let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
  var pc: RTCPeerConnection!
  let display: Display?
  var control: InputLink?
  var input: RTCVideoTrack?
  var capture: Capture?
  var sender: RTCRtpSender?
  var send: ((Signal) -> Void)!
  var pending = [RTCIceCandidate]()
  var ready = false
  var negotiated = false
  var files: Files?
  var sound: Sound?
  var quality = Quality.auto
  var resolution = Resolution()
  var cap = Ceiling()
  var lastReport = -1.0
  var verified = false
  var path = PathReport()
  var stunErrors = 0
  // The answering side opens its own routers towards the other side before it tells where it is. See egress.h.
  let hops: Int
  var known = false
  var kept = [Signal]()
  var told = false
  init(factory: RTCPeerConnectionFactory, display: Display?, local: Bool) {
    self.factory = factory
    self.display = display
    // Far enough to pass the routers of this side, too short to arrive at the other one. Without it not one
    // of 12 connections between two networks came up where the routers refuse a sender that was first; with 3, 5 or 8 all 24 did.
    hops = display != nil && !local ? 5 : 0
    super.init()
    let cfg = RTCConfiguration()
    cfg.sdpSemantics = .unifiedPlan
    cfg.tcpCandidatePolicy = .disabled
    let urls = Discovery.servers(
      local: local, lab: ProcessInfo.processInfo.environment["DESK_LAB_DISCOVERY"] == "1",
      assigned: ProcessInfo.processInfo.environment["DESK_STUN"])
    cfg.iceServers = urls.map { RTCIceServer(urlStrings: [$0]) }
    pc = factory.peerConnection(with: cfg, constraints: constraints, delegate: self)
    if display == nil {
      _ = pc.setBweMinBitrateBps(nil, currentBitrateBps: 6_000_000, maxBitrateBps: 48_000_000)
      let source = factory.videoSource(forScreenCast: true)
      capture = Capture(source)
      let track = factory.videoTrack(with: source, trackId: "desktop")
      let options = RTCRtpTransceiverInit()
      options.direction = .sendOnly
      options.streamIds = ["desk"]
      sender = pc.addTransceiver(with: track, init: options)?.sender
      guard sender != nil else { fail("cannot add sender") }
    }
    let config = RTCDataChannelConfiguration()
    config.isNegotiated = true
    config.channelId = 0
    config.isOrdered = true
    guard let channel = pc.dataChannel(forLabel: "desk.input.v1", configuration: config) else {
      fail("missing channel")
    }
    control = InputLink(channel, host: display == nil, canGrant: CommandLine.arguments[1] == "host")
    display?.surface.link = control
    if let control { display?.controls(control) }
    capture?.link = control
    control?.qualityChanged = { [weak self] q in
      guard let self, let capture = self.capture, self.quality != q else { return }
      self.quality = q
      self.resolution.choose(q)
      if capture.current != self.resolution.current {
        capture.current = self.resolution.current
        capture.refresh()
      }
      self.cap = Ceiling(ultra: q == .ultra)
      self.applyCap()
    }
    if let mb = Int(ProcessInfo.processInfo.environment["DESK_FILE_MB"] ?? ""),
      (1...102400).contains(mb)
    {
      let options = RTCDataChannelConfiguration()
      options.isNegotiated = true
      options.channelId = 4
      options.isOrdered = true
      if let data = pc.dataChannel(forLabel: "desk.files.v1", configuration: options) {
        files = Files(data, limit: mb * 1_048_576, input: control)
        if let display { files?.install(display.window) }
      }
    }
    let audio = RTCDataChannelConfiguration()
    audio.isNegotiated = true
    audio.channelId = 2
    audio.isOrdered = false
    audio.maxRetransmits = 0
    if let channel = pc.dataChannel(forLabel: "desk.sound.v1", configuration: audio) {
      sound = Sound(channel, sending: display == nil)
      capture?.audio = sound
    }
  }
  func publish(_ desc: RTCSessionDescription?, _ error: Error?) {
    guard let desc else { fail("SDP creation failed") }
    pc.setLocalDescription(desc) { err in
      if err != nil { fail("set local failed") }
      DispatchQueue.main.async {
        self.send(Signal(kind: desc.type == .offer ? "offer" : "answer", value: desc.sdp))
      }
    }
  }
  func receive(_ signal: Signal) {
    if signal.kind == "ice" {
      guard Direct.accepts(signal.value) else { fail("unexpected candidate") }
      open(signal.value)
      let c = RTCIceCandidate(sdp: signal.value, sdpMLineIndex: 0, sdpMid: "0")
      if ready { add(c) } else if pending.count < 128 { pending.append(c) }
      return
    }
    let offer = display != nil
    let sdp = signal.value.lowercased()
    guard !negotiated, signal.kind == (offer ? "offer" : "answer"),
      !sdp.contains("a=candidate:"), sdp.contains("a=fingerprint:sha-256 "),
      sdp.contains("udp/tls/rtp/savpf"), !sdp.contains("m=audio"),
      sdp.contains("m=application 9 udp/dtls/sctp webrtc-datachannel")
    else { fail("unexpected SDP") }
    negotiated = true
    pc.setRemoteDescription(
      RTCSessionDescription(type: offer ? .offer : .answer, sdp: signal.value)
    ) { err in
      if err != nil { fail("set remote failed") }
      DispatchQueue.main.async { [self] in
        ready = true
        pending.forEach(add)
        pending.removeAll()
        if offer {
          pc.answer(for: constraints, completionHandler: publish)
        } else {
          _ = pc.setBweMinBitrateBps(nil, currentBitrateBps: 6_000_000, maxBitrateBps: 48_000_000)
          applyCap()
        }
      }
    }
  }
  // Before WebRTC hears of the address, so that nothing it sends there can be first.
  func open(_ candidate: String) {
    let f = candidate.split(separator: " ").map(String.init)
    guard hops > 0, f.count >= 6, !PathReport.isPrivate(f[4]), let port = Int32(f[5]),
      desk_egress_open(f[4], port, Int32(hops)) == 1
    else { return }
    known = true
    if told { desk_egress_within(1000) } else { tell() }
  }
  func tell() {
    guard !kept.isEmpty else { return }
    // The other side starts sending when it gets these. Not hearing it within a second means it is an older one.
    desk_egress_within(1000)
    told = true
    kept.forEach(send)
    kept.removeAll()
  }
  func add(_ candidate: RTCIceCandidate) {
    pc.add(candidate) { if $0 != nil { logLine("ice_rejected") } }
  }
  func applyCap() {
    guard let sender else { return }
    let params = sender.parameters
    params.degradationPreference = NSNumber(
      value: (quality == .auto ? RTCDegradationPreference.maintainFramerate : .maintainResolution).rawValue)
    for encoding in params.encodings {
      encoding.maxBitrateBps = NSNumber(value: cap.bps)
      encoding.maxFramerate = 60
    }
    sender.parameters = params
    logLine(
      "ceiling=\(cap.bps) applied=\(sender.parameters.encodings.first?.maxBitrateBps?.intValue ?? -1)"
    )
  }
  // Tells apart the router and a blocked path when the connection fails. The parent keeps the last one.
  func describePath(_ rows: [String: RTCStatistics]) {
    func sum(_ name: String) -> Int {
      rows.values.filter { $0.type == "candidate-pair" }.reduce(0) {
        $0 + (($1.values[name] as? NSNumber)?.intValue ?? 0)
      }
    }
    logLine(
      "path held=\(desk_egress_bound()) refused=\(desk_egress_refused()) opened=\(desk_egress_opened()) "
        + "shortened=\(desk_egress_shortened()) heard=\(desk_egress_heard()) waiting=\(desk_egress_waiting()) varies=\(path.varies ? 1 : 0) inside=\(path.inside ? 1 : 0) stun_errors=\(stunErrors) "
        + "sent=\(sum("requestsSent")) seen=\(sum("requestsReceived")) answered=\(sum("responsesReceived"))")
  }
  func stats(_ report: RTCStatisticsReport) {
    let rows = report.statistics
    if !verified { describePath(rows) }
    guard let transport = rows.values.first(where: { $0.type == "transport" }),
      let key = transport.values["selectedCandidatePairId"] as? String, let pair = rows[key]
    else { return }
    var path = [String]()
    for id in ["localCandidateId", "remoteCandidateId"] {
      guard let k = pair.values[id] as? String, let candidate = rows[k],
        let type = candidate.values["candidateType"] as? String,
        ["host", "prflx", "srflx"].contains(type), candidate.values["protocol"] as? String == "udp"
      else { fail("unverified ICE path") }
      path.append(type)
    }
    verified = true
    let rtt = (pair.values["currentRoundTripTime"] as? NSNumber)?.doubleValue
    let available = (pair.values["availableOutgoingBitrate"] as? NSNumber)?.doubleValue
    if let capture, quality == .auto, resolution.update(available) {
      capture.current = resolution.current
      capture.refresh()
    }
    var line =
      "ice=\(path.joined(separator:"/")) rtt_ms=\(Int((rtt ?? -1)*1000)) available=\(Int(available ?? -1))"
    for row in rows.values
    where ["inbound-rtp", "outbound-rtp", "remote-inbound-rtp"].contains(row.type) {
      for name in [
        "framesEncoded", "framesDecoded", "framesDropped", "framesPerSecond", "frameWidth",
        "frameHeight", "bytesSent", "bytesReceived", "encoderImplementation",
        "decoderImplementation", "fractionLost", "packetsLost", "qualityLimitationReason",
      ] {
        if let v = row.values[name] { line += " \(name)=\(v)" }
      }
      if row.type == "remote-inbound-rtp", row.timestamp_us > lastReport, let rtt,
        let loss = row.values["fractionLost"] as? NSNumber
      {
        lastReport = row.timestamp_us
        if cap.sample(loss: loss.doubleValue, rtt: rtt, available: available) != nil { applyCap() }
      }
    }
    logLine(line)
  }
  func peerConnection(_ p: RTCPeerConnection, didGenerate c: RTCIceCandidate) {
    if Direct.accepts(c.sdp) {
      DispatchQueue.main.async { [self] in
        path.add(c.sdp)
        let signal = Signal(kind: "ice", value: c.sdp)
        let f = c.sdp.split(separator: " ")
        // An address in the same network is needed at once, and nothing stands between the two there.
        guard hops > 0, f.count >= 8, f[7] != "host" else { return send(signal) }
        kept.append(signal)
        if known {
          tell()
        } else if kept.count == 1 {
          // The other side has no public address at all, or is slow to find it.
          DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { self.tell() }
        }
      }
    }
  }
  func peerConnection(
    _ p: RTCPeerConnection, didFailToGatherIceCandidate event: RTCIceCandidateErrorEvent
  ) {
    DispatchQueue.main.async { self.stunErrors += 1 }
  }
  func peerConnection(
    _ p: RTCPeerConnection, didAdd receiver: RTCRtpReceiver, streams: [RTCMediaStream]
  ) {
    guard let track = receiver.track as? RTCVideoTrack, let display else { return }
    DispatchQueue.main.async {
      self.input = track
      track.add(display)
    }
  }
  func peerConnection(_ p: RTCPeerConnection, didChange s: RTCIceConnectionState) {
    logLine("ice_state=\(s.rawValue)")
    if s == .failed { fail("P2P failed") }
  }
  func peerConnection(_ p: RTCPeerConnection, didChange s: RTCSignalingState) {}
  func peerConnection(_ p: RTCPeerConnection, didChange s: RTCIceGatheringState) {}
  func peerConnection(_ p: RTCPeerConnection, didAdd s: RTCMediaStream) {}
  func peerConnection(_ p: RTCPeerConnection, didRemove s: RTCMediaStream) {}
  func peerConnectionShouldNegotiate(_ p: RTCPeerConnection) {}
  func peerConnection(_ p: RTCPeerConnection, didRemove c: [RTCIceCandidate]) {}
  func peerConnection(_ p: RTCPeerConnection, didOpen d: RTCDataChannel) { d.close() }
}

// The stock factory advertises level 3.1 (only 21 fps at 1440x900).
private let desktopCodec = RTCVideoCodecInfo(
  name: "H264",
  parameters: [
    "level-asymmetry-allowed": "1", "packetization-mode": "1", "profile-level-id": "42e034",
  ])
final class Encoder: RTCVideoEncoderFactoryH264 {
  override func supportedCodecs() -> [RTCVideoCodecInfo] { [desktopCodec] }
  // Browsers answer with level 3.1 whatever they can decode, and VideoToolbox then refuses every picture larger than
  // 1280x720 (-12902). The level in the stream itself is what decoders go by, so ours is always used.
  override func createEncoder(_ info: RTCVideoCodecInfo) -> (any RTCVideoEncoder)? {
    RTCVideoEncoderH264(codecInfo: desktopCodec)
  }
}
final class Decoder: RTCVideoDecoderFactoryH264 {
  override func supportedCodecs() -> [RTCVideoCodecInfo] { [desktopCodec] }
}
