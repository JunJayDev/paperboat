import PaperboatKit
import XCTest

/// Which windows that come to a stage by themselves go home: every one in
/// the first seconds, and later every one but a window of an app the device
/// is using, right after the device did something.
final class StageStraysTests: XCTestCase {
    func testEveryWindowGoesHomeWhileTheStageSettles() {
        XCTAssertTrue(StageStrays.sendsHome(age: 0.5, appHasPulledWindow: false, sinceAction: 100))
        XCTAssertTrue(StageStrays.sendsHome(age: 4.9, appHasPulledWindow: true, sinceAction: 0.1))
    }

    /// Xcode's Device Hub was shown over the browser window the iPhone had
    /// fetched from the moment the first five seconds were over.
    func testALateWindowOfAnotherAppGoesHome() {
        XCTAssertTrue(StageStrays.sendsHome(age: 5.1, appHasPulledWindow: false, sinceAction: 100))
        XCTAssertTrue(StageStrays.sendsHome(age: 5.1, appHasPulledWindow: false, sinceAction: 0.1))
        XCTAssertTrue(StageStrays.sendsHome(age: 600, appHasPulledWindow: false, sinceAction: 0.5))
    }

    func testALateWindowOfTheAppInUseGoesHomeWhenTheDeviceDidNothing() {
        XCTAssertTrue(StageStrays.sendsHome(age: 30, appHasPulledWindow: true, sinceAction: 10))
    }

    func testALateWindowOfTheAppInUseStaysRightAfterTheDeviceActed() {
        XCTAssertFalse(StageStrays.sendsHome(age: 30, appHasPulledWindow: true, sinceAction: 1))
        XCTAssertFalse(StageStrays.sendsHome(age: 5.0, appHasPulledWindow: true, sinceAction: StageStrays.userTime - 0.01))
    }

    // MARK: Asking

    /// It is asked for as long as it stays, never twice at once, and less
    /// and less often.
    func testAStrayIsAskedUntilItHasGone() {
        var visits = StrayVisits()
        XCTAssertTrue(visits.onStage(now: 0))
        XCTAssertFalse(visits.onStage(now: 0.4), "not while it is being asked")
        visits.answered(now: 0.4)
        XCTAssertFalse(visits.onStage(now: 0.5))
        XCTAssertTrue(visits.onStage(now: 0.56))
        visits.answered(now: 0.96)
        var now = 0.96, asked = 2
        while now < 120 {
            now += 0.05
            if visits.onStage(now: now) { asked += 1; visits.answered(now: now) }
        }
        XCTAssertEqual(visits.asked, asked)
        XCTAssertGreaterThan(asked, 50, "a hung app may be back after minutes")
        XCTAssertLessThan(asked, 70)
        XCTAssertEqual(visits.visits, 1)
    }

    /// Asking counted the layouts looked at, not the visits: the second time
    /// Device Hub came it was left there.
    func testAStrayThatComesBackIsAskedAgain() {
        var visits = StrayVisits()
        for visit in 1...5 {
            let start = Double(visit) * 10
            _ = visits.onStage(now: start)
            XCTAssertTrue(visit == 1 || visits.onStage(now: start + 0.5))
            XCTAssertEqual(visits.asked, 1)
            visits.answered(now: start + 0.6)
            visits.away()
        }
        XCTAssertEqual(visits.visits, 5)
    }

    // MARK: Where it goes

    func testAStrayGoesWhereItWas() {
        let screens = [CGRect(x: 0, y: 0, width: 2048, height: 1152), CGRect(x: 2048, y: -100, width: 1512, height: 982)]
        let was = CGRect(x: 2100, y: 50, width: 964, height: 852)
        XCTAssertEqual(StageStrays.place(for: was, displays: screens), was)
    }

    /// It was on a display that is gone, or on nothing: out of reach there.
    func testAStrayThatWasNowhereGoesToTheMainDisplay() {
        let screens = [CGRect(x: 0, y: 0, width: 1512, height: 982)]
        XCTAssertEqual(StageStrays.place(for: CGRect(x: 5000, y: 1800, width: 964, height: 852), displays: screens),
                       CGRect(x: 274, y: 65, width: 964, height: 852))
        XCTAssertEqual(StageStrays.place(for: CGRect(x: 5000, y: 1800, width: 2400, height: 1700), displays: screens),
                       CGRect(x: 0, y: 25, width: 1512, height: 957))
    }
}
