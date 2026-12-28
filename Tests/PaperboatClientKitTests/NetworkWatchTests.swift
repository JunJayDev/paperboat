import XCTest
@testable import PaperboatClientKit

final class NetworkWatchTests: XCTestCase {
    private let home = NetworkWay(usable: true, interfaces: ["en0"], routers: ["192.0.2.1"])
    private let none = NetworkWay(usable: false, interfaces: [], routers: [])

    func testHowThingsAreAtFirstIsNotNews() {
        XCTAssertFalse(home.isNews(after: nil))
        XCTAssertFalse(none.isNews(after: nil))
        XCTAssertFalse(home.isNews(after: home))
    }

    func testLosingAndFindingANetworkIsNews() {
        XCTAssertTrue(none.isNews(after: home))
        XCTAssertTrue(home.isNews(after: none))
        // Still none, whatever else the system says of it.
        XCTAssertFalse(NetworkWay(usable: false, interfaces: ["en0"], routers: []).isNews(after: none))
    }

    func testAnotherInterfaceOrRouterIsNews() {
        XCTAssertTrue(NetworkWay(usable: true, interfaces: ["pdp_ip0"], routers: ["192.0.2.1"]).isNews(after: home))
        XCTAssertTrue(NetworkWay(usable: true, interfaces: ["en7", "en0"], routers: ["192.0.2.1"]).isNews(after: home))
        XCTAssertTrue(NetworkWay(usable: true, interfaces: ["en0"], routers: ["198.51.100.1"]).isNews(after: home))
    }

    /// Waking: the notification, then the network in three steps.
    func testNewsThatComesTogetherIsToldOnce() throws {
        var pace = NewsPace()
        XCTAssertEqual(pace.came(now: 100), NewsPace.settle)
        XCTAssertNil(pace.came(now: 100.1))
        XCTAssertNil(pace.came(now: 100.4))
        pace.told(now: 100.5)
        // What comes after is not lost, only later.
        XCTAssertEqual(try XCTUnwrap(pace.came(now: 101)), 2.5, accuracy: 0.0001)
        XCTAssertNil(pace.came(now: 102))
        pace.told(now: 103.5)
        XCTAssertEqual(pace.came(now: 200), NewsPace.settle)
    }
}
