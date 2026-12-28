import CoreGraphics
import Foundation

/// How much taller than its usable area a stage is made: by the menu bar the
/// system puts on it. Guessed wrong, the stage is resized once it is up,
/// which costs more than half a second; so the height measured last time is
/// the next guess.
public enum StageMenuBar {
    /// For a Mac that has not had a stage yet.
    public static let guess = 30.0
    /// No menu bar is taller. The display has room for this much.
    public static let most = 100.0

    public static func height(remembered: Double?) -> Double {
        guard let remembered, remembered.isFinite, remembered >= 0, remembered <= most else { return guess }
        return remembered.rounded(.up)
    }

    /// What to remember of a stage `size` points large whose usable area is
    /// `visible` (top-left origin). Nil when something else took space too
    /// (the Dock, called over by the pointer): that is not there next time.
    public static func measured(visible: CGRect, size: CGSize) -> Double? {
        guard abs(visible.maxY - size.height) < 1, visible.minY >= 0, visible.minY <= most else { return nil }
        return Double(visible.minY)
    }
}

/// Says when a stage that has just appeared, or was just resized or moved,
/// has come to rest.
///
/// The system arranges a new display, tells the apps, and puts a menu bar on
/// it, one after the other; until then every value may still change. That it
/// is over shows in the last of these steps: the menu bar has taken its
/// strip, and what is left is exactly the height asked for, which was worked
/// out from the menu bar's height at rest the last time. Before the bar is
/// there the usable height is larger by the whole bar, so no step on the way
/// looks like this. Everything must also have stayed the same for `steady`
/// seconds.
///
/// A stage that does not come out as expected (another menu bar height, or
/// no menu bar at all, with "Displays have separate Spaces" off) gives no
/// such sign, and is taken as settled after `patience`, as all were before.
public struct StageSettling {
    /// What the system says about the display at one moment.
    public struct Look: Equatable {
        /// The window server's rectangle for it, in global coordinates.
        public var bounds: CGRect
        /// AppKit's, in the same coordinates; nil while it has no screen for it.
        public var screen: CGRect?
        /// The usable area in the display's own points (top-left origin).
        public var visible: CGRect

        public init(bounds: CGRect, screen: CGRect?, visible: CGRect) {
            self.bounds = bounds
            self.screen = screen
            self.visible = visible
        }
    }

    public static let patience = 0.25
    public static let steady = 0.05

    private let size: CGSize
    private let visibleHeight: Double
    private let since: Double
    private let quick: Bool
    private var last: Look?
    private var unchangedSince = 0.0

    /// `quick` false waits for `patience` whatever is seen.
    public init(size: CGSize, visibleHeight: Double, since: Double, quick: Bool) {
        self.size = size
        self.visibleHeight = visibleHeight
        self.since = since
        self.quick = quick
    }

    public mutating func settled(_ look: Look, now: Double) -> Bool {
        if now - since >= Self.patience { return true }
        if look != last {
            last = look
            unchangedSince = now
        }
        guard quick, look.bounds.size == size, look.screen == look.bounds,
              look.visible.minY > 0, abs(Double(look.visible.height) - visibleHeight) < 1 else { return false }
        return now - unchangedSince >= Self.steady
    }
}
