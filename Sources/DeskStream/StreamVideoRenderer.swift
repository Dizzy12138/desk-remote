import AVFoundation
import CoreMedia
import DeskCore
import Foundation

public enum VideoFormatError: Error, Equatable, Sendable {
    case incompleteParameterSets
    case formatDescription(OSStatus)
    case blockBuffer(OSStatus)
    case sampleBuffer(OSStatus)
    case empty
}

/// CoreMedia glue: format descriptions from parameter sets and display-immediately sample buffers.
public enum VideoFormat {
    /// A format description for 4-byte length-prefixed samples.
    public static func formatDescription(for sets: VideoParameterSets) throws -> CMVideoFormatDescription {
        guard sets.isComplete else { throw VideoFormatError.incompleteParameterSets }
        let ordered = sets.ordered
        let blob = ordered.reduce(into: Data()) { $0.append($1) }
        return try blob.withUnsafeBytes { raw -> CMVideoFormatDescription in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { throw VideoFormatError.incompleteParameterSets }
            var pointers: [UnsafePointer<UInt8>] = []
            var sizes: [Int] = []
            var offset = 0
            for set in ordered {
                pointers.append(base + offset)
                sizes.append(set.count)
                offset += set.count
            }
            var format: CMFormatDescription?
            let status: OSStatus = switch sets.codec {
            case .h264:
                CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: pointers.count,
                    parameterSetPointers: pointers, parameterSetSizes: sizes, nalUnitHeaderLength: 4,
                    formatDescriptionOut: &format)
            case .hevc:
                CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: pointers.count,
                    parameterSetPointers: pointers, parameterSetSizes: sizes, nalUnitHeaderLength: 4,
                    extensions: nil, formatDescriptionOut: &format)
            }
            guard status == noErr, let format else { throw VideoFormatError.formatDescription(status) }
            return format
        }
    }

    /// A sample buffer for one length-prefixed access unit, marked to display immediately (no timing: the
    /// renderer shows it as soon as it is decoded) and, unless `isSync`, as depending on earlier frames.
    public static func sampleBuffer(lengthPrefixed data: Data, format: CMVideoFormatDescription,
                                    isSync: Bool) throws -> CMSampleBuffer {
        guard !data.isEmpty else { throw VideoFormatError.empty }
        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: data.count, blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil, offsetToData: 0, dataLength: data.count, flags: CMBlockBufferFlags(kCMBlockBufferAssureMemoryNowFlag),
            blockBufferOut: &block)
        guard status == noErr, let block else { throw VideoFormatError.blockBuffer(status) }
        status = data.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0,
                                          dataLength: data.count)
        }
        guard status == noErr else { throw VideoFormatError.blockBuffer(status) }
        var sample: CMSampleBuffer?
        var size = data.count
        status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: 1,
            sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size,
            sampleBufferOut: &sample)
        guard status == noErr, let sample else { throw VideoFormatError.sampleBuffer(status) }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            let yes: CFBoolean = kCFBooleanTrue
            let no: CFBoolean = kCFBooleanFalse
            func set(_ key: CFString, _ value: CFBoolean) {
                CFDictionarySetValue(dictionary, Unmanaged.passUnretained(key).toOpaque(),
                                     Unmanaged.passUnretained(value).toOpaque())
            }
            set(kCMSampleAttachmentKey_DisplayImmediately, yes)
            set(kCMSampleAttachmentKey_NotSync, isSync ? no : yes)
            set(kCMSampleAttachmentKey_DependsOnOthers, isSync ? no : yes)
        }
        return sample
    }

    /// Whether a sample buffer carries the display-immediately attachment (for tests).
    public static func displaysImmediately(_ sample: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false),
              CFArrayGetCount(attachments) > 0 else { return false }
        let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFDictionary.self) as NSDictionary
        return (dictionary[kCMSampleAttachmentKey_DisplayImmediately] as? Bool) == true
    }
}

/// Feeds access units into an AVSampleBufferDisplayLayer for the lowest latency (no presentation timing,
/// display-immediately samples), recreating the format description when the parameter sets change and recovering
/// from decoder failures: flush, report the failure (so the core requests an IDR/RFI and withholds undecodable
/// frames), wait for the next IDR, flush again and continue.
public final class StreamVideoRenderer: @unchecked Sendable {
    // @unchecked Sendable: every mutable property below is confined to `queue` (a serial queue); `pending` has its
    // own lock; the callbacks are @Sendable; AVSampleBufferVideoRenderer is designed to be fed from a background
    // queue (only `displayLayer` is touched by the view, on the main thread).
    public struct Callbacks: Sendable {
        /// The first access unit was enqueued for display (with the time it happened).
        public var firstFrame: @Sendable (ContinuousClock.Instant) -> Void
        /// The decoder failed; `lastFrameIndex` is the last AU handed to it. Report it to the session
        /// (`reportDecodeFailure`) and ask for an IDR.
        public var decodeFailure: @Sendable (_ lastFrameIndex: UInt32) -> Void

        public init(firstFrame: @escaping @Sendable (ContinuousClock.Instant) -> Void = { _ in },
                    decodeFailure: @escaping @Sendable (UInt32) -> Void = { _ in }) {
            self.firstFrame = firstFrame
            self.decodeFailure = decodeFailure
        }
    }

    public let displayLayer: AVSampleBufferDisplayLayer
    private let renderer: AVSampleBufferVideoRenderer
    private let callbacks: Callbacks
    private let queue = DispatchQueue(label: "com.deskremote.stream.video", qos: .userInteractive)
    /// AUs handed to `queue` and not yet processed; beyond `maxPending` new AUs are dropped (and recovered).
    private let pendingLock = NSLock()
    private var pending = 0
    private let maxPending = 6

    // Confined to `queue`.
    private var parameterSets: VideoParameterSets?
    private var format: CMVideoFormatDescription?
    private var waitingForIDR = true
    private var flushBeforeNextIDR = false
    private var firstFrameSent = false
    private var lastFrameIndex: UInt32 = 0
    private var stopped = false

    @MainActor
    public init(callbacks: Callbacks) {
        self.callbacks = callbacks
        displayLayer = AVSampleBufferDisplayLayer()
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = CGColor(gray: 0, alpha: 1)
        renderer = displayLayer.sampleBufferRenderer
    }

    /// Hands an AU to the render queue. Never blocks; call from the core's video thread.
    public func submit(_ unit: VideoAccessUnit) {
        let accepted = pendingLock.withLock {
            guard pending < maxPending else { return false }
            pending += 1
            return true
        }
        queue.async { [self] in
            if accepted {
                pendingLock.withLock { pending -= 1 }
                enqueue(unit)
            } else {
                overflow(unit)
            }
        }
    }

    /// Stops rendering and clears the picture.
    public func stop() {
        queue.async { [self] in
            stopped = true
            renderer.flush(removingDisplayedImage: true, completionHandler: nil)
        }
    }

    private func overflow(_ unit: VideoAccessUnit) {
        guard !stopped, !waitingForIDR else { return }
        // A dropped reference frame breaks every later P-frame: recover like a decoder failure.
        failed()
    }

    private func failed() {
        guard !waitingForIDR else { return }
        waitingForIDR = true
        flushBeforeNextIDR = true
        renderer.flush()
        callbacks.decodeFailure(lastFrameIndex)
    }

    private func enqueue(_ unit: VideoAccessUnit) {
        guard !stopped, let codec = unit.codec.bitstream else { return }
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding { failed() }

        let isIDR = unit.isIDR || AnnexB.containsRandomAccess(unit.data, codec: codec)
        if isIDR {
            let sets = AnnexB.parameterSets(in: unit.data, codec: codec)
            if sets.isComplete, sets != parameterSets || format == nil {
                do {
                    format = try VideoFormat.formatDescription(for: sets)
                    // A new format after an earlier one: start the decoder afresh.
                    if parameterSets != nil { flushBeforeNextIDR = true }
                    parameterSets = sets
                } catch {
                    format = nil
                    parameterSets = nil
                    waitingForIDR = false // let failed() report it
                    failed()
                    return
                }
            }
        }
        guard let format else { return } // nothing decodable before the first IDR with parameter sets
        if waitingForIDR {
            guard isIDR else { return }
            waitingForIDR = false
        }
        if isIDR && flushBeforeNextIDR {
            renderer.flush()
            flushBeforeNextIDR = false
        }
        guard let data = AnnexB.lengthPrefixed(unit.data, codec: codec),
              let sample = try? VideoFormat.sampleBuffer(lengthPrefixed: data, format: format, isSync: isIDR) else {
            return
        }
        renderer.enqueue(sample)
        lastFrameIndex = unit.frameIndex
        if !firstFrameSent {
            firstFrameSent = true
            callbacks.firstFrame(.now)
        }
    }
}
