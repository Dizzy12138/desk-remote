import CoreGraphics
import TransportPolicy
import XCTest

final class DiscoveryTests: XCTestCase {
  func testDirectOnlyDiscovery() {
    for lab in [true, false] {
      XCTAssertTrue(Discovery.servers(local: true, lab: lab).isEmpty)
      let urls = Discovery.servers(local: false, lab: lab)
      XCTAssertTrue(urls.allSatisfy { $0.hasPrefix("stun:") && !$0.contains("44205") })
      XCTAssertEqual(urls.contains("stun:183.195.251.174:44206"), lab)
      XCTAssertEqual(urls.contains("stun:desk2-test.dizzyma.com:44206"), lab)
    }
  }
  func testAssignedServersComeFirstAndNeverRelay() {
    let urls = Discovery.servers(
      local: false, lab: false, assigned: "stun:stun.example.cn:3478,turn:relay.example.cn:3478")
    XCTAssertEqual(urls.first, "stun:stun.example.cn:3478")
    XCTAssertEqual(urls.count, 3)
    XCTAssertTrue(urls.allSatisfy { $0.hasPrefix("stun:") })
    XCTAssertTrue(
      Discovery.servers(local: true, lab: false, assigned: "stun:stun.example.cn:3478").isEmpty)
  }
  func testPathReportTellsRoutersApart() {
    func mapped(_ to: String, _ from: String) -> String {
      let (a, b) = (to.split(separator: ":"), from.split(separator: ":"))
      return "candidate:1 1 udp 1 \(a[0]) \(a[1]) typ srflx raddr \(b[0]) rport \(b[1]) generation 0"
    }
    var path = PathReport()
    path.add("candidate:1 1 udp 1 192.168.1.2 5000 typ host generation 0")
    XCTAssertFalse(path.varies || path.inside)
    path.add(mapped("203.0.113.5:6000", "192.168.1.2:5000"))
    path.add(mapped("203.0.113.5:6000", "192.168.1.2:5000"))
    path.add(mapped("203.0.113.5:6001", "192.168.1.3:5001"))
    XCTAssertFalse(path.varies || path.inside)
    path.add(mapped("203.0.113.5:6002", "192.168.1.2:5000"))
    XCTAssertTrue(path.varies)
    var inner = PathReport()
    inner.add(mapped("100.64.3.4:6000", "192.168.1.2:5000"))
    XCTAssertTrue(inner.inside)
    XCTAssertTrue(PathReport.isPrivate("172.31.0.1"))
    XCTAssertFalse(PathReport.isPrivate("172.32.0.1"))
  }
  func testDoubleClick() {
    var clicks = Clicks()
    let p = CGPoint(x: 10, y: 10)
    XCTAssertEqual(clicks.press(0, at: p, time: 1, interval: 0.5), 1)
    XCTAssertEqual(clicks.press(0, at: CGPoint(x: 12, y: 11), time: 1.3, interval: 0.5), 2)
    XCTAssertEqual(clicks.press(0, at: p, time: 1.6, interval: 0.5), 3)
    XCTAssertEqual(clicks.press(1, at: p, time: 1.7, interval: 0.5), 1)
    XCTAssertEqual(clicks.press(1, at: CGPoint(x: 40, y: 10), time: 1.8, interval: 0.5), 1)
    XCTAssertEqual(clicks.press(1, at: CGPoint(x: 40, y: 10), time: 3, interval: 0.5), 1)
  }
}
