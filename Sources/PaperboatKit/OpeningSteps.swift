import Foundation

/// When each step of an opening was reached: from a device's request for a
/// window, with no stage up, to the first picture with the window in it.
/// Gives the one line the log gets about it.
public struct OpeningSteps {
    public enum Step: String, CaseIterable {
        /// The display is in its mode, and AppKit has a screen for it.
        case displayUp = "display up"
        /// Arranged, with its menu bar, at its final size.
        case settled = "settled"
        /// Capturing it returns it.
        case checked = "checked"
        /// The stream the pictures come from runs.
        case capturing = "capture running"
        /// The window is on the stage, its app says.
        case moved = "window moved"
        /// The capture has delivered a picture taken after the window began
        /// to move. Encoding and sending it come on top.
        case picture = "first picture captured"
    }

    private let started: Double
    private var times: [Step: Double] = [:]
    private var builds = 1
    private var moveBegan: Double?
    /// The line has been given.
    public private(set) var finished = false

    public init(started: Double) {
        self.started = started
    }

    /// The line, if this was the last step missing. Only the first time
    /// counts: a second window may follow into the same stage.
    public mutating func reached(_ step: Step, at time: Double) -> String? {
        guard !finished, times[step] == nil else { return nil }
        times[step] = time
        return times.count == Step.allCases.count ? line(ending: nil) : nil
    }

    /// The display was taken down and is built again: its steps begin anew.
    public mutating func rebuilt() {
        builds += 1
        times = [:]
    }

    public mutating func moveBegins(at time: Double) {
        if moveBegan == nil { moveBegan = time }
    }

    /// A picture arrived that was captured at `captured`.
    public mutating func picture(captured: Double, at time: Double) -> String? {
        guard let moveBegan, captured >= moveBegan else { return nil }
        return reached(.picture, at: time)
    }

    /// The line for an opening that ended before its last step.
    public mutating func failed(_ why: String) -> String? {
        finished ? nil : line(ending: why)
    }

    private mutating func line(ending: String?) -> String {
        finished = true
        let steps = Step.allCases.map { step in
            "\(step.rawValue) " + (times[step].map { "\(Int((($0 - started) * 1000).rounded()))" } ?? "-")
        }
        return "opening, ms after the request: " + steps.joined(separator: ", ")
            + (builds > 1 ? "; built \(builds) times" : "") + (ending.map { "; \($0)" } ?? "")
    }
}
