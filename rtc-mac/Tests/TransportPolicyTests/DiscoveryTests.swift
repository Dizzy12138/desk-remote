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
}
