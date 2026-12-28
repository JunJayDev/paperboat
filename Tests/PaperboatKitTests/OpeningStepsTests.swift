import PaperboatKit
import XCTest

/// The line the log gets about an opening.
final class OpeningStepsTests: XCTestCase {
    func testTheLineComesWithTheLastStep() {
        var steps = OpeningSteps(started: 100)
        XCTAssertNil(steps.reached(.displayUp, at: 100.2))
        XCTAssertNil(steps.reached(.settled, at: 100.3))
        XCTAssertNil(steps.reached(.checked, at: 100.5))
        XCTAssertNil(steps.reached(.capturing, at: 100.55))
        XCTAssertNil(steps.picture(captured: 100.56, at: 100.57), "the empty stage")
        steps.moveBegins(at: 100.6)
        XCTAssertNil(steps.picture(captured: 100.59, at: 100.61), "taken before the window moved")
        XCTAssertNil(steps.picture(captured: 100.62, at: 100.63))
        XCTAssertNil(steps.picture(captured: 100.64, at: 100.65), "only the first counts")
        XCTAssertEqual(steps.reached(.moved, at: 100.7),
                       "opening, ms after the request: display up 200, settled 300, checked 500, capture running 550, window moved 700, first picture captured 630")
        XCTAssertTrue(steps.finished)
        XCTAssertNil(steps.reached(.moved, at: 101), "once")
        XCTAssertNil(steps.failed("too late"))
    }

    func testAStageBuiltAgainStartsItsStepsAnew() {
        var steps = OpeningSteps(started: 100)
        _ = steps.reached(.displayUp, at: 100.2)
        _ = steps.reached(.settled, at: 100.3)
        steps.rebuilt()
        XCTAssertNil(steps.reached(.displayUp, at: 102))
        XCTAssertEqual(steps.failed("no window"),
                       "opening, ms after the request: display up 2000, settled -, checked -, capture running -, window moved -, first picture captured -; built 2 times; no window")
    }
}
