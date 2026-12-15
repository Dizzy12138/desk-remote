import CoreMedia
import Darwin
import DeskCore
@testable import DeskStream
import Foundation
import Testing

/// Loads the static stream core through the Swift wrapper (ABI, identity, clock, pairing argument checks, a
/// cancelled pairing) and checks the CoreMedia glue with byte fixtures.
struct DeskStreamTests {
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

    // 64x48 test streams (same fixtures as DeskCoreTests/VideoBitstreamTests).
    static let h264SPS = hex("6742c00adc47b0110000030001000003003c0f122780")
    static let h264PPS = hex("68ce0f2c80")
    static let h264IDR = hex("65888404bc98a00038a32727275d75d75d75d780")
    static let hevcVPS = hex("40010c01ffff01600000030090000003000003001e959809")
    static let hevcSPS = hex("42010101600000030090000003000003001ea02083165959ae4caf016808000003000800000300f040")
    static let hevcPPS = hex("4401c173d089")

    @Test func libraryMatchesHeader() {
        #expect(DeskStream.headerABIVersion >= 2)
        #expect(DeskStream.abiVersion == DeskStream.headerABIVersion)
        #expect(DeskStream.isCompatible)
    }

    @Test func clockIsMonotonicAndMapsToContinuousClock() {
        let a = DeskStream.clockNowNs()
        let b = DeskStream.clockNowNs()
        #expect(b >= a)
        let instant = DeskStream.instant(ofCoreNs: b)
        let now = ContinuousClock.now
        #expect(instant <= now)
        #expect(now - instant < .seconds(5))
    }

    @Test func identityRoundTripsThroughPEM() throws {
        let identity = try StreamIdentity.generate(commonName: "Desk Remote Test")
        let pem = try identity.exportPEM()
        #expect(String(decoding: pem.certificate, as: UTF8.self).hasPrefix("-----BEGIN CERTIFICATE-----"))
        #expect(String(decoding: pem.privateKey, as: UTF8.self).contains("PRIVATE KEY-----"))
        let reloaded = try StreamIdentity(certificatePEM: pem.certificate, privateKeyPEM: pem.privateKey)
        let again = try reloaded.exportPEM()
        #expect(again.certificate == pem.certificate)
    }

    @Test func malformedIdentityIsRejected() {
        #expect(throws: DeskStreamError.self) {
            _ = try StreamIdentity(certificatePEM: Data("nope".utf8), privateKeyPEM: Data("nope".utf8))
        }
    }

    @Test func invalidPinFailsBeforeAnyIO() async throws {
        let identity = try StreamIdentity.generate()
        do {
            _ = try await StreamPairing.pair(identity: identity, host: "127.0.0.1", httpPort: 1, pin: "12a4",
                                             deviceName: "test")
            Issue.record("pairing with an invalid PIN succeeded")
        } catch let error as DeskStreamError {
            #expect(error.code == .invalidArgument)
            #expect(!(error.errorDescription ?? "").isEmpty)
        }
    }

    @Test func cancellingTheTaskCancelsPairing() async throws {
        let identity = try StreamIdentity.generate()
        // A listening socket that is never accepted from: the connection completes (backlog) and the pairing
        // request then waits for an answer that never comes, until cancelled.
        let listener = try SilentListener()
        defer { listener.close() }
        let port = listener.port
        let task = Task {
            try await StreamPairing.pair(identity: identity, host: "127.0.0.1", httpPort: port, pin: "1234",
                                         deviceName: "test")
        }
        try await Task.sleep(for: .milliseconds(300))
        let started = ContinuousClock.now
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(ContinuousClock.now - started < .seconds(2))
    }

    @Test func h264FormatDescription() throws {
        let sets = VideoParameterSets(codec: .h264, sps: [Self.h264SPS], pps: [Self.h264PPS])
        let format = try VideoFormat.formatDescription(for: sets)
        #expect(CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_H264)
        let size = CMVideoFormatDescriptionGetDimensions(format)
        #expect(size.width == 64 && size.height == 48)
    }

    @Test func hevcFormatDescription() throws {
        let sets = VideoParameterSets(codec: .hevc, vps: [Self.hevcVPS], sps: [Self.hevcSPS], pps: [Self.hevcPPS])
        let format = try VideoFormat.formatDescription(for: sets)
        #expect(CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_HEVC)
        let size = CMVideoFormatDescriptionGetDimensions(format)
        #expect(size.width == 64)
        // Coded height 64 with a conformance window to 48; CoreMedia reports one of them.
        #expect(size.height == 48 || size.height == 64)
    }

    @Test func incompleteParameterSetsAreRejected() {
        let sets = VideoParameterSets(codec: .hevc, sps: [Self.hevcSPS], pps: [Self.hevcPPS])
        #expect(throws: VideoFormatError.incompleteParameterSets) { _ = try VideoFormat.formatDescription(for: sets) }
    }

    @Test func sampleBufferDisplaysImmediately() throws {
        let format = try VideoFormat.formatDescription(
            for: VideoParameterSets(codec: .h264, sps: [Self.h264SPS], pps: [Self.h264PPS]))
        let annexB = Data([0, 0, 0, 1]) + Self.h264SPS + Data([0, 0, 0, 1]) + Self.h264PPS + Data([0, 0, 1]) + Self.h264IDR
        let avcc = try #require(AnnexB.lengthPrefixed(annexB, codec: .h264))
        let sample = try VideoFormat.sampleBuffer(lengthPrefixed: avcc, format: format, isSync: true)
        #expect(VideoFormat.displaysImmediately(sample))
        #expect(CMSampleBufferGetTotalSampleSize(sample) == avcc.count)
        #expect(CMSampleBufferGetNumSamples(sample) == 1)
        #expect(throws: VideoFormatError.empty) {
            _ = try VideoFormat.sampleBuffer(lengthPrefixed: Data(), format: format, isSync: false)
        }
    }

    @Test func codecMapping() {
        #expect(StreamCodec.h264.bitstream == .h264)
        #expect(StreamCodec.hevc.bitstream == .hevc)
        #expect(StreamCodec.av1.bitstream == nil)
    }
}

/// A loopback TCP socket in the listening state that nobody accepts from.
private struct SilentListener {
    let fd: Int32
    let port: UInt16

    init() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer in
                bind(fd, pointer, length) == 0 && listen(fd, 8) == 0 && getsockname(fd, pointer, &length) == 0
            }
        }
        guard bound else {
            Darwin.close(fd)
            throw POSIXError(.EADDRNOTAVAIL)
        }
        self.fd = fd
        port = UInt16(bigEndian: address.sin_port)
    }

    func close() { Darwin.close(fd) }
}
