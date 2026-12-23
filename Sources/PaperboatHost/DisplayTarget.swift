import AppKit
import PaperboatKit

/// A display the host takes pictures of and posts input on: a stage, which
/// Paperboat made and has to itself, or one of this Mac's own, shown whole
/// (Entire Screen). Capture, the video pipeline and the injector work on
/// either; what differs between them is said here.
protocol DisplayTarget: AnyObject {
    var displayID: CGDirectDisplayID { get }
    /// Its rectangle in the global coordinate space events and accessibility use.
    var bounds: CGRect { get }
    /// Size in points.
    var size: CGSize { get }
    /// The size of the pictures taken of it, in pixels.
    var pixelWidth: Int { get }
    var pixelHeight: Int { get }
    /// Picture pixels per point.
    var scale: Double { get }
    /// What is left out of the input for it.
    var inputRules: DisplayInputRules { get }
    /// The bottom of its menu bar in global coordinates: a window moved by
    /// the host keeps its top below it.
    var menuBarBottom: CGFloat { get }
    /// A point of the display in the global space, kept inside the display.
    func global(_ point: CGPoint) -> CGPoint
}

extension Stage: DisplayTarget {
    var inputRules: DisplayInputRules { .stage(bottomMargin: pointerMargin) }
    var menuBarBottom: CGFloat { origin.y + visible.minY }
}
