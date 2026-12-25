import CoreGraphics
import TransportPolicy
import XCTest

final class PolicyTests: XCTestCase {
  func testCandidates() {
    let prefix = "candidate:1 1 udp 124 192.0.2.1 5000 typ "
    XCTAssertTrue(Direct.accepts(prefix + "srflx"))
    XCTAssertFalse(Direct.accepts(prefix + "relay"))
    XCTAssertFalse(Direct.accepts(prefix + "host\r\na=candidate:other"))
    XCTAssertFalse(Direct.accepts(prefix.replacingOccurrences(of: "udp", with: "tcp") + "host"))
  }
  func testHysteresis() {
    var cap = Ceiling()
    XCTAssertEqual(cap.sample(loss: 0.11, rtt: 0.1, available: nil), 4_400_000)
    XCTAssertNil(cap.sample(loss: 0.11, rtt: 0.1, available: nil))
    for _ in 0..<5 { _ = cap.sample(loss: 0, rtt: 0.1, available: 8e6) }
    XCTAssertEqual(cap.bps, 4_900_000)
    for _ in 0..<50 { _ = cap.sample(loss: 1, rtt: 1, available: nil) }
    XCTAssertEqual(cap.bps, 1_500_000)
  }
}

extension PolicyTests {
  func testCongestionAndRecovery() {
    var cap = Ceiling()
    XCTAssertEqual(cap.sample(loss: 0, rtt: 0.26, available: 16e6), 6_400_000)
    for _ in 0..<10 { XCTAssertNil(cap.sample(loss: 0, rtt: 0.1, available: 3e6)) }
    for _ in 0..<120 { _ = cap.sample(loss: 0, rtt: 0.1, available: 30e6) }
    XCTAssertEqual(cap.bps, 16_000_000)
  }

  func testMissingOrCorruptStatistics() {
    var cap = Ceiling()
    XCTAssertNil(cap.sample(loss: .nan, rtt: 0, available: nil))
    XCTAssertNil(cap.sample(loss: -1, rtt: 0.9, available: nil))
    XCTAssertNil(cap.sample(loss: 0.10, rtt: .infinity, available: nil))
    XCTAssertEqual(cap.bps, 8_000_000)
  }

  func testDirectOnly() {
    XCTAssertTrue(Direct.accepts("candidate:2 1 UDP 124 2001:db8::1 42000 typ prflx"))
    XCTAssertFalse(
      Direct.accepts("candidate:2 1 UDP 124 2001:db8::1 42000 typ relay raddr 0.0.0.0 rport 0"))
    XCTAssertFalse(Direct.accepts("candidate:2"))
  }
}

extension PolicyTests {
  func testAdaptiveResolution() {
    var mode = Resolution()
    XCTAssertFalse(mode.update(2e6))
    XCTAssertFalse(mode.update(nil))
    for _ in 0..<2 { XCTAssertFalse(mode.update(2e6)) }
    XCTAssertTrue(mode.update(2e6))
    XCTAssertEqual(mode.current.height, 720)
    for _ in 0..<7 { XCTAssertFalse(mode.update(7e6)) }
    XCTAssertTrue(mode.update(7e6))
    XCTAssertEqual(mode.current.height, 1080)
    mode.choose(.ultra)
    XCTAssertEqual(mode.current.height, 2160)
  }
  func testDisplayOffsetsAndBars() {
    let rect = CGRect(x: -1600, y: 100, width: 1600, height: 1000)
    XCTAssertNil(Geometry.pointer(0.01, 0.5, in: rect, aspect: 16.0 / 9))
    XCTAssertEqual(Geometry.pointer(0.5, 0.5, in: rect, aspect: 16.0 / 9), CGPoint(x: -800, y: 600))
    XCTAssertNil(Geometry.pointer(.nan, 0, in: rect, aspect: 1))
  }
  func testUltraBound() {
    var cap = Ceiling(ultra: true)
    for _ in 0..<300 { _ = cap.sample(loss: 0, rtt: 0.02, available: 100e6) }
    XCTAssertEqual(cap.bps, 48_000_000)
  }
}
