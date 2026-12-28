import XCTest
@testable import PaperboatKit

final class LinkPulseTests: XCTestCase {
    /// Beats until the link is given up, nothing arriving; nil after 100.
    private func beats(_ pulse: inout LinkPulse, arrivals: Int, bulk: Int = 0) -> Int? {
        (1...100).first { _ in !pulse.beat(arrivals: arrivals, bulk: bulk) }
    }

    func testSilenceEndsIt() {
        var pulse = LinkPulse()
        XCTAssertTrue(pulse.beat(arrivals: 0, bulk: 0))
        XCTAssertEqual(beats(&pulse, arrivals: 0), LinkPulse.patience)
    }

    /// Answers are late, but part of a picture arrives now and then.
    func testAnythingArrivingKeepsIt() {
        var pulse = LinkPulse()
        for second in 0..<200 {
            pulse.pinged(UInt32(second), bulk: 0)
            XCTAssertTrue(pulse.beat(arrivals: second / 9, bulk: 0))
        }
    }

    func testADoubtfulLinkIsSettledQuickly() {
        var pulse = LinkPulse()
        _ = pulse.beat(arrivals: 5, bulk: 0)
        pulse.doubt(arrivals: 7)
        XCTAssertEqual(beats(&pulse, arrivals: 7), LinkPulse.quick)

        var alive = LinkPulse()
        alive.doubt(arrivals: 7)
        XCTAssertTrue(alive.beat(arrivals: 8, bulk: 0))
        XCTAssertEqual(beats(&alive, arrivals: 8), LinkPulse.patience)
    }

    func testMoreNetworkChangesDoNotKeepASilentLinkAlive() {
        var pulse = LinkPulse()
        pulse.doubt(arrivals: 7)
        for _ in 1..<LinkPulse.quick {
            XCTAssertTrue(pulse.beat(arrivals: 7, bulk: 0))
            pulse.doubt(arrivals: 7)
        }
        XCTAssertFalse(pulse.beat(arrivals: 7, bulk: 0))
    }

    /// Two megabytes of a file wait on a slow link, and the ping behind them.
    func testAnswersBehindAFileMayTakeLonger() {
        var pulse = LinkPulse()
        _ = pulse.beat(arrivals: 1, bulk: 0)
        pulse.pinged(1, bulk: 0)
        pulse.answered(1)
        pulse.pinged(2, bulk: 2_000_000)
        XCTAssertEqual(beats(&pulse, arrivals: 1, bulk: 2_000_000), LinkPulse.patience + 20)

        var arrived = LinkPulse()
        _ = arrived.beat(arrivals: 1, bulk: 0)
        arrived.pinged(1, bulk: 0)
        arrived.pinged(2, bulk: 2_000_000)
        arrived.answered(2)
        XCTAssertEqual(beats(&arrived, arrivals: 1, bulk: 2_000_000), LinkPulse.patience)

        var huge = LinkPulse()
        _ = huge.beat(arrivals: 1, bulk: 0)
        XCTAssertEqual(beats(&huge, arrivals: 1, bulk: 1_000_000_000), LinkPulse.longest)
    }
}
