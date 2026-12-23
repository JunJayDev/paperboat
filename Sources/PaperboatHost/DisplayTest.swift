import AppKit
import CoreImage
import PaperboatKit
import UniformTypeIdentifiers

/// `--display-test <folder>`: Entire Screen's capture and input on a real
/// host, without a picture of anything the Mac's user has on screen.
///
/// It makes a virtual display with nothing on it, moves Paperboat Probe's
/// window there, and runs against that display, and that display only,
/// exactly what a device looking at one of the Mac's own displays gets: the
/// whole-display capture (`Capture.Content.wholeDisplay`) and the injector
/// with the rules of a display of the Mac's (`OwnDisplay`). It clicks the
/// Probe's button, types into its editor, writes a picture from before and
/// one from after into the folder with a `result.json`, puts the Probe's
/// window and the pointer back where they were, and quits.
///
/// It takes no display to run against, and refuses any it did not make
/// (`guarded`): the Mac's own displays show the user's work, which is never
/// captured here. Nothing is typed unless the Probe is the app in front.
/// Nothing else of the host runs (no listener, no menu bar item).
///
/// Needs Paperboat Probe open, and the Screen Recording and Accessibility
/// permissions of the installed app; without them it says so and quits.
final class DisplayTest {
    private let folder: URL
    private var stage: Stage?
    private var capture: Capture?
    private var result: [String: Any] = [:]
    private var problems: [String] = []
    private let lock = NSLock()
    private var latest: CVPixelBuffer?
    private var frames = 0
    /// Where the Probe's window and the pointer were, to put them back.
    private var probe: (pid: pid_t, id: CGWindowID, window: AXWindow, home: CGRect)?
    private var pointerBefore: CGPoint?

    private static var running: DisplayTest?

    static func run(into folder: URL) {
        let test = DisplayTest(folder: folder)
        running = test
        test.start()
    }

    private init(folder: URL) {
        self.folder = folder
    }

    // MARK: The display it may touch

    /// The display to run against, only if this process made it: one of
    /// Paperboat's virtual displays, the one just created, not the main
    /// one, and not lying over any display of the Mac's own.
    private func guarded(_ stage: Stage) -> OwnDisplay? {
        let id = stage.displayID
        let own = OwnDisplays.ids().map(CGDisplayBounds)
        guard CGDisplayVendorNumber(id) == Stage.vendorID, Stage.paperboatDisplays().contains(id), id != CGMainDisplayID(),
              !OwnDisplays.ids().contains(id), !own.contains(where: { $0.intersects(CGDisplayBounds(id)) }) else { return nil }
        return OwnDisplay(id: id, maxSide: nil)
    }

    // MARK: Steps

    private func start() {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard CGPreflightScreenCaptureAccess(), AXIsProcessTrusted() else {
            return finish("This copy of Paperboat Host lacks Screen Recording or Accessibility; run the installed one.", code: 3)
        }
        // Asked of the app: the window server also lists windows of AppKit's own.
        guard let pid = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier?.hasSuffix(".probe") == true })?.processIdentifier,
              let window = AXWindow.windows(of: pid).first(where: { $0.title == "Paperboat Probe" }),
              let id = window.windowID, let home = window.frame else {
            return finish("Paperboat Probe has no window open.", code: 2)
        }
        probe = (pid, id, window, home)
        pointerBefore = CGEvent(source: nil)?.location
        Log.info("display-test: displays before: \(Stage.describeDisplays())")
        Stage.create(visibleSize: CGSize(width: 1280, height: 800), scale: 2, refreshRate: 60) { [weak self] stage in
            guard let self else { return }
            guard let stage else { return self.finish("The virtual display could not be made, or its capture returned another display.", code: 1) }
            self.stage = stage
            guard let display = self.guarded(stage) else { return self.finish("Refused: display \(stage.displayID) is not one this test made.", code: 4) }
            self.result["display"] = ["id": display.displayID, "points": [display.size.width, display.size.height],
                                      "pixels": [display.pixelWidth, display.pixelHeight]]
            Log.info("display-test: made display \(display.displayID) at \(display.bounds); displays: \(Stage.describeDisplays())")
            self.moveProbe(onto: display)
        }
    }

    private func moveProbe(onto display: OwnDisplay) {
        guard let probe else { return }
        let bounds = display.bounds
        let wanted = CGRect(x: bounds.minX + 80, y: display.menuBarBottom + 40, width: min(probe.home.width, bounds.width - 160),
                            height: min(probe.home.height, bounds.height - 160))
        probe.window.setFrame(wanted)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            guard let now = ServerWindow.lookup(probe.id)?.bounds, bounds.contains(CGPoint(x: now.midX, y: now.midY)) else {
                return self.finish("The Probe's window did not move onto the test display.", code: 1)
            }
            self.result["probeWindow"] = [now.minX - bounds.minX, now.minY - bounds.minY, now.width, now.height]
            self.startCapture(of: display)
        }
    }

    private func startCapture(of display: OwnDisplay) {
        // What a device gets: the whole display, pointer included.
        let capture = Capture(stage: display, fps: 30, content: .wholeDisplay(pointer: true))
        capture.onFrame = { [weak self] buffer, _ in
            guard let self else { return }
            self.lock.withLock {
                self.latest = buffer
                self.frames += 1
            }
        }
        self.capture = capture
        capture.start { [weak self] error in
            DispatchQueue.main.async {
                guard let self else { return }
                if let error { return self.finish("The capture did not start: \(error)", code: 1) }
                // The first picture comes within a moment of the start.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.act(on: display) }
            }
        }
    }

    private func act(on display: OwnDisplay) {
        guard let probe, write("1-before.png") else { return finish("No picture came from the test display.", code: 1) }
        let events = Self.logs.appendingPathComponent("probe-events.jsonl")
        let eventsBefore = (try? Data(contentsOf: events))?.count ?? 0
        let injector = Injector(stage: display, pointer: nil)
        let origin = display.bounds.origin
        func tap(_ global: CGRect) {
            injector.tap(TapEvent(x: global.midX - origin.x, y: global.midY - origin.y, button: 0, clickCount: 1, reach: 0, time: uptime()))
        }
        let app = AXUIElementCreateApplication(probe.pid)
        guard let button = Self.find(in: app, role: kAXButtonRole, title: "Click me"),
              let editor = Self.find(in: app, role: kAXTextAreaRole, editable: true),
              display.bounds.contains(button), display.bounds.contains(editor) else {
            return finish("The Probe's button and editor were not found on the test display.", code: 1)
        }
        tap(button)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            tap(editor)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                let word = "paperboat display test \(Int.random(in: 1000...9999))"
                // Typing goes to whatever is in front: only to the Probe.
                let inFront = NSWorkspace.shared.frontmostApplication?.processIdentifier == probe.pid
                if inFront { injector.text(word) } else { self.problems.append("The Probe did not come to the front; nothing was typed.") }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                    injector.releaseAll()
                    _ = self.write("2-after.png")
                    let added = (try? Data(contentsOf: events)).map { $0.dropFirst(eventsBefore) } ?? Data()
                    let lines = String(decoding: added, as: UTF8.self).split(separator: "\n")
                    let clicked = lines.contains { $0.contains("\"buttonAction\"") }
                    let typed = (try? String(contentsOf: Self.logs.appendingPathComponent("probe-text.txt"), encoding: .utf8))?.contains(word) ?? false
                    self.result["clicked"] = clicked
                    self.result["typed"] = typed
                    self.result["probeEvents"] = lines.count
                    if !clicked { self.problems.append("The click did not reach the Probe's button.") }
                    if inFront, !typed { self.problems.append("The text did not reach the Probe's editor.") }
                    self.finish(nil, code: self.problems.isEmpty ? 0 : 1)
                }
            }
        }
    }

    // MARK: Leaving everything as it was

    private func finish(_ problem: String?, code: Int32) {
        if let problem { problems.append(problem) }
        capture?.stop()
        capture = nil
        if let probe { probe.window.setFrame(probe.home) }
        result["frames"] = lock.withLock { frames }
        result["problems"] = problems
        result["ok"] = problems.isEmpty
        if let data = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: folder.appendingPathComponent("result.json"))
        }
        problems.forEach { Log.error("display-test: \($0)") }
        Log.info("display-test: \(problems.isEmpty ? "passed" : "failed"), \(result["frames"] ?? 0) pictures")
        // The window first, then the display it was on.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            self.stage?.destroy()
            self.stage = nil
            if let pointerBefore = self.pointerBefore { CGWarpMouseCursorPosition(pointerBefore) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                Log.info("display-test: displays after: \(Stage.describeDisplays())")
                Log.flush()
                exit(code)
            }
        }
    }

    // MARK: Pictures and the Probe

    private static let logs = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Paperboat")

    /// The newest picture of the test display, as a PNG in the folder.
    private func write(_ name: String) -> Bool {
        guard let buffer = lock.withLock({ latest }),
              let image = CIContext().createCGImage(CIImage(cvPixelBuffer: buffer), from: CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(buffer),
                                                                                                 height: CVPixelBufferGetHeight(buffer))),
              let destination = CGImageDestinationCreateWithURL(folder.appendingPathComponent(name) as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { return false }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return false }
        var pictures = result["pictures"] as? [String] ?? []
        pictures.append(name)
        result["pictures"] = pictures
        return true
    }

    /// The frame (global coordinates) of the first element of the Probe
    /// with this role, and this title or editable.
    private static func find(in element: AXUIElement, role: String, title: String? = nil, editable: Bool = false, depth: Int = 0) -> CGRect? {
        func value<T>(_ name: String) -> T? {
            var raw: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, name as CFString, &raw) == .success else { return nil }
            return raw as? T
        }
        if value(kAXRoleAttribute) == role {
            var settable = DarwinBoolean(false)
            AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable)
            let titled = title == nil || value(kAXTitleAttribute) == title
            if titled, !editable || settable.boolValue, let position: AXValue = value(kAXPositionAttribute), let size: AXValue = value(kAXSizeAttribute) {
                var origin = CGPoint.zero, extent = CGSize.zero
                AXValueGetValue(position, .cgPoint, &origin)
                AXValueGetValue(size, .cgSize, &extent)
                if extent.width > 4, extent.height > 4 { return CGRect(origin: origin, size: extent) }
            }
        }
        guard depth < 12, let children: [AXUIElement] = value(kAXChildrenAttribute) else { return nil }
        for child in children {
            if let found = find(in: child, role: role, title: title, editable: editable, depth: depth + 1) { return found }
        }
        return nil
    }
}
