// Local, paced synthetic HEVC round trip. No display capture, network, player, or device credentials.
// Latency starts immediately before EncodeFrame and ends in the decoder's output callback.
import Foundation
import VideoToolbox

let width = 3840, height = 2160, fps = 60, seconds = 8
// Consecutive requests exercise delayed output. Match the encoded sample by PTS.
let forcedKeys: Set<Int> = [7, 8, 89, 185, 306, 307, 459]
let frames = fps * seconds, bitrate = 50_000_000
let attrs: [CFString: Any] = [
    kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
    kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]
]
let clockScale: Double = {
    var info = mach_timebase_info_data_t()
    mach_timebase_info(&info)
    return Double(info.numer) / Double(info.denom) / 1_000_000
}()

func output(_ result: [String: Any], code: Int32 = 0) -> Never {
    var fields = result
    fields["scope"] = "local_synthetic_motion_only"
    fields["codec"] = "HEVC"
    fields["size"] = "\(width)x\(height)"
    fields["target_fps"] = fps
    fields["target_seconds"] = seconds
    fields["target_mbps"] = bitrate / 1_000_000
    var data = try! JSONSerialization.data(withJSONObject: fields, options: .sortedKeys)
    data.append(10)
    FileHandle.standardOutput.write(data)
    exit(code)
}

func check(_ status: OSStatus, _ operation: String) {
    if status != noErr { output(["error": operation, "osstatus": status], code: 1) }
}

func requireHardware(_ session: VTSession, _ property: CFString) {
    var value: CFTypeRef?
    let status = withUnsafeMutablePointer(to: &value) {
        VTSessionCopyProperty(session, key: property, allocator: nil, valueOut: $0)
    }
    check(status, "check \(property)")
    guard value as? Bool == true else { output(["error": "\(property) is false"], code: 1) }
}

func rounded(_ x: Double) -> NSDecimalNumber {
    NSDecimalNumber(mantissa: UInt64((x * 100).rounded()), exponent: -2, isNegative: false)
}

// Full-frame scrolling texture in two planes plus a moving bright square on a dark bottom strip.
// The decoder verifies the marker at each frame's own timestamp.
struct Pattern {
    let luma: [UInt8]
    let chroma: [UInt8]
    init() {
        var y = [UInt8](), uv = [UInt8]()
        for row in 0..<128 {
            for col in 0..<(2 * width) {
                let checker = ((row / 32) ^ (col / 48)) & 1
                y.append(UInt8(30 + checker * 72 + ((col / 4 + row) % 100)))
                uv.append(UInt8(80 + ((col / 64 + (col % 2) * 7 + row / 8) % 13) * 8))
            }
        }
        luma = y
        chroma = uv
    }

    static func marker(_ index: Int) -> Int { (index * 38) % (width - 128) }

    func draw(_ image: CVPixelBuffer, _ index: Int) {
        check(CVPixelBufferLockBaseAddress(image, []), "lock synthetic frame")
        defer { CVPixelBufferUnlockBaseAddress(image, []) }
        for plane in 0...1 {
            let base = CVPixelBufferGetBaseAddressOfPlane(image, plane)!
            let stride = CVPixelBufferGetBytesPerRowOfPlane(image, plane)
            let rows = CVPixelBufferGetHeightOfPlane(image, plane)
            let shift = (index * 12) % width
            (plane == 0 ? luma : chroma).withUnsafeBytes { buffer in
                for row in 0..<rows {
                    let source = ((row + index * (plane == 0 ? 2 : 1)) % 128) * width * 2 + shift
                    memcpy(base + stride * row, buffer.baseAddress! + source, width)
                }
            }
            for row in (rows - (plane == 0 ? 128 : 64))..<rows {
                memset(base + stride * row, plane == 0 ? 16 : 128, width)
                if plane == 0 { memset(base + stride * row + Self.marker(index), 235, 128) }
            }
        }
    }

    static func verify(_ image: CVPixelBuffer, _ index: Int) -> Bool {
        guard CVPixelBufferGetWidth(image) == width, CVPixelBufferGetHeight(image) == height,
              CVPixelBufferGetPlaneCount(image) == 2, CVPixelBufferLockBaseAddress(image, .readOnly) == 0 else { return false }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        let row = CVPixelBufferGetBaseAddressOfPlane(image, 0)! + (height - 64) * CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        let x = marker(index)
        return row.load(fromByteOffset: x + 64, as: UInt8.self) > 175 &&
               row.load(fromByteOffset: (x + 192) % width, as: UInt8.self) < 70
    }
}

final class Trial: @unchecked Sendable {
    private let stats = NSLock()
    private let decodeQueue = DispatchQueue(label: "desk.synthetic.decode")
    private var decoder: VTDecompressionSession?
    private var confirmedKeys = Set<Int>()
    private var encoded = 0, bytes = 0, verified = 0
    private var times = [Int: Double]()
    private var finishTicks: UInt64 = 0

    func consume(_ sample: CMSampleBuffer, _ index: Int, _ submitted: UInt64) {
        // VT completes all encode callbacks before the final sync barrier below.
        decodeQueue.async { [self] in
            let pts = CMTimeConvertScale(CMSampleBufferGetPresentationTimeStamp(sample),
                                         timescale: Int32(fps), method: .default)
            if pts.isNumeric, forcedKeys.contains(Int(pts.value)),
               let metadata = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true)
                    as? [[String: Any]], let first = metadata.first,
               first[kCMSampleAttachmentKey_NotSync as String] as? Bool != true {
                confirmedKeys.insert(Int(pts.value))
            }
            encoded += 1
            bytes += CMSampleBufferGetTotalSampleSize(sample)
            if decoder == nil {
                let spec = [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true] as CFDictionary
                check(VTDecompressionSessionCreate(allocator: nil, formatDescription: sample.formatDescription!,
                    decoderSpecification: spec, imageBufferAttributes: attrs as CFDictionary,
                    outputCallback: nil, decompressionSessionOut: &decoder), "create hardware decoder")
                requireHardware(decoder!, kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder)
                check(VTSessionSetProperty(decoder!, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue),
                      "set realtime decode")
            }
            let result = VTDecompressionSessionDecodeFrame(decoder!, sampleBuffer: sample,
                flags: [._EnableAsynchronousDecompression], infoFlagsOut: nil) { [self] status, flags, image, pts, _ in
                check(status, "decode callback")
                guard !flags.contains(.frameDropped), let image else { return }
                let tick = mach_absolute_time()
                let valid = pts == CMTime(value: Int64(index), timescale: Int32(fps)) && Pattern.verify(image, index)
                stats.withLock {
                    if valid { verified += 1 }
                    finishTicks = max(finishTicks, tick)
                    times[index] = Double(tick - submitted) * clockScale
                }
            }
            check(result, "decode submission")
        }
    }

    func run() {
        let pattern = Pattern()
        var session: VTCompressionSession?
        let spec = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary
        check(VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
            codecType: kCMVideoCodecType_HEVC, encoderSpecification: spec, imageBufferAttributes: attrs as CFDictionary,
            compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &session),
              "create hardware encoder")
        let encoder = session!
        let options: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true, kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_ExpectedFrameRate: fps, kVTCompressionPropertyKey_MaxKeyFrameInterval: fps,
            kVTCompressionPropertyKey_AverageBitRate: bitrate
        ]
        for (key, value) in options {
            check(VTSessionSetProperty(encoder, key: key, value: value as CFTypeRef), "set \(key)")
        }
        check(VTCompressionSessionPrepareToEncodeFrames(encoder), "prepare encoder")
        requireHardware(encoder, kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder)
        guard let pool = VTCompressionSessionGetPixelBufferPool(encoder) else {
            output(["error": "missing pixel buffer pool"], code: 1)
        }
        let step = CMTime(value: 1, timescale: Int32(fps))
        let start = mach_absolute_time()
        var late = 0
        for index in 0..<frames {
            autoreleasepool {
                let target = start + UInt64(Double(index) * 1000 / Double(fps) / clockScale)
                mach_wait_until(target)
                var image: CVPixelBuffer?
                check(CVPixelBufferPoolCreatePixelBuffer(nil, pool, &image), "allocate frame")
                pattern.draw(image!, index)
                let submitted = mach_absolute_time()
                if submitted > target && Double(submitted - target) * clockScale > 1000 / Double(fps) { late += 1 }
                let result = VTCompressionSessionEncodeFrame(encoder, imageBuffer: image!,
                    presentationTimeStamp: CMTime(value: Int64(index), timescale: Int32(fps)), duration: step,
                    frameProperties: forcedKeys.contains(index)
                        ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil,
                    infoFlagsOut: nil) { [self] status, flags, sample in
                    check(status, "encode callback")
                    guard !flags.contains(.frameDropped), let sample else { return }
                    consume(sample, index, submitted)
                }
                check(result, "encode submission")
            }
        }
        check(VTCompressionSessionCompleteFrames(encoder, untilPresentationTimeStamp: .invalid), "flush encoder")
        decodeQueue.sync {
            guard let decoder else { output(["error": "no encoded frames"], code: 1) }
            check(VTDecompressionSessionFinishDelayedFrames(decoder), "flush decoder")
            check(VTDecompressionSessionWaitForAsynchronousFrames(decoder), "drain decoder")
            VTDecompressionSessionInvalidate(decoder)
        }
        VTCompressionSessionInvalidate(encoder)
        let ordered = times.values.sorted()
        guard !ordered.isEmpty else { output(["error": "no decoded frames"], code: 1) }
        let elapsed = Double(finishTicks - start) * clockScale / 1000
        let latency = ["p50": rounded(ordered[(ordered.count - 1) / 2]),
                       "p95": rounded(ordered[Int(ceil(Double(ordered.count) * 0.95)) - 1]), "max": rounded(ordered.last!)]
        output(["requested_sync_frames": forcedKeys.count, "confirmed_sync_frames": confirmedKeys.count,
                "missing_sync_pts": forcedKeys.subtracting(confirmedKeys).sorted(), "hardware_encode": true, "hardware_decode": true, "elapsed_s": rounded(elapsed),
                "submitted": frames, "encoded": encoded, "decoded": ordered.count, "dropped": frames - ordered.count,
                "motion_verified": verified, "late_submissions": late, "codec_latency_ms": latency,
                "decoded_fps": rounded(Double(ordered.count) / elapsed),
                "encoded_mbps": rounded(Double(bytes * 8) / 1_000_000 / Double(seconds))],
               code: verified == frames && confirmedKeys == forcedKeys ? 0 : 1)
    }
}

DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(30)) {
    output(["error": "codec trial timeout"], code: 124)
}
Trial().run()
