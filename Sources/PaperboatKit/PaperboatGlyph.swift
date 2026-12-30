#if os(macOS)
import AppKit

/// The paper boat of the apps' icon (Scripts/ios-icon.swift) as a template image
/// for the menu bar: the near side and the sail, with a gap where the sail stands
/// in the boat.
public enum PaperboatGlyph {
    /// A template image `width` points wide, as tall as the boat needs.
    public static func menuBar(width: CGFloat = 22) -> NSImage {
        // The icon's 1024 space, y down: the boat from the stern to the bow, from
        // the top of the sail to the water.
        let left: CGFloat = 200, right: CGFloat = 783, top: CGFloat = 322, bottom: CGFloat = 650
        let k = width / (right - left)
        let edge = 17.4 * k, gap = 56 * k
        let size = NSSize(width: width, height: ((bottom - top) * k).rounded(.up))
        let image = NSImage(size: size, flipped: true) { rect in
            let drop = (rect.height - (bottom - top) * k) / 2
            func path(_ points: [(CGFloat, CGFloat)]) -> NSBezierPath {
                let path = NSBezierPath()
                for (i, point) in points.enumerated() {
                    let at = NSPoint(x: (point.0 - left) * k, y: (point.1 - top) * k + drop)
                    if i == 0 { path.move(to: at) } else { path.line(to: at) }
                }
                path.close()
                path.lineJoinStyle = .round
                path.lineWidth = edge
                return path
            }
            let sail = path([(473, 332), (607, 636), (346, 604)])
            let side = path([(211, 434), (429, 568), (772, 481), (678, 641), (307, 641)])
            NSColor.black.set()
            sail.fill()
            sail.stroke()
            NSGraphicsContext.current?.compositingOperation = .clear
            side.lineWidth = edge + gap
            side.stroke()
            NSGraphicsContext.current?.compositingOperation = .sourceOver
            side.lineWidth = edge
            side.fill()
            side.stroke()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Paperboat"
        return image
    }
}
#endif
