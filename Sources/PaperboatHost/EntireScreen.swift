import AppKit
import PaperboatKit

// Entire Screen: one of this Mac's own displays shown live to a device and
// controlled from it. The display is captured as it is and input lands
// where the device points; no window is moved, no display made, and none of
// what exists only because a stage is Paperboat's own runs here: no
// DockKeeper, no windows sent home, no press left out for being on the
// desktop, no layout, and the pointer stays where the device left it.

/// One of this Mac's own displays, as the capture and the injector see it.
final class OwnDisplay: DisplayTarget {
    let displayID: CGDirectDisplayID
    /// The size it had when the pictures began, in points and in pixels: a
    /// display that changes is shown anew (`EntireScreenHost.displaysChanged`).
    let size: CGSize
    let nativePixels: CGSize
    let pixelWidth: Int
    let pixelHeight: Int
    let inputRules = DisplayInputRules.ownDisplay

    init(id: CGDirectDisplayID, maxSide: Int?) {
        displayID = id
        size = CGDisplayBounds(id).size
        nativePixels = OwnDisplays.pixels(of: id)
        (pixelWidth, pixelHeight) = EntireScreenPicture.size(pixels: nativePixels, maxSide: maxSide)
    }

    var bounds: CGRect { CGDisplayBounds(displayID) }
    var scale: Double { size.width > 0 ? Double(pixelWidth) / size.width : 1 }

    var menuBarBottom: CGFloat {
        let screen = NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID
        }
        guard let screen else { return bounds.minY }
        return bounds.minY + (screen.frame.maxY - screen.visibleFrame.maxY)
    }

    func global(_ point: CGPoint) -> CGPoint { inputRules.global(point, in: bounds) }
}

/// This Mac's own displays: those that are not Paperboat's stages.
enum OwnDisplays {
    /// Those online that mirror no other, the main one first. Online, not
    /// active: a display that is off is no longer active, and is still the
    /// display to show once it is on again.
    static func ids() -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        CGGetOnlineDisplayList(16, &ids, &count)
        let own = ids.prefix(Int(count)).filter {
            CGDisplayVendorNumber($0) != Stage.vendorID && CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay
        }
        let main = CGMainDisplayID()
        return own.filter { $0 == main } + own.filter { $0 != main }
    }

    static func pixels(of id: CGDirectDisplayID) -> CGSize {
        if let mode = CGDisplayCopyDisplayMode(id) { return CGSize(width: mode.pixelWidth, height: mode.pixelHeight) }
        return CGSize(width: CGDisplayPixelsWide(id), height: CGDisplayPixelsHigh(id))
    }

    /// How often it refreshes; 60 when it does not say.
    static func refreshRate(of id: CGDirectDisplayID) -> Double {
        let rate = CGDisplayCopyDisplayMode(id)?.refreshRate ?? 0
        return rate > 1 ? rate : 60
    }

    /// Main queue (the names come from AppKit).
    static func list() -> [HostDisplay] {
        let own = ids()
        let main = own.contains(CGMainDisplayID()) ? CGMainDisplayID() : own.first
        return HostDisplay.mainFirst(own.map { describe($0, main: $0 == main) })
    }

    static func describe(_ id: CGDirectDisplayID, main: Bool) -> HostDisplay {
        let bounds = CGDisplayBounds(id), pixels = pixels(of: id)
        let screen = NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
        }
        let name = screen?.localizedName ?? (CGDisplayIsBuiltin(id) != 0 ? "Built-in Display" : "Display")
        return HostDisplay(id: id, name: name, width: bounds.width, height: bounds.height,
                           scale: bounds.width > 0 ? pixels.width / bounds.width : 1, main: main)
    }

    /// Whether the Mac shows its login window over everything, or another
    /// user has the screen: the session says so itself.
    static var locked: Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        if session["CGSSessionScreenIsLocked"] as? Bool == true { return true }
        return session[kCGSessionOnConsoleKey as String] as? Bool == false
    }

    /// How a display is for someone who wants to look at it.
    static func state(of id: CGDirectDisplayID) -> EntireScreenInfo.State {
        if CGDisplayIsAsleep(id) != 0 { return .asleep }
        if locked { return .locked }
        return .live
    }
}

/// Shows one of this Mac's own displays to one client: the capture and the
/// encoder a fetched window has (`VideoPipeline`), the same injector, and a
/// watch on what can happen to a display (off, locked, changed, unplugged).
/// One per session; everything on the main queue but what says otherwise.
final class EntireScreenHost {
    private let connection: PaperboatConnection
    /// The session's queue: `injector`, `video` and `limits` live there.
    private let queue: DispatchQueue
    /// The device's name, for the log.
    var label: () -> String = { "" }

    private struct Feed {
        let display: OwnDisplay
        let video: VideoPipeline
        let injector: Injector
    }
    /// Set and cleared on `queue` (from the main queue, synchronously).
    private var feed: Feed?
    /// Whether what the client sends is posted: only while its user sees
    /// the display (`EntireScreenInfo.takesInput`). On `queue`.
    private var takesInput = false
    /// The client's caps on pictures. On `queue`.
    private var limits = VideoLimits()

    /// What the client asked for last; nil while it does not look.
    private var request: EntireScreenRequest?
    /// The display its pictures are of, or were until the capture ended.
    private var shown: CGDirectDisplayID?
    private var sent: EntireScreenInfo?
    private var state = EntireScreenInfo.State.live
    private var watch: Timer?
    private var observer: NSObjectProtocol?
    private var settle: Timer?
    /// Bumped at every start and stop: an answer of an earlier capture is
    /// not taken for one of this.
    private var generation = 0

    /// The pictures began or ended: the session starts or stops what goes
    /// with them (the pointer's shape, the clipboard).
    var onRunning: ((Bool) -> Void)?

    init(connection: PaperboatConnection, queue: DispatchQueue) {
        self.connection = connection
        self.queue = queue
    }

    /// The client looks at a display now.
    var running: Bool { request != nil }

    /// Session queue. Where the client's input goes while it looks at a
    /// display that is on and unlocked; nil otherwise.
    var injector: Injector? { takesInput ? feed?.injector : nil }
    /// Session queue.
    var video: VideoPipeline? { feed?.video }
    /// Session queue. The display shown, for a drop of files.
    var display: DisplayTarget? { takesInput ? feed?.display : nil }

    /// Session queue.
    func limit(_ limits: VideoLimits) {
        self.limits = limits
        feed?.video.limit(limits)
    }

    // MARK: Starting and stopping

    /// Shows the display asked for, another one, or the same with or
    /// without the pointer.
    func show(_ request: EntireScreenRequest) {
        let before = self.request
        self.request = request
        if before == nil {
            observer = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
            ) { [weak self] _ in self?.displaysChangedSoon() }
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.check() }
            RunLoop.main.add(timer, forMode: .common)
            watch = timer
            onRunning?(true)
        }
        guard let chosen = HostDisplay.choose(request.display, among: OwnDisplays.list()) else {
            Log.error("screen view: this Mac has no display of its own to show")
            return end()
        }
        // The same display at the same size: only the pointer may differ.
        if let current = queue.sync(execute: { feed }), same(current.display, as: chosen), before?.maxSide == request.maxSide {
            current.video.showPointer(request.pointer)
            return tell(force: true)
        }
        start(chosen, request)
    }

    private func same(_ display: OwnDisplay, as chosen: HostDisplay) -> Bool {
        display.displayID == chosen.id && display.size == chosen.size && display.nativePixels == OwnDisplays.pixels(of: chosen.id)
    }

    private func start(_ chosen: HostDisplay, _ request: EntireScreenRequest) {
        stopFeed()
        let generation = generation
        shown = chosen.id
        state = OwnDisplays.state(of: chosen.id)
        // A display that is off has no picture to take; its capture starts
        // when it is on again (`check`).
        guard state != .asleep else {
            Log.info("screen view: \(label()) looks at \(chosen.name) (\(chosen.id)), which is off")
            return tell(force: true)
        }
        let display = OwnDisplay(id: chosen.id, maxSide: request.maxSide)
        let wanted = min(max((request.refreshRate ?? 60).rounded(), 30), 120)
        let fps = Int(min(wanted, OwnDisplays.refreshRate(of: chosen.id).rounded()))
        Log.info("screen view: \(label()) looks at \(chosen.name) (\(chosen.id)), \(Int(display.size.width))x\(Int(display.size.height)) points, pictures \(display.pixelWidth)x\(display.pixelHeight) at up to \(fps) a second, pointer \(request.pointer ? "in the picture" : "drawn by the device")")
        let video = VideoPipeline(stage: display, director: nil, connection: connection, fps: fps, bitrate: 40_000_000,
                                  content: .wholeDisplay(pointer: request.pointer))
        video.onCaptureStopped = { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.generation == generation, self.request != nil else { return }
                self.captureEnded()
            }
        }
        let feed = Feed(display: display, video: video, injector: Injector(stage: display, pointer: nil))
        let live = state == .live
        queue.sync {
            self.feed = feed
            self.takesInput = live
            video.limit(self.limits)
        }
        // Before the first picture, so that the client knows its size.
        tell(force: true)
        video.start { [weak self] error in
            guard let error else { return }
            Log.error("screen view: the capture did not start: \(error)")
            DispatchQueue.main.async {
                guard let self, self.generation == generation, self.request != nil else { return }
                self.captureEnded()
            }
        }
    }

    /// The client stopped looking, fetched a window, or is gone.
    func stop() {
        guard request != nil else { return }
        Log.info("screen view: \(label()) no longer looks at the display")
        request = nil
        shown = nil
        sent = nil
        watch?.invalidate()
        watch = nil
        settle?.invalidate()
        settle = nil
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        stopFeed()
        onRunning?(false)
    }

    private func stopFeed() {
        generation += 1
        let old = queue.sync { () -> Feed? in
            defer {
                feed = nil
                takesInput = false
            }
            return feed
        }
        guard let old else { return }
        // Whatever the device held down is let go; the pointer stays.
        old.injector.releaseAll()
        old.video.stop()
    }

    /// The capture ended by itself (stopped by the system or from its menu
    /// bar item, the display went off or away) or never began. A display
    /// that is gone gives way to another; one that is off or locked is said
    /// to be; otherwise no picture can be taken, and the client may ask again.
    private func captureEnded() {
        guard let request else { return }
        stopFeed()
        let displays = OwnDisplays.list()
        guard let chosen = HostDisplay.choose(request.display, among: displays) else { return end() }
        if chosen.id != shown { return start(chosen, request) }
        let now = OwnDisplays.state(of: chosen.id)
        state = now == .live ? .failed : now
        tell(force: true)
    }

    /// The Mac has nothing left to show: told once, then over.
    private func end() {
        connection.send(HostMessage.entireScreen(EntireScreenInfo(state: .ended, display: nil, displays: [])))
        stop()
    }

    // MARK: What can happen to a display

    /// Once a second: off, on again, locked, unlocked.
    private func check() {
        guard let request, state != .failed, let shown else { return }
        let now = OwnDisplays.state(of: shown)
        guard now != state else { return }
        Log.info("screen view: the display is \(now.rawValue) (was \(state.rawValue))")
        state = now
        let current = queue.sync { () -> Feed? in
            takesInput = now == .live && feed != nil
            return feed
        }
        guard let current else {
            // Its capture ended while nobody could look, or never began.
            if now != .asleep, let chosen = OwnDisplays.list().first(where: { $0.id == shown }) { return start(chosen, request) }
            return tell(force: true)
        }
        tell(force: true)
        // Whatever it missed while nobody could look: a picture that needs
        // no predecessor.
        if now == .live { current.video.requestKeyframe() } else { current.injector.releaseAll() }
    }

    /// Displays change in several steps (a stage coming up for another
    /// device changes them too); looked at once they have come to rest.
    private func displaysChangedSoon() {
        settle?.invalidate()
        settle = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: false) { [weak self] _ in self?.displaysChanged() }
    }

    /// The display shown changed its size or sharpness, or is gone: the
    /// pictures start again from what is there now (another display when
    /// that one went), and the client is told. A display that only moved
    /// in the arrangement, or another one's change, restarts nothing.
    private func displaysChanged() {
        guard let request, state != .failed else { return }
        guard let chosen = HostDisplay.choose(request.display, among: OwnDisplays.list()) else { return end() }
        if let current = queue.sync(execute: { feed }), same(current.display, as: chosen) { return tell(force: false) }
        if shown == chosen.id, state == .asleep { return tell(force: false) }
        Log.info("screen view: the displays changed; now \(chosen.name) (\(chosen.id)) \(Int(chosen.width))x\(Int(chosen.height))")
        start(chosen, request)
    }

    /// Says how things are, when that changed or `force`.
    private func tell(force: Bool) {
        let pictures = queue.sync { feed?.display }
        let displays = OwnDisplays.list()
        let info = EntireScreenInfo(state: state, display: displays.first { $0.id == shown }, displays: displays,
                                    pixelWidth: pictures?.pixelWidth ?? 0, pixelHeight: pictures?.pixelHeight ?? 0)
        guard force || info != sent else { return }
        sent = info
        connection.send(HostMessage.entireScreen(info))
    }
}
