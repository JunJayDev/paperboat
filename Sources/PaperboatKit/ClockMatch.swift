import Foundation

/// How far the other Mac's clock (`uptime()` there) is ahead of this
/// device's, from pings and their answers.
///
/// An answer that took r seconds tells the difference to within r / 2, so the
/// quickest recent one is used. Only a recent one: the two clocks run at
/// slightly different speeds, and one lucky ping kept for good was a third of
/// a second out after a day.
public struct ClockMatch {
    /// How long an answer counts.
    public static let window = 60.0
    /// Clocks do not drift apart by this much within the window.
    static let slack = 0.02

    private struct Answer {
        var at: Double
        var roundTrip: Double
        var offset: Double
    }
    private var answers: [Answer] = []
    /// Seconds this device had slept when last asked.
    private var asleep: Double?
    /// Pings sent before this say nothing: this device slept since.
    private var since = -Double.infinity

    /// The other clock minus this one; nil until an answer has come.
    public private(set) var offset: Double?

    public init() {}

    /// `total`: seconds this device has slept since it started
    /// (`sleptSeconds()`). Neither clock runs while its Mac sleeps, so after a
    /// sleep the matching begins anew. Call before sending a ping and before
    /// `answered`.
    public mutating func slept(_ total: Double, now: Double) {
        let before = asleep
        asleep = total
        // The two system clocks behind `total` are not read at the same instant.
        guard let before, total - before > 0.05 else { return }
        answers = []
        offset = nil
        since = now
    }

    /// The answer to a ping sent at `sent` arrived at `now`; the other clock
    /// showed `hostTime` in between.
    public mutating func answered(sent: Double, hostTime: Double, now: Double) {
        guard sent > since, now >= sent else { return }
        let roundTrip = now - sent
        let answer = Answer(at: now, roundTrip: roundTrip, offset: hostTime - (sent + roundTrip / 2))
        // Two answers that cannot both be right: the other clock stood still
        // for a while (that Mac slept), and what was learnt before is void.
        if answers.contains(where: { abs($0.offset - answer.offset) > ($0.roundTrip + roundTrip) / 2 + Self.slack }) {
            answers = []
        }
        answers.removeAll { now - $0.at > Self.window }
        answers.append(answer)
        offset = answers.min { $0.roundTrip < $1.roundTrip }?.offset
    }
}

/// How long this device has been asleep since it started: `uptime()` stands
/// still meanwhile, the clock it is compared with here does not.
public func sleptSeconds() -> Double {
    Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9 - Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9
}
