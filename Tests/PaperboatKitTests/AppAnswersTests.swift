import CoreGraphics
import PaperboatKit
import XCTest

/// A slow app does not hold up the list of windows, is not asked twice at
/// once, and its windows stay in the list meanwhile.
final class AppAnswersTests: XCTestCase {
    private let queue = DispatchQueue(label: "test.answers", attributes: .concurrent)

    private func make(wait: Double = 0.15) -> AppAnswers<String> {
        AppAnswers(wait: wait) { [queue] work in queue.async(execute: work) }
    }

    private func text(_ said: AppAnswers<String>.Said?) -> String {
        switch said {
        case .now(let answer): "now \(answer)"
        case .before(let answer): "before \(answer)"
        case .nothing: "nothing"
        case nil: "not asked"
        }
    }

    func testQuickAppsAreNotWaitedForLongerThanTheyTake() {
        let answers = make(wait: 5), started = uptime()
        let said = answers.answers(of: [1, 2, 3]) { "app \($0)" }
        XCTAssertEqual([1, 2, 3].map { text(said[$0]) }, ["now app 1", "now app 2", "now app 3"])
        XCTAssertLessThan(uptime() - started, 1)
    }

    func testASlowAppStandsInWithWhatItSaidAndIsTakenForTheNextList() {
        let answers = make(), hold = DispatchSemaphore(value: 0), answered = expectation(description: "answered")
        XCTAssertEqual(text(answers.answers(of: [1]) { _ in "old" }[1]), "now old")

        let started = uptime()
        let said = answers.answers(of: [1, 2]) { pid in
            guard pid == 1 else { return "quick" }
            hold.wait()
            defer { self.queue.asyncAfter(deadline: .now() + 0.05) { answered.fulfill() } }
            return "new"
        }
        XCTAssertEqual(text(said[1]), "before old")
        XCTAssertEqual(text(said[2]), "now quick")
        XCTAssertLessThan(uptime() - started, 1)

        hold.signal()
        wait(for: [answered], timeout: 5)
        // Slow again: what it said late is what stands in now.
        let again = answers.answers(of: [1]) { _ in hold.wait(); return "newest" }
        XCTAssertEqual(text(again[1]), "before new")
        hold.signal()
    }

    func testAnAppIsNotAskedTwiceAtOnceNorWaitedForTwice() {
        let answers = make(), hold = DispatchSemaphore(value: 0), lock = NSLock()
        var asked = 0
        let ask: (Int32) -> String? = { _ in
            lock.withLock { asked += 1 }
            hold.wait()
            return "late"
        }
        XCTAssertEqual(text(answers.answers(of: [1], ask: ask)[1]), "nothing")
        // Its question has been open for the whole wait: no list waits for it again.
        let started = uptime()
        for _ in 0..<5 { XCTAssertEqual(text(answers.answers(of: [1], ask: ask)[1]), "nothing") }
        XCTAssertLessThan(uptime() - started, 0.14)
        XCTAssertEqual(lock.withLock { asked }, 1)
        hold.signal()
    }

    func testTwoListsAtOnceShareTheQuestion() {
        let answers = make(wait: 2), lock = NSLock(), both = expectation(description: "both")
        both.expectedFulfillmentCount = 2
        var asked = 0, said: [String] = []
        for _ in 0..<2 {
            queue.async {
                let answer = answers.answers(of: [1]) { _ in
                    lock.withLock { asked += 1 }
                    Thread.sleep(forTimeInterval: 0.2)
                    return "one"
                }
                lock.withLock { said.append(self.text(answer[1])) }
                both.fulfill()
            }
        }
        wait(for: [both], timeout: 5)
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(said, ["now one", "now one"])
    }

    /// An app that gave no answer (it is hung) keeps what it said before.
    func testNoAnswerIsNotAnEmptyOne() {
        let answers = make()
        _ = answers.answers(of: [1]) { _ in "old" }
        XCTAssertEqual(text(answers.answers(of: [1]) { _ in nil }[1]), "before old")
        XCTAssertEqual(text(answers.answers(of: [1]) { _ in "new" }[1]), "now new")
    }

    /// The process number of one that quit may be another app's next.
    func testAnAppThatQuitIsForgottenEvenIfItAnswersAfterwards() {
        let answers = make(), hold = DispatchSemaphore(value: 0), gone = expectation(description: "gone")
        _ = answers.answers(of: [1]) { _ in
            hold.wait()
            defer { self.queue.asyncAfter(deadline: .now() + 0.05) { gone.fulfill() } }
            return "the one that quit"
        }
        _ = answers.answers(of: [2]) { _ in "other" }
        let next = DispatchSemaphore(value: 0)
        XCTAssertEqual(text(answers.answers(of: [1]) { _ in next.wait(); return "the new one" }[1]), "nothing")
        hold.signal()
        wait(for: [gone], timeout: 5)
        XCTAssertEqual(text(answers.answers(of: [1]) { _ in nil }[1]), "nothing")
        next.signal()
    }

    // MARK: What stands in

    private func window(_ id: UInt32, _ title: String, minimized: Bool = false) -> WindowInfo {
        WindowInfo(id: id, pid: 9, app: "Music", bundleID: nil, title: title, width: 400, height: 300, onStage: false, minimized: minimized)
    }

    private func seen(_ id: UInt32, _ size: CGSize = CGSize(width: 500, height: 350), ordinary: Bool = true) -> StandInWindows.Seen {
        StandInWindows.Seen(id: id, bounds: CGRect(origin: .zero, size: size), title: "", ordinary: ordinary)
    }

    func testStandInsAreTheLastOnesWithoutThoseClosedSince() {
        let last = [window(1, "Library"), window(2, "Closed"), window(3, "In the Dock", minimized: true)]
        let now = StandInWindows.windows(last: last, seen: [seen(1), seen(3, CGSize(width: 64, height: 64), ordinary: false), seen(4)]) { _ in
            XCTFail("nothing is made up for an app that has said its windows")
            return self.window(0, "")
        }
        XCTAssertEqual(now.map(\.title), ["Library", "In the Dock"])
        XCTAssertEqual(now.map(\.width), [500, 400])
    }

    func testAWindowServerThatSaysNothingTakesNothingAway() {
        XCTAssertEqual(StandInWindows.windows(last: [window(1, "Library")], seen: []) { _ in self.window(0, "") }.count, 1)
    }

    func testAnAppThatNeverAnsweredHasItsOrdinaryWindowsInSight() {
        let now = StandInWindows.windows(last: nil, seen: [seen(1), seen(2, ordinary: false), seen(3, CGSize(width: 40, height: 40))]) {
            self.window($0.id, $0.title)
        }
        XCTAssertEqual(now.map(\.id), [1])
    }
}
