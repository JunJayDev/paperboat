import XCTest
@testable import PaperboatClientKit

final class CopiedFilesTurnTests: XCTestCase {
    private let fileName = Data("name".utf8), other = Data("other".utf8)

    func testNothingCopiedHereMeanwhile() {
        var turn = CopiedFilesTurn(changeCount: 5)
        XCTAssertTrue(turn.filesArrived(changeCount: 5, remoteDigest: nil))
    }

    func testTheNameThatCameAsTextIsReplaced() {
        var turn = CopiedFilesTurn(changeCount: 5)
        XCTAssertTrue(turn.takesText)
        turn.textWritten(digest: fileName, changeCount: 7)
        XCTAssertTrue(turn.filesArrived(changeCount: 7, remoteDigest: nil))
    }

    func testWhatWasCopiedHereStays() {
        var turn = CopiedFilesTurn(changeCount: 5)
        XCTAssertFalse(turn.filesArrived(changeCount: 6, remoteDigest: nil))
        turn = CopiedFilesTurn(changeCount: 5)
        turn.textWritten(digest: fileName, changeCount: 7)
        XCTAssertFalse(turn.filesArrived(changeCount: 8, remoteDigest: nil))
    }

    func testOnlyTheSameNameFromUniversalClipboardIsReplaced() {
        var turn = CopiedFilesTurn(changeCount: 5)
        turn.textWritten(digest: fileName, changeCount: 7)
        var same = turn
        XCTAssertTrue(same.filesArrived(changeCount: 8, remoteDigest: fileName))
        XCTAssertFalse(turn.filesArrived(changeCount: 8, remoteDigest: other))
    }

    /// The name arriving late must not take the files' place, nor that of
    /// something copied here since.
    func testTextIsRefusedOnceTheFilesHaveArrived() {
        var turn = CopiedFilesTurn(changeCount: 5)
        XCTAssertTrue(turn.filesArrived(changeCount: 5, remoteDigest: nil))
        XCTAssertFalse(turn.takesText)
        XCTAssertFalse(turn.filesArrived(changeCount: 5, remoteDigest: nil))
        turn = CopiedFilesTurn(changeCount: 5)
        XCTAssertFalse(turn.filesArrived(changeCount: 6, remoteDigest: nil))
        XCTAssertFalse(turn.takesText)
    }

    func testLimits() {
        for address in ["Mac-mini.local", "172.16.0.4"] {
            XCTAssertEqual(CopiedFilesRules.limit(for: address), 200_000_000, address)
        }
        for address in ["100.100.1.2", "mac-mini.tail1234.ts.net", "mac-mini"] {
            XCTAssertEqual(CopiedFilesRules.limit(for: address), 25_000_000, address)
        }
    }

    func testOnlyOldFoldersThatAreNotOnThePasteboardGo() {
        let root = URL(fileURLWithPath: "/nowhere/CopiedFiles", isDirectory: true)
        let now = Date(timeIntervalSince1970: 1_000_000)
        func folder(_ name: String, minutes: Double) -> (url: URL, lastUsed: Date) {
            (root.appendingPathComponent(name, isDirectory: true), now.addingTimeInterval(-minutes * 60))
        }
        let folders = [folder("a", minutes: 61), folder("ab", minutes: 300), folder("c", minutes: 59)]
        let held = [root.appendingPathComponent("ab/report.pdf")]
        XCTAssertEqual(CopiedFilesRules.outdated(folders, held: held, now: now).map(\.lastPathComponent), ["a"])
        XCTAssertEqual(CopiedFilesRules.outdated(folders, held: [], now: now).map(\.lastPathComponent), ["a", "ab"])
    }
}
