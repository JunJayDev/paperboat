import Foundation

// The screen remote: the Mac's display brightness, turning the display off,
// locking, sleep, keeping the Mac awake, a screenshot, and slide keys for a
// presentation. A client whose `Hello.screenRemote` is true sends these only
// to a host whose `Welcome.screenRemote` is true; the host answers each with
// `HostMessage.screenState` (a screenshot comes as files, as copied files do).

/// What the remote shows of the Mac's screen.
public struct ScreenState: Codable, Equatable {
    /// The Mac's own displays whose brightness can be changed from here,
    /// the built-in one first. Paperboat's own displays are never listed.
    public var displays: [ScreenDisplay]
    /// Nil while Keep Awake is off.
    public var keepAwake: KeepAwakeState?
    /// All of the Mac's own displays are off. Nil from a host that cannot
    /// turn them on again (`ScreenAction.displayWake`).
    public var displaysAsleep: Bool?

    public init(displays: [ScreenDisplay], keepAwake: KeepAwakeState?, displaysAsleep: Bool? = nil) {
        self.displays = displays
        self.keepAwake = keepAwake
        self.displaysAsleep = displaysAsleep
    }
}

/// One display of the Mac and its brightness.
public struct ScreenDisplay: Codable, Equatable, Identifiable {
    /// The host's `CGDirectDisplayID`.
    public var id: UInt32
    /// Its name as the Mac's System Settings shows it.
    public var name: String
    public var builtIn: Bool
    /// 0 to 1. Nil when the host can only make it brighter or darker by a
    /// step, as the brightness keys do, without knowing the level.
    public var brightness: Double?

    public init(id: UInt32, name: String, builtIn: Bool, brightness: Double?) {
        self.id = id
        self.name = name
        self.builtIn = builtIn
        self.brightness = brightness
    }
}

/// Keep Awake is on: the Mac and its display do not go to sleep by
/// themselves.
public struct KeepAwakeState: Codable, Equatable {
    /// How long it was asked for, in seconds; nil: until it is turned off.
    public var duration: Double?
    /// Seconds left when the host sent this; nil: until it is turned off.
    /// Counted by each end on its own clock, so the two clocks need not agree.
    public var secondsLeft: Double?

    public init(duration: Double?, secondsLeft: Double?) {
        self.duration = duration
        self.secondsLeft = secondsLeft
    }

    /// When it ends, for a state that arrived at `received`; nil: never.
    public func ends(receivedAt received: Date) -> Date? {
        secondsLeft.map { received.addingTimeInterval($0) }
    }
}

/// What the remote can do to the whole Mac.
public enum ScreenAction: String, Codable, CaseIterable {
    /// Turns the displays off now, as the Mac does after a while of nothing.
    case displaySleep
    /// Turns them on again, as a key press on the Mac does. Only for a host
    /// that says `ScreenState.displaysAsleep`; an older one cannot read it.
    case displayWake
    /// Locks the screen: the Mac asks for its password again.
    case lock
    /// Puts the Mac to sleep. The connection ends with it.
    case sleep
}

// MARK: - Rules both ends keep

public enum KeepAwake {
    /// The durations the remote offers: an hour, four hours, until turned off.
    public static let choices: [Double?] = [3600, 4 * 3600, nil]
    /// The longest a host keeps the Mac awake for a set time.
    public static let longest = 24.0 * 3600

    /// Whether a host takes this duration: nil (until turned off), or a
    /// finite number of seconds from a minute to a day.
    public static func accepts(_ seconds: Double?) -> Bool {
        guard let seconds else { return true }
        return seconds.isFinite && seconds >= 60 && seconds <= longest
    }
}

/// Keep Awake's own time, on one end's clock (`uptime()`, which does not
/// jump when the clock is set).
public struct KeepAwakeClock: Equatable {
    public var started: Double
    /// Nil: until turned off.
    public var duration: Double?

    public init(started: Double, duration: Double?) {
        self.started = started
        self.duration = duration
    }

    /// Seconds left at `now`, never below 0; nil: until turned off.
    public func secondsLeft(at now: Double) -> Double? {
        duration.map { max(0, started + $0 - now) }
    }

    public func expired(at now: Double) -> Bool {
        secondsLeft(at: now) == 0
    }

    public func state(at now: Double) -> KeepAwakeState {
        KeepAwakeState(duration: duration, secondsLeft: secondsLeft(at: now))
    }
}

public enum Brightness {
    /// The steps of the brightness keys: sixteen from dark to full.
    public static let steps = 16.0

    /// A level from the wire as a host sets it: 0 to 1, nil when it is no
    /// number at all.
    public static func level(_ value: Double) -> Double? {
        guard value.isFinite else { return nil }
        return min(max(value, 0), 1)
    }

    /// One key press brighter or darker from `level`, on the keys' steps:
    /// from the step nearest to it, so that a press always changes it by at
    /// least half a step.
    public static func step(from level: Double, up: Bool) -> Double {
        let at = (min(max(level.isFinite ? level : 0, 0), 1) * steps).rounded()
        return min(max((at + (up ? 1 : -1)) / steps, 0), 1)
    }
}

/// The keys of the presentation remote: what slide apps (Keynote,
/// PowerPoint, Google Slides in a browser) take for the next and previous
/// slide and for ending the show.
public enum SlideKey: String, CaseIterable, Codable {
    case previous, next, end

    public var keyCode: UInt16 {
        switch self {
        case .previous: MacKey.left
        case .next: MacKey.right
        case .end: MacKey.escape
        }
    }

    /// A key the host posts for the remote while it has no stage (and so
    /// no window of the device's to send keys to): only these.
    public static func isSlideKey(_ code: UInt16) -> Bool {
        allCases.contains { $0.keyCode == code }
    }
}

/// The names of a screenshot's files, one per display, as the Mac names
/// its own: "Screenshot 2026-12-20 at 20.30.15.png", then " (2)" and so on
/// for the other displays.
public enum ScreenshotName {
    public static func files(at date: Date, count: Int, timeZone: TimeZone = .current) -> [String] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let stem = "Screenshot \(formatter.string(from: date))"
        return (0..<max(count, 0)).map { $0 == 0 ? "\(stem).png" : "\(stem) (\($0 + 1)).png" }
    }
}
