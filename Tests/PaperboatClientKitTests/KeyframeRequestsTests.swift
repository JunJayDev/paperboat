import XCTest
@testable import PaperboatClientKit

final class KeyframeRequestsTests: XCTestCase {
    func testTheFirstFailureAsksAtOnceAndFurtherOnesAreCovered() {
        var requests = KeyframeRequests()
        XCTAssertFalse(requests.wanted)
        XCTAssertEqual(requests.needed(now: 100), 0)
        XCTAssertEqual(requests.asked(now: 100), 2)
        XCTAssertNil(requests.needed(now: 100.1))
        XCTAssertTrue(requests.wanted)
        requests.came(now: 100.2)
        XCTAssertFalse(requests.wanted)
    }

    /// This froze the picture for good: the second request was dropped.
    func testAFailureWithinTheLimitAsksWhenTheLimitIsOver() throws {
        var requests = KeyframeRequests()
        XCTAssertEqual(requests.needed(now: 100), 0)
        _ = requests.asked(now: 100)
        requests.came(now: 100.1)
        XCTAssertEqual(try XCTUnwrap(requests.needed(now: 100.2)), 0.3, accuracy: 0.0001)
    }

    func testRepeatsUntilAKeyframeIsDecodedAndEverMoreRarely() {
        var requests = KeyframeRequests()
        var now = 0.0, times: [Double] = []
        XCTAssertEqual(requests.needed(now: now), 0)
        for _ in 0..<7 {
            times.append(now)
            now += requests.asked(now: now)
        }
        XCTAssertEqual(times, [0, 2, 6, 14, 30, 46, 62])
        XCTAssertTrue(requests.wanted)
    }

    /// Each keyframe decodes and the picture after it does not.
    func testNoStormWhenEveryKeyframeIsFollowedByAFailure() throws {
        var requests = KeyframeRequests()
        var now = 0.0, count = 0
        while now < 60 {
            now += try XCTUnwrap(requests.needed(now: now))
            _ = requests.asked(now: now)
            count += 1
            requests.came(now: now + 0.05)
            now += 0.1
        }
        XCTAssertLessThan(count, 14)
    }

    func testStartsOverOncePicturesWentWellForAWhile() throws {
        var requests = KeyframeRequests()
        XCTAssertEqual(requests.needed(now: 0), 0)
        for second in 0..<4 { _ = requests.asked(now: Double(second)) }
        requests.came(now: 4)
        XCTAssertEqual(requests.needed(now: 20), 0)
        XCTAssertEqual(requests.asked(now: 20), 2)
        requests.came(now: 20.1)
        XCTAssertEqual(try XCTUnwrap(requests.needed(now: 20.2)), 0.3, accuracy: 0.0001)
    }

    func testHurriesOnlyWhenOneIsWanted() throws {
        var requests = KeyframeRequests()
        XCTAssertNil(requests.hurry(now: 0))
        _ = requests.needed(now: 0)
        for second in 0..<5 { _ = requests.asked(now: Double(second)) }
        XCTAssertEqual(try XCTUnwrap(requests.hurry(now: 4.1)), 0.4, accuracy: 0.0001)
        XCTAssertEqual(requests.hurry(now: 5), 0)
        XCTAssertEqual(requests.asked(now: 5), 4)
    }
}
