#if os(macOS)
import XCTest
@testable import PaperboatKit

final class EncoderRetryTests: XCTestCase {
    func testTheFirstFailureIsMadeGoodAtOnceAndAPermanentOneDoesNotSpin() {
        var retry = EncoderRetry()
        XCTAssertLessThan(retry.notBefore, 0)
        retry.failed(now: 100)
        XCTAssertEqual(retry.notBefore, 100)
        // Fails every time it is tried.
        var tries = 0
        while retry.notBefore < 400 {
            retry.failed(now: retry.notBefore)
            tries += 1
        }
        XCTAssertLessThan(tries, 45)
        XCTAssertGreaterThan(tries, 25)
        // Long after the last one it is a new story.
        retry.failed(now: 1000)
        XCTAssertEqual(retry.failures, 1)
        XCTAssertEqual(retry.notBefore, 1000)
    }
}
#endif
