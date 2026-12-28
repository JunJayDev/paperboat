import PaperboatKit
import XCTest

/// How often a stage's stream is opened again after it ended by itself.
final class CaptureRestartsTests: XCTestCase {
    func testThePausesGrowAndEnd() {
        var restarts = CaptureRestarts()
        var pauses: [Double] = []
        while let pause = restarts.pause(ran: 0), pauses.count < 100 { pauses.append(pause) }
        XCTAssertEqual(pauses, CaptureRestarts.pauses)
        XCTAssertEqual(pauses, pauses.sorted())
        XCTAssertNil(restarts.pause(ran: 1), "given up")
    }

    /// One that keeps ending soon after it was opened does not go on for ever.
    func testAStreamThatEndsSoonUsesUpItsTries() {
        var restarts = CaptureRestarts()
        for pause in CaptureRestarts.pauses { XCTAssertEqual(restarts.pause(ran: 3), pause) }
        XCTAssertNil(restarts.pause(ran: 3))
    }

    func testAStreamThatRanForLongHasAllItsTriesAgain() {
        var restarts = CaptureRestarts()
        _ = restarts.pause(ran: 100)
        _ = restarts.pause(ran: 0)
        XCTAssertEqual(restarts.pause(ran: CaptureRestarts.sound), CaptureRestarts.pauses[0])
        XCTAssertEqual(restarts.pause(ran: 0), CaptureRestarts.pauses[1])
    }
}
