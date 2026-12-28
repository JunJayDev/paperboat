import AppKit
import CoreVideo
import PaperboatClientKit
import PaperboatKit

/// Remote pointer shapes, turned into local cursors.
final class CursorStore {
    private var cursors: [UInt32: NSCursor] = [:]
    private(set) var current: NSCursor = .arrow
    private(set) var currentID: UInt32 = 0
    var count: Int { cursors.count }
    var images: [UInt32: NSImage] { cursors.mapValues(\.image) }

    func add(_ shape: CursorShape) {
        guard let image = NSImage(data: shape.png) else { return }
        image.size = NSSize(width: shape.width, height: shape.height)
        let cursor = NSCursor(image: image, hotSpot: NSPoint(x: shape.hotX, y: shape.hotY))
        cursors[shape.id] = cursor
        current = cursor
        currentID = shape.id
    }

    func select(_ id: UInt32) {
        if let cursor = cursors[id] {
            current = cursor
            currentID = id
        }
    }
}

/// Keeps one local window per window on the host's stage, in the same place,
/// order and size, each showing its cut of the stage picture. One per Mac
/// with a stage for this Mac: what it does with the keyboard, the menus,
/// the clipboard and the input source it does only while one of its own
/// windows has the keyboard.
///
/// When the connection is lost it stays, without a session: its windows keep
/// their place and their last picture (`hold`), and the next session's stage
/// carries on with them (`resume`).
final class MirrorManager {
    /// Nil while the connection is lost, or the host has no stage.
    private var session: RemoteSession?
    /// The Mac (`MacLink.id`) and its name.
    let mac: Int
    let macName: String
    private(set) var cursors = CursorStore()
    private(set) var mapping: StageMapping

    private var windows: [UInt32: MirrorWindow] = [:]
    /// Windows to put in front of every app when they appear.
    var comeForward: Set<UInt32> = []
    /// Something to tell about files dropped on a window.
    var onDropNotice: ((String) -> Void)?
    /// The layout on screen now, front to back.
    private(set) var layout: [StageWindow] = []
    /// Windows minimized on the host; their local windows sit in the Dock.
    private var minimized: Set<UInt32> = []
    /// Layouts that belong to pictures not shown yet.
    private var pending: [Geometry] = []
    private var pendingTimer: Timer?
    private var buffer: CVPixelBuffer?
    /// The rectangle of the stage `buffer` covers, in stage points.
    private(set) var region = CGRect.zero
    private var scale: Double
    private(set) var shownSeq: UInt32 = 0
    private var frontID: UInt32?
    private var lastSentPoint: CGPoint?
    private var eventMonitor: Any?

    /// A left-button drag that started in a mirrored window. If the host
    /// answers it by moving that window (the user grabbed its title bar), the
    /// local window from then on follows the local pointer directly instead of
    /// waiting for each new position to come back over the network: a window
    /// drag then feels exactly like dragging a local window. What the window
    /// shows still comes from the host, so nothing can drift.
    private struct WindowDrag {
        let id: UInt32
        /// Pointer position on the local screen when the button went down.
        let pointerStart: CGPoint
        /// And where it is now.
        var pointer: CGPoint
        let localStart: CGRect
        let remoteStart: CGRect
        var following = false
        var released = false
    }
    private var drag: WindowDrag?

    /// A test's script makes the pointer's events itself; they say where
    /// they are by their place in the window alone.
    var pointerIsScripted = false

    /// Called when the last mirrored window has gone.
    var onEmpty: (() -> Void)?
    /// The user wants this window sent back to the other Mac.
    var onSendBack: ((UInt32) -> Void)?
    /// The user wants the list of the other Mac's windows.
    var onList: (() -> Void)?
    /// The remote apps that have a window here, whenever they or their
    /// windows' titles change: what the Dock shows an icon for.
    var onApps: (([RemoteApp]) -> Void)?
    private(set) var apps: [RemoteApp] = []

    /// The bar outside the fetched window that has the keyboard.
    let handle = HandleBar()
    /// For tests, which cannot count on Paperboat being the frontmost app: the
    /// window the bar is shown on regardless of what has the keyboard.
    var handlePinned: UInt32? {
        didSet { handle.follow(handleOwner()) }
    }
    /// The window whose close button the left button went down on, while
    /// that button means "send back": the press is ours, not the host's.
    private weak var closePress: MirrorWindow?

    /// Whether a fetched window's red button sends the window back instead of
    /// closing it on the other Mac. ⌥-click always closes.
    static var closeSendsBack: Bool {
        get { UserDefaults.standard.object(forKey: "closeSendsBack") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "closeSendsBack") }
    }
    private var hadWindows = false

    // MARK: A lost connection

    /// The windows that wait for the connection, or for their first picture
    /// after it is back.
    private var kept = KeptWindows()
    /// Some of them were on the screen when the connection was lost, and not
    /// all are back.
    private var returning = false
    private var waitingTimer: Timer?
    private var alongTimer: Timer?
    /// The layout applied last, and whether it said something about a window
    /// that could not be shown yet.
    private var lastGeometry: Geometry?
    private var overdue = false
    /// The ordinary windows on the host's stage, front to back. While windows
    /// come back, the order here is the one from before.
    private var hostOrder: [UInt32] = []
    /// The order the host was asked to restore, and until when that is
    /// waited for.
    private var orderAsked: (ids: [UInt32], until: Double)?
    /// The windows were fetched again without the host's keyboard, because
    /// the user was elsewhere: the host is told when they come back to one.
    private var focusOwed = false
    /// The mouse buttons whose press went to the host.
    private var buttonsDown: Set<Int> = []
    /// Windows the user has sent back that are still on the stage.
    private var sentBack: Set<UInt32> = []
    /// A layout can still show a window after its return was cancelled.
    private var dismissed: Set<UInt32> = []
    /// Asks the host for a window again.
    var onFetch: ((KeptWindows.Window, Bool) -> Void)?

    /// Outlines by window, and the latest one seen per kind of window. A menu
    /// lives for a second or two; by the time its own outline has been
    /// measured it may be gone, so a new window starts with the outline of the
    /// last window of the same app and level, which is almost always right.
    private var shapes: [UInt32: WindowShape] = [:]
    private var shapeByKind: [String: WindowShape] = [:]

    // Clipboard and input source travel with the keyboard: they are sent to
    // the host when a mirrored window takes the keyboard and whenever they
    // change while it has it.
    private var clipboardSent = Clipboard.changeCount
    /// The content last sent to or received from the host.
    private var clipboardDigest: Data?
    private var inputSourceSent: String?
    private var keyboardTimer: Timer?
    private var inputSourceObserver: NSObjectProtocol?
    private var keyObservers: [NSObjectProtocol] = []
    /// Keys the host currently believes are held down.
    private var keysDown: Set<UInt16> = []
    private(set) lazy var menus: MenuProxy = MenuProxy(send: { [weak self] in self?.send($0) })
    /// The app whose menus are showing.
    private var menuPID: Int32?

    init(session: RemoteSession, stage: StageInfo, screen: NSScreen, mac: Int, macName: String) {
        self.session = session
        self.mac = mac
        self.macName = macName
        self.scale = stage.scale
        self.mapping = StageMapping(localVisible: screen.visibleFrame, stageVisible: stage.visible.cgRect)
        handle.onSendBack = { [weak self] id in self?.onSendBack?(id) }
        handle.onList = { [weak self] in self?.onList?() }
        installEventMonitor()
        keyObservers.append(NotificationCenter.default.addObserver(
            forName: NSWindow.didDeminiaturizeNotification, object: nil, queue: .main
        ) { [weak self] note in
            if let window = note.object as? MirrorWindow, self?.owns(window) == true { self?.windowLeftDock(window) }
        })
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                     NSApplication.didResignActiveNotification] {
            keyObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) {
                [weak self] _ in
                // After the hand-over has finished, so the new key window is known.
                DispatchQueue.main.async { self?.keyWindowChanged() }
            })
        }
        inputSourceObserver = DistributedNotificationCenter.default().addObserver(
            forName: InputSource.changedNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.syncKeyboardState() }
        keyboardTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.syncKeyboardState()
        }
    }

    deinit {
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
        if let inputSourceObserver { DistributedNotificationCenter.default().removeObserver(inputSourceObserver) }
        keyObservers.forEach(NotificationCenter.default.removeObserver)
        keyboardTimer?.invalidate()
    }

    /// Nothing is kept for later: what the host was not told while the
    /// connection was away, it is not told at all.
    private func send(_ message: ClientMessage) { session?.send(message) }

    /// Whether what is done to `window` reaches the host: not while it waits.
    private func takesInput(_ window: NSWindow?) -> Bool {
        guard session != nil else { return false }
        return (window as? MirrorWindow).map { owns($0) && !kept.contains($0.remoteID) } ?? true
    }

    /// Whether `window` is one of this Mac's windows here. Another Mac's may
    /// carry the same number.
    func owns(_ window: NSWindow?) -> Bool {
        guard let window = window as? MirrorWindow else { return false }
        return windows[window.remoteID] === window
    }

    /// The remote app's menus replace Paperboat's while one of its windows has
    /// the keyboard, and only then.
    private func keyWindowChanged() {
        if NSApp.isActive, owns(NSApp.keyWindow), takesInput(NSApp.keyWindow) {
            menus.activate()
        } else {
            releaseKeys()
            // A window that waits keeps its app's menus for as long as
            // nothing else shows that it does (`KeptWindows.unseen`).
            let unseen = (NSApp.keyWindow as? MirrorWindow).map { owns($0) && !takesInput($0) && !$0.isWaiting } ?? false
            if NSApp.keyWindow != nil, !unseen { menus.deactivate() }
        }
        handle.follow(handleOwner())
    }

    /// The fetched window the bar belongs to: the one with the keyboard.
    private func handleOwner() -> MirrorWindow? {
        if let pinned = handlePinned { return windows[pinned] }
        guard NSApp.isActive, let key = NSApp.keyWindow as? MirrorWindow, owns(key) else { return nil }
        return fetchedWindow(for: key)
    }

    /// The fetched window a local window stands for: itself, or the fetched
    /// window of its app. A dialog, a sheet and the small window macOS keeps
    /// a window's three buttons in are windows of their own on the host, and
    /// so here, but to the user they are part of the window they came with.
    func fetchedWindow(for window: MirrorWindow) -> MirrorWindow? {
        guard owns(window) else { return nil }
        if window.info.pulled == true { return window }
        return layout.first { $0.pid == window.info.pid && $0.pulled == true }.flatMap { windows[$0.id] }
    }

    /// Tells the host that every key is up. Without this, switching away
    /// while holding a key (⌘-Tab does exactly that) would leave the key held
    /// down on the host, because its release goes to the app switched to.
    private func releaseKeys() {
        guard !keysDown.isEmpty else { return }
        let now = uptime()
        for code in keysDown {
            send(.key(KeyEvent(keyCode: code, down: false, modifier: Self.modifierKeys[code] != nil,
                               flags: 0, isRepeat: false, keyboardType: 0, time: now)))
        }
        keysDown.removeAll()
    }

    var isEmpty: Bool { windows.isEmpty }

    /// The screen the stage was made for, as the host wants it described.
    private var screenInfo: ScreenInfo {
        ScreenInfo(visibleWidth: mapping.localVisible.width, visibleHeight: mapping.localVisible.height,
                   scale: scale, refreshRate: 60)
    }
    var latestBuffer: CVPixelBuffer? { buffer }

    func closeAll() {
        session = nil
        handle.follow(nil)
        menus.deactivate()
        pendingTimer?.invalidate()
        waitingTimer?.invalidate()
        alongTimer?.invalidate()
        kept = KeptWindows()
        returning = false
        for window in windows.values {
            window.releaseFloating()
            if window.info.layer == 0 { window.leave() } else { window.orderOut(nil) }
        }
        windows.removeAll()
        layout = []
        reportApps()
    }

    // MARK: Apps

    /// Works out which apps have an ordinary window here, and says so when
    /// that has changed.
    private func reportApps() {
        var found: [RemoteApp] = []
        func add(_ info: StageWindow) {
            guard info.layer == 0 else { return }
            let index = found.firstIndex { $0.pid == info.pid } ?? {
                found.append(RemoteApp(mac: mac, macName: macName, pid: info.pid, name: info.app, windows: []))
                return found.count - 1
            }()
            // A fetched window, or one with a name: not the small nameless
            // windows some apps keep around a text field.
            if info.pulled == true || !info.title.isEmpty {
                found[index].windows.append(.init(id: info.id, title: info.title.isEmpty ? info.app : info.title))
            }
        }
        layout.forEach(add)
        // Those in the Dock are in no layout, but still here.
        for id in minimized.sorted() {
            if let window = windows[id] { add(window.info) }
        }
        guard found != apps else { return }
        apps = found
        onApps?(found)
    }

    /// Brings a remote app's windows forward, here and on the other Mac, as
    /// a click on a local app's Dock icon does.
    func activate(app pid: Int32) {
        let own = layout.filter { $0.pid == pid && $0.layer == 0 }.compactMap { windows[$0.id] }
        guard let front = own.first else {
            // All of them are in the Dock: take one out.
            if let docked = windows.values.filter({ $0.info.pid == pid && $0.isMiniaturized })
                .min(by: { $0.remoteID < $1.remoteID }) {
                docked.deminiaturize(nil)
                NSApp.activate()
            }
            return
        }
        // Back to front: each comes before the ones raised earlier.
        for window in own.reversed() {
            send(.focus(windowID: window.remoteID))
            window.orderFront(nil)
        }
        front.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    /// Brings one window forward and gives it the keyboard.
    func activate(window id: UInt32) {
        guard let window = windows[id] else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    /// The windows of an app that this Mac fetched, those in the Dock too.
    func fetched(of pid: Int32) -> [UInt32] {
        windows.values.filter { $0.info.pid == pid && $0.info.pulled == true }.map(\.remoteID).sorted()
    }

    // MARK: Pictures and layout

    func receive(_ geometry: Geometry) {
        guard session != nil else { return }
        if geometry.frameSeq <= shownSeq {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            apply(geometry)
            refreshContents()
            CATransaction.commit()
        } else {
            // Its picture has not arrived yet. Apply both together so a moving
            // window and its contents never disagree.
            pending.append(geometry)
            pendingTimer?.invalidate()
            pendingTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: false) { [weak self] _ in
                self?.flushPending()
            }
        }
    }

    private func flushPending() {
        guard let last = pending.last else { return }
        pending.removeAll()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        apply(last)
        refreshContents()
        CATransaction.commit()
    }

    func present(_ buffer: CVPixelBuffer, _ header: VideoFrameHeader) {
        guard session != nil else { return }
        shownSeq = header.seq
        self.buffer = buffer
        region = CGRect(x: Double(header.originX) / scale, y: Double(header.originY) / scale,
                        width: Double(CVPixelBufferGetWidth(buffer)) / scale,
                        height: Double(CVPixelBufferGetHeight(buffer)) / scale)
        // A layout that came ahead of its picture is due once more, for the
        // windows that waited for the picture.
        let due = pending.last { $0.frameSeq <= header.seq } ?? (overdue ? lastGeometry : nil)
        pending.removeAll { $0.frameSeq <= header.seq }
        if pending.isEmpty { pendingTimer?.invalidate() }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let due { apply(due) }
        refreshContents()
        CATransaction.commit()
    }

    private func refreshContents() {
        guard let buffer, let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue() else { return }
        // One that waits keeps its last picture until its next one is here.
        for window in windows.values where !kept.contains(window.remoteID) {
            window.mirrorView.show(surface, region: region)
        }
    }

    private func apply(_ geometry: Geometry) {
        // The system's cover over a window's three buttons is a window on
        // the host. Here it is none: it is part of the picture of the
        // window it lies on, shown as it is.
        let incoming = geometry.windows.filter { $0.controlsOf == nil && !dismissed.contains($0.id) }
        let ids = Set(incoming.map(\.id))
        let drawn = buffer != nil && geometry.frameSeq <= shownSeq
        lastGeometry = geometry
        overdue = false
        hostOrder = incoming.filter { $0.layer == 0 }.map(\.id)
        var back: [UInt32] = []
        for id in geometry.minimized where kept.contains(id) {
            if kept.isHeld(id) {
                if kept.isAsked(id) { overdue = true }
                continue
            }
            // Minimized on the host while it was on its way here.
            kept.remove(id)
            back.append(id)
        }
        minimized = Set(geometry.minimized).subtracting(dismissed).union(kept.docked)
        for (id, window) in windows where !ids.contains(id) && !kept.contains(id) {
            // What floated over it finds another window below, and it lets
            // go of the window it floated over itself.
            window.releaseFloating()
            window.parent?.removeChildWindow(window)
            if minimized.contains(id) {
                // Minimized on the host: goes into the local Dock, where a
                // click brings it back (see `windowLeftDock`).
                if !window.isMiniaturized { window.miniaturize(nil) }
            } else {
                // One its app closed has shown its own end in the picture.
                if sentBack.contains(id) { window.leave() } else { window.orderOut(nil) }
                windows[id] = nil
            }
        }
        sentBack.formIntersection(ids.union(minimized))

        var created: [MirrorWindow] = []
        // Back to front, so new windows stack the way they do on the host.
        for info in incoming.reversed() {
            if kept.contains(info.id) {
                // Its new place and its new picture take over together, once
                // the host has said that it stands where it belongs.
                guard drawn, !kept.isHeld(info.id) else {
                    overdue = true
                    continue
                }
                kept.remove(info.id)
                back.append(info.id)
            }
            var frame = mapping.local(fromStage: info.frame.cgRect)
            if let window = windows[info.id] {
                if info.id == drag?.id {
                    frame = frameDuringDrag(of: window, remote: info.frame.cgRect, mapped: frame)
                }
                window.update(info, frame: frame)
                // Back on the stage (restored on the host): out of the Dock.
                if window.isMiniaturized { window.deminiaturize(nil) }
            } else {
                let window = MirrorWindow(info: info, frame: frame, manager: self)
                windows[info.id] = window
                created.append(window)
                if let shape = shapes[info.id] {
                    window.mirrorView.setShape(shape)
                } else if info.layer == 0 {
                    // Until its own outline arrives, the outline of the last
                    // window of its kind: almost always the same.
                    if let shape = shapeByKind[Self.kind(info)] { window.mirrorView.setShape(shape) }
                } else {
                    // A menu or other floating window is rarely a plain
                    // rectangle: its window is larger than what it shows.
                    // Shown before its outline is known, it would flash the
                    // other Mac's desktop around itself. Wait for the outline,
                    // but not for long.
                    window.alphaValue = 0
                    DispatchQueue.main.asyncAfter(deadline: .now() + Self.outlineWait) { [weak window] in
                        window?.alphaValue = 1
                    }
                }
            }
        }
        let keepsOrder = orderStands()
        layout = keepsOrder ? merged(incoming) : incoming
        for window in created where window.info.layer == 0 {
            // One the user fetched. Not what its app opens by itself.
            if window.info.pulled == true {
                window.alphaValue = 0
                // Outside of this layout's transaction, which has no animations.
                DispatchQueue.main.async { [weak window] in window?.appear() }
            }
            // A window handed over by dragging it against the other Mac's
            // edge arrives while another app is in front here: it comes over
            // that app, where the pointer is about to come looking for it.
            if comeForward.remove(window.remoteID) != nil {
                window.orderFrontRegardless()
            } else if let (place, neighbour) = neighbour(of: window) {
                // Among the remote windows already here, not over whatever
                // local window lies on them.
                window.order(place, relativeTo: neighbour.windowNumber)
            } else {
                window.orderFront(nil)
            }
        }
        floatOverOwners()
        restack(created: created, keepsOrder: keepsOrder)
        for id in back { windows[id]?.setWaiting(false) }
        // Its window may have gone, moved, changed size, or only now be
        // known as fetched.
        handle.follow(handleOwner())
        handle.reposition()
        reportApps()
        if !windows.isEmpty {
            hadWindows = true
        } else if hadWindows {
            hadWindows = false
            onEmpty?()
        }
        if !back.isEmpty { cameBack() }
        // Everything left is in the Dock: nothing of Paperboat's is on screen, so
        // do not bring the window list up on top of the user's other work.
    }

    /// The nearest ordinary window on the screen behind a new one in the
    /// host's order, or else the nearest in front of it: where the new one
    /// goes in.
    private func neighbour(of window: MirrorWindow) -> (NSWindow.OrderingMode, MirrorWindow)? {
        let ordinary = layout.filter { $0.layer == 0 }
        guard let index = ordinary.firstIndex(where: { $0.id == window.remoteID }) else { return nil }
        func shown(_ info: StageWindow) -> MirrorWindow? {
            windows[info.id].flatMap { $0.isVisible && !$0.isMiniaturized ? $0 : nil }
        }
        if let behind = ordinary[(index + 1)...].lazy.compactMap(shown).first { return (.above, behind) }
        if let inFront = ordinary[..<index].reversed().lazy.compactMap(shown).first { return (.below, inFront) }
        return nil
    }

    /// Gives every floating window the ordinary window it floats over (see
    /// `MirrorWindow.float`). It stays with that window for as long as the
    /// window is on the screen.
    private func floatOverOwners() {
        let ordinary = layout.filter { info in
            info.layer == 0 && windows[info.id].map { $0.isVisible && !$0.isMiniaturized } == true
        }
        // Back to front: a later child comes above the earlier ones.
        for info in layout.reversed() where info.layer > 0 {
            guard let window = windows[info.id] else { continue }
            if let owner = window.parent as? MirrorWindow, ordinary.contains(where: { $0.id == owner.remoteID }) { continue }
            window.float(over: FloatingOwner.find(for: info, among: ordinary).flatMap { windows[$0.id] })
        }
    }

    /// Makes the local stacking order agree with the host's. `keepsOrder`:
    /// not now, for windows are coming back and the order here leads.
    private func restack(created: [MirrorWindow], keepsOrder: Bool) {
        let normal = layout.filter { $0.layer == 0 }.compactMap { windows[$0.id] }
        let floating = layout.filter { $0.layer > 0 }.compactMap { windows[$0.id] }
        let alone = floating.filter { $0.parent == nil }

        if keepsOrder {
            frontID = hostOrder.first
        } else if let front = normal.first, front.remoteID != frontID {
            frontID = front.remoteID
            // A window the host brought forward (newly pulled, newly opened, or
            // raised by its app) comes forward here too — but only while the
            // user is working in Paperboat, never over another app, and never
            // over a window of another Mac that has the keyboard.
            let key = NSApp.keyWindow as? MirrorWindow
            if NSApp.isActive, created.contains(front) || owns(key) || NSApp.keyWindow == nil
                || (key?.isLeaving == true && key?.manager === self) {
                front.makeKeyAndOrderFront(nil)
            }
        } else if normal.isEmpty {
            frontID = nil
        }

        for group in keepsOrder ? [alone] : [normal, alone] where group.count > 1 {
            let local = NSApp.orderedWindows.compactMap { $0 as? MirrorWindow }.filter { group.contains($0) }
            guard local != group else { continue }
            for index in 1..<group.count {
                group[index].order(.below, relativeTo: group[index - 1].windowNumber)
            }
        }
        // Children lie in the order they were added, and only adding them
        // again changes it.
        for owner in normal {
            let wanted = Array(floating.filter { $0.parent === owner }.reversed())
            guard wanted.count > 1, (owner.childWindows ?? []).compactMap({ $0 as? MirrorWindow }) != wanted else { continue }
            for window in wanted {
                owner.removeChildWindow(window)
                owner.addChildWindow(window, ordered: .above)
            }
        }
    }

    /// The user took a window out of the local Dock. If it is still minimized
    /// on the host, ask for it back.
    private func windowLeftDock(_ window: MirrorWindow) {
        if kept.contains(window.remoteID) { return keptWindowLeftDock(window) }
        guard minimized.contains(window.remoteID) else { return }
        send(.pull(windowID: window.remoteID, focus: true, screen: screenInfo))
    }

    // MARK: Outlines

    private static func kind(_ info: StageWindow) -> String { "\(info.pid)/\(info.layer)" }

    /// How long a floating window stays invisible waiting for its outline.
    private static let outlineWait = 0.2

    func receive(_ shape: WindowShape) {
        shapes[shape.windowID] = shape
        if shapes.count > 300 {
            let live = Set(windows.keys)
            shapes = shapes.filter { live.contains($0.key) }
        }
        guard let window = windows[shape.windowID] else { return }
        // Only an outline that fits any size can stand in for another window's.
        if shape.mask == nil { shapeByKind[Self.kind(window.info)] = shape }
        window.mirrorView.setShape(shape)
        // Only floating windows wait for it; a fetched one may be fading in.
        if window.info.layer > 0 { window.alphaValue = 1 }
        window.invalidateShadow()
    }

    // MARK: Window dragging

    /// Where the local window belongs while it is being dragged.
    private func frameDuringDrag(of window: MirrorWindow, remote: CGRect, mapped: CGRect) -> CGRect {
        guard var state = drag else { return mapped }
        if !state.following {
            // Moved without changing size, button still down: a title bar drag.
            guard !state.released, remote.size == state.remoteStart.size,
                  remote.origin != state.remoteStart.origin else { return mapped }
            state.following = true
            drag = state
            Log.info("drag: window \(state.id) is being moved; following the pointer locally")
        } else if remote.size != state.remoteStart.size {
            // It turned into a resize; let the host lead again.
            drag = nil
            return mapped
        }
        return state.released ? window.frame : followedFrame(state)
    }

    private func followedFrame(_ state: WindowDrag) -> CGRect {
        var frame = state.localStart.offsetBy(dx: state.pointer.x - state.pointerStart.x,
                                              dy: state.pointer.y - state.pointerStart.y)
        // The host will not let a window's top go above its menu bar; the two
        // usable areas coincide, so the same limit applies here.
        frame.origin.y = min(frame.origin.y, mapping.localVisible.maxY - frame.height)
        return frame
    }

    private func dragBegan(in window: MirrorWindow, at pointer: CGPoint) {
        guard window.info.layer == 0 else { return }
        drag = WindowDrag(id: window.remoteID, pointerStart: pointer, pointer: pointer,
                          localStart: window.frame, remoteStart: window.info.frame.cgRect)
    }

    private func dragMoved(to pointer: CGPoint) {
        guard drag != nil, drag?.released == false else { return }
        drag?.pointer = pointer
        guard let state = drag, state.following, let window = windows[state.id] else { return }
        window.setFrameOrigin(followedFrame(state).origin)
    }

    private func dragEnded() {
        guard drag != nil else { return }
        if dragCount.events > 0 {
            Log.info(String(format: "drag: of %d moves of the pointer, %d were placed up to %.1f points off by their place in the window",
                            dragCount.events, dragCount.apart, dragCount.most))
        }
        dragCount = (0, 0, 0)
        drag?.released = true
        let id = drag?.id
        // The host's last few positions are still on their way. Hold the local
        // window where it was dropped until they have arrived, then agree with
        // the host about where it ended up.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, self.drag?.id == id, self.drag?.released == true else { return }
            self.drag = nil
            if let id, let window = self.windows[id] {
                window.update(window.info, frame: self.mapping.local(fromStage: window.info.frame.cgRect))
            }
        }
    }

    // MARK: Pointer shape

    func cursorChanged() {
        for window in windows.values {
            window.invalidateCursorRects(for: window.mirrorView)
        }
        if NSApp.isActive, pointerIsOverMirror() {
            cursors.current.set()
        }
    }

    private func pointerIsOverMirror() -> Bool {
        let location = NSEvent.mouseLocation
        let number = NSWindow.windowNumber(at: location, belowWindowWithWindowNumber: 0)
        return windows.values.contains { $0.windowNumber == number }
    }

    // MARK: Input

    /// Where on the screen the pointer was at this event.
    private func screenPoint(for event: NSEvent) -> CGPoint {
        // The event's own place on the screen, when it has one. Its place
        // in its window is measured from where the window was when the
        // system made the event, and a window being dragged has often been
        // moved on by the event before: turned back into a place on the
        // screen with the window's frame of now, the pointer came out one
        // step too far, and the window twitched back with the next event.
        if !pointerIsScripted, Self.fromThePointer.contains(event.type), let location = event.cgEvent?.location,
           let main = NSScreen.screens.first {
            let point = CGPoint(x: location.x, y: main.frame.maxY - location.y)
            if let window = event.window { compare(point, with: window.convertPoint(toScreen: event.locationInWindow), event) }
            return point
        }
        return event.window.map { $0.convertPoint(toScreen: event.locationInWindow) } ?? NSEvent.mouseLocation
    }

    /// Keeps count of how far the two ways of placing an event are apart,
    /// for the log: while a window follows the pointer they differ by the
    /// steps described above; at a press on a window that stands still
    /// they must not differ at all.
    private func compare(_ point: CGPoint, with byWindow: CGPoint, _ event: NSEvent) {
        let apart = hypot(point.x - byWindow.x, point.y - byWindow.y)
        if event.type == .leftMouseDragged, drag?.following == true, drag?.released == false {
            dragCount.events += 1
            if apart > 0.5 {
                dragCount.apart += 1
                dragCount.most = max(dragCount.most, apart)
            }
        } else if event.type == .leftMouseDown, apart > 1, !saidPlacesDiffer {
            saidPlacesDiffer = true
            Log.error(String(format: "pointer: a press at %.1f, %.1f on the screen is at %.1f, %.1f by its place in the window",
                             point.x, point.y, byWindow.x, byWindow.y))
        }
    }

    private var dragCount = (events: 0, apart: 0, most: 0.0)
    private var saidPlacesDiffer = false

    /// Events the system makes for the pointer itself. Entering and leaving
    /// a window are made up by AppKit and carry no place of their own.
    private static let fromThePointer: Set<NSEvent.EventType> = [
        .mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .rightMouseUp,
        .rightMouseDragged, .otherMouseDown, .otherMouseUp, .otherMouseDragged,
    ]

    private static func flags(of event: NSEvent) -> UInt64 {
        event.cgEvent?.flags.rawValue ?? UInt64(event.modifierFlags.rawValue)
    }

    func forwardMouse(_ kind: MouseKind, button: Int, event: NSEvent) {
        if let window = event.window as? MirrorWindow, !owns(window) { return }
        // Taken before the window is moved below: the event's position is
        // relative to the window as it was when the event happened.
        let pointer = screenPoint(for: event)
        let point = mapping.stage(fromLocal: pointer)
        if button == 0, closeButtonTook(kind, event: event, pointer: pointer) { return }
        if kind == .move, let window = event.window as? MirrorWindow, window === handle.window {
            handle.pointerMoved(fromTop: window.frame.maxY - pointer.y)
        }
        guard takesInput(event.window) else {
            // A click that goes nowhere must not pass for one that did.
            if kind == .down { NSSound.beep() }
            return
        }
        // Of a press the host has not seen (the connection was lost under
        // it) it does not hear the rest either.
        switch kind {
        case .down: buttonsDown.insert(button)
        case .drag: guard buttonsDown.contains(button) else { return }
        case .up: guard buttonsDown.remove(button) != nil else { return }
        case .move: break
        }
        lastSentPoint = point
        if button == 0 {
            switch kind {
            case .down: if let window = event.window as? MirrorWindow { dragBegan(in: window, at: pointer) }
            case .drag: dragMoved(to: pointer)
            case .up: dragEnded()
            case .move: break
            }
        }
        send(.mouse(MouseEvent(
            kind: kind, button: button, x: point.x, y: point.y,
            clickCount: kind == .move ? 0 : event.clickCount, flags: Self.flags(of: event),
            dx: event.deltaX, dy: event.deltaY,
            pressure: kind == .move ? 0 : Double(event.pressure), time: event.timestamp)))
        if kind == .move, NSApp.isActive, NSCursor.current != cursors.current {
            cursors.current.set()
        }
    }

    /// A click on a fetched window's red button sends the window back instead
    /// of reaching the host, where it would close the window. Returns true
    /// when the event was used up here. ⌥-click is passed on, and so closes.
    /// The button of a window that waits closes the window here whatever the
    /// setting: there is no host to pass the click on to.
    private func closeButtonTook(_ kind: MouseKind, event: NSEvent, pointer: CGPoint) -> Bool {
        func onButton(_ window: MirrorWindow) -> Bool {
            guard let button = window.info.closeButton?.cgRect else { return false }
            // The button's rectangle is measured from the window's top-left.
            let inWindow = CGPoint(x: pointer.x - window.frame.minX, y: window.frame.maxY - pointer.y)
            return button.insetBy(dx: -2, dy: -2).contains(inWindow)
        }
        switch kind {
        case .down:
            closePress = nil
            guard event.window is MirrorWindow, let window = fetchedWindow(under: pointer), onButton(window),
                  !takesInput(window) || (Self.closeSendsBack && !event.modifierFlags.contains(.option))
            else { return false }
            closePress = window
            return true
        case .drag:
            return closePress != nil
        case .up:
            guard let window = closePress else { return false }
            closePress = nil
            // Released elsewhere: changed their mind, as with any button.
            if owns(window), onButton(window) { onSendBack?(window.remoteID) }
            return true
        case .move:
            return false
        }
    }

    /// The fetched window at this point of the local screen, if it is the
    /// front one there. Windows of its own app in front of it do not count:
    /// macOS keeps the three buttons of the active window in a small window
    /// of their own, and that is what a click on them lands on.
    private func fetchedWindow(under pointer: CGPoint) -> MirrorWindow? {
        var inFront: [StageWindow] = []
        for info in layout {
            guard let window = windows[info.id], window.frame.contains(pointer) else { continue }
            if info.pulled == true {
                return inFront.allSatisfy { $0.pid == info.pid } ? window : nil
            }
            inFront.append(info)
        }
        return nil
    }

    /// Scroll and gesture events go over as the system's own serialized event,
    /// so momentum, phases and gesture amounts survive untouched.
    private func forwardRaw(_ event: NSEvent) {
        guard let data = event.cgEvent?.data as Data? else { return }
        let point = mapping.stage(fromLocal: NSEvent.mouseLocation)
        // The host delivers these to whatever is under its pointer, so make
        // sure its pointer is where ours is.
        if point != lastSentPoint {
            lastSentPoint = point
            send(.mouse(MouseEvent(kind: .move, button: 0, x: point.x, y: point.y, clickCount: 0,
                                   flags: Self.flags(of: event), dx: 0, dy: 0, pressure: 0,
                                   time: event.timestamp)))
        }
        send(.raw(RawEvent(data: data, x: point.x, y: point.y, time: event.timestamp)))
    }

    private static let modifierKeys: [UInt16: NSEvent.ModifierFlags] = [
        55: .command, 54: .command, 56: .shift, 60: .shift, 58: .option, 61: .option,
        59: .control, 62: .control, 57: .capsLock, 63: .function,
    ]

    private func forwardKey(_ event: NSEvent) {
        let down: Bool
        if event.type == .flagsChanged {
            // Caps Lock itself is not sent. Its state reaches the host in the
            // flags of every other key, and where it is set up to switch input
            // sources, the switch reaches the host through `syncKeyboardState`.
            guard event.keyCode != 57, let flag = Self.modifierKeys[event.keyCode] else { return }
            down = event.modifierFlags.contains(flag)
        } else {
            down = event.type == .keyDown
        }
        // The host let go when the connection went. A held key can still
        // repeat here after it is back, even one first pressed while away.
        if down {
            if event.type == .keyDown, event.isARepeat, !keysDown.contains(event.keyCode) { return }
            keysDown.insert(event.keyCode)
        } else {
            guard keysDown.remove(event.keyCode) != nil else { return }
        }
        send(.key(KeyEvent(
            keyCode: event.keyCode, down: down, modifier: event.type == .flagsChanged,
            flags: Self.flags(of: event), isRepeat: event.type == .keyDown && event.isARepeat,
            keyboardType: Int(event.cgEvent?.getIntegerValueField(.keyboardEventKeyboardType) ?? 0),
            time: event.timestamp)))
    }

    /// Keys, scrolling and gestures are taken before AppKit can act on them:
    /// while a mirrored window has the keyboard, ⌘Q, ⌘W and the rest belong
    /// to the remote app, not to Paperboat.
    private func installEventMonitor() {
        let mask: NSEvent.EventTypeMask = [
            .keyDown, .keyUp, .flagsChanged, .scrollWheel, .magnify, .rotate, .smartMagnify, .swipe,
            .beginGesture, .endGesture, .pressure,
        ]
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            guard let self else { return event }
            switch event.type {
            case .keyDown, .keyUp, .flagsChanged:
                guard self.owns(NSApp.keyWindow) else { return event }
                guard self.takesInput(NSApp.keyWindow) else { return self.untaken(event) }
                self.forwardKey(event)
                return nil
            default:
                guard self.owns(event.window) else { return event }
                guard self.takesInput(event.window) else { return nil }
                self.forwardRaw(event)
                return nil
            }
        }
    }

    /// A key pressed on a window that waits. It is not lost in silence: with
    /// the remote app's menus gone from the menu bar it is Paperboat's own
    /// (⌘Q, ⌘H), and what no menu takes the system answers with its alert
    /// sound. Until then the sound is made here.
    private func untaken(_ event: NSEvent) -> NSEvent? {
        guard event.type == .keyDown, !event.isARepeat else { return nil }
        guard menus.showing else { return event }
        NSSound.beep()
        return nil
    }

    /// Sends the clipboard and the input source to the host if they changed,
    /// but only while one of this Mac's windows has the keyboard: they go to
    /// the Mac of the window in front.
    private func syncKeyboardState() {
        guard NSApp.isActive, owns(NSApp.keyWindow), takesInput(NSApp.keyWindow) else { return }
        let count = Clipboard.changeCount
        if count != clipboardSent {
            clipboardSent = count
            if let content = Clipboard.read(), content.digest != clipboardDigest {
                clipboardDigest = content.digest
                send(.clipboard(content))
            }
        }
        if let source = InputSource.currentID, source != inputSourceSent {
            inputSourceSent = source
            send(.inputSource(id: source))
        }
        // Keeps check marks and greyed-out items roughly current, and picks up
        // the new app's menus when the front window changes hands.
        menus.requestRefresh(interval: 2)
    }

    func receiveClipboard(_ content: ClipboardContent) {
        clipboardDigest = content.digest
        // Not the name of copied files that are on the pasteboard already.
        if let session, !CopiedFilesPasteboard.shared.takesText(from: session) { return }
        defer { if let session { CopiedFilesPasteboard.shared.textArrived(content, from: session) } }
        // Already here (Universal Clipboard can be quicker): writing it again
        // would only make the system pass it around once more.
        guard Clipboard.read()?.digest != content.digest else { return }
        // Remember the resulting change count so it is not sent straight back.
        clipboardSent = Clipboard.write(content)
        Log.info("clipboard: received \(content.items.keys.sorted()) from the host")
    }

    func windowBecameKey(_ window: MirrorWindow) {
        // One that waits is seen to when it is back (`cameBack`).
        guard takesInput(window) else { return }
        syncKeyboardState()
        // A click also raises the window on the host by itself; this covers
        // the ways of switching windows that involve no click (⌘`, Mission
        // Control, the Dock).
        if window.remoteID != frontID || focusOwed {
            focusOwed = false
            send(.focus(windowID: window.remoteID))
        }
    }

    /// The user sends this window back: it fades once the host has it off
    /// the stage.
    func sendsBack(_ id: UInt32) {
        if windows[id] != nil { sentBack.insert(id) }
    }

    func dismiss(_ id: UInt32) { dismissed.insert(id) }

    func fetching(_ id: UInt32) { dismissed.remove(id) }

    /// Another device fetched this window from the host: it goes from here
    /// at once, without waiting for the next layout to leave it out.
    func letGo(of id: UInt32) {
        guard let window = windows[id] else { return }
        window.releaseFloating()
        window.parent?.removeChildWindow(window)
        if window.info.layer == 0 { window.leave() } else { window.orderOut(nil) }
        windows[id] = nil
        let waited = kept.contains(id)
        kept.remove(id)
        layout.removeAll { $0.id == id }
        minimized.remove(id)
        if frontID == id { frontID = nil }
        if drag?.id == id { drag = nil }
        handle.follow(handleOwner())
        reportApps()
        if windows.isEmpty, hadWindows {
            hadWindows = false
            onEmpty?()
        }
        if waited { cameBack() }
    }

    // MARK: Inspection (for tests and debugging)

    func window(id: UInt32) -> MirrorWindow? { windows[id] }

    /// Like `window(matching:)`, but also finds a window sitting in the Dock.
    func anyWindow(matching text: String) -> MirrorWindow? {
        let needle = text.lowercased()
        return windows.values.first {
            $0.info.layer == 0 && ($0.info.app.lowercased().contains(needle) || $0.info.title.lowercased().contains(needle))
        }
    }

    /// The front window whose title matches, or else the front one whose app
    /// does: an app's name also matches its dialogs and the like.
    func window(matching text: String) -> MirrorWindow? {
        let needle = text.lowercased()
        let normal = layout.filter { $0.layer == 0 }
        let found = normal.first { $0.title.lowercased().contains(needle) }
            ?? normal.first { $0.app.lowercased().contains(needle) }
        return found.flatMap { windows[$0.id] }
    }

    /// The local window a click at this point of the screen lands on.
    func frontWindow(at point: CGPoint) -> MirrorWindow? {
        layout.lazy.compactMap { self.windows[$0.id] }.first { $0.isVisible && $0.frame.contains(point) }
    }

    var cursorImages: [UInt32: NSImage] { cursors.images }
    var minimizedDescription: [[String: Any]] {
        minimized.sorted().map { ["mac": macName, "id": $0, "inDock": windows[$0]?.isMiniaturized ?? false] }
    }

    var cursorDescription: [String: Any] {
        ["id": cursors.currentID, "known": cursors.count,
         "size": [cursors.current.image.size.width, cursors.current.image.size.height],
         "hotSpot": [cursors.current.hotSpot.x, cursors.current.hotSpot.y]]
    }

    /// For tests: the ordinary windows here that are on the screen, front first.
    var shownWindows: [MirrorWindow] {
        layout.filter { $0.layer == 0 }.compactMap { windows[$0.id] }.filter(\.isVisible)
    }

    func describe() -> [[String: Any]] {
        layout.map { info in
            let window = windows[info.id]
            return [
                "mac": macName, "macID": mac,
                "id": info.id, "app": info.app, "title": info.title, "layer": info.layer,
                "stageFrame": [info.frame.x, info.frame.y, info.frame.width, info.frame.height],
                "localFrame": window.map { [$0.frame.minX, $0.frame.minY, $0.frame.width, $0.frame.height] } ?? [],
                "key": window?.isKeyWindow ?? false, "visible": window?.isVisible ?? false,
                "level": window?.level.rawValue ?? -1,
                "floatsOver": (window?.parent as? MirrorWindow).map { Int($0.remoteID) } ?? 0,
                "inDock": window?.isMiniaturized ?? false,
                "pulled": info.pulled ?? false,
                "waiting": window?.isWaiting ?? false,
                "closeButton": info.closeButton.map { [$0.x, $0.y, $0.width, $0.height] } ?? [],
            ]
        }
    }
}

// MARK: - A lost connection

extension MirrorManager {
    /// The host has a stage for this Mac.
    var hasStage: Bool { session != nil }
    /// Windows are here that are not on the host's stage.
    var keepsWindows: Bool { !kept.isEmpty }
    /// Some of them are on the screen, not in the Dock.
    var isReturning: Bool { kept.isReturning }

    /// The connection is lost, or about to be made anew. The ordinary windows
    /// stay as they are, and wait. Also when they were still coming back
    /// from the time before.
    func hold() {
        session = nil
        alongTimer?.invalidate()
        alongTimer = nil
        pendingTimer?.invalidate()
        pending.removeAll()
        lastGeometry = nil
        overdue = false
        orderAsked = nil
        // The host lets go of every key and button itself when a session ends.
        keysDown.removeAll()
        buttonsDown.removeAll()
        drag = nil
        lastSentPoint = nil
        // A send-back that the host has not shown yet still stands.
        for id in sentBack { letGo(of: id) }
        sentBack.removeAll()
        dismissed.removeAll()
        // The next session has not been told.
        inputSourceSent = nil

        let shown = layout.filter { $0.layer == 0 }.map(\.id)
        let docked = minimized.subtracting(shown).sorted()
        kept.lost((shown + docked).compactMap { id in
            guard let window = windows[id] else { return nil }
            // Where it is here: a window being dragged is ahead of the host.
            let corner = mapping.stage(fromLocal: CGPoint(x: window.frame.minX, y: window.frame.maxY))
            return KeptWindows.Window(id: id, pid: window.info.pid, frame: CGRect(origin: corner, size: window.frame.size),
                                      fetched: window.info.pulled == true)
        })
        returning = true
        // Counted from the loss, not from the attempts that follow it.
        guard waitingTimer == nil else { return }
        waitingTimer = Timer.scheduledTimer(withTimeInterval: KeptWindows.unseen, repeats: false) { [weak self] _ in
            self?.waitingTimer = nil
            self?.showWaiting()
        }
    }

    /// The interruption has lasted long enough to be shown.
    private func showWaiting() {
        guard kept.isReturning else { return }
        if session == nil {
            removeFloating()
            // The pointer's shape was the remote app's.
            cursors = CursorStore()
            cursorChanged()
        }
        for window in windows.values where kept.contains(window.remoteID) && !kept.isDocked(window.remoteID) {
            window.setWaiting(true)
        }
        keyWindowChanged()
    }

    /// Menus and tooltips go with the old session, even if the last
    /// ordinary window leaves before the wait is long enough to show.
    private func removeFloating() {
        for id in Array(windows.keys) where windows[id]?.info.layer ?? 0 > 0 {
            letGo(of: id)
        }
    }

    /// The host is back and says which windows it has. Those that are not
    /// coming back leave; the others are to be fetched, in this order, each
    /// with whether it takes the host's keyboard: only the one that has the
    /// keyboard here, so that coming back by itself disturbs nobody.
    func listed(_ list: [WindowInfo]) -> (decision: KeptWindows.Decision, keyboard: UInt32?) {
        let inDock = Set(windows.values.filter(\.isMiniaturized).map(\.remoteID))
        let decision = kept.listed(list, inDock: inDock)
        for id in decision.gone + Array(decision.taken.keys) { letGo(of: id) }
        // In the Dock as one minimized on the host is: in no layout.
        minimized.formUnion(kept.docked)
        layout.removeAll { kept.isDocked($0.id) }
        var keyboard: UInt32?
        if NSApp.isActive, let key = NSApp.keyWindow as? MirrorWindow, owns(key) {
            // A sheet has the keyboard for the window it belongs to.
            let candidates = [key.remoteID, fetchedWindow(for: key)?.remoteID]
            keyboard = candidates.compactMap { $0 }.first { id in decision.fetch.contains { $0.id == id } }
        }
        if !decision.fetch.isEmpty { focusOwed = keyboard == nil }
        cameBack()
        return (decision, keyboard)
    }

    /// The new session's stage is there: the windows that wait are on it, or
    /// about to be.
    func resume(session: RemoteSession, stage: StageInfo, screen: NSScreen) {
        self.session = session
        mapping = StageMapping(localVisible: screen.visibleFrame, stageVisible: stage.visible.cgRect)
        scale = stage.scale
        // Pictures are counted anew, and the last one is of a stage that is gone.
        shownSeq = 0
        buffer = nil
        region = .zero
        pendingTimer?.invalidate()
        pending.removeAll()
        lastGeometry = nil
        overdue = false
        hostOrder = []
        // So are the pointer's shapes.
        cursors = CursorStore()
        cursorChanged()
    }

    /// The host has taken its stage down, for nothing was left on it. What
    /// is in the Dock here and was not fetched again stays there. False when
    /// that is nothing.
    func stageClosed() -> Bool {
        guard keepsWindows else { return false }
        session = nil
        keysDown.removeAll()
        buttonsDown.removeAll()
        drag = nil
        lastSentPoint = nil
        inputSourceSent = nil
        pendingTimer?.invalidate()
        pending.removeAll()
        lastGeometry = nil
        alongTimer?.invalidate()
        alongTimer = nil
        for id in Array(windows.keys) where !kept.contains(id) { letGo(of: id) }
        return keepsWindows
    }

    /// The host's answer to a fetch. False when it is not about a window that waited.
    func answered(_ id: UInt32, ok: Bool) -> Bool {
        guard kept.answered(id, ok: ok) else { return false }
        if ok {
            // The layout with it in may have come before the answer.
            if overdue { applyAgain() }
        } else {
            letGo(of: id)
            cameBack()
        }
        return true
    }

    /// Whether the window waits: sending it back means closing it here.
    func waits(_ id: UInt32) -> Bool { kept.contains(id) }

    /// Whether the host has been asked for it and has not answered.
    func isAsked(_ id: UInt32) -> Bool { kept.isAsked(id) }

    /// The host has had time enough: what is not here by now leaves.
    func giveUpReturning(cancel: (UInt32, Bool) -> Void = { _, _ in }) -> [UInt32] {
        let before = kept
        let left = kept.giveUp()
        for id in left {
            if before.isAsked(id) || before.isComing(id) { cancel(id, before.isAsked(id)) }
            letGo(of: id)
        }
        if !left.isEmpty { cameBack() }
        return left
    }

    /// A window that waited has its picture again, or has left.
    private func cameBack() {
        guard returning else { return }
        if !kept.onlyAlongLeft {
            alongTimer?.invalidate()
            alongTimer = nil
        }
        if !kept.isReturning {
            returning = false
            waitingTimer?.invalidate()
            waitingTimer = nil
            if session == nil { removeFloating() }
            settleOrder()
        } else if kept.onlyAlongLeft, alongTimer == nil {
            alongTimer = Timer.scheduledTimer(withTimeInterval: KeptWindows.toComeAlong, repeats: false) { [weak self] _ in
                self?.alongTimer = nil
                guard let self, self.session != nil, self.kept.onlyAlongLeft else { return }
                _ = self.giveUpReturning()
            }
        }
        // Not in the middle of a layout. The window with the keyboard may be
        // the one that is back: its app's menus, the clipboard and the input
        // source go with it.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.session != nil else { return }
            self.keyWindowChanged()
            if NSApp.isActive, let key = NSApp.keyWindow as? MirrorWindow, self.owns(key) { self.windowBecameKey(key) }
        }
    }

    /// All are back. If the host has them in another order (someone used it
    /// meanwhile), it is asked for the one here while the user works in one
    /// of them; otherwise the host's is taken.
    private func settleOrder() {
        guard session != nil else { return }
        let here = layout.filter { $0.layer == 0 && hostOrder.contains($0.id) }.map(\.id)
        guard here != hostOrder else { return }
        if NSApp.isActive, owns(NSApp.keyWindow) {
            for id in here.reversed() { send(.focus(windowID: id)) }
            orderAsked = (here, uptime() + 1.5)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + (orderAsked == nil ? 0 : 1.6)) { [weak self] in self?.applyAgain() }
    }

    /// Whether the order of the windows here stands, whatever the host's is.
    private func orderStands() -> Bool {
        if let asked = orderAsked, uptime() > asked.until || hostOrder.filter({ asked.ids.contains($0) }) == asked.ids {
            orderAsked = nil
        }
        return returning || orderAsked != nil
    }

    /// The host's layout, with the windows that wait at the places they had.
    private func merged(_ incoming: [StageWindow]) -> [StageWindow] {
        let onStage = Dictionary(incoming.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let waiting = Set(windows.keys.filter { kept.contains($0) && !kept.isDocked($0) })
        return KeptWindows.order(before: layout.map(\.id), onStage: incoming.map(\.id), waiting: waiting).compactMap { id in
            waiting.contains(id) ? windows[id]?.info : onStage[id]
        }
    }

    private func applyAgain() {
        guard session != nil, let lastGeometry else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        apply(lastGeometry)
        refreshContents()
        CATransaction.commit()
    }

    /// The user took a window out of the Dock that has not been fetched since
    /// the connection was lost.
    private func keptWindowLeftDock(_ window: MirrorWindow) {
        let id = window.remoteID
        minimized.remove(id)
        if !layout.contains(where: { $0.id == id }) { layout.insert(window.info, at: 0) }
        reportApps()
        // With the connection away it waits like the others.
        guard let again = kept.leftDock(id) else { return }
        alongTimer?.invalidate()
        alongTimer = nil
        returning = true
        window.setWaiting(true)
        handle.follow(handleOwner())
        onFetch?(again, true)
    }
}

// MARK: - Dropped files

extension MirrorManager {
    /// What a drag of files over a fetched window may do: copy them to the
    /// host, for a host that takes files.
    func dropOperation(_ info: NSDraggingInfo) -> NSDragOperation {
        guard session?.takesFiles == true, takesInput(info.draggingDestinationWindow) else { return [] }
        let pasteboard = info.draggingPasteboard
        let files = pasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        let promised = pasteboard.canReadObject(forClasses: [NSFilePromiseReceiver.self], options: nil)
        return files || promised ? .copy : []
    }

    /// Sends the files let go on a fetched window to the host, to be dropped
    /// on the same spot there. Files an app only promises (Photos, Mail) are
    /// written to a folder of Paperboat's first.
    func performDrop(_ info: NSDraggingInfo) -> Bool {
        guard let session, session.takesFiles, let window = info.draggingDestinationWindow, takesInput(window) else { return false }
        let point = mapping.stage(fromLocal: window.convertPoint(toScreen: info.draggingLocation))
        let pasteboard = info.draggingPasteboard
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if !urls.isEmpty {
            let files = urls.filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
            guard !files.isEmpty else {
                onDropNotice?(DropCopy.folders)
                return false
            }
            sendFiles(files, at: point)
            return true
        }
        let promises = pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self], options: nil) as? [NSFilePromiseReceiver] ?? []
        guard !promises.isEmpty,
              let folder = try? FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                       appropriateFor: FileManager.default.temporaryDirectory, create: true)
        else { return false }
        let group = DispatchGroup()
        let lock = NSLock()
        var received: [URL] = []
        for promise in promises {
            group.enter()
            promise.receivePromisedFiles(atDestination: folder, options: [:], operationQueue: Self.promiseQueue) { url, error in
                if error == nil {
                    lock.lock(); received.append(url); lock.unlock()
                }
                group.leave()
            }
        }
        group.notify(queue: .main) { [weak self, weak session, weak window] in
            // The promised files can take longer than the connection. Their
            // drop point belongs to the stage the user dropped them on.
            guard let self, let session, self.session === session, let window, self.takesInput(window) else {
                try? FileManager.default.removeItem(at: folder)
                self?.onDropNotice?(DropCopy.failed)
                return
            }
            let files = received.filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
            guard !files.isEmpty else {
                try? FileManager.default.removeItem(at: folder)
                self.onDropNotice?(received.isEmpty ? DropCopy.failed : DropCopy.folders)
                return
            }
            self.sendFiles(files, at: point) { try? FileManager.default.removeItem(at: folder) }
        }
        return true
    }

    private static let promiseQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.qualityOfService = .userInitiated
        return queue
    }()

    /// While they go, Finder shows how far on each file's icon.
    private func sendFiles(_ files: [URL], at point: CGPoint, done: @escaping () -> Void = {}) {
        let progresses = files.map { url -> Progress in
            let progress = Progress(totalUnitCount: 1000)
            progress.kind = .file
            progress.fileOperationKind = .uploading
            progress.fileURL = url
            progress.isCancellable = false
            progress.publish()
            return progress
        }
        let id = session?.sendFiles(files.map { RemoteSession.OutgoingFile(url: $0) }, at: point, progress: { share in
            for progress in progresses { progress.completedUnitCount = Int64(share * 1000) }
        }, sent: { [weak self] ok in
            for progress in progresses { progress.unpublish() }
            if !ok { self?.onDropNotice?(DropCopy.failed) }
            done()
        })
        if id == nil {
            for progress in progresses { progress.unpublish() }
            let total = files.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
            onDropNotice?(total > FileDrop.limit || files.count > FileDrop.maxFiles ? DropCopy.tooLarge : DropCopy.failed)
            done()
        }
    }
}

