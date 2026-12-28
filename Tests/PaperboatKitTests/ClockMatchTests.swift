import XCTest
@testable import PaperboatKit

final class ClockMatchTests: XCTestCase {
    /// A ping sent at `sent`, whose way there took `there` and back `back`;
    /// the other clock is ahead by `ahead`.
    private func ping(_ clock: inout ClockMatch, at sent: Double, there: Double, back: Double, ahead: Double) {
        clock.answered(sent: sent, hostTime: sent + there + ahead, now: sent + there + back)
    }

    func testNothingBeforeTheFirstAnswer() {
        XCTAssertNil(ClockMatch().offset)
    }

    func testTheQuickestAnswerCounts() throws {
        var clock = ClockMatch()
        ping(&clock, at: 0, there: 0.001, back: 0.040, ahead: 100)
        ping(&clock, at: 1, there: 0.001, back: 0.001, ahead: 100)
        ping(&clock, at: 2, there: 0.030, back: 0.001, ahead: 100)
        XCTAssertEqual(try XCTUnwrap(clock.offset), 100, accuracy: 0.0001)
    }

    /// 0.3 ms a minute, for eight hours: with the quickest ping of all kept
    /// for good this ended 144 ms out.
    func testFollowsADriftThroughALongSession() throws {
        var clock = ClockMatch()
        let drift = 0.0003 / 60
        for second in 0..<(8 * 3600) {
            let sent = Double(second)
            // The very first is the quickest of all.
            let way = second == 0 ? 0.0005 : 0.001 + Double(second % 7) * 0.0005
            ping(&clock, at: sent, there: way, back: way, ahead: 50 + drift * sent)
            XCTAssertEqual(try XCTUnwrap(clock.offset), 50 + drift * sent, accuracy: 0.001)
        }
    }

    /// The other Mac slept for 20 seconds with the connection up.
    func testAJumpOfTheOtherClockIsTakenAtOnce() throws {
        var clock = ClockMatch()
        for second in 0..<30 { ping(&clock, at: Double(second), there: 0.001, back: 0.001, ahead: 500) }
        ping(&clock, at: 31, there: 0.004, back: 0.004, ahead: 480)
        XCTAssertEqual(try XCTUnwrap(clock.offset), 480, accuracy: 0.0001)
    }

    /// Pictures fill the link: answers queue behind them, on the way back only.
    func testARunOfSlowRoundTripsDoesNotMoveIt() throws {
        var clock = ClockMatch()
        for second in 0..<10 { ping(&clock, at: Double(second), there: 0.002, back: 0.002, ahead: 10) }
        for second in 10..<50 {
            ping(&clock, at: Double(second), there: 0.002, back: 0.6, ahead: 10)
            XCTAssertEqual(try XCTUnwrap(clock.offset), 10, accuracy: 0.0001)
        }
        ping(&clock, at: 51, there: 0.002, back: 0.002, ahead: 10)
        XCTAssertEqual(try XCTUnwrap(clock.offset), 10, accuracy: 0.0001)
    }

    func testAnOldAnswerLeavesTheWindow() throws {
        var clock = ClockMatch()
        ping(&clock, at: 0, there: 0.001, back: 0.001, ahead: 10)
        ping(&clock, at: ClockMatch.window + 1, there: 0.004, back: 0.002, ahead: 10)
        XCTAssertEqual(try XCTUnwrap(clock.offset), 10.001, accuracy: 0.0001)
    }

    func testBeginsAnewAfterThisDeviceSlept() throws {
        var clock = ClockMatch()
        clock.slept(1000, now: 0)
        ping(&clock, at: 1, there: 0.001, back: 0.001, ahead: 10)
        clock.slept(1000.001, now: 2)
        XCTAssertNotNil(clock.offset, "the two clocks are not read at the same instant")
        clock.slept(1300, now: 3)
        XCTAssertNil(clock.offset)
        // Sent before the sleep, answered after it.
        clock.answered(sent: 2, hostTime: 12, now: 3.001)
        XCTAssertNil(clock.offset)
        clock.slept(1300, now: 4)
        ping(&clock, at: 4, there: 0.001, back: 0.001, ahead: 310)
        XCTAssertEqual(try XCTUnwrap(clock.offset), 310, accuracy: 0.0001)
    }

    func testTwoReadingsOfTheTimeAsleepAgree() {
        let first = sleptSeconds(), second = sleptSeconds()
        XCTAssertGreaterThan(first, -0.05)
        XCTAssertEqual(first, second, accuracy: 0.05)
    }
}
