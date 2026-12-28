import Foundation
import PaperboatKit

/// Times one opening, from a device's request for a window to the first
/// picture of it, and writes the one line about it (`OpeningSteps`). Its
/// steps are reached on several queues; any may call.
final class OpeningTimer {
    private let lock = NSLock()
    private var steps = OpeningSteps(started: uptime())

    func reached(_ step: OpeningSteps.Step) {
        say(lock.withLock { steps.reached(step, at: uptime()) })
    }

    func rebuilt() {
        lock.withLock { steps.rebuilt() }
    }

    func moveBegins() {
        lock.withLock { steps.moveBegins(at: uptime()) }
    }

    /// A picture captured at `captured` (`uptime()`) arrived. True once
    /// there is nothing left to time.
    func picture(captured: Double) -> Bool {
        let (line, finished) = lock.withLock { (steps.picture(captured: captured, at: uptime()), steps.finished) }
        say(line)
        return finished
    }

    func failed(_ why: String) {
        say(lock.withLock { steps.failed(why) })
    }

    private func say(_ line: String?) {
        guard let line else { return }
        Log.info("stage: \(line)")
    }
}
