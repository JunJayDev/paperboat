import AppKit
import PaperboatKit

/// Turns the client's mouse, scroll, gesture and key events into real events
/// on the host. Requires the Accessibility permission.
final class Injector {
    /// The display the events land on: a stage, or one of this Mac's own
    /// (Entire Screen), which differ in what is left out (`DisplayInputRules`).
    private let stage: DisplayTarget
    private let source = CGEventSource(stateID: .hidSystemState)
    /// Smallest observed (host clock − client clock). Adding it to a client
    /// timestamp gives a host timestamp that keeps the spacing between events
    /// exactly as it was on the client, free of network jitter.
    private var clockOffset = Double.infinity
    private var buttonsDown: Set<Int> = []
    /// Buttons whose press was left out, until their release.
    private var droppedPresses: Set<Int> = []
    private var keysDown: Set<UInt16> = []
    /// Where the host's pointer was before the first event moved it.
    private var pointerBefore: CGPoint?
    /// Where the last event this injector posted put the pointer.
    private var pointerAt: CGPoint?
    /// Parts of a point of scrolling not yet sent: events carry whole points.
    private var scrollLeft = CGVector.zero
    /// The last tap: where the finger was, and where the click went.
    private var lastTap: (asked: CGPoint, landed: CGPoint)?
    /// The number of the current press. A real mouse numbers each press,
    /// and the drags and the release that belong to it carry the same
    /// number; see `nextPressNumber`.
    private var pressNumber: Int64 = 0
    /// Where the last mouse event was, in stage points.
    private var lastMouse: CGPoint?

    /// Moves a window that is dragged by a title bar its app draws itself.
    private let mover: WindowMover

    /// Tells when something else moves this Mac's pointer. Nil for a display
    /// of this Mac's: there the pointer is everybody's.
    private let pointer: PointerGuard?

    /// Asked before anything that goes to the window under a point: false
    /// when that window is not one the client sees (`WindowDirector.makeWay`).
    var makeWay: ((CGPoint) -> Bool) = { _ in true }

    init(stage: DisplayTarget, pointer: PointerGuard?) {
        self.stage = stage
        self.pointer = pointer
        self.mover = WindowMover(stage: stage)
    }

    private func timestamp(_ clientTime: Double) -> CGEventTimestamp {
        let now = uptime()
        clockOffset = min(clockOffset, now - clientTime)
        return CGEventTimestamp(max(0, min(clientTime + clockOffset, now)) * 1e9)
    }

    /// The number for a new press. macOS 27 follows a press through its
    /// drags to its release by this number: a window is dragged, a title
    /// bar's or one an app moves itself, only when all of them carry one
    /// number, and one the system has not seen before. A made-up event has
    /// 0. The system counts the presses of every mouse button; the next
    /// number is one more than it has counted, and never one used here.
    private func nextPressNumber() -> Int64 {
        let counted = [CGEventType.leftMouseDown, .rightMouseDown, .otherMouseDown].reduce(Int64(0)) {
            $0 + Int64(CGEventSource.counterForEventType(.hidSystemState, eventType: $1))
        }
        return max(pressNumber, counted) + 1
    }

    /// A release comes no sooner than this after its press. With both at once
    /// the click arrives, but one in three does not bring its app to the front
    /// (11 of 17 did on macOS 27.2, 48 of 48 with this), and
    /// what is typed next goes to the app that stayed there.
    private static let shortestPress = 0.03
    private var pressedAt = -Double.infinity

    /// Before a release is posted. A tap is one message, and the network can
    /// bring a mouse's press and release together.
    private func holdPress() {
        let left = pressedAt + Self.shortestPress - uptime()
        if left > 0 { Thread.sleep(forTimeInterval: left) }
    }

    /// Call before anything that moves the pointer.
    private func rememberPointer() {
        if pointerBefore == nil {
            pointerBefore = CGEvent(source: nil)?.location
        }
    }

    func mouse(_ e: MouseEvent) {
        // A move from the client while someone else moves the pointer here
        // is the client's pointer held still by a program that shares the
        // mouse; see `PointerGuard`. A held button is someone dragging in a
        // fetched window: that goes on.
        if e.kind == .move, buttonsDown.isEmpty, pointer?.othersMoving == true {
            lastMouse = CGPoint(x: e.x, y: e.y)
            return
        }
        // A press on the desktop would push every window aside (see
        // `ServerWindow.desktop`); it is left out, and its drags and release.
        let global = stage.global(CGPoint(x: e.x, y: e.y))
        if e.kind == .down, stage.inputRules.dropsDesktopPresses, ServerWindow.desktop(at: global, margin: 6) {
            droppedPresses.insert(e.button)
            Log.info(String(format: "mouse: press at %.0f,%.0f is on the desktop; left out", global.x, global.y))
            return
        }
        if e.kind == .down, !makeWay(global) {
            droppedPresses.insert(e.button)
            return
        }
        if e.kind == .drag || e.kind == .up, droppedPresses.contains(e.button) {
            if e.kind == .up { droppedPresses.remove(e.button) }
            return
        }
        rememberPointer()
        if e.kind == .up { holdPress() }
        pointerAt = global
        let type: CGEventType
        switch (e.kind, e.button) {
        case (.move, _): type = .mouseMoved
        case (.down, 0): type = .leftMouseDown
        case (.up, 0): type = .leftMouseUp
        case (.drag, 0): type = .leftMouseDragged
        case (.down, 1): type = .rightMouseDown
        case (.up, 1): type = .rightMouseUp
        case (.drag, 1): type = .rightMouseDragged
        case (.down, _): type = .otherMouseDown
        case (.up, _): type = .otherMouseUp
        case (.drag, _): type = .otherMouseDragged
        }
        let button = CGMouseButton(rawValue: UInt32(max(0, e.button))) ?? .left
        guard let event = CGEvent(mouseEventSource: source, mouseType: type,
                                  mouseCursorPosition: stage.global(CGPoint(x: e.x, y: e.y)),
                                  mouseButton: button) else { return }
        event.flags = CGEventFlags(rawValue: e.flags)
        event.setIntegerValueField(.mouseEventClickState, value: Int64(e.clickCount))
        event.setIntegerValueField(.mouseEventButtonNumber, value: Int64(e.button))
        // How far the pointer moved since the last event. A client's event
        // may come without (one made by a test does); the way from the last
        // position is the same thing.
        var dx = e.dx, dy = e.dy
        if dx == 0, dy == 0, e.kind == .drag || e.kind == .move, let last = lastMouse {
            dx = e.x - last.x
            dy = e.y - last.y
        }
        lastMouse = CGPoint(x: e.x, y: e.y)
        event.setIntegerValueField(.mouseEventDeltaX, value: Int64(dx.rounded()))
        event.setIntegerValueField(.mouseEventDeltaY, value: Int64(dy.rounded()))
        if e.kind != .move {
            event.setDoubleValueField(.mouseEventPressure, value: e.pressure)
            // An app that draws its own title bar (every Chromium and
            // Electron app) moves its window by handing the press to the
            // system: "start dragging this window, for this press". The
            // system knows a press by its number and does nothing for one
            // numbered 0, which is what a made-up event has.
            if e.kind == .down { pressNumber = nextPressNumber() }
            event.setIntegerValueField(.mouseEventNumber, value: pressNumber)
        }
        event.timestamp = timestamp(e.time)
        event.postAsPaperboat()

        switch e.kind {
        case .down:
            buttonsDown.insert(e.button)
            pressedAt = uptime()
        case .up: buttonsDown.remove(e.button)
        default: break
        }
        if e.button == 0, let point = pointerAt {
            switch e.kind {
            case .down: mover.pressed(at: point)
            case .drag: mover.dragged(to: point)
            case .up: mover.released()
            case .move: break
            }
        }
    }

    /// What the client's window server wrote into an event when it delivered
    /// it there: the window it went to (51) and that window's owner (52, 53).
    /// They survive serialization, and this system would honour them: an
    /// event naming a window that does not exist here is delivered to nobody.
    private static let deliveryFields: [UInt32] = [51, 52, 53]

    /// Scroll and gesture events arrive as the client system's own serialized
    /// event. The location and time are rewritten, and where the client's
    /// system had delivered it is removed, so that this system decides anew.
    func raw(_ e: RawEvent) {
        guard let event = CGEvent(withDataAllocator: nil, data: e.data as CFData) else {
            Log.error("inject: unreadable raw event (\(e.data.count) bytes)")
            return
        }
        for field in Self.deliveryFields {
            if let field = CGEventField(rawValue: field) { event.setIntegerValueField(field, value: 0) }
        }
        event.location = stage.global(CGPoint(x: e.x, y: e.y))
        guard makeWay(event.location) else { return }
        event.timestamp = timestamp(e.time)
        event.postAsPaperboat()
    }

    func key(_ e: KeyEvent) {
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: e.keyCode, keyDown: e.down) else { return }
        if e.modifier { event.type = .flagsChanged }
        event.flags = CGEventFlags(rawValue: e.flags)
        if e.isRepeat { event.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        event.timestamp = timestamp(e.time)
        event.postAsPaperboat()
        if e.down { keysDown.insert(e.keyCode) } else { keysDown.remove(e.keyCode) }
    }

    // MARK: From a touch screen

    /// Scroll and gesture events are delivered to what is under the pointer,
    /// so the pointer goes there first.
    private func movePointer(to point: CGPoint, time: CGEventTimestamp) {
        rememberPointer()
        guard point != pointerAt else { return }
        pointerAt = point
        guard let event = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point,
                                  mouseButton: .left) else { return }
        event.timestamp = time
        event.postAsPaperboat()
    }

    /// A step of scrolling by fingers on glass, as the event a trackpad
    /// would have produced: continuous, in points, with its place in the
    /// gesture, so that lists rubber-band and coast as they do on a Mac.
    func scroll(_ e: ScrollEvent) {
        guard makeWay(stage.global(CGPoint(x: e.x, y: e.y))) else { return }
        let time = timestamp(e.time)
        movePointer(to: stage.global(CGPoint(x: e.x, y: e.y)), time: time)
        if e.phase == .began { scrollLeft = .zero }
        scrollLeft.dx += e.dx
        scrollLeft.dy += e.dy
        let dx = scrollLeft.dx.rounded(.towardZero), dy = scrollLeft.dy.rounded(.towardZero)
        scrollLeft.dx -= dx
        scrollLeft.dy -= dy
        guard let event = TouchEvents.scroll(e.phase, dx: Int32(dx), dy: Int32(dy), source: source) else { return }
        // A new event is made at wherever the pointer is known to be, and the
        // move just posted may not have got there yet: without this the first
        // step of a scroll goes to what the pointer was over before.
        event.location = stage.global(CGPoint(x: e.x, y: e.y))
        event.flags = CGEventFlags(rawValue: e.flags)
        event.timestamp = time
        event.postAsPaperboat()
    }

    /// A pinch for the app under the pointer.
    func magnify(_ e: MagnifyEvent) {
        guard makeWay(stage.global(CGPoint(x: e.x, y: e.y))) else { return }
        let time = timestamp(e.time)
        movePointer(to: stage.global(CGPoint(x: e.x, y: e.y)), time: time)
        guard let event = TouchEvents.magnify(e.phase, by: e.magnification) else { return }
        event.location = stage.global(CGPoint(x: e.x, y: e.y))
        event.timestamp = time
        event.postAsPaperboat()
    }

    /// A finger's click. A finger is far less exact than a pointer, so when
    /// it came down on nothing that takes a click, the click goes to the
    /// control next to it, if one is within reach.
    func tap(_ e: TapEvent) {
        rememberPointer()
        let asked = stage.global(CGPoint(x: e.x, y: e.y))
        guard makeWay(asked) else { return }
        var point = asked
        if e.button == 0, e.reach > 0 {
            if e.clickCount > 1, let lastTap, hypot(lastTap.asked.x - asked.x, lastTap.asked.y - asked.y) <= e.reach * 2 {
                // The second tap of a double tap belongs where the first went.
                point = lastTap.landed
            } else {
                point = TouchTargets.landing(for: asked, reach: e.reach, inside: stage.bounds)
                lastTap = (asked, point)
                if point != asked {
                    Log.info(String(format: "tap: %.0f,%.0f lands on the control at %.0f,%.0f",
                                    asked.x, asked.y, point.x, point.y))
                }
            }
        }
        guard !(stage.inputRules.dropsDesktopPresses && ServerWindow.desktop(at: point)) else {
            Log.info(String(format: "tap: %.0f,%.0f is on the desktop; left out", point.x, point.y))
            return
        }
        let time = timestamp(e.time)
        movePointer(to: point, time: time)
        let right = e.button == 1
        for type in right ? [CGEventType.rightMouseDown, .rightMouseUp] : [.leftMouseDown, .leftMouseUp] {
            let press = type == .leftMouseDown || type == .rightMouseDown
            if !press { holdPress() }
            guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point,
                                      mouseButton: right ? .right : .left) else { continue }
            event.flags = CGEventFlags(rawValue: e.flags)
            event.setIntegerValueField(.mouseEventClickState, value: Int64(e.clickCount))
            event.setIntegerValueField(.mouseEventButtonNumber, value: Int64(e.button))
            if press { event.setDoubleValueField(.mouseEventPressure, value: 1) }
            // The release's own time is this Mac's, not the client's: `timestamp`
            // would take it for the client's clock.
            event.timestamp = press ? time : max(time, CGEventTimestamp(uptime() * 1e9))
            event.postAsPaperboat()
            if press { pressedAt = uptime() }
        }
    }

    /// Types text as it is. The characters travel inside the key events, so
    /// neither the host's keyboard layout nor its input method has a say;
    /// only line breaks and tabs go as the keys they are.
    func text(_ text: String) {
        func type(_ piece: String) {
            for chunk in TypedText.pieces(of: piece, limit: 20) {
                for down in [true, false] {
                    TouchEvents.text(chunk, down: down, source: source)?.postAsPaperboat()
                }
            }
        }
        func press(_ code: UInt16) {
            for down in [true, false] {
                guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { continue }
                event.flags = []
                event.postAsPaperboat()
            }
        }
        var piece = ""
        for character in text {
            switch character {
            case "\n", "\r", "\r\n", "\t":
                type(piece)
                piece = ""
                press(character == "\t" ? MacKey.tab : MacKey.returnKey)
            default:
                piece.append(character)
            }
        }
        type(piece)
    }

    /// Leaves the host as it was found: lets go of anything still held, so a
    /// dropped connection cannot leave a button stuck down, and returns the
    /// pointer to where it was before the session moved it onto the stage.
    func releaseAll() {
        if !buttonsDown.isEmpty, let location = CGEvent(source: nil)?.location {
            for button in buttonsDown {
                let type: CGEventType = button == 0 ? .leftMouseUp : button == 1 ? .rightMouseUp : .otherMouseUp
                CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: location,
                        mouseButton: CGMouseButton(rawValue: UInt32(button)) ?? .left)?.postAsPaperboat()
            }
            buttonsDown.removeAll()
        }
        droppedPresses.removeAll()
        for code in keysDown {
            CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false)?.postAsPaperboat()
        }
        keysDown.removeAll()
        if let pointerBefore {
            // On a display of this Mac's the pointer stays where it was put.
            if stage.inputRules.returnsPointer { CGWarpMouseCursorPosition(pointerBefore) }
            self.pointerBefore = nil
        }
    }
}
