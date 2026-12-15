import Foundation

/// Pure H.264 / HEVC bitstream helpers for the native player: Annex-B parsing, parameter-set
/// extraction and conversion to the length-prefixed (AVCC / HVCC) sample format that
/// VideoToolbox and AVSampleBufferDisplayLayer consume. No CoreMedia here, so it is testable on
/// every platform and used from DeskStream.
public enum VideoBitstreamCodec: Sendable, Equatable {
    case h264
    case hevc

    /// The NAL unit type from the first header byte (H.264: 5 bits, HEVC: 6 bits after the forbidden bit).
    public func nalType(_ header: UInt8) -> UInt8 {
        switch self {
        case .h264: header & 0x1F
        case .hevc: (header >> 1) & 0x3F
        }
    }

    /// Parameter sets (H.264 SPS 7 / PPS 8; HEVC VPS 32 / SPS 33 / PPS 34).
    public func isParameterSet(_ type: UInt8) -> Bool {
        switch self {
        case .h264: type == 7 || type == 8
        case .hevc: (32...34).contains(type)
        }
    }

    /// Access unit delimiters carry nothing a decoder needs once the AU is framed.
    public func isAccessUnitDelimiter(_ type: UInt8) -> Bool {
        switch self {
        case .h264: type == 9
        case .hevc: type == 35
        }
    }

    /// A decoder refresh point: H.264 IDR (5); HEVC IRAP pictures (BLA/IDR/CRA, 16...21).
    public func isRandomAccess(_ type: UInt8) -> Bool {
        switch self {
        case .h264: type == 5
        case .hevc: (16...21).contains(type)
        }
    }
}

/// The parameter sets that define a stream's format description.
public struct VideoParameterSets: Sendable, Equatable {
    public let codec: VideoBitstreamCodec
    /// HEVC only.
    public var vps: [Data] = []
    public var sps: [Data] = []
    public var pps: [Data] = []

    public init(codec: VideoBitstreamCodec, vps: [Data] = [], sps: [Data] = [], pps: [Data] = []) {
        self.codec = codec
        self.vps = vps
        self.sps = sps
        self.pps = pps
    }

    /// Enough to build a format description: H.264 needs SPS + PPS, HEVC also a VPS.
    public var isComplete: Bool {
        !sps.isEmpty && !pps.isEmpty && (codec == .h264 || !vps.isEmpty)
    }

    /// In the order CoreMedia expects: (VPS,) SPS, PPS.
    public var ordered: [Data] { vps + sps + pps }
}

public enum AnnexB {
    /// NAL unit payload ranges (without start codes) in an Annex-B byte stream. Accepts 3- and
    /// 4-byte start codes; trailing zero bytes before the next start code are not part of a NAL
    /// unit and are dropped. Bytes before the first start code are ignored. Empty NAL units are
    /// skipped.
    public static func nalUnits(in data: Data) -> [Range<Data.Index>] {
        var units: [Range<Data.Index>] = []
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let bytes = raw.bindMemory(to: UInt8.self)
            let count = bytes.count
            var starts: [Int] = [] // index of the first payload byte after each start code
            var i = 0
            while i + 2 < count {
                if bytes[i + 2] > 1 {
                    i += 3 // fast skip: no start code can end here
                } else if bytes[i] == 0, bytes[i + 1] == 0, bytes[i + 2] == 1 {
                    starts.append(i + 3)
                    i += 3
                } else {
                    i += 1
                }
            }
            for (n, start) in starts.enumerated() {
                var end = n + 1 < starts.count ? starts[n + 1] - 3 : count
                while end > start, bytes[end - 1] == 0 { end -= 1 }
                if end > start { units.append((data.startIndex + start)..<(data.startIndex + end)) }
            }
        }
        return units
    }

    /// The parameter sets contained in an access unit (usually only present on IDRs).
    public static func parameterSets(in data: Data, codec: VideoBitstreamCodec) -> VideoParameterSets {
        var sets = VideoParameterSets(codec: codec)
        for range in nalUnits(in: data) {
            let nal = Data(data[range])
            switch (codec, codec.nalType(nal[nal.startIndex])) {
            case (.h264, 7), (.hevc, 33): if !sets.sps.contains(nal) { sets.sps.append(nal) }
            case (.h264, 8), (.hevc, 34): if !sets.pps.contains(nal) { sets.pps.append(nal) }
            case (.hevc, 32): if !sets.vps.contains(nal) { sets.vps.append(nal) }
            default: break
            }
        }
        return sets
    }

    /// Whether the access unit contains a random-access (IDR/IRAP) picture.
    public static func containsRandomAccess(_ data: Data, codec: VideoBitstreamCodec) -> Bool {
        nalUnits(in: data).contains { codec.isRandomAccess(codec.nalType(data[$0.lowerBound])) }
    }

    /// Converts an Annex-B access unit to length-prefixed form: each NAL unit preceded by its
    /// size as a 4-byte big-endian integer. Parameter sets and access unit delimiters are
    /// dropped by default (they belong in the format description). Returns nil when nothing
    /// decodable remains.
    public static func lengthPrefixed(_ data: Data, codec: VideoBitstreamCodec,
                                      keepParameterSets: Bool = false) -> Data? {
        let units = nalUnits(in: data)
        var out = Data()
        out.reserveCapacity(data.count + units.count)
        for range in units {
            let type = codec.nalType(data[range.lowerBound])
            if codec.isAccessUnitDelimiter(type) { continue }
            if codec.isParameterSet(type) && !keepParameterSets { continue }
            let length = UInt32(range.count)
            withUnsafeBytes(of: length.bigEndian) { out.append(contentsOf: $0) }
            out.append(data[range])
        }
        return out.isEmpty ? nil : out
    }
}
