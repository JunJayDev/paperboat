/// When to ask the host for a keyframe, once the pictures cannot be read:
/// soon, again when none came, and ever more rarely when asking does not
/// help, for each answer is a large picture. Times are `uptime()`.
struct KeyframeRequests {
    /// Between two requests at least, doubled with each that did not last.
    static let shortest = 0.5
    /// A request is repeated when no keyframe was decoded for this long,
    /// doubled likewise. Not sooner: over a slow link the picture asked for
    /// may well be on its way.
    static let patience = 2.0
    /// Pictures decoded for this long end a run of failures.
    static let calm = 5.0

    /// The pictures cannot be read until a keyframe has been decoded.
    private(set) var wanted = false
    private var last = -Double.infinity
    private var mended = -Double.infinity
    /// Requests since pictures last went well.
    private var tries = 0

    /// Pictures cannot be read. Returns how long from now to ask; nil when
    /// that is settled already.
    mutating func needed(now: Double) -> Double? {
        guard !wanted else { return nil }
        wanted = true
        if now - mended >= Self.calm { tries = 0 }
        return wait(now)
    }

    /// A request goes out. Returns how long from now to repeat it, unless a
    /// keyframe is decoded before.
    mutating func asked(now: Double) -> Double {
        last = now
        tries += 1
        return min(16, Self.patience * factor)
    }

    /// A keyframe was decoded.
    mutating func came(now: Double) {
        guard wanted else { return }
        wanted = false
        mended = now
    }

    /// Something changed that may have been in the way (the app is in front
    /// again, the network is another): how long from now to ask; nil when no
    /// keyframe is wanted.
    mutating func hurry(now: Double) -> Double? {
        guard wanted else { return nil }
        tries = min(tries, 1)
        return wait(now)
    }

    private func wait(_ now: Double) -> Double {
        tries == 0 ? 0 : max(0, last + min(8, Self.shortest * factor) - now)
    }

    /// 1 after the first request, then 2, 4, 8, 16.
    private var factor: Double { Double(1 << min(max(tries - 1, 0), 4)) }
}
