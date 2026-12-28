import XCTest
@testable import PaperboatKit

final class RefinementTests: XCTestCase {
    private let pixels = 2560 * 1600

    /// Passes made when each brings this many bytes.
    private func passes(_ refinement: inout Refinement, bytes: (Int) -> Int?) -> Int {
        var count = 0
        while refinement.wanted, count < 1000 {
            count += 1
            refinement.pass()
            if let size = bytes(count) { refinement.passed(bytes: size, pixels: pixels) }
        }
        return count
    }

    func testNothingIsOwedBeforeTheFirstPicture() {
        XCTAssertFalse(Refinement().wanted)
    }

    func testASharpPictureComesToRestSoon() {
        var refinement = Refinement()
        refinement.newPicture()
        XCTAssertEqual(passes(&refinement) { _ in 300 }, Refinement.least)
        XCTAssertFalse(refinement.wanted)
    }

    func testASoftOneGoesOnUntilNothingIsAdded() {
        var refinement = Refinement()
        refinement.newPicture()
        XCTAssertEqual(passes(&refinement) { $0 <= 10 ? 20_000 : 300 }, 12)
        XCTAssertFalse(refinement.wanted)
    }

    func testThereIsAnEndToIt() {
        var refinement = Refinement()
        refinement.newPicture()
        XCTAssertEqual(passes(&refinement) { _ in 20_000 }, Refinement.most)
        refinement.newPicture()
        // Left out by the encoder every time.
        XCTAssertEqual(passes(&refinement) { _ in nil }, Refinement.most)
        refinement.newPicture()
        XCTAssertTrue(refinement.wanted)
    }
}
