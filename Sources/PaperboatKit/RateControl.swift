import Foundation

/// Chooses the video bit rate for a link whose capacity is not known and can
/// change: a home network carries anything, a link across the internet may
/// carry a tenth of it.
///
/// The rate is cut as soon as pictures start to wait for the link, and raised
/// again while they do not. One cut may have been for a passing stall, so the
/// rate goes back up fast to what it was; if the link backs up again on the
/// way there, the limit is real, and the rate goes near it carefully.
public struct RateControl {
    public private(set) var ceiling: Int
    public let floor: Int
    public private(set) var target: Int
    private var trouble = Trouble.none
    /// The rate has gone up since the last cut.
    private var climbed = false
    private var lastCut = -Double.infinity
    private var lastChange: Double
    /// What the link has proved to carry: the most it delivered since the
    /// last cut, or what it delivered then. 0 before any traffic.
    public private(set) var proven = 0
    /// When it last delivered about that much.
    public private(set) var provenAt: Double
    /// What it delivered when it was full, unless it has shown since that it
    /// carries more.
    private var fullRate: Int?
    public var full: Bool { fullRate != nil }

    /// What the cuts so far say about the link.
    private enum Trouble {
        case none
        /// Cut from this rate, once or several times on end, but not again
        /// after a climb: it may have been a passing stall.
        case once(from: Int)
        /// It backed up again on the way back up: about this is all it
        /// carries. Forgotten a minute after it last did.
        case limit(knee: Int, at: Double)
    }

    /// The rate a link through a tunnel starts at when nothing is known of it.
    public static let tunnelStart = 3_000_000

    /// Bits per second. `start`: the rate to begin at, when the link is known
    /// from before (`LinkRecord`).
    public init(ceiling: Int, floor: Int, now: Double, overTunnel: Bool = false, start: Int? = nil) {
        self.ceiling = ceiling
        self.floor = min(floor, ceiling)
        // Start conservatively over a tunnel, then probe up to the normal
        // ceiling. A fast peer should not be stuck at the starting rate.
        self.target = min(ceiling, max(floor, start ?? (overTunnel ? Self.tunnelStart : ceiling)))
        self.lastChange = now
        self.provenAt = now
    }

    /// A new ceiling (the client capped the rate, or lifted its cap). The
    /// rate drops to a lower one at once and climbs to a higher one as the
    /// link allows.
    public mutating func setCeiling(_ value: Int, now: Double) {
        ceiling = max(value, floor)
        if target > ceiling {
            target = ceiling
            lastChange = now
        }
    }

    /// Call a few times a second. `congested`: pictures have been waiting for
    /// the link, or arriving late, and it is not getting better. `delivered`:
    /// the bits per second the link actually took lately; when congested, only
    /// what it took while it had more than enough to do (`LinkWatch` sees to
    /// that). Returns the rate to encode at.
    public mutating func update(congested: Bool, delivered: Int, now: Double) -> Int {
        if congested {
            // One cut per second at most: a cut takes that long to show.
            guard now - lastCut >= 1 else { return target }
            // While it is backing up, what the link takes is all it carries.
            // Next to nothing is no such measure: the link stood still. What
            // it carries when it moves again is unknown, so halve the rate.
            let measured = delivered >= target / 32
            let reached = min(target, max(delivered, floor))
            switch trouble {
            case .none:
                trouble = .once(from: target)
            case .once:
                if climbed, measured { trouble = .limit(knee: reached, at: now) }
            case .limit(let knee, _):
                trouble = .limit(knee: measured ? reached : knee, at: now)
            }
            if measured {
                proven = reached
                provenAt = now
                if case .limit = trouble { fullRate = reached }
            }
            // A little under it, so that what is waiting drains.
            target = max(floor, measured ? Int(Double(reached) * 0.85) : target / 2)
            climbed = false
            lastCut = now
            lastChange = now
            return target
        }
        // What was sent in one go may still wait somewhere, so no more than
        // the rate counts.
        let carried = min(delivered, target)
        if carried > 0, Double(carried) >= Double(proven) * 0.8 { provenAt = now }
        proven = max(proven, carried)
        if let known = fullRate, Double(carried) > Double(known) * 1.3 { fullRate = nil }
        // A still window gives no evidence of spare capacity. Probing while
        // idle made the first scroll after a pause flood a slow connection.
        let calm = now - lastChange
        switch trouble {
        case .once(let from):
            if target >= min(from, ceiling) {
                // Back where it was. Trouble that comes at once is still the
                // same; after a while there it would be another.
                if calm >= 10 || (calm >= 3 && delivered >= target / 4) { trouble = .none }
                return target
            }
            // The link carried this rate before, so less traffic than usual
            // is enough to go back to it.
            guard delivered >= target / 4, now - lastCut >= 2.5, calm >= 1 else { return target }
            target = min(ceiling, from, target * 2)
            climbed = true
        case .limit(let knee, let at) where now - at <= 60 && Double(target) >= Double(knee) * 0.8:
            guard target < ceiling, delivered >= target / 2, calm >= 4 else { return target }
            target = min(ceiling, Int(Double(target) * 1.05))
        case .none, .limit:
            if case .limit(_, let at) = trouble, now - at > 60 { trouble = .none }
            guard target < ceiling, delivered >= target / 2, calm >= 2 else { return target }
            target = min(ceiling, Int(Double(target) * 1.25))
        }
        lastChange = now
        return target
    }

    /// At a low rate, fewer pictures each get more bits: 30 a second that are
    /// sharp beat 60 that are not.
    public var frameRateLimit: Int? {
        if target < 5_000_000 { return 30 }
        if target < 12_000_000 { return 60 }
        return nil
    }

    /// How many bytes may wait for the link before the next picture is held
    /// back: a fifth of a second's worth, so the wait stays short at any rate.
    public var backlogLimit: Int { min(600_000, max(40_000, target / 8 / 5)) }

    /// One initial picture must get into the stream even when discovery
    /// traffic has filled the socket. After that, bound latency as usual.
    public func canSubmit(pending: Int, awaitingFirstPicture: Bool) -> Bool {
        awaitingFirstPicture || pending < backlogLimit
    }
}
