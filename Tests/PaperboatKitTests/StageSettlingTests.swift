import PaperboatKit
import XCTest

/// How a stage's height is guessed, and when it counts as settled.
final class StageSettlingTests: XCTestCase {
    // MARK: Menu bar

    func testTheMenuBarMeasuredLastTimeIsTheNextGuess() {
        XCTAssertEqual(StageMenuBar.height(remembered: nil), 30)
        XCTAssertEqual(StageMenuBar.height(remembered: 31), 31)
        XCTAssertEqual(StageMenuBar.height(remembered: 0), 0, "a Mac without a menu bar on other displays")
        XCTAssertEqual(StageMenuBar.height(remembered: 30.5), 31, "a display has whole points")
        XCTAssertEqual(StageMenuBar.height(remembered: -3), 30)
        XCTAssertEqual(StageMenuBar.height(remembered: 500), 30)
        XCTAssertEqual(StageMenuBar.height(remembered: .nan), 30)
    }

    func testOnlyAMenuBarIsRemembered() {
        let size = CGSize(width: 2890, height: 2921)
        XCTAssertEqual(StageMenuBar.measured(visible: CGRect(x: 0, y: 31, width: 2890, height: 2890), size: size), 31)
        XCTAssertNil(StageMenuBar.measured(visible: CGRect(x: 0, y: 31, width: 2890, height: 2804), size: size),
                     "the Dock is at the bottom")
        XCTAssertNil(StageMenuBar.measured(visible: CGRect(x: 0, y: 400, width: 2890, height: 2521), size: size))
    }

    // MARK: Settling

    private let size = CGSize(width: 1000, height: 831)
    private let place = CGRect(x: 2048, y: 1152, width: 1000, height: 831)
    private func makeSettling(quick: Bool = true) -> StageSettling {
        StageSettling(size: size, visibleHeight: 800, since: 10, quick: quick)
    }
    private func look(menuBar: Double = 31, screen: CGRect? = CGRect(x: 2048, y: 1152, width: 1000, height: 831)) -> StageSettling.Look {
        StageSettling.Look(bounds: place, screen: screen, visible: CGRect(x: 0, y: menuBar, width: 1000, height: 831 - menuBar))
    }

    func testSettledOnceTheExpectedAreaHasStayedTheSame() {
        var settling = makeSettling()
        XCTAssertFalse(settling.settled(look(), now: 10.01))
        XCTAssertFalse(settling.settled(look(), now: 10.04))
        XCTAssertTrue(settling.settled(look(), now: 10.07))
    }

    func testAChangeStartsTheCountAgain() {
        var settling = makeSettling()
        XCTAssertFalse(settling.settled(look(screen: place.offsetBy(dx: 0, dy: -1)), now: 10.01))
        XCTAssertFalse(settling.settled(look(), now: 10.05))
        XCTAssertFalse(settling.settled(look(), now: 10.09))
        XCTAssertTrue(settling.settled(look(), now: 10.11))
    }

    func testWithoutTheExpectedMenuBarTheOldWaitHolds() {
        for odd in [look(menuBar: 0), look(menuBar: 25), look(screen: nil), look(screen: place.offsetBy(dx: 100, dy: 0))] {
            var settling = makeSettling()
            XCTAssertFalse(settling.settled(odd, now: 10.01))
            XCTAssertFalse(settling.settled(odd, now: 10.24))
            XCTAssertTrue(settling.settled(odd, now: 10.26))
        }
    }

    /// No menu bar expected and none there: the same is seen before a menu
    /// bar comes, so it proves nothing.
    func testNoMenuBarIsNoSign() {
        var settling = StageSettling(size: size, visibleHeight: 831, since: 10, quick: true)
        XCTAssertFalse(settling.settled(look(menuBar: 0), now: 10.01))
        XCTAssertFalse(settling.settled(look(menuBar: 0), now: 10.2))
        XCTAssertTrue(settling.settled(look(menuBar: 0), now: 10.25))
    }

    func testNotQuickWaitsWhateverIsSeen() {
        var settling = makeSettling(quick: false)
        XCTAssertFalse(settling.settled(look(), now: 10.01))
        XCTAssertFalse(settling.settled(look(), now: 10.2))
        XCTAssertTrue(settling.settled(look(), now: 10.25))
    }
}
