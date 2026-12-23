import CoreGraphics
import Foundation

/// Windows that come to a stage by themselves.
///
/// macOS remembers, for every arrangement of displays it has seen, where each
/// window was, and puts windows back there when the arrangement returns. A
/// stage is such an arrangement: a window that was on a stage once (fetched,
/// or put there by the system before) comes back to the next stage by
/// itself, though nobody asked for it, and lies over the window the device
/// fetched. Most are there before the stage is ready (Xcode's Device Hub,
/// 2026-12-23), and one sent home can come again.
///
/// One is asked to go home until it has gone (`StrayVisits`). Until then it
/// is left out of the picture and gets none of the device's clicks.
public enum StageStrays {
    /// How long after a stage appears every window that was on the Mac
    /// before is sent home without question.
    public static let settleTime = 5.0
    /// How long after something done on the device a window that turns up
    /// is taken as its doing.
    public static let userTime = 3.0

    /// Where a stray goes: where it was, if its title bar can be reached
    /// there, else the middle of the main display. `displays`: the others
    /// than the stage's own, the main one first.
    public static func place(for was: CGRect, displays: [CGRect]) -> CGRect {
        let grip = CGPoint(x: was.midX, y: was.minY + 10)
        guard let main = displays.first, !displays.contains(where: { $0.contains(grip) }) else { return was }
        let size = CGSize(width: min(was.width, main.width), height: min(was.height, main.height - 25))
        return CGRect(x: (main.midX - size.width / 2).rounded(), y: max(main.minY + 25, (main.midY - size.height / 2).rounded()),
                      width: size.width, height: size.height)
    }

    /// Whether a window that existed before the stage, was never pulled
    /// onto it, and is on it now goes back where it was.
    ///
    /// - `age`: seconds since the stage appeared.
    /// - `appHasPulledWindow`: its app has a window pulled onto this stage.
    /// - `sinceAction`: seconds since the device last pressed, tapped, typed
    ///   or opened something.
    ///
    /// Once the stage has settled, the only window that may move there by
    /// itself and stay is one of an app the device is using, right after the
    /// device did something in it: the app may have brought it there on
    /// purpose. Nothing else on the Mac can reach the stage, which lies where
    /// the pointer cannot go.
    public static func sendsHome(age: Double, appHasPulledWindow: Bool, sinceAction: Double) -> Bool {
        if age < settleTime { return true }
        return !(appHasPulledWindow && sinceAction < userTime)
    }
}

/// When a stray is asked to go home: at once, then again and again, less
/// often the longer it stays, for as long as it is on the stage. Its app may
/// be busy or hung, and one that has gone may come back.
public struct StrayVisits {
    /// How often it has come to the stage.
    public private(set) var visits = 0
    /// How often it has been asked during this visit.
    public private(set) var asked = 0
    private var here = false
    private var asking = false
    private var next = 0.0

    public init() {}

    /// It is on the stage. Whether to ask it now; then `answered` must follow.
    public mutating func onStage(now: Double) -> Bool {
        if !here {
            here = true
            visits += 1
            asked = 0
            // One that is brought back each time it goes is not chased
            // without a pause.
            next = now + min(0.1 * Double(visits - 1), 2)
        }
        guard !asking, now >= next else { return false }
        asking = true
        asked += 1
        return true
    }

    public mutating func answered(now: Double) {
        asking = false
        next = now + min(0.15 * pow(2, Double(asked - 1)), 2)
    }

    /// It is not on the stage (any more).
    public mutating func away() { here = false }
}
