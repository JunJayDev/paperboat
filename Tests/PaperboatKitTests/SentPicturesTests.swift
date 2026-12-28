import Foundation
import PaperboatKit
import XCTest

/// Which pictures of the window list go to a client: those it does not have.
final class SentPicturesTests: XCTestCase {
    private let a = SentPictures.mark(of: Data("a".utf8))
    private let b = SentPictures.mark(of: Data("b".utf8))

    /// Offered and, if it is to go, sent.
    private func send(_ window: UInt32, _ mark: Data, _ pictures: inout SentPictures) -> Bool {
        guard pictures.offer(window, mark: mark) else { return false }
        pictures.went(window)
        return true
    }

    func testAPictureGoesOnceUntilItChanges() {
        var pictures = SentPictures()
        XCTAssertTrue(send(1, a, &pictures))
        XCTAssertFalse(send(1, a, &pictures))
        XCTAssertTrue(send(1, b, &pictures))
        XCTAssertTrue(send(1, a, &pictures))
        XCTAssertTrue(send(2, a, &pictures), "another window that looks the same")
    }

    func testAWindowThatComesBackToTheListIsSentAgain() {
        var pictures = SentPictures()
        pictures.listed([1, 2], leading: [2])
        XCTAssertTrue(send(1, a, &pictures))
        pictures.listed([1, 2], leading: [2])
        XCTAssertFalse(send(1, a, &pictures))
        pictures.listed([2], leading: [2])
        pictures.listed([1, 2], leading: [2])
        XCTAssertTrue(send(1, a, &pictures))
    }

    func testAPictureOnItsWayIsNotTakenTwice() {
        var pictures = SentPictures()
        XCTAssertTrue(pictures.offer(1, mark: a))
        XCTAssertFalse(pictures.offer(1, mark: a))
        XCTAssertTrue(pictures.offer(1, mark: b), "a newer one takes its place")
        pictures.went(1)
        XCTAssertFalse(pictures.offer(1, mark: b))
        XCTAssertTrue(pictures.offer(1, mark: a))
    }

    /// Fetching a window clears the pictures that wait for the link.
    func testAPictureThatWasNotSentIsOfferedAgain() {
        var pictures = SentPictures()
        XCTAssertTrue(send(1, a, &pictures))
        XCTAssertTrue(pictures.offer(1, mark: b))
        XCTAssertTrue(pictures.offer(2, mark: b))
        pictures.dropWaiting()
        XCTAssertFalse(pictures.offer(1, mark: a), "the client still has this one")
        XCTAssertTrue(pictures.offer(2, mark: b))
    }

    /// Its window left the list while the picture waited: the client drops
    /// it with the next list.
    func testAPictureSentAfterItsWindowLeftTheListCountsForNothing() {
        var pictures = SentPictures()
        XCTAssertTrue(pictures.offer(1, mark: a))
        pictures.listed([2], leading: [2])
        pictures.went(1)
        pictures.listed([1, 2], leading: [2])
        XCTAssertTrue(pictures.offer(1, mark: a))
    }

    func testTheLeadingWindowsAreSentAgainWhenTheyChange() {
        var pictures = SentPictures()
        pictures.listed([1, 2, 3], leading: [1])
        for id: UInt32 in [1, 2, 3] { XCTAssertTrue(send(id, a, &pictures)) }
        pictures.listed([1, 2, 3], leading: [2, 1])
        XCTAssertTrue(send(2, a, &pictures))
        XCTAssertTrue(send(1, a, &pictures))
        XCTAssertFalse(send(3, a, &pictures))
        pictures.listed([1, 2, 3], leading: [2, 1])
        XCTAssertFalse(send(2, a, &pictures))
    }
}
