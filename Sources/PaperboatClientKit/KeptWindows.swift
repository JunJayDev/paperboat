import Foundation
import PaperboatKit

/// The windows of one Mac that stay on the screen here although their
/// connection was lost: which of them are fetched again once the Mac is back,
/// which leave, and how long they wait. It only decides: `MirrorManager` has
/// the windows, `MacLink` talks to the host.
///
/// On the host, the end of a session sends every window home and removes the
/// stage (`Session.closeStage`). The windows keep their numbers for as long as
/// they are open, and a new session starts with no stage and none of them.
public struct KeptWindows {
    public struct Window: Equatable {
        public var id: UInt32
        public var pid: Int32
        /// Where it was on the stage, in the stage's points.
        public var frame: CGRect
        /// The user fetched it, as opposed to one its app opened by itself.
        public var fetched: Bool

        public init(id: UInt32, pid: Int32, frame: CGRect, fetched: Bool) {
            self.id = id
            self.pid = pid
            self.frame = frame
            self.fetched = fetched
        }
    }

    private enum Step {
        /// The connection is away, or the host has not listed its windows yet.
        case waiting
        /// Asked of the host, which has not answered.
        case asked
        /// The host has put it on the stage; its picture is on the way.
        case coming
        /// Not in the host's list, as a sheet is not: it comes back with the
        /// window it belongs to, or not at all.
        case along
        /// In the Dock here. Fetching it would take it out of the Dock, so
        /// it is fetched when the user does that.
        case docked
    }

    /// Front to back, as they were when the connection was lost.
    public private(set) var windows: [Window] = []
    private var steps: [UInt32: Step] = [:]

    public init() {}

    public var isEmpty: Bool { steps.isEmpty }

    public func contains(_ id: UInt32) -> Bool { steps[id] != nil }

    /// Not on the host's stage as far as is known: what the host says about
    /// the stage is not about this window yet.
    public func isHeld(_ id: UInt32) -> Bool {
        switch steps[id] {
        case .waiting, .asked, .docked: return true
        case .coming, .along, nil: return false
        }
    }

    public func isAsked(_ id: UInt32) -> Bool { steps[id] == .asked }

    public func isComing(_ id: UInt32) -> Bool { steps[id] == .coming }

    public func isDocked(_ id: UInt32) -> Bool { steps[id] == .docked }

    public var docked: Set<UInt32> { Set(steps.filter { $0.value == .docked }.keys) }

    /// Some window on the screen still waits for its picture.
    public var isReturning: Bool { steps.values.contains { $0 != .docked } }

    /// Every fetched window is settled; only some that may come along with
    /// one are not here.
    public var onlyAlongLeft: Bool {
        isReturning && steps.values.allSatisfy { $0 == .along || $0 == .docked }
    }

    // MARK: What happens

    /// The connection is gone. `now`: the ordinary windows here, front to
    /// back, whether they were back from an earlier loss or not.
    public mutating func lost(_ now: [Window]) {
        windows = now
        steps = Dictionary(now.map { ($0.id, Step.waiting) }, uniquingKeysWith: { first, _ in first })
    }

    public struct Decision: Equatable {
        /// To be fetched, back to front: the front one is asked for last, and
        /// so ends up in front on the host too.
        public var fetch: [Window] = []
        /// Closed on the host meanwhile.
        public var gone: [UInt32] = []
        /// On another device now, by its name. Fetching it would take it from there.
        public var taken: [UInt32: String] = [:]
    }

    /// The host is back and says which windows it has. `inDock`: the windows
    /// that are in the Dock here.
    public mutating func listed(_ list: [WindowInfo], inDock: Set<UInt32>) -> Decision {
        var decision = Decision()
        let there = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var along: [Window] = []
        for window in windows.reversed() {
            guard let step = steps[window.id], step == .waiting || step == .docked else { continue }
            // The same number in another process is another window: the host
            // was restarted meanwhile, and numbers begin anew.
            guard let listed = there[window.id], listed.pid == window.pid else {
                if window.fetched || step == .docked || there[window.id] != nil {
                    decision.gone.append(window.id)
                } else {
                    steps[window.id] = .along
                    along.append(window)
                }
                continue
            }
            if let device = listed.elsewhere {
                decision.taken[window.id] = device
            } else if inDock.contains(window.id) {
                steps[window.id] = .docked
            } else {
                steps[window.id] = .asked
                decision.fetch.append(window)
            }
        }
        // Decide this once. A later list can arrive after the parent is
        // back but before its sheet has had time to follow.
        let coming = Set(windows.filter { steps[$0.id] == .asked || steps[$0.id] == .coming }.map(\.pid))
        decision.gone += along.reversed().filter { !coming.contains($0.pid) }.map(\.id)
        for id in decision.gone + Array(decision.taken.keys) { remove(id) }
        return decision
    }

    /// The host's answer to a fetch. False when it is not about a window
    /// that was kept.
    public mutating func answered(_ id: UInt32, ok: Bool) -> Bool {
        guard steps[id] == .asked else { return false }
        if ok { steps[id] = .coming } else { remove(id) }
        return true
    }

    /// The user took it out of the Dock here: it is to be fetched now.
    public mutating func leftDock(_ id: UInt32) -> Window? {
        guard steps[id] == .docked else { return nil }
        steps[id] = .asked
        return windows.first { $0.id == id }
    }

    /// Its picture is here, or it has left.
    public mutating func remove(_ id: UInt32) {
        steps[id] = nil
        windows.removeAll { $0.id == id }
    }

    /// Those on the screen that have not come back by now; they leave.
    public mutating func giveUp() -> [UInt32] {
        let left = windows.map(\.id).filter { steps[$0] != .docked }
        left.forEach { remove($0) }
        return left
    }

    // MARK: Rules

    /// How long, in seconds, windows wait for a lost connection. A session
    /// that was lost was back after about a minute (median, Macs switched off
    /// included); three times that, and they are only in the way.
    public static let longest = 180.0
    /// After Paperboat Host ended the session in good order. Quitting for an
    /// update it is back within seconds; quit by its user it is not.
    public static let afterGoodbye = 30.0
    /// For the host, once it is back, to list its windows and move them.
    public static let toReturn = 20.0
    /// For what comes along with a window, after the window.
    public static let toComeAlong = 1.0
    /// An interruption shorter than this shows nowhere.
    public static let unseen = 0.5

    /// How long the windows wait after the connection ended this way; nil
    /// when it does not come back by itself, and they leave at once.
    public static func patience(after problem: RemoteSession.Problem?, farewell: Farewell?) -> Double? {
        switch problem {
        case .keyRejected, .turnedAway: return nil
        case .endedByHost: return farewell == .replaced ? nil : afterGoodbye
        case .refused, .unreachable, .unknownName, .localNetworkDenied, .dropped, nil: return longest
        }
    }

    /// The windows here, front to back, while some of them are not on the
    /// host's stage yet: in the order they had, and each new one of the
    /// host's just in front of the one that is behind it there.
    public static func order(before: [UInt32], onStage: [UInt32], waiting: Set<UInt32>) -> [UInt32] {
        let there = Set(onStage)
        var result = before.filter { there.contains($0) || waiting.contains($0) }
        for index in onStage.indices.reversed() where !result.contains(onStage[index]) {
            let behind = index + 1 < onStage.count ? result.firstIndex(of: onStage[index + 1]) : nil
            result.insert(onStage[index], at: behind ?? result.count)
        }
        return result
    }
}
