import CoreGraphics
import Foundation

/// Asks every app the same question at once, and waits for the answers only
/// so long: a slow app (busy, asleep, hung) stands in the list with what it
/// said before, and what it says in the end is there for the next list.
///
/// An app whose question is still open is not asked again. A list that
/// comes while one is open waits for it as well, but never longer than
/// `wait` seconds after it was put: an app that is stuck holds up the list
/// that found it so, and none after.
public final class AppAnswers<Answer> {
    public enum Said {
        /// It answered in time.
        case now(Answer)
        /// It did not; this is what it said the last time it did.
        case before(Answer)
        /// It has not answered yet, ever.
        case nothing
    }

    private struct App {
        /// When the open question was put; nil: none is open.
        var asked: Double?
        /// Tells the open question from one put to an app of the same
        /// process number that has quit since.
        var question = 0
        var last: Answer?
        /// Whether the last question was answered, rather than given up.
        var answered = false
    }

    private let wait: Double
    private let run: (@escaping () -> Void) -> Void
    private let changed = NSCondition()
    private var apps: [Int32: App] = [:]
    private var questions = 0

    /// `run`: does the asking, off the calling thread, all apps side by side.
    public init(wait: Double = 0.6, run: @escaping (@escaping () -> Void) -> Void) {
        self.wait = wait
        self.run = run
    }

    /// What each of these apps says. `ask` may take as long as it likes, and
    /// returns nil when the app did not answer it. Apps not among `pids`
    /// have quit, and are forgotten.
    public func answers(of pids: [Int32], ask: @escaping (Int32) -> Answer?) -> [Int32: Said] {
        changed.lock()
        defer { changed.unlock() }
        let running = Set(pids), now = uptime()
        apps = apps.filter { running.contains($0.key) }
        /// The questions this list waits for.
        var open: [Int32: Int] = [:]
        for pid in running {
            var app = apps[pid] ?? App()
            if let asked = app.asked {
                if now - asked < wait { open[pid] = app.question }
                continue
            }
            questions += 1
            let question = questions
            app.asked = now
            app.question = question
            app.answered = false
            apps[pid] = app
            open[pid] = question
            run { [weak self] in
                let answer = ask(pid)
                self?.take(answer, of: pid, question: question)
            }
        }
        let until = Date().addingTimeInterval(wait)
        while open.contains(where: { apps[$0.key]?.asked != nil && apps[$0.key]?.question == $0.value }) {
            if !changed.wait(until: until) { break }
        }
        return Dictionary(uniqueKeysWithValues: running.map { pid in
            guard let app = apps[pid], let last = app.last else { return (pid, .nothing) }
            return (pid, app.asked == nil && app.answered && open[pid] != nil ? .now(last) : .before(last))
        })
    }

    private func take(_ answer: Answer?, of pid: Int32, question: Int) {
        changed.lock()
        defer { changed.unlock() }
        guard apps[pid]?.question == question else { return }
        apps[pid]?.asked = nil
        if let answer {
            apps[pid]?.last = answer
            apps[pid]?.answered = true
        }
        changed.broadcast()
    }
}

/// The windows of an app that has not said in time which it has: those it
/// had the last time, as far as the window server still knows them.
public enum StandInWindows {
    /// A window as the window server has it.
    public struct Seen {
        public var id: UInt32
        public var bounds: CGRect
        public var title: String
        /// One of the ordinary windows in sight now, not a menu, a panel or
        /// one that is away.
        public var ordinary: Bool

        public init(id: UInt32, bounds: CGRect, title: String, ordinary: Bool) {
            self.id = id
            self.bounds = bounds
            self.title = title
            self.ordinary = ordinary
        }
    }

    /// The least a window measures to be offered.
    public static let least = CGSize(width: 80, height: 60)

    /// `last`: what the app said before; nil if it never has, and then the
    /// ordinary windows in sight stand in, as `made` lists them. `seen`: all
    /// of the app's windows; empty when the window server did not say.
    public static func windows(last: [WindowInfo]?, seen: [Seen], made: (Seen) -> WindowInfo) -> [WindowInfo] {
        guard let last else {
            return seen.filter { $0.ordinary && $0.bounds.width >= least.width && $0.bounds.height >= least.height }.map(made)
        }
        guard !seen.isEmpty else { return last }
        let now = Dictionary(seen.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return last.compactMap { window in
            guard let there = now[window.id] else { return nil }
            var window = window
            // One in the Dock measures what its app says, not what is seen of it.
            if !window.minimized, there.bounds.width > 0, there.bounds.height > 0 {
                window.width = there.bounds.width
                window.height = there.bounds.height
            }
            return window
        }
    }
}
