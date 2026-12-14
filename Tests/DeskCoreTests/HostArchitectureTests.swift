@testable import DeskCore
import Foundation
import Testing

private func bigEndian(_ values: [UInt32]) -> Data {
    Data(values.flatMap { [UInt8($0 >> 24 & 0xFF), UInt8($0 >> 16 & 0xFF), UInt8($0 >> 8 & 0xFF), UInt8($0 & 0xFF)] })
}

private func littleEndian(_ values: [UInt32]) -> Data {
    Data(values.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8 & 0xFF), UInt8($0 >> 16 & 0xFF), UInt8($0 >> 24 & 0xFF)] })
}

@Test func readsThinAndUniversalMachOHeaders() {
    // mach_header_64: magic, cputype, cpusubtype, ...
    let arm = littleEndian([0xFEED_FACF, 0x0100_000C, 0, 2])
    let intel = littleEndian([0xFEED_FACF, 0x0100_0007, 3, 2])
    #expect(MachOArchitecture.slices(inHeader: arm) == [.arm64])
    #expect(MachOArchitecture.slices(inHeader: intel) == [.x86_64])
    // fat_header + two fat_arch (cputype, cpusubtype, offset, size, align).
    let universal = bigEndian([0xCAFE_BABE, 2, 0x0100_0007, 3, 0x4000, 100, 14, 0x0100_000C, 0, 0x8000, 100, 14])
    #expect(MachOArchitecture.slices(inHeader: universal) == [.arm64, .x86_64])
    // fat_arch_64 entries are 32 bytes (offset and size are 64-bit, plus reserved).
    let universal64 = bigEndian([0xCAFE_BABF, 1, 0x0100_000C, 0, 0, 0x4000, 0, 100, 14, 0])
    #expect(MachOArchitecture.slices(inHeader: universal64) == [.arm64])
    #expect(MachOArchitecture.slices(inHeader: Data("#!/bin/sh\n".utf8)).isEmpty)
    #expect(MachOArchitecture.slices(inHeader: bigEndian([0xCAFE_BABE, 4, 0x0100_000C])) == [.arm64])
}

@Test func intelCannotHostWithArm64OnlySunshine() {
    #expect(!MachOArchitecture.canRun([.arm64], on: .x86_64))
    #expect(MachOArchitecture.canRun([.arm64], on: .arm64))
    #expect(MachOArchitecture.canRun([.arm64, .x86_64], on: .x86_64))
    // Apple silicon runs an Intel-only build through Rosetta.
    #expect(MachOArchitecture.canRun([.x86_64], on: .arm64))
}
