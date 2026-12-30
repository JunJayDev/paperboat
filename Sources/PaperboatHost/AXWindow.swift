import AppKit
import ApplicationServices
import PaperboatKit
import PaperboatPrivate

/// A window as the accessibility API sees it: the only public way to move,
/// resize, raise or un-minimize another app's window.
struct AXWindow {
    let element: AXUIElement
    let pid: pid_t

    static func windows(of pid: pid_t) -> [AXWindow] {
        let app = AXUIElementCreateApplication(pid)
        // An app that is busy or hung must not stall the host.
        AXUIElementSetMessagingTimeout(app, 0.4)
        guard let elements: [AXUIElement] = attribute(app, kAXWindowsAttribute) else { return [] }
        return elements.map { AXWindow(element: $0, pid: pid) }
    }

    /// A window as the list for a device needs it.
    struct Facts {
        var id: CGWindowID
        var title: String
        var frame: CGRect
        var minimized: Bool
    }

    /// The windows of an app that can be fetched (as `WindowDirector.fetchable`
    /// has them), or nil when the app did not answer all of it: some windows
    /// missing would look like windows closed. Nobody waits for this, so a
    /// slow app gets the time it needs.
    static func facts(of pid: pid_t, patience: Float = 5) -> [Facts]? {
        var silent = false
        func value<T>(_ element: AXUIElement, _ name: String) -> T? {
            guard !silent else { return nil }
            var value: CFTypeRef?
            let result = AXUIElementCopyAttributeValue(element, name as CFString, &value)
            // Too busy to answer, or failing at the list: not an app without
            // windows.
            if result == .cannotComplete || (result == .failure && name == kAXWindowsAttribute) { silent = true }
            return result == .success ? value as? T : nil
        }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, patience)
        let elements: [AXUIElement] = value(app, kAXWindowsAttribute) ?? []
        let facts = elements.compactMap { element -> Facts? in
            AXUIElementSetMessagingTimeout(element, patience)
            guard !silent else { return nil }
            var id: CGWindowID = 0
            let known = _AXUIElementGetWindow(element, &id)
            if known == .cannotComplete { silent = true }
            guard known == .success, id != 0,
                  let subrole: String = value(element, kAXSubroleAttribute),
                  subrole == kAXStandardWindowSubrole as String || subrole == kAXDialogSubrole as String,
                  let place: AXValue = value(element, kAXPositionAttribute),
                  let extent: AXValue = value(element, kAXSizeAttribute) else { return nil }
            var origin = CGPoint.zero, size = CGSize.zero
            guard AXValueGetValue(place, .cgPoint, &origin), AXValueGetValue(extent, .cgSize, &size),
                  size.width >= StandInWindows.least.width, size.height >= StandInWindows.least.height else { return nil }
            let title: String? = value(element, kAXTitleAttribute)
            let minimized: NSNumber? = value(element, kAXMinimizedAttribute)
            return Facts(id: id, title: title ?? "", frame: CGRect(origin: origin, size: size), minimized: minimized?.boolValue ?? false)
        }
        return silent ? nil : facts
    }

    /// Whether the app answers a question about its windows within `seconds`.
    static func answers(_ pid: pid_t, within seconds: Float) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, seconds)
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) != .cannotComplete
    }

    static func find(pid: pid_t, windowID: CGWindowID) -> AXWindow? {
        windows(of: pid).first { $0.windowID == windowID }
    }

    /// How long this window's app may take over each request; the system's
    /// own limit is six seconds.
    func limitWait(_ seconds: Float) { AXUIElementSetMessagingTimeout(element, seconds) }

    var windowID: CGWindowID? {
        var id: CGWindowID = 0
        return _AXUIElementGetWindow(element, &id) == .success && id != 0 ? id : nil
    }

    var title: String { Self.attribute(element, kAXTitleAttribute) ?? "" }
    var subrole: String { Self.attribute(element, kAXSubroleAttribute) ?? "" }

    var isMinimized: Bool {
        (Self.attribute(element, kAXMinimizedAttribute) as NSNumber?)?.boolValue ?? false
    }

    var isFullScreen: Bool {
        (Self.attribute(element, "AXFullScreen") as NSNumber?)?.boolValue ?? false
    }

    /// Top-left corner in global coordinates.
    var position: CGPoint? {
        guard let value: AXValue = Self.attribute(element, kAXPositionAttribute) else { return nil }
        var point = CGPoint.zero
        return AXValueGetValue(value, .cgPoint, &point) ? point : nil
    }

    var size: CGSize? {
        guard let value: AXValue = Self.attribute(element, kAXSizeAttribute) else { return nil }
        var size = CGSize.zero
        return AXValueGetValue(value, .cgSize, &size) ? size : nil
    }

    var frame: CGRect? {
        guard let position, let size else { return nil }
        return CGRect(origin: position, size: size)
    }

    /// The close button's rectangle, measured from the window's top-left
    /// corner. Nil for a window without one.
    var closeButton: CGRect? {
        guard let element: AXUIElement = Self.attribute(element, kAXCloseButtonAttribute),
              let origin = position else { return nil }
        let button = AXWindow(element: element, pid: pid)
        guard let corner = button.position, let size = button.size, size.width > 0, size.height > 0 else { return nil }
        return CGRect(x: corner.x - origin.x, y: corner.y - origin.y, width: size.width, height: size.height)
    }

    /// What kind of thing an app says is at a point of the screen ("AXButton",
    /// "AXGroup", …); nil when it does not say in time.
    static func role(at point: CGPoint, pid: pid_t) -> String? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var found: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &found) == .success,
              let found else { return nil }
        return attribute(found, kAXRoleAttribute)
    }

    @discardableResult
    func setPosition(_ point: CGPoint) -> Bool {
        var point = point
        guard let value = AXValueCreate(.cgPoint, &point) else { return false }
        return AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value) == .success
    }

    @discardableResult
    func setSize(_ size: CGSize) -> Bool {
        var size = size
        guard let value = AXValueCreate(.cgSize, &size) else { return false }
        return AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, value) == .success
    }

    /// Moves and resizes. The size a window accepts depends on the display it
    /// is on, so the position goes first, then the size, then the position
    /// again in case the resize shifted it.
    /// Size, place, and both again. A window larger than the display it
    /// is going to is cut down by the system as it arrives and then may not
    /// take the size asked for, so it is given that size before it leaves;
    /// one going to a larger display can only grow once it is there.
    func setFrame(_ frame: CGRect) {
        setSize(frame.size)
        setPosition(frame.origin)
        setSize(frame.size)
        setPosition(frame.origin)
    }

    func setMinimized(_ minimized: Bool) {
        AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString, minimized as CFBoolean)
    }

    /// Brings the window in front of its app's other windows and makes the app
    /// the one receiving keys.
    func focus() {
        AXUIElementPerformAction(element, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(element, kAXMainAttribute as CFString, kCFBooleanTrue)
        NSRunningApplication(processIdentifier: pid)?.activate()
    }

    private static func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? T
    }
}

/// Window server facts about on-screen windows, straight from the window list.
struct ServerWindow {
    let id: CGWindowID
    let pid: pid_t
    let layer: Int
    /// Global coordinates, top-left origin.
    let bounds: CGRect
    let alpha: Double
    let title: String
    let owner: String

    /// Every on-screen window, front to back.
    static func onScreen() -> [ServerWindow] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return [] }
        return list.compactMap(ServerWindow.init(info:))
    }

    /// Whether a click at `point` (global) would land on the desktop: no
    /// window there, nor within `margin` points of one (a window's edge can
    /// be taken a little outside it). The pointer's own window does not
    /// count. A click on the wallpaper makes macOS 14 and later push every
    /// window aside to show the desktop, which it does unless turned off.
    static func desktop(at point: CGPoint, margin: CGFloat = 0) -> Bool {
        let cursor = Int(CGWindowLevelForKey(.cursorWindow))
        return !onScreen().contains { window in
            window.layer >= 0 && window.layer < cursor && window.alpha > 0.01
                && window.bounds.insetBy(dx: -margin, dy: -margin).contains(point)
        }
    }

    /// Every window, on screen or not: a hidden app's, a minimized one,
    /// another Space's.
    static func all() -> [ServerWindow] {
        guard let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return [] }
        return list.compactMap(ServerWindow.init(info:))
    }

    static func lookup(_ id: CGWindowID) -> ServerWindow? {
        guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]] else { return nil }
        return list.first.flatMap(ServerWindow.init(info:))
    }

    private init?(info: [String: Any]) {
        guard let id = info[kCGWindowNumber as String] as? Int,
              let pid = info[kCGWindowOwnerPID as String] as? Int,
              let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: boundsDict) else { return nil }
        self.id = CGWindowID(id)
        self.pid = pid_t(pid)
        self.layer = info[kCGWindowLayer as String] as? Int ?? 0
        self.bounds = bounds
        self.alpha = info[kCGWindowAlpha as String] as? Double ?? 1
        self.title = info[kCGWindowName as String] as? String ?? ""
        self.owner = info[kCGWindowOwnerName as String] as? String ?? ""
    }
}
