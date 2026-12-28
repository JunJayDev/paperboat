import XCTest
@testable import PaperboatKit

final class LinkMemoryTests: XCTestCase {
    private let usual = RateControl.tunnelStart

    func testATunnelStartsALittleBelowWhatItCarried() {
        let record = LinkRecord(rate: 20_000_000, full: false, time: 1000)
        XCTAssertEqual(record.start(overTunnel: true, usual: usual, at: 2000), 17_000_000)
        // Little was sent the last time: that does not make it slow.
        let still = LinkRecord(rate: 400_000, full: false, time: 1000)
        XCTAssertNil(still.start(overTunnel: true, usual: usual, at: 2000))
        // Full, and slower than usual.
        let slow = LinkRecord(rate: 2_000_000, full: true, time: 1000)
        XCTAssertEqual(slow.start(overTunnel: true, usual: usual, at: 2000), 1_700_000)
    }

    func testALocalLinkStartsAtTheCeilingUnlessItWasFull() {
        XCTAssertNil(LinkRecord(rate: 8_000_000, full: false, time: 1000)
            .start(overTunnel: false, usual: 40_000_000, at: 2000))
        XCTAssertEqual(LinkRecord(rate: 8_000_000, full: true, time: 1000)
            .start(overTunnel: false, usual: 40_000_000, at: 2000), 6_800_000)
    }

    func testAnOldRecordIsNotTrusted() {
        let record = LinkRecord(rate: 20_000_000, full: true, time: 1000)
        XCTAssertNil(record.start(overTunnel: true, usual: usual, at: 1000 + 25 * 3600))
        // Nor one from the future: the clock was set back.
        XCTAssertNil(record.start(overTunnel: true, usual: usual, at: 0))
    }

    func testAStillWindowDoesNotWipeOutWhatIsKnown() {
        let known = LinkRecord(rate: 20_000_000, full: false, time: 1000)
        XCTAssertFalse(LinkRecord(rate: 300_000, full: false, time: 2000).replaces(known, reached: 3_000_000))
        XCTAssertTrue(LinkRecord(rate: 300_000, full: false, time: 200_000).replaces(known, reached: 3_000_000))
        XCTAssertTrue(LinkRecord(rate: 4_000_000, full: true, time: 2000).replaces(known, reached: 3_400_000))
        // It was slow, and carries far more now.
        let slow = LinkRecord(rate: 4_000_000, full: true, time: 1000)
        XCTAssertTrue(LinkRecord(rate: 3_000_000, full: false, time: 2000).replaces(slow, reached: 12_000_000))
        XCTAssertFalse(LinkRecord(rate: 3_000_000, full: false, time: 2000).replaces(slow, reached: 5_000_000))
    }

    func testDevicesAndTheirTwoLinksAreKeptApart() throws {
        let suite = "PaperboatLinkMemoryTests"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let memory = LinkMemory(defaults: defaults)
        let record = LinkRecord(rate: 9_000_000, full: false, time: 1000)
        memory.note(record, reached: 9_000_000, device: "a", overTunnel: true)
        XCTAssertEqual(LinkMemory(defaults: defaults).record(device: "a", overTunnel: true), record)
        XCTAssertNil(memory.record(device: "a", overTunnel: false))
        XCTAssertNil(memory.record(device: "b", overTunnel: true))
        // Stale ones go when another is written.
        memory.note(LinkRecord(rate: 1, full: false, time: 200_000), reached: 1, device: "b", overTunnel: true)
        XCTAssertNil(memory.record(device: "a", overTunnel: true))
    }

    func testAnIdleStageClosingLastKeepsNewerReadings() throws {
        let suite = "PaperboatLinkMemoryOrderTests"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let memory = LinkMemory(defaults: defaults)
        let newer = LinkRecord(rate: 9_000_000, full: false, time: 2000)
        let older = LinkRecord(rate: 4_000_000, full: true, time: 1000)
        memory.note(newer, reached: newer.rate, device: "a", overTunnel: true)
        memory.note(older, reached: older.rate, device: "b", overTunnel: true)
        XCTAssertEqual(memory.record(device: "a", overTunnel: true), newer)
        memory.note(older, reached: older.rate, device: "a", overTunnel: true)
        XCTAssertEqual(memory.record(device: "a", overTunnel: true), newer)
        XCTAssertEqual(memory.record(device: "b", overTunnel: true), older)
    }

    func testTheRateControlStartsThereAndSaysWhatWasProved() {
        var rate = RateControl(ceiling: 40_000_000, floor: 1_500_000, now: 0, overTunnel: true, start: 17_000_000)
        XCTAssertEqual(rate.target, 17_000_000)
        XCTAssertEqual(RateControl(ceiling: 10_000_000, floor: 1_500_000, now: 0, start: 17_000_000).target, 10_000_000)
        XCTAssertEqual(RateControl(ceiling: 10_000_000, floor: 1_500_000, now: 0, start: 100).target, 1_500_000)
        XCTAssertEqual(rate.proven, 0)
        _ = rate.update(congested: false, delivered: 6_000_000, now: 1)
        _ = rate.update(congested: false, delivered: 100_000, now: 50)
        XCTAssertEqual(rate.proven, 6_000_000)
        XCTAssertEqual(rate.provenAt, 1)
        XCTAssertFalse(rate.full)
        // One cut may be a stall; a second on the way back up is the limit.
        _ = rate.update(congested: true, delivered: 5_000_000, now: 60)
        XCTAssertFalse(rate.full)
        _ = rate.update(congested: false, delivered: 4_250_000, now: 63)
        XCTAssertGreaterThan(rate.target, 5_000_000)
        _ = rate.update(congested: true, delivered: 5_000_000, now: 64)
        XCTAssertTrue(rate.full)
        XCTAssertEqual(rate.proven, 5_000_000)
        // Later it carries much more.
        for second in 65...200 { _ = rate.update(congested: false, delivered: rate.target, now: Double(second)) }
        XCTAssertFalse(rate.full)
        XCTAssertEqual(rate.proven, 40_000_000)
    }
}
