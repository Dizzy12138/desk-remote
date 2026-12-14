import Foundation

/// CPU slices of a Mach-O executable, read from its header. Used to tell whether the bundled
/// Sunshine (host side) can run on this Mac: the pinned official Sunshine build is arm64-only,
/// while the installer and Moonlight are universal.
public enum MachOArchitecture: String, Sendable, CaseIterable {
    case arm64, x86_64

    /// The slices named in a Mach-O header. Thin and fat (32- and 64-bit offset) files are supported;
    /// anything else yields an empty set. Only the first 4 KiB are needed.
    public static func slices(inHeader data: Data) -> Set<MachOArchitecture> {
        let bytes = [UInt8](data.prefix(4096))
        func u32(_ offset: Int, bigEndian: Bool) -> UInt32? {
            guard offset >= 0, offset + 4 <= bytes.count else { return nil }
            let b = bytes[offset..<offset + 4].map(UInt32.init)
            return bigEndian ? b[0] << 24 | b[1] << 16 | b[2] << 8 | b[3]
                             : b[3] << 24 | b[2] << 16 | b[1] << 8 | b[0]
        }
        func architecture(_ cpuType: UInt32) -> MachOArchitecture? {
            switch cpuType {
            case 0x0100_000C: .arm64   // CPU_TYPE_ARM64
            case 0x0100_0007: .x86_64  // CPU_TYPE_X86_64
            default: nil
            }
        }
        guard let magic = u32(0, bigEndian: true) else { return [] }
        switch magic {
        case 0xCFFA_EDFE: // MH_MAGIC_64 stored little-endian
            return Set([u32(4, bigEndian: false).flatMap(architecture)].compactMap { $0 })
        case 0xCAFE_BABE, 0xCAFE_BABF: // FAT_MAGIC, FAT_MAGIC_64 (big-endian headers)
            let entry = magic == 0xCAFE_BABE ? 20 : 32
            guard let count = u32(4, bigEndian: true), count > 0, count <= 16 else { return [] }
            var result = Set<MachOArchitecture>()
            for index in 0..<Int(count) {
                if let cpu = u32(8 + index * entry, bigEndian: true), let arch = architecture(cpu) {
                    result.insert(arch)
                }
            }
            return result
        default:
            return []
        }
    }

    /// Whether an executable with `slices` can run on a Mac whose native architecture is `native`.
    /// Apple silicon also runs x86_64 code through Rosetta; Intel cannot run arm64 code.
    public static func canRun(_ slices: Set<MachOArchitecture>, on native: MachOArchitecture) -> Bool {
        slices.contains(native) || (native == .arm64 && slices.contains(.x86_64))
    }
}

#if os(macOS)
public enum HostCapability {
    /// The hardware architecture, even when this process itself runs translated.
    public static var nativeArchitecture: MachOArchitecture {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("hw.optional.arm64", &value, &size, nil, 0) == 0, value == 1 { return .arm64 }
        #if arch(arm64)
        return .arm64
        #else
        return .x86_64
        #endif
    }

    /// Whether the Sunshine executable at `url` has a slice this Mac can run. Unreadable files are
    /// reported as supported so that the existing "missing component" errors stay in charge.
    public static func canHost(sunshine url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return true }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 4096) else { return true }
        let slices = MachOArchitecture.slices(inHeader: header)
        return slices.isEmpty || MachOArchitecture.canRun(slices, on: nativeArchitecture)
    }

    /// Hosting needs the bundled Sunshine. False on an Intel Mac with the arm64-only build.
    public static var canHost: Bool {
        guard let sunshine = MacTools.application("Sunshine") else { return true }
        return canHost(sunshine: sunshine)
    }

    public static let unsupportedHostMessage =
        "这台 Mac 使用 Intel 处理器，内置的串流组件（Sunshine）仅支持 Apple 芯片。本机可以控制其他设备，但不能被远程控制。"
}
#endif
