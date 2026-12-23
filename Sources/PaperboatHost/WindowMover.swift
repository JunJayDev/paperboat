import AppKit
import PaperboatKit

/// Moves a window with the pointer when the system does not, though its app
/// asked it to. `WindowDragAssist` says when; this looks at the windows and
/// does the moving, off the queue the input arrives on: a question to an app
/// can take a while, and the pointer must not wait for it.
final class WindowMover {
    private let stage: DisplayTarget
    private let queue = DispatchQueue(label: "paperboat.mover", qos: .userInteractive)

    // `queue` only.
    private var assist = WindowDragAssist()
    private var pressed: (id: CGWindowID, pid: pid_t, point: CGPoint)?
    private var window: AXWindow?

    /// Positions on their way to `queue`. Only the newest is acted on.
    private let lock = NSLock()
    private var waiting = 0

    init(stage: DisplayTarget) {
        self.stage = stage
        assist.band = 36
    }

    /// The left button went down at this point (global coordinates).
    func pressed(at point: CGPoint) {
        queue.async {
            self.window = nil
            // The front window there, whatever small thing lies over its
            // corner (the system's cover over its three buttons).
            let under = ServerWindow.onScreen().first {
                $0.layer == 0 && $0.alpha > 0.01 && $0.bounds.contains(point)
                    && ($0.bounds.width > 120 || $0.bounds.height > 40)
            }
            self.pressed = under.map { ($0.id, $0.pid, point) }
            self.assist.press(at: point, window: under?.bounds)
        }
    }

    func dragged(to point: CGPoint) {
        lock.lock()
        waiting += 1
        lock.unlock()
        queue.async {
            self.lock.lock()
            self.waiting -= 1
            let newest = self.waiting == 0
            self.lock.unlock()
            let step = self.assist.drag(to: point, time: uptime())
            if step == .check {
                self.act(self.check())
            } else if newest {
                self.act(step)
            }
        }
    }

    func released() {
        queue.async {
            self.act(self.assist.release())
            self.pressed = nil
            self.window = nil
        }
    }

    /// Has the window followed the pointer by itself, and was the press on
    /// something that takes a press?
    private func check() -> WindowDragAssist.Step {
        guard let pressed else { return assist.verdict(windowNow: nil, onControl: false) }
        let now = ServerWindow.lookup(pressed.id)?.bounds
        let role = AXWindow.role(at: pressed.point, pid: pressed.pid)
        let step = assist.verdict(windowNow: now, onControl: role.map(WindowDragAssist.takesPress) ?? false)
        if assist.isMoving {
            window = AXWindow.find(pid: pressed.pid, windowID: pressed.id)
            Log.info("drag: window \(pressed.id) does not follow the pointer (pressed on \(role ?? "nothing known")); moving it")
        }
        return step
    }

    private func act(_ step: WindowDragAssist.Step) {
        guard case .move(var origin) = step, let window else { return }
        // As when the system drags: a window's top stays below the menu bar.
        origin.y = max(origin.y, stage.menuBarBottom)
        window.setPosition(CGPoint(x: origin.x.rounded(), y: origin.y.rounded()))
    }
}
