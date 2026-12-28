import XCTest
@testable import PaperboatKit

final class LinkWatchTests: XCTestCase {
    /// A link that carries `capacity` bits a second and takes `delay` seconds
    /// besides, with a client at the other end and pictures of 1/60 s each.
    private struct Run {
        var rate: RateControl
        var watch: LinkWatch
        var capacity: Double
        var delay = 0.02
        var receipts = true
        /// Nothing arrives between these times.
        var stall: ClosedRange<Double>?
        var frame = 0
        var now: Double { Double(frame) / 60 }

        private var total = 0
        private var free = 0.0
        private var arrivals: [(total: Int, time: Double)] = []
        private var arrived = 0

        init(capacity: Double, receipts: Bool = true, overTunnel: Bool = false) {
            rate = RateControl(ceiling: 40_000_000, floor: 1_500_000, now: 0, overTunnel: overTunnel)
            watch = LinkWatch(now: 0)
            self.capacity = capacity
            self.receipts = receipts
        }

        /// `traffic`: the bits per second the pictures need, up to the rate.
        /// Returns the lowest and the highest rate meanwhile.
        @discardableResult
        mutating func run(until end: Double, traffic: Double) -> (low: Int, high: Int) {
            var low = rate.target, high = rate.target
            while now < end {
                frame += 1
                while let first = arrivals.first, first.time <= now {
                    arrivals.removeFirst()
                    arrived = first.total
                    if receipts { watch.received(first.total, now: first.time) }
                }
                let pending = receipts ? 0 : total - arrived
                if let verdict = watch.check(pending: pending, rate: rate, now: now) {
                    _ = rate.update(congested: verdict.congested, delivered: verdict.delivered, now: now)
                }
                low = min(low, rate.target)
                high = max(high, rate.target)
                let waiting = watch.waiting(pending: pending, target: rate.target, now: now)
                guard rate.canSubmit(pending: waiting, awaitingFirstPicture: total == 0) else { continue }
                let bytes = Int(min(traffic, Double(rate.target)) / 8 / 60)
                guard bytes > 0 else { continue }
                total += bytes
                watch.sent(total: total, now: now)
                var start = max(now, free)
                if let stall, stall.contains(start) { start = stall.upperBound }
                free = start + Double(bytes) * 8 / capacity
                arrivals.append((total, free + delay))
            }
            return (low, high)
        }
    }

    func testAStallOfAStillWindowChangesNothing() {
        var link = Run(capacity: 200_000_000)
        link.stall = 3...3.8
        XCTAssertEqual(link.run(until: 10, traffic: 400_000).low, 40_000_000)
        // Nor with a client that reports only its delay, one report a second.
        var watch = LinkWatch(now: 0)
        var rate = RateControl(ceiling: 40_000_000, floor: 1_500_000, now: 0)
        for second in 1...30 {
            let now = Double(second)
            watch.sent(total: second * 20_000, now: now - 0.5)
            watch.clientDelay(second % 7 == 0 || second > 20 ? 0.6 : 0.02, rate: rate, now: now)
            guard let verdict = watch.check(pending: 0, rate: rate, now: now) else { return XCTFail() }
            XCTAssertFalse(verdict.congested)
            XCTAssertEqual(rate.update(congested: verdict.congested, delivered: verdict.delivered, now: now), 40_000_000)
        }
    }

    func testAFastLinkKeepsItsRateWithReceipts() {
        var link = Run(capacity: 200_000_000)
        XCTAssertEqual(link.run(until: 20, traffic: 40_000_000).low, 40_000_000)
    }

    func testASlowLinkIsFoundWithinAboutASecond() {
        for receipts in [true, false] {
            var link = Run(capacity: 5_000_000, receipts: receipts)
            link.run(until: 1.5, traffic: 40_000_000)
            XCTAssertLessThanOrEqual(link.rate.target, 5_000_000, "receipts: \(receipts)")
            XCTAssertGreaterThanOrEqual(link.rate.target, 3_000_000, "receipts: \(receipts)")
            link.run(until: 15, traffic: 40_000_000)
            let settled = link.run(until: 60, traffic: 40_000_000)
            XCTAssertLessThanOrEqual(settled.high, 6_500_000, "receipts: \(receipts)")
            XCTAssertGreaterThanOrEqual(settled.low, 2_500_000, "receipts: \(receipts)")
        }
    }

    func testAfterAShortStallTheFormerRateIsBackWithinTenSeconds() {
        var link = Run(capacity: 200_000_000)
        link.run(until: 5, traffic: 20_000_000)
        link.stall = 5...7.5
        XCTAssertLessThan(link.run(until: 7.5, traffic: 20_000_000).low, 40_000_000)
        link.run(until: 17.5, traffic: 20_000_000)
        XCTAssertEqual(link.rate.target, 40_000_000)
    }

    func testAMistakenCutToTheFloorIsMadeGoodWithinTenSeconds() {
        var rate = RateControl(ceiling: 40_000_000, floor: 1_500_000, now: 0)
        for step in 0..<8 { _ = rate.update(congested: true, delivered: 0, now: 100 + Double(step)) }
        XCTAssertEqual(rate.target, 1_500_000)
        // Still for minutes: nothing happens, and nothing is forgotten.
        for step in 0..<600 { _ = rate.update(congested: false, delivered: 0, now: 108 + Double(step) * 0.5) }
        XCTAssertEqual(rate.target, 1_500_000)
        for step in 0...20 { _ = rate.update(congested: false, delivered: rate.target / 2, now: 500 + Double(step) * 0.5) }
        XCTAssertEqual(rate.target, 40_000_000)
    }

    func testALinkThatStandsStillHalvesTheRateAndNoMore() {
        var rate = RateControl(ceiling: 40_000_000, floor: 1_500_000, now: 0)
        XCTAssertEqual(rate.update(congested: true, delivered: 200_000, now: 10), 20_000_000)
        XCTAssertEqual(rate.update(congested: true, delivered: 200_000, now: 10.5), 20_000_000)
        XCTAssertEqual(rate.update(congested: true, delivered: 200_000, now: 11), 10_000_000)
    }

    /// The client corrects its clock estimate: every delay is a quarter of a
    /// second longer from then on.
    func testAJumpOfTheClientsClockCostsOneCutAtMost() {
        var watch = LinkWatch(now: 0)
        var rate = RateControl(ceiling: 40_000_000, floor: 1_500_000, now: 0)
        var total = 0, cuts = 0, lowSince: Double?
        for step in 1...240 {
            let now = Double(step) * 0.25
            total += min(10_000_000, rate.target) / 8 / 4
            watch.sent(total: total, now: now)
            if step % 4 == 0 { watch.clientDelay(now < 20 ? 0.05 : 0.3, rate: rate, now: now) }
            guard let verdict = watch.check(pending: 0, rate: rate, now: now) else { return XCTFail() }
            let before = rate.target
            let target = rate.update(congested: verdict.congested, delivered: verdict.delivered, now: now)
            if target < before { cuts += 1 }
            if target == 40_000_000 {
                if let since = lowSince { XCTAssertLessThanOrEqual(now - since, 10) }
                lowSince = nil
            } else if lowSince == nil {
                lowSince = now
            }
        }
        XCTAssertLessThanOrEqual(cuts, 1)
        XCTAssertEqual(rate.target, 40_000_000)
    }

    func testDelayThatKeepsGrowingUnderFullTrafficIsCongestion() {
        var watch = LinkWatch(now: 0)
        let rate = RateControl(ceiling: 40_000_000, floor: 1_500_000, now: 0, overTunnel: true)
        watch.sent(total: 375_000, now: 0.9)
        watch.clientDelay(0.05, rate: rate, now: 1)
        XCTAssertEqual(watch.check(pending: 0, rate: rate, now: 1)?.congested, false)
        watch.sent(total: 750_000, now: 1.9)
        watch.clientDelay(0.4, rate: rate, now: 2)
        XCTAssertEqual(watch.check(pending: 0, rate: rate, now: 2),
                       LinkWatch.Verdict(congested: true, delivered: 3_000_000))
        // Acted on once.
        XCTAssertEqual(watch.check(pending: 0, rate: rate, now: 2.5)?.congested, false)
    }

    /// The count of a connection goes on from one pipeline to the next.
    func testReceiptsOfAnEarlierPipelineAreNoDelayOfThisOne() {
        var watch = LinkWatch(sentBefore: 1_000_000, now: 0)
        XCTAssertFalse(watch.byReceipts(now: 0))
        XCTAssertEqual(watch.waiting(pending: 7, target: 1_500_000, now: 0), 7)
        watch.received(700_000, now: 0.1)
        XCTAssertTrue(watch.byReceipts(now: 0.1))
        // 300 KB on their way, less the 30 ms that are always unacknowledged.
        XCTAssertEqual(Double(watch.waiting(pending: 0, target: 1_600_000, now: 0.1)), 294_000, accuracy: 1)
        watch.sent(total: 1_050_000, now: 0.2)
        watch.received(1_000_000, now: 0.3)
        watch.received(1_050_000, now: 0.4)
        XCTAssertEqual(watch.waiting(pending: 0, target: 1_600_000, now: 0.4), 0)
        // A client whose receipts stop does not hold the pictures back.
        watch.sent(total: 2_050_000, now: 1)
        XCTAssertGreaterThan(watch.waiting(pending: 0, target: 1_600_000, now: 5.9), 900_000)
        // Repeating the last count is no sign the pictures are getting through.
        watch.received(1_050_000, now: 6)
        XCTAssertEqual(watch.waiting(pending: 0, target: 1_600_000, now: 6.1), 0)
    }
}
