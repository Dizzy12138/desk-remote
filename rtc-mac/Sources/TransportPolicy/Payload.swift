import CryptoKit
import Foundation

// A transfer is never published using the sender's path. Only a user-selected new URL is valid.
public final class IncomingFile {
  private let destination: URL
  private let staging: URL
  private let expected: Int
  private var writer: FileHandle?
  private var checksum = SHA256()
  private var committed = false
  public private(set) var count = 0
  public init(destination: URL, expected: Int, limit: Int) throws {
    guard destination.isFileURL, expected >= 0, expected <= limit,
      !FileManager.default.fileExists(atPath: destination.path)
    else { throw CocoaError(.fileWriteFileExists) }
    self.destination = destination
    self.expected = expected
    staging = destination.deletingLastPathComponent().appendingPathComponent(
      ".desk-" + UUID().uuidString + ".part")
    let fd = open(staging.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
    writer = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
  }
  public func append(_ data: Data) throws {
    guard let writer, (1...16384).contains(data.count), data.count <= expected - count else {
      throw CocoaError(.fileReadCorruptFile)
    }
    try writer.write(contentsOf: data)
    checksum.update(data: data)
    count += data.count
  }
  public func complete(_ digest: Data?) throws {
    guard let writer, count == expected, digest == Data(checksum.finalize()) else {
      throw CocoaError(.fileReadCorruptFile)
    }
    try writer.close()
    self.writer = nil
    guard renamex_np(staging.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
      throw CocoaError(.fileWriteFileExists)
    }
    committed = true
  }
  deinit {
    try? writer?.close()
    if !committed { try? FileManager.default.removeItem(at: staging) }
  }
}

public enum Stereo {
  public static func packet(sequence: UInt32, frames: Int, sample: (Int, Int) -> Float) -> Data? {
    guard (1...240).contains(frames) else { return nil }
    var seq = sequence.littleEndian
    var bytes = Data(bytes: &seq, count: 4)
    var values = [Int16]()
    values.reserveCapacity(frames * 2)
    for frame in 0..<frames {
      for side in 0...1 {
        let value = sample(frame, side)
        values.append(value.isFinite ? Int16(min(1, max(-1, value)) * 32767).littleEndian : 0)
      }
    }
    values.withUnsafeBytes { bytes.append(contentsOf: $0) }
    return bytes
  }
  public static func read(_ data: Data, after last: UInt32?) -> UInt32? {
    guard (8...964).contains(data.count), data.count % 4 == 0 else { return nil }
    let seq = UInt32(littleEndian: data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
    if let last, Int32(bitPattern: seq &- last) <= 0 { return nil }
    return seq
  }
}
