import XCTest
@testable import PaperboatClientKit

final class HostAddressTests: XCTestCase {
    func testTheLocalNetworkAndACableAreNear() {
        for address in ["Mac-mini.local", "mac-mini.local.", "172.16.0.20", "fe80::1", WiredLink.address] {
            XCTAssertTrue(HostDirectory.isNear(address), address)
        }
    }

    func testTailscaleIsNot() {
        for address in ["mac-mini.tail1234.ts.net", "100.100.1.2", "fd7a:115c:a1e0::1", "mac-mini"] {
            XCTAssertFalse(HostDirectory.isNear(address), address)
        }
    }
}
