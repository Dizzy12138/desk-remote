import AVFoundation
import TransportPolicy
import WebRTC

// 5 ms stereo PCM packets. No microphone or fallback to a system input device.
final class Sound: NSObject, RTCDataChannelDelegate {
  private let channel: RTCDataChannel
  private let sending: Bool
  private let queue = DispatchQueue(label: "desk.playback")
  private let engine = AVAudioEngine()
  private let player = AVAudioPlayerNode()
  private let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
  private var sequence: UInt32 = 0
  private var last: UInt32?
  private var attached = false
  private let capacity = DispatchSemaphore(value: 16)
  init(_ channel: RTCDataChannel, sending: Bool) {
    self.channel = channel
    self.sending = sending
    super.init()
    channel.delegate = self
  }
  func push(_ sample: CMSampleBuffer) {
    guard sending, channel.readyState == .open, sample.isValid,
      let desc = sample.formatDescription?.audioStreamBasicDescription,
      desc.mSampleRate == 48000, desc.mChannelsPerFrame == 2,
      desc.mFormatID == kAudioFormatLinearPCM, desc.mBitsPerChannel == 32,
      desc.mFormatFlags & kAudioFormatFlagIsFloat != 0
    else { return }
    try? sample.withAudioBufferList { list, _ in
      guard list.count == 1 || list.count == 2 else { return }
      let step = 2 / list.count
      guard list.allSatisfy({ Int($0.mDataByteSize) >= sample.numSamples * 4 * step }),
        let left = list[0].mData?.assumingMemoryBound(to: Float.self),
        let right = list[list.count - 1].mData?.assumingMemoryBound(to: Float.self)
      else { return }
      for start in stride(from: 0, to: sample.numSamples, by: 240) {
        guard channel.bufferedAmount < 16384 else { return }
        sequence &+= 1
        guard
          let data = Stereo.packet(
            sequence: sequence, frames: min(sample.numSamples - start, 240),
            sample: { i, c in
              c == 0 ? left[(start + i) * step] : right[(start + i) * step + step - 1]
            })
        else { return }
        _ = channel.sendData(RTCDataBuffer(data: data, isBinary: true))
      }
    }
  }
  func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
    if dataChannel.readyState != .open {
      queue.async {
        self.player.stop()
        self.engine.stop()
      }
    }
  }
  func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
    let bytes = buffer.data
    guard !sending, buffer.isBinary, (8...964).contains(bytes.count), bytes.count % 4 == 0,
      capacity.wait(timeout: .now()) == .success
    else { return }
    queue.async { [self] in
      var scheduled = false
      defer { if !scheduled { capacity.signal() } }
      guard let seq = Stereo.read(bytes, after: last) else { return }
      last = seq
      if !attached {
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        attached = true
      }
      if !engine.isRunning {
        do { try engine.start() } catch { return }
      }
      let frames = AVAudioFrameCount(bytes.count / 4 - 1)
      guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
        let channels = pcm.floatChannelData
      else { return }
      pcm.frameLength = frames
      bytes.withUnsafeBytes { raw in
        for i in 0..<Int(frames) {
          for c in 0...1 {
            channels[c][i] =
              Float(raw.loadUnaligned(fromByteOffset: 4 + i * 4 + c * 2, as: Int16.self)) / 32768
          }
        }
      }
      player.scheduleBuffer(pcm, completionCallbackType: .dataPlayedBack) { [capacity] _ in
        capacity.signal()
      }
      scheduled = true
      if !player.isPlaying { player.play() }
    }
  }
}
