import Network
import PaperboatKit
import XCTest
@testable import PaperboatClientKit

final class SessionEndTests: XCTestCase {
    private func problem(welcomed: Bool = true, saysGoodbye: Bool, farewell: Farewell? = nil, error: Error? = nil) -> RemoteSession.Problem {
        RemoteSession.problem(welcomed: welcomed, saysGoodbye: saysGoodbye, farewell: farewell, error: error)
    }

    /// A host that was killed closes the connection in good order, without a word.
    func testAHostThatWasKilledIsComeBackTo() {
        XCTAssertEqual(problem(saysGoodbye: true), .dropped)
    }

    /// Hosts for one device at a time end it that way when another takes over.
    func testAnOlderHostThatEndsItIsLeftAlone() {
        XCTAssertEqual(problem(saysGoodbye: false), .endedByHost)
    }

    func testAGoodbyeIsBelievedWhateverFollows() {
        XCTAssertEqual(problem(saysGoodbye: true, farewell: .replaced), .endedByHost)
        XCTAssertEqual(problem(saysGoodbye: true, farewell: .quitting, error: NWError.posix(.ECONNRESET)), .endedByHost)
    }

    func testALostLinkIsNoGoodbye() {
        XCTAssertEqual(problem(saysGoodbye: true, error: NWError.posix(.ECONNRESET)), .dropped)
        XCTAssertEqual(problem(welcomed: false, saysGoodbye: false, error: NWError.posix(.ECONNREFUSED)), .refused)
    }
}
