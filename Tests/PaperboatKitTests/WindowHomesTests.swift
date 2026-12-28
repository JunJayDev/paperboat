import CoreGraphics
import PaperboatKit
import XCTest

/// What a host that was killed left behind: which windows the next one sends
/// home, and that the stages of several devices keep their homes apart.
final class WindowHomesTests: XCTestCase {
    private let main = CGRect(x: 0, y: 0, width: 1920, height: 1080)
    private let home = CGRect(x: 100, y: 80, width: 900, height: 700)
    private let staged = CGSize(width: 1000, height: 800)

    private func kept(window: UInt32 = 7, staged: CGSize? = nil) -> KeptHome {
        KeptHome(window: window, pid: 500, bundleID: "com.example.editor", launched: 1_000, boot: "A",
                 home: home, staged: staged ?? self.staged, seen: 5_000)
    }

    private func now(_ frame: CGRect, pid: Int32 = 500, bundleID: String? = "com.example.editor",
                     launched: Double? = 1_000, boot: String = "A") -> KeptHome.Now {
        KeptHome.Now(pid: pid, bundleID: bundleID, launched: launched, boot: boot, frame: frame)
    }

    /// Where the stage was: past the corner of the main display.
    private var onFormerStage: CGRect { CGRect(origin: CGPoint(x: 1920, y: 1080), size: staged) }
    private var movedBySystem: CGRect { CGRect(origin: CGPoint(x: 300, y: 100), size: staged) }

    // MARK: Whether it is the same window

    func testAnotherWindowWithTheNumberIsLeftAlone() {
        XCTAssertEqual(kept().verdict(nil, displays: [main], time: 5_010), .gone)
        XCTAssertEqual(kept().verdict(now(onFormerStage, pid: 501), displays: [main], time: 5_010), .gone)
        XCTAssertEqual(kept().verdict(now(onFormerStage, bundleID: "com.example.other"), displays: [main], time: 5_010), .gone)
        XCTAssertEqual(kept().verdict(now(onFormerStage, launched: 2_000), displays: [main], time: 5_010), .gone)
        XCTAssertEqual(kept().verdict(now(onFormerStage, launched: nil), displays: [main], time: 5_010), .gone)
        XCTAssertEqual(kept().verdict(now(onFormerStage, boot: "B"), displays: [main], time: 5_010), .gone)
    }

    func testARunOfTheMacThatIsNotKnownCountsForNothing() {
        var unknown = kept()
        unknown.boot = ""
        XCTAssertEqual(unknown.verdict(now(onFormerStage, boot: ""), displays: [main], time: 5_010), .gone)
    }

    // MARK: Whether it goes home

    func testAWindowAtHomeStays() {
        XCTAssertEqual(kept().verdict(now(home.offsetBy(dx: 1, dy: 0)), displays: [main], time: 5_010), .home)
    }

    /// No one can have put it where there is no display, however long ago.
    func testAWindowOnNoDisplayGoesHome() {
        XCTAssertEqual(kept().verdict(now(onFormerStage), displays: [main], time: 5_010), .sendHome)
        XCTAssertEqual(kept().verdict(now(onFormerStage), displays: [main], time: 500_000), .sendHome)
    }

    func testAWindowTheSystemMovedGoesHomeSoonAfter() {
        XCTAssertEqual(kept().verdict(now(movedBySystem), displays: [main], time: 5_010), .sendHome)
    }

    func testAWindowTheUserMayHaveMovedStays() {
        XCTAssertEqual(kept().verdict(now(movedBySystem), displays: [main], time: 5_000 + KeptHome.fresh), .leave)
        XCTAssertEqual(kept().verdict(now(movedBySystem), displays: [main], time: 4_000), .leave, "the clock was set back")
    }

    func testAWindowTheUserResizedStays() {
        let resized = CGRect(x: 300, y: 100, width: 700, height: 800)
        XCTAssertEqual(kept().verdict(now(resized), displays: [main], time: 5_010), .leave)
    }

    /// Larger than the display it was moved to, so macOS cut it down.
    func testAWindowCutDownToTheDisplayGoesHome() {
        let large = kept(staged: CGSize(width: 1000, height: 1400))
        let cut = CGRect(x: 300, y: 25, width: 1000, height: 1055)
        XCTAssertEqual(large.verdict(now(cut), displays: [main], time: 5_010), .sendHome)
        let half = CGRect(x: 300, y: 25, width: 1000, height: 500)
        XCTAssertEqual(large.verdict(now(half), displays: [main], time: 5_010), .leave)
    }

    /// A tall window of an iPad held upright, put back where it was and cut
    /// off at the Dock (2026-12-28, on a display of 2048 by 1152).
    func testAWindowCutOffAtTheDockGoesHome() {
        let display = CGRect(x: 0, y: 0, width: 2048, height: 1152)
        var tall = kept(staged: CGSize(width: 592, height: 834))
        tall.home = CGRect(x: 80, y: 484, width: 760, height: 548)
        XCTAssertEqual(tall.verdict(now(CGRect(x: 80, y: 484, width: 592, height: 570)), displays: [display], time: 5_010), .sendHome)
        // Shorter, but nothing was in its way there.
        XCTAssertEqual(tall.verdict(now(CGRect(x: 80, y: 100, width: 592, height: 570)), displays: [display], time: 5_010), .leave)
    }

    func testTheRecordSurvivesTheDisk() throws {
        let data = try JSONEncoder().encode([kept()])
        XCTAssertEqual(try JSONDecoder().decode([KeptHome].self, from: data), [kept()])
    }

    // MARK: Several stages

    func testStagesKeepTheirWindowsApart() {
        let first = UUID(), second = UUID()
        var homes = WindowHomes()
        homes.hold(kept(window: 1), by: first)
        homes.hold(kept(window: 2), by: second)
        XCTAssertEqual(homes.all.map(\.window), [1, 2])
        XCTAssertFalse(homes.letGo(2, by: first))
        XCTAssertTrue(homes.letGo(1, by: first))
        XCTAssertEqual(homes.all.map(\.window), [2])
    }

    func testAWindowHandedToAnotherStageIsNoLongerTheFirstOnes() {
        let first = UUID(), second = UUID()
        var homes = WindowHomes()
        homes.hold(kept(), by: first)
        homes.hold(kept(), by: second)
        XCTAssertFalse(homes.letGo(7, by: first))
        XCTAssertFalse(homes.saw([7: CGSize(width: 1, height: 1)], by: first, at: 6_000))
        XCTAssertEqual(homes.all, [kept()])
        XCTAssertTrue(homes.saw([7: CGSize(width: 640, height: 480)], by: second, at: 6_000))
        XCTAssertEqual(homes.all.first?.staged, CGSize(width: 640, height: 480))
        XCTAssertEqual(homes.all.first?.seen, 6_000)
        XCTAssertEqual(homes.all.first?.home, home)
    }
}
