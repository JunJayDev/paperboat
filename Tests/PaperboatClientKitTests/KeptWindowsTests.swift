import PaperboatKit
import XCTest
@testable import PaperboatClientKit

final class KeptWindowsTests: XCTestCase {
    private func window(_ id: UInt32, pid: Int32 = 1, fetched: Bool = true) -> KeptWindows.Window {
        KeptWindows.Window(id: id, pid: pid, frame: CGRect(x: Double(id), y: 30, width: 600, height: 400), fetched: fetched)
    }

    private func listed(_ id: UInt32, pid: Int32 = 1, elsewhere: String? = nil) -> WindowInfo {
        WindowInfo(id: id, pid: pid, app: "Notes", bundleID: nil, title: "Note \(id)", width: 600, height: 400,
                   onStage: false, minimized: false, elsewhere: elsewhere)
    }

    private func lost(_ windows: [KeptWindows.Window]) -> KeptWindows {
        var kept = KeptWindows()
        kept.lost(windows)
        return kept
    }

    func testWindowsAreFetchedAgainWhereTheyWereTheFrontOneLast() {
        var kept = lost([window(1), window(2), window(3)])
        XCTAssertTrue(kept.isReturning)
        let decision = kept.listed([listed(3), listed(1), listed(2)], inDock: [])
        XCTAssertEqual(decision.fetch, [window(3), window(2), window(1)])
        XCTAssertEqual(decision.gone, [])
        XCTAssertEqual(decision.taken, [:])
        // The list comes again every few seconds: nothing is asked for twice.
        XCTAssertEqual(kept.listed([listed(1), listed(2), listed(3)], inDock: []), KeptWindows.Decision())
    }

    func testWhatTheHostSaysOfTheStageCountsOnlyAfterItsAnswer() {
        var kept = lost([window(1)])
        XCTAssertTrue(kept.isHeld(1))
        _ = kept.listed([listed(1)], inDock: [])
        XCTAssertTrue(kept.isHeld(1))
        XCTAssertTrue(kept.answered(1, ok: true))
        XCTAssertFalse(kept.isHeld(1))
        XCTAssertTrue(kept.isReturning)
        kept.remove(1)
        XCTAssertTrue(kept.isEmpty)
    }

    func testAWindowClosedOnTheHostLeaves() {
        var kept = lost([window(1), window(2)])
        let decision = kept.listed([listed(2)], inDock: [])
        XCTAssertEqual(decision.gone, [1])
        XCTAssertEqual(decision.fetch, [window(2)])
        XCTAssertFalse(kept.contains(1))
    }

    /// After a restart of the other Mac the numbers begin anew.
    func testTheSameNumberInAnotherProcessIsAnotherWindow() {
        var kept = lost([window(1, pid: 40), window(2, pid: 40, fetched: false)])
        let decision = kept.listed([listed(1, pid: 41), listed(2, pid: 41)], inDock: [])
        XCTAssertEqual(Set(decision.gone), [1, 2])
        XCTAssertEqual(decision.fetch, [])
        XCTAssertTrue(kept.isEmpty)
    }

    func testAWindowOnAnotherDeviceIsLeftThere() {
        var kept = lost([window(1)])
        let decision = kept.listed([listed(1, elsewhere: "iPad")], inDock: [])
        XCTAssertEqual(decision.taken, [1: "iPad"])
        XCTAssertEqual(decision.fetch, [])
        XCTAssertTrue(kept.isEmpty)
    }

    func testAWindowTheHostCannotFetchLeaves() {
        var kept = lost([window(1)])
        _ = kept.listed([listed(1)], inDock: [])
        XCTAssertTrue(kept.answered(1, ok: false))
        XCTAssertTrue(kept.isEmpty)
        // An answer about a window the user has just asked for is not this one's.
        XCTAssertFalse(kept.answered(7, ok: true))
    }

    func testAWindowClosedHereWhileItWaitsIsNotFetchedAgain() {
        var kept = lost([window(1), window(2)])
        kept.remove(1)
        XCTAssertEqual(kept.listed([listed(1), listed(2)], inDock: []).fetch, [window(2)])
    }

    func testGivingUpWhileOneAnswerAndOnePictureAreStillOnTheWay() {
        var kept = lost([window(1), window(2), window(3)])
        _ = kept.listed([listed(1), listed(2), listed(3)], inDock: [3])
        XCTAssertTrue(kept.answered(2, ok: true))
        XCTAssertTrue(kept.isAsked(1))
        XCTAssertFalse(kept.isComing(1))
        XCTAssertTrue(kept.isComing(2))
        XCTAssertFalse(kept.isAsked(2))
        XCTAssertEqual(kept.giveUp(), [1, 2])
        XCTAssertFalse(kept.answered(1, ok: true))
        XCTAssertEqual(kept.docked, [3])
    }

    func testAWindowInTheDockIsFetchedWhenItIsTakenOut() {
        var kept = lost([window(1), window(2)])
        XCTAssertEqual(kept.listed([listed(1), listed(2)], inDock: [2]).fetch, [window(1)])
        XCTAssertEqual(kept.docked, [2])
        XCTAssertNil(kept.leftDock(1))
        kept.remove(1)
        XCTAssertFalse(kept.isReturning)
        XCTAssertEqual(kept.giveUp(), [])
        XCTAssertEqual(kept.leftDock(2), window(2))
        XCTAssertTrue(kept.isAsked(2))
    }

    func testAWindowInTheDockLeavesWhenItIsClosedOnTheHost() {
        var kept = lost([window(2)])
        _ = kept.listed([listed(2)], inDock: [2])
        XCTAssertEqual(kept.listed([], inDock: [2]).gone, [2])
        XCTAssertTrue(kept.isEmpty)
    }

    func testASheetComesAlongWithItsWindowOrLeaves() {
        var kept = lost([window(9, fetched: false), window(1), window(8, pid: 2, fetched: false)])
        let decision = kept.listed([listed(1)], inDock: [])
        XCTAssertEqual(decision.fetch, [window(1)])
        // Nothing of its app is on the way.
        XCTAssertEqual(decision.gone, [8])
        XCTAssertFalse(kept.isHeld(9))
        XCTAssertFalse(kept.onlyAlongLeft)
        _ = kept.answered(1, ok: true)
        kept.remove(1)
        XCTAssertTrue(kept.onlyAlongLeft)
        // The list requested after the answer may beat the sheet here.
        XCTAssertEqual(kept.listed([listed(1)], inDock: []).gone, [])
        XCTAssertTrue(kept.onlyAlongLeft)
        XCTAssertEqual(kept.giveUp(), [9])
        XCTAssertTrue(kept.isEmpty)
    }

    func testASecondWindowItsAppOpenedIsFetchedToo() {
        var kept = lost([window(2, fetched: false), window(1)])
        XCTAssertEqual(kept.listed([listed(1), listed(2)], inDock: []).fetch, [window(1), window(2, fetched: false)])
    }

    /// Lost once more while windows were coming back: all begin again.
    func testASecondLossStartsOver() {
        var kept = lost([window(1), window(2)])
        _ = kept.listed([listed(1), listed(2)], inDock: [])
        _ = kept.answered(2, ok: true)
        kept.lost([window(1), window(2)])
        XCTAssertTrue(kept.isHeld(2))
        XCTAssertEqual(kept.listed([listed(1), listed(2)], inDock: []).fetch, [window(2), window(1)])
    }

    func testHowLongWindowsWait() {
        XCTAssertEqual(KeptWindows.patience(after: .dropped, farewell: nil), KeptWindows.longest)
        XCTAssertEqual(KeptWindows.patience(after: .unreachable, farewell: nil), KeptWindows.longest)
        XCTAssertEqual(KeptWindows.patience(after: .endedByHost, farewell: .quitting), KeptWindows.afterGoodbye)
        XCTAssertEqual(KeptWindows.patience(after: .endedByHost, farewell: nil), KeptWindows.afterGoodbye)
        XCTAssertNil(KeptWindows.patience(after: .endedByHost, farewell: .replaced))
        XCTAssertNil(KeptWindows.patience(after: .keyRejected, farewell: nil))
        XCTAssertNil(KeptWindows.patience(after: .turnedAway, farewell: nil))
    }

    func testTheOrderStandsWhileWindowsComeBack() {
        // 1 in front of 2 in front of 3; the host has only 3 and then 1 so far.
        XCTAssertEqual(KeptWindows.order(before: [1, 2, 3], onStage: [3], waiting: [1, 2]), [1, 2, 3])
        XCTAssertEqual(KeptWindows.order(before: [1, 2, 3], onStage: [3, 1], waiting: [2]), [1, 2, 3])
        // What is neither there nor waited for goes.
        XCTAssertEqual(KeptWindows.order(before: [1, 2, 3], onStage: [3], waiting: [1]), [1, 3])
    }

    func testANewWindowGoesInFrontOfTheOneBehindItOnTheHost() {
        XCTAssertEqual(KeptWindows.order(before: [1, 2, 3], onStage: [7, 3], waiting: [1, 2]), [1, 2, 7, 3])
        XCTAssertEqual(KeptWindows.order(before: [1, 2], onStage: [8, 7, 1, 2], waiting: []), [8, 7, 1, 2])
        XCTAssertEqual(KeptWindows.order(before: [1], onStage: [7], waiting: [1]), [1, 7])
    }
}
