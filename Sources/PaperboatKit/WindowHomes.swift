import CoreGraphics
import Foundation

/// Where a fetched window goes back to, as kept on disk while it is away from
/// there: a host that was killed knows nothing of it when it starts again,
/// and would take the place the window was left in for its home.
public struct KeptHome: Codable, Equatable {
    /// The window's number and its process: valid only while the app runs
    /// and the Mac has not been restarted. The rest tells whether they are.
    public var window: UInt32
    public var pid: Int32
    public var bundleID: String?
    /// When the app was started, in seconds since 1970, if the system says.
    public var launched: Double?
    /// The system's name for this run of the Mac, another after a restart.
    public var boot: String
    /// Where it goes back to, in global coordinates.
    public var home: CGRect
    /// The size it was last seen to have on the stage.
    public var staged: CGSize
    /// When it was last known to be on the stage, in seconds since 1970.
    public var seen: Double

    public init(window: UInt32, pid: Int32, bundleID: String?, launched: Double?, boot: String,
                home: CGRect, staged: CGSize, seen: Double) {
        self.window = window
        self.pid = pid
        self.bundleID = bundleID
        self.launched = launched
        self.boot = boot
        self.home = home
        self.staged = staged
        self.seen = seen
    }

    /// The same window as it is now, for `verdict`.
    public struct Now {
        public var pid: Int32
        public var bundleID: String?
        public var launched: Double?
        public var boot: String
        public var frame: CGRect

        public init(pid: Int32, bundleID: String?, launched: Double?, boot: String, frame: CGRect) {
            self.pid = pid
            self.bundleID = bundleID
            self.launched = launched
            self.boot = boot
            self.frame = frame
        }
    }

    public enum Verdict: Equatable {
        /// The window is gone; what has its number is another one.
        case gone
        /// It is at home already.
        case home
        /// The stage left it where it is: it goes home.
        case sendHome
        /// It may be where the user of the Mac put it, and stays there.
        case leave
    }

    /// How long after a window was last known to be on the stage its size
    /// alone says that nobody has touched it since. A host that is replaced
    /// or started again after a crash is back within seconds.
    public static let fresh = 120.0
    /// What the menu bar and the Dock may take from a display's height or
    /// width: a window larger than the rest may have been cut down.
    static let furniture: CGFloat = 140

    /// What becomes of the window when a host starts and finds this record.
    /// `now`: nil when no window has the number. `displays`: the Mac's own,
    /// without those Paperboat makes.
    ///
    /// When a stage vanishes from under a window, macOS leaves the window
    /// there or moves it to another display, whole or cut down to fit. It
    /// does not say which windows it moved, so:
    /// - a window that touches no display is where no one could have put it;
    /// - one with another size than it had on the stage has been resized
    ///   since, by the user or its app, and is left alone;
    /// - one of the stage's size may have been moved by macOS or, with
    ///   enough time, by the user. Only shortly after is it taken for macOS.
    public func verdict(_ now: Now?, displays: [CGRect], time: Double) -> Verdict {
        guard let now, now.pid == pid, now.bundleID == bundleID, !boot.isEmpty, now.boot == boot,
              Self.sameStart(launched, now.launched) else { return .gone }
        if Self.near(now.frame.minX, home.minX), Self.near(now.frame.minY, home.minY),
           Self.near(now.frame.width, home.width), Self.near(now.frame.height, home.height) { return .home }
        let overlaps = displays.map { display -> (display: CGRect, area: CGFloat) in
            let part = display.intersection(now.frame)
            return (display, part.isNull ? 0 : part.width * part.height)
        }
        guard let most = overlaps.max(by: { $0.area < $1.area }), most.area > 0 else { return .sendHome }
        let age = time - seen
        guard age >= 0, age < Self.fresh,
              Self.untouched(now.frame.minX, now.frame.width, staged: staged.width, display: (most.display.minX, most.display.width)),
              Self.untouched(now.frame.minY, now.frame.height, staged: staged.height, display: (most.display.minY, most.display.height))
        else { return .leave }
        return .sendHome
    }

    private static func near(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) <= 2 }

    private static func sameStart(_ a: Double?, _ b: Double?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        return abs(a - b) < 1
    }

    /// Whether a width or height is what it was on the stage, or what may
    /// have become of it on a display it did not fit: macOS puts the window
    /// where it was before the stage and cuts it off at the display's end, or
    /// at the Dock's (a tall one from an iPad held upright, 834 points at
    /// 484 of 1152: 570).
    private static func untouched(_ start: CGFloat, _ now: CGFloat, staged: CGFloat, display: (start: CGFloat, length: CGFloat)) -> Bool {
        if near(now, staged) { return true }
        let end = display.start + display.length
        return now < staged && start + now >= end - furniture && start + now <= end + 2
    }
}

/// The homes of the windows of all stages. Each stage's director has an
/// `owner` of its own: a window goes from one stage to another, and what the
/// first says of it after that no longer counts.
public struct WindowHomes {
    private var kept: [UInt32: (owner: UUID, home: KeptHome)] = [:]

    public init() {}

    public var all: [KeptHome] { kept.values.map(\.home).sorted { $0.window < $1.window } }

    /// `owner` holds this window now, whoever did before.
    public mutating func hold(_ home: KeptHome, by owner: UUID) {
        kept[home.window] = (owner, home)
    }

    /// The size the window was last given or seen to have on a stage.
    public func staged(_ window: UInt32) -> CGSize? { kept[window]?.home.staged }

    /// These windows of `owner` are on its stage, or minimized from it, with
    /// these sizes. Whether there is anything to write.
    public mutating func saw(_ sizes: [UInt32: CGSize], by owner: UUID, at time: Double) -> Bool {
        var any = false
        for (id, size) in sizes where kept[id]?.owner == owner {
            kept[id]?.home.staged = size
            kept[id]?.home.seen = time
            any = true
        }
        return any
    }

    /// The window is home, or gone. Whether there was anything to forget.
    public mutating func letGo(_ window: UInt32, by owner: UUID) -> Bool {
        guard kept[window]?.owner == owner else { return false }
        kept[window] = nil
        return true
    }
}
