import DeskCore
import Foundation
import Testing

/// Byte fixtures: parameter sets and an IDR slice of tiny 64x48 streams (H.264 baseline, HEVC Main).
enum VideoFixtures {
    static func hex(_ text: String) -> Data {
        var data = Data()
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            data.append(UInt8(text[index..<next], radix: 16)!)
            index = next
        }
        return data
    }

    static let h264SPS = hex("6742c00adc47b0110000030001000003003c0f122780")
    static let h264PPS = hex("68ce0f2c80")
    static let h264IDR = hex("65888404bc98a00038a32727275d75d75d75d780")
    static let h264AUD = hex("09f0")
    static let hevcVPS = hex("40010c01ffff01600000030090000003000003001e959809")
    static let hevcSPS = hex("42010101600000030090000003000003001ea02083165959ae4caf016808000003000800000300f040")
    static let hevcPPS = hex("4401c173d089")
    static let hevcIDR = hex("2801af0860f123d7ffd98b1c304c92")
    static let hevcAUD = hex("460150")

    static let four = Data([0, 0, 0, 1])
    static let three = Data([0, 0, 1])

    /// AUD, SPS, PPS, IDR with mixed 3- and 4-byte start codes and trailing zero padding.
    static var h264AccessUnit: Data {
        four + h264AUD + three + h264SPS + Data([0]) + four + h264PPS + three + h264IDR + Data([0, 0])
    }

    static var hevcAccessUnit: Data {
        four + hevcAUD + four + hevcVPS + four + hevcSPS + three + hevcPPS + four + hevcIDR
    }

    static func lengthPrefixed(_ units: Data...) -> Data {
        units.reduce(into: Data()) { out, unit in
            withUnsafeBytes(of: UInt32(unit.count).bigEndian) { out.append(contentsOf: $0) }
            out.append(unit)
        }
    }
}

struct VideoBitstreamTests {
    @Test func splitsMixedStartCodesAndDropsTrailingZeros() {
        let au = VideoFixtures.h264AccessUnit
        let units = AnnexB.nalUnits(in: au).map { Data(au[$0]) }
        #expect(units == [VideoFixtures.h264AUD, VideoFixtures.h264SPS, VideoFixtures.h264PPS, VideoFixtures.h264IDR])
    }

    @Test func handlesSlicesAndLeadingGarbage() {
        // A Data slice with a non-zero startIndex, bytes before the first start code, and empty NAL units.
        let padded = Data([0xAA, 0xBB]) + VideoFixtures.three + VideoFixtures.three + VideoFixtures.h264PPS
        let slice = (Data([0xFF]) + padded).dropFirst()
        let units = AnnexB.nalUnits(in: slice).map { Data(slice[$0]) }
        #expect(units == [VideoFixtures.h264PPS])
        #expect(AnnexB.nalUnits(in: Data()).isEmpty)
        #expect(AnnexB.nalUnits(in: Data([0, 0, 1])).isEmpty)
    }

    @Test func nalTypes() {
        #expect(VideoBitstreamCodec.h264.nalType(VideoFixtures.h264SPS[0]) == 7)
        #expect(VideoBitstreamCodec.h264.nalType(VideoFixtures.h264IDR[0]) == 5)
        #expect(VideoBitstreamCodec.hevc.nalType(VideoFixtures.hevcVPS[0]) == 32)
        #expect(VideoBitstreamCodec.hevc.nalType(VideoFixtures.hevcSPS[0]) == 33)
        #expect(VideoBitstreamCodec.hevc.nalType(VideoFixtures.hevcPPS[0]) == 34)
        #expect(VideoBitstreamCodec.hevc.nalType(VideoFixtures.hevcAUD[0]) == 35)
        #expect(VideoBitstreamCodec.hevc.nalType(VideoFixtures.hevcIDR[0]) == 20)
    }

    @Test func extractsH264ParameterSets() {
        let sets = AnnexB.parameterSets(in: VideoFixtures.h264AccessUnit, codec: .h264)
        #expect(sets.isComplete)
        #expect(sets.vps.isEmpty)
        #expect(sets.ordered == [VideoFixtures.h264SPS, VideoFixtures.h264PPS])
        #expect(!AnnexB.parameterSets(in: VideoFixtures.four + VideoFixtures.h264IDR, codec: .h264).isComplete)
    }

    @Test func extractsHEVCParameterSets() {
        let sets = AnnexB.parameterSets(in: VideoFixtures.hevcAccessUnit, codec: .hevc)
        #expect(sets.isComplete)
        #expect(sets.ordered == [VideoFixtures.hevcVPS, VideoFixtures.hevcSPS, VideoFixtures.hevcPPS])
        // HEVC without a VPS is not enough for a format description.
        let partial = VideoParameterSets(codec: .hevc, sps: [VideoFixtures.hevcSPS], pps: [VideoFixtures.hevcPPS])
        #expect(!partial.isComplete)
    }

    @Test func detectsRandomAccess() {
        #expect(AnnexB.containsRandomAccess(VideoFixtures.h264AccessUnit, codec: .h264))
        #expect(AnnexB.containsRandomAccess(VideoFixtures.hevcAccessUnit, codec: .hevc))
        let pSlice = VideoFixtures.four + Data([0x41, 0x9A, 0x00])
        #expect(!AnnexB.containsRandomAccess(pSlice, codec: .h264))
        let trail = VideoFixtures.four + Data([0x02, 0x01, 0xD0])
        #expect(!AnnexB.containsRandomAccess(trail, codec: .hevc))
    }

    @Test func lengthPrefixesH264() {
        let out = AnnexB.lengthPrefixed(VideoFixtures.h264AccessUnit, codec: .h264)
        #expect(out == VideoFixtures.lengthPrefixed(VideoFixtures.h264IDR))
        let kept = AnnexB.lengthPrefixed(VideoFixtures.h264AccessUnit, codec: .h264, keepParameterSets: true)
        #expect(kept == VideoFixtures.lengthPrefixed(VideoFixtures.h264SPS, VideoFixtures.h264PPS, VideoFixtures.h264IDR))
    }

    @Test func lengthPrefixesHEVC() {
        let out = AnnexB.lengthPrefixed(VideoFixtures.hevcAccessUnit, codec: .hevc)
        #expect(out == VideoFixtures.lengthPrefixed(VideoFixtures.hevcIDR))
        // A length prefix is big-endian: 15 bytes of slice.
        #expect(out.map { Array($0.prefix(4)) } == [0, 0, 0, 15])
    }

    @Test func nothingDecodableIsNil() {
        let onlyParameterSets = VideoFixtures.four + VideoFixtures.h264SPS + VideoFixtures.four + VideoFixtures.h264PPS
        #expect(AnnexB.lengthPrefixed(onlyParameterSets, codec: .h264) == nil)
        #expect(AnnexB.lengthPrefixed(Data(), codec: .hevc) == nil)
    }
}
