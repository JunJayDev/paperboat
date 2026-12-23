import CoreGraphics
import Foundation

// Entire Screen: one of the Mac's own displays shown live on a device and
// controlled from it, as a remote desktop app shows a computer. Nothing on
// the Mac is moved for it: the display is captured as it is, and what the
// device sends lands where it points.
//
// Coordinates are "display points": points of the display shown, origin at
// its top-left corner, y growing downward. The mouse, tap, scroll and
// magnify messages a fetched window uses carry them while a device looks at
// the entire screen.
//
// A connection carries one picture at a time: the stage's or a display's.
// Asking for the entire screen sends this device's fetched windows home
// first, and fetching a window ends the entire screen.

/// One of the Mac's own displays.
public struct HostDisplay: Codable, Equatable, Identifiable {
    /// The display's number on the Mac (`CGDirectDisplayID`).
    public var id: UInt32
    /// Its name as the Mac's settings show it.
    public var name: String
    /// Size in points.
    public var width: Double
    public var height: Double
    /// Pixels per point on the Mac.
    public var scale: Double
    /// The display with the menu bar.
    public var main: Bool

    public init(id: UInt32, name: String, width: Double, height: Double, scale: Double, main: Bool) {
        self.id = id
        self.name = name
        self.width = width
        self.height = height
        self.scale = scale
        self.main = main
    }

    public var size: CGSize { CGSize(width: width, height: height) }

    /// The display to show when `wanted` is asked for: that one while the
    /// Mac has it, else the main one, else the first.
    public static func choose(_ wanted: UInt32?, among displays: [HostDisplay]) -> HostDisplay? {
        displays.first { $0.id == wanted } ?? displays.first(where: \.main) ?? displays.first
    }

    /// The main display first, the others in the order given.
    public static func mainFirst(_ displays: [HostDisplay]) -> [HostDisplay] {
        displays.filter(\.main) + displays.filter { !$0.main }
    }
}

/// What a device asks for when it wants to look at the entire screen.
public struct EntireScreenRequest: Codable, Equatable {
    /// `HostDisplay.id`; nil: the main display.
    public var display: UInt32?
    /// The longer side of the picture, in pixels, at most; nil: as many as
    /// the display has, up to what the host encodes (`EntireScreenPicture.limit`).
    public var maxSide: Int?
    /// Whether the Mac's pointer is drawn into the picture. A device that
    /// draws the pointer itself (trackpad mode, a mouse of its own) asks for
    /// a picture without.
    public var pointer: Bool
    /// How often the device's screen refreshes; nil: 60.
    public var refreshRate: Double?

    public init(display: UInt32? = nil, maxSide: Int? = nil, pointer: Bool = true, refreshRate: Double? = nil) {
        self.display = display
        self.maxSide = maxSide
        self.pointer = pointer
        self.refreshRate = refreshRate
    }
}

/// How the entire screen is for one device, said in answer to its request
/// and again whenever it changes.
public struct EntireScreenInfo: Codable, Equatable {
    public enum State: String, Codable {
        /// Pictures of `display` come whenever it changes.
        case live
        /// The display is off. `ScreenAction.displayWake` turns it on.
        case asleep
        /// The Mac is locked: its screen shows the login window, which no
        /// app may look at or type into.
        case locked
        /// No picture could be taken.
        case failed
        /// The host stopped showing it: the Mac has no display left to show.
        case ended
    }

    public var state: State
    /// The display shown, or that would be.
    public var display: HostDisplay?
    /// The Mac's own displays, the main one first.
    public var displays: [HostDisplay]
    /// The size of the pictures that follow, in pixels.
    public var pixelWidth: Int
    public var pixelHeight: Int

    public init(state: State, display: HostDisplay?, displays: [HostDisplay], pixelWidth: Int = 0, pixelHeight: Int = 0) {
        self.state = state
        self.display = display
        self.displays = displays
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }

    /// Whether what the device sends is posted on the Mac: only while its
    /// user sees what it lands on.
    public var takesInput: Bool { state == .live && display != nil }
}

/// The size of the pictures of a display.
public enum EntireScreenPicture {
    /// The longer side the host encodes at most, in pixels: a 4K display in
    /// full, a larger one made smaller.
    public static let limit = 3840

    /// The picture for a display of `pixels`: the display's own pixels when
    /// the longer side is within `maxSide` (and `limit`), else made smaller
    /// to it, the shape kept. Even numbers both ways, as the encoder's
    /// colour planes need.
    public static func size(pixels: CGSize, maxSide: Int?) -> (width: Int, height: Int) {
        let cap = Double(min(max(maxSide ?? limit, 320), limit))
        let longer = max(pixels.width, pixels.height)
        let factor = longer > cap ? cap / longer : 1
        func even(_ value: Double) -> Int { max(2, Int((value * factor).rounded()) & ~1) }
        return (even(pixels.width), even(pixels.height))
    }

    /// The display point a pixel of the picture shows.
    public static func displayPoint(ofPixel pixel: CGPoint, picture: CGSize, display: CGSize) -> CGPoint {
        guard picture.width > 0, picture.height > 0 else { return .zero }
        return CGPoint(x: pixel.x * display.width / picture.width, y: pixel.y * display.height / picture.height)
    }

    /// Where in the picture a display point is, in pixels.
    public static func pixel(ofDisplayPoint point: CGPoint, picture: CGSize, display: CGSize) -> CGPoint {
        guard display.width > 0, display.height > 0 else { return .zero }
        return CGPoint(x: point.x * picture.width / display.width, y: point.y * picture.height / display.height)
    }
}

/// What the host does with input for a display, which differs between the
/// stage, a virtual display of Paperboat's own, and a display of the Mac.
///
/// On the stage a press on the desktop is left out (it would push every
/// window aside, and the client shows no desktop), the pointer keeps clear
/// of the bottom edge (it would call the Dock over), and the pointer goes
/// back where it was once the stage is gone. A display of the Mac's is shown
/// whole, desktop and Dock included, and is where the pointer belongs: none
/// of that applies.
public struct DisplayInputRules: Equatable {
    /// A press that lands on the desktop is left out.
    public var dropsDesktopPresses: Bool
    /// Points of the display's bottom edge the pointer stays out of.
    public var bottomMargin: Double
    /// The pointer returns to where it was before the first event.
    public var returnsPointer: Bool

    public init(dropsDesktopPresses: Bool, bottomMargin: Double, returnsPointer: Bool) {
        self.dropsDesktopPresses = dropsDesktopPresses
        self.bottomMargin = bottomMargin
        self.returnsPointer = returnsPointer
    }

    public static func stage(bottomMargin: Double) -> DisplayInputRules {
        DisplayInputRules(dropsDesktopPresses: true, bottomMargin: bottomMargin, returnsPointer: true)
    }

    public static let ownDisplay = DisplayInputRules(dropsDesktopPresses: false, bottomMargin: 0, returnsPointer: false)

    /// A point of a display (its own points, top-left origin) in the Mac's
    /// global coordinates, kept inside the display so that a stray
    /// coordinate cannot land on another one. `bounds`: the display's
    /// rectangle in global coordinates.
    public func global(_ point: CGPoint, in bounds: CGRect) -> CGPoint {
        CGPoint(x: bounds.minX + min(max(point.x, 0), max(bounds.width - 1, 0)),
                y: bounds.minY + min(max(point.y, 0), max(bounds.height - 1 - bottomMargin, 0)))
    }

    /// Whether a press at a point that is on the desktop (nothing but the
    /// wallpaper and its icons under it) is left out.
    public func leavesOut(pressOnDesktop: Bool) -> Bool {
        dropsDesktopPresses && pressOnDesktop
    }
}
