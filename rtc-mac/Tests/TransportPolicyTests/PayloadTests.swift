import CryptoKit
import Foundation
import TransportPolicy
import XCTest

final class PayloadTests: XCTestCase {
  func testStereo() throws {
    let packet = try XCTUnwrap(Stereo.packet(sequence: 0, frames: 240) { _, c in c == 0 ? 1 : -1 })
    XCTAssertEqual(packet.count, 964)
    XCTAssertEqual(packet[4...7], Data([255, 127, 1, 128]))
    XCTAssertEqual(Stereo.read(packet, after: UInt32.max), 0)
    XCTAssertNil(Stereo.read(packet, after: 0))
    XCTAssertNil(Stereo.read(packet, after: 3))
    XCTAssertNil(Stereo.read(packet.dropLast(), after: nil))
    XCTAssertNil(Stereo.packet(sequence: 2, frames: 241) { _, _ in 1 })
  }
  func testTransfer() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("sample")
    let payload = Data(repeating: 17, count: 20000)
    let digest = Data(SHA256.hash(data: payload))
    XCTAssertThrowsError(try IncomingFile(destination: url, expected: 20000, limit: 1))
    do {
      let writer = try IncomingFile(destination: url, expected: 20000, limit: 20000)
      XCTAssertThrowsError(try writer.append(payload))
      try writer.append(payload.prefix(15000))
      XCTAssertThrowsError(try writer.complete(digest))
      try writer.append(payload.suffix(5000))
      XCTAssertThrowsError(try writer.complete(Data()))
    }
    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
    let writer = try IncomingFile(destination: url, expected: 20000, limit: 20000)
    try writer.append(payload.prefix(15000))
    try writer.append(payload.suffix(5000))
    try writer.complete(digest)
    XCTAssertEqual(try Data(contentsOf: url), payload)
    XCTAssertThrowsError(try IncomingFile(destination: url, expected: 0, limit: 1))
  }
  func testNoOverwriteAfterSelection() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    let writer = try IncomingFile(destination: url, expected: 0, limit: 2)
    try Data([5]).write(to: url)
    XCTAssertThrowsError(try writer.complete(Data(SHA256.hash(data: Data()))))
    XCTAssertEqual(try Data(contentsOf: url), Data([5]))
  }
}
