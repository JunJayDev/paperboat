import AppKit
import PaperboatKit

/// Knows which windows exist on the host, moves them onto the stage and back,
/// and reports what is on the stage.
final class WindowDirector {
    private let stage: Stage
    /// Where each pulled window was before it was moved to the stage.
    /// `HomeKeeper` has the same on disk, for a host started after this one
    /// was killed.
    private var home: [CGWindowID: (pid: pid_t, frame: CGRect)] = [:]
    /// Tells this stage's windows from another's there.
    private let owner = UUID()
    /// The sizes `HomeKeeper` was last told, and when.
    private var sizesTold: (sizes: [CGWindowID: CGSize], time: Double) = ([:], -.infinity)
    /// Each pulled window's close button, measured from its top-left corner.
    private var closeButtons: [CGWindowID: CGRect] = [:]
    private let lock = NSLock()
    private var appNames: [pid_t: AppInfo] = [:]
    private struct AppInfo {
        var name: String
        var bundleID: String?
        /// The system's furniture: never on the client.
        var chrome: Bool
        /// Neither Apple's nor an input method: its floating windows on the
        /// stage are its own business unless it has a window there.
        var foreign: Bool
    }
    /// Apps whose floating windows sit on the stage without belonging to
    /// anything fetched: a dictation app's bar that follows the display in
    /// use, say. Kept out of the picture and the list of the stage's apps.
    private var overlayApps: Set<pid_t> = []
    /// The windows on the stage that came to it by themselves and have not
    /// gone home yet (`StageStrays`): not in the picture, nor in what the
    /// client is told.
    private var strays: Set<CGWindowID> = []
    /// Called off the main queue when `overlayApps` or `strays` changes.
    var onLeftOutChanged: ((Capture.LeftOut) -> Void)?

    /// What became of a pulled window that is no longer on the stage.
    private enum Absence {
        /// Being found out; until then the window is reported as still there.
        case checking(since: Double)
        case minimized(checked: Double)
    }
    private var absent: [CGWindowID: Absence] = [:]
    /// AX moves the origin and size separately. Between those writes a
    /// window can be mostly outside the display for a capture frame.
    private var placing: Set<CGWindowID> = []
    /// How each pulled window looked when it was last seen on the stage.
    private var lastSeen: [CGWindowID: StageWindow] = [:]
    private let absenceQueue = DispatchQueue(label: "paperboat.absence", qos: .userInitiated)

    /// The part of the stage a client with a small screen is looking at, in
    /// global coordinates: where it last asked for its window to be. Nil for
    /// a client that sees the whole stage.
    private var lookedAt: CGRect?
    /// The client is a Mac, whose screen the stage was made for. It names a
    /// window's place too, when it takes one over at the screen's edge or
    /// fetches it again after a lost connection, and is not looking at that
    /// part alone: what its apps open by themselves stays where they put it.
    private let wholeInSight: Bool
    /// Windows that opened by themselves and have been brought into that
    /// part of the stage, or found to be there already.
    private var arranged: Set<CGWindowID> = []

    /// Where the windows that existed before the stage were then. A window
    /// that comes back to the stage by itself, as macOS brings windows back
    /// to an arrangement of displays it has seen, is sent home again; see
    /// `StageStrays` and `sendHomeStrays`.
    private var before: [CGWindowID: (pid: pid_t, frame: CGRect)]
    private var strayVisits: [CGWindowID: StrayVisits] = [:]
    /// Windows about to be pulled: one that is on the stage already, by
    /// itself, is not sent home from under the pull.
    private var expected: Set<CGWindowID> = []
    /// A hung app holds up only its own window.
    private let strayQueue = DispatchQueue(label: "paperboat.strays", qos: .userInitiated, attributes: .concurrent)
    private let created = uptime()

    /// `windowsBefore`: every window as it was just before the stage was
    /// made, on screen or not (a hidden app's, a minimized one, another
    /// Space's), since any of them may come back to the stage later.
    init(stage: Stage, windowsBefore: [ServerWindow] = [], wholeInSight: Bool = false) {
        self.stage = stage
        self.wholeInSight = wholeInSight
        before = Dictionary(windowsBefore.filter { $0.layer == 0 }.map { ($0.id, ($0.pid, $0.bounds)) },
                            uniquingKeysWith: { first, _ in first })
    }

    /// These are about to be pulled.
    func expect(_ ids: Set<CGWindowID>) {
        lock.withLock { expected.formUnion(ids) }
    }

    /// Call with `lock` held. Takes out of `windows` those the system moved
    /// to the stage by itself, when it appeared or later, and asks them to go
    /// home until they have.
    private func sendHomeStrays(_ windows: inout [StageWindow]) {
        guard !before.isEmpty else { return }
        let now = uptime(), age = now - created
        let sinceAction = now - lastAction
        let pulledApps = Set(home.values.map(\.pid))
        var here: Set<CGWindowID> = []
        windows.removeAll { window in
            guard window.layer == 0, home[window.id] == nil, let was = before[window.id] else { return false }
            guard !expected.contains(window.id) else { return true }
            guard StageStrays.sendsHome(age: age, appHasPulledWindow: pulledApps.contains(was.pid),
                                        sinceAction: sinceAction) else {
                // Its app's doing, after the device did something there:
                // from now on an ordinary window that opened here.
                before[window.id] = nil
                return false
            }
            here.insert(window.id)
            if strayVisits[window.id, default: StrayVisits()].onStage(now: now), let visit = strayVisits[window.id] {
                strayQueue.async { self.sendHome(window, was: was, age: age, visit: visit) }
            }
            return true
        }
        for id in strays.subtracting(here) { strayVisits[id]?.away() }
        strays = here
    }

    /// Asks a stray once to go back to where it was. `strayQueue`.
    private func sendHome(_ window: StageWindow, was: Home, age: Double, visit: StrayVisits) {
        defer { lock.withLock { strayVisits[window.id]?.answered(now: uptime()) } }
        let stray = AXWindow.find(pid: was.pid, windowID: window.id)
        // Fetched in the meantime: then the stage is its place.
        guard !lock.withLock({ home[window.id] != nil || expected.contains(window.id) }) else { return }
        let place = homePlace(was.frame)
        if let stray {
            stray.limitWait(0.4)
            stray.setFrame(place)
        }
        let left = ServerWindow.lookup(window.id).map { !stage.bounds.contains(CGPoint(x: $0.bounds.midX, y: $0.bounds.midY)) } ?? true
        // Said for the first visits only: a window may keep coming.
        guard visit.visits <= 3 else { return }
        if left {
            Log.info("windows: \(window.id) (\(window.app): \(window.title)) came to the stage by itself "
                     + "\(String(format: "%.1f", age)) s after it appeared; back to \(place)"
                     + (visit.asked > 1 ? ", asked \(visit.asked) times" : ""))
        } else if visit.asked == 4 {
            Log.info("windows: \(window.id) (\(window.app): \(window.title)) came to the stage by itself and does not leave "
                     + "(\(stray == nil ? "its app does not answer" : "it stayed where it was")); not in the picture, still asking")
        }
    }

    /// Where a window that was at `frame` before the stage goes back to.
    private func homePlace(_ frame: CGRect) -> CGRect {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        CGGetActiveDisplayList(16, &ids, &count)
        // The main display comes first in the list.
        return StageStrays.place(for: frame, displays: ids.prefix(Int(count)).filter { !stage.displayIDs.contains($0) }.map(CGDisplayBounds))
    }

    /// Before a press, a tap or a scroll at `point` (global): what is there
    /// must not be a stray, which the client does not see and did not mean.
    /// One in front of the client's window goes behind it. False when it
    /// could not be put there; the input is then left out.
    func makeWay(at point: CGPoint) -> Bool {
        let (strays, pulled) = lock.withLock { (self.strays, Set(home.values.map(\.pid))) }
        guard !strays.isEmpty else { return true }
        let cursor = Int(CGWindowLevelForKey(.cursorWindow))
        func windows() -> [ServerWindow] {
            ServerWindow.onScreen().filter { $0.layer >= 0 && $0.layer < cursor && $0.alpha > 0.01 && $0.bounds.contains(point) }
        }
        let there = windows()
        guard let top = there.first, strays.contains(top.id) else { return true }
        // A scroll is many events; one that cannot get through is not tried
        // for each of them.
        guard uptime() - lastWayTry > 0.5 else { return false }
        lastWayTry = uptime()
        if let mine = there.first(where: { !strays.contains($0.id) && pulled.contains($0.pid) }),
           let window = AXWindow.find(pid: mine.pid, windowID: mine.id) {
            window.focus()
            let deadline = uptime() + 0.4
            while uptime() < deadline {
                Thread.sleep(forTimeInterval: 0.015)
                guard let top = windows().first, strays.contains(top.id) else {
                    Log.info("windows: \(mine.id) in front of \(top.id), which came to the stage by itself, for the client's click")
                    return true
                }
            }
        }
        Log.info("windows: \(top.id), which came to the stage by itself, lies over the client's click; the click is left out")
        return false
    }

    /// Session queue.
    private var lastWayTry = -Double.infinity

    // MARK: Catalog

    /// System processes whose windows are furniture, not something to paperboat.
    private static let chromeBundles: Set<String> = [
        "com.apple.dock", "com.apple.WindowManager", "com.apple.controlcenter",
        "com.apple.notificationcenterui", "com.apple.systemuiserver", "com.apple.wallpaper.agent",
        "com.apple.Spotlight", "com.apple.screencaptureui",
        // Paperboat Host itself: its setup window and its pairing question.
        Bundle.main.bundleIdentifier ?? "com.whyeung.ferry.host",
    ]

    /// The identifiers Paperboat's apps start with here: the fixed one and,
    /// for a build made under another, that of the Paperboat this host lives in
    /// (Paperboat.app/Contents/Library/LoginItems/Paperboat Host.app).
    static let ownFamilies: [String] = {
        let paperboat = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let enclosing = paperboat.pathExtension == "app" ? Bundle(url: paperboat)?.bundleIdentifier : nil
        return Array(Set([OwnApps.family, enclosing].compactMap { $0 })).sorted()
    }()

    /// Whether a process is one of Paperboat's own apps (see `OwnApps`).
    static func isOwnApp(_ pid: pid_t) -> Bool {
        OwnApps.contains(NSRunningApplication(processIdentifier: pid)?.bundleIdentifier, families: ownFamilies)
    }

    private func appInfo(_ pid: pid_t) -> AppInfo {
        lock.lock(); defer { lock.unlock() }
        if let known = appNames[pid] { return known }
        let app = NSRunningApplication(processIdentifier: pid)
        let bundleID = app?.bundleIdentifier
        // An input method's candidates belong to whatever is being typed in.
        let inputMethod = app?.bundleURL?.path.contains("/Input Methods/") ?? false
        let info = AppInfo(name: app?.localizedName ?? "", bundleID: bundleID,
                           chrome: app == nil || bundleID.map(Self.chromeBundles.contains) ?? false,
                           foreign: app != nil && !(bundleID?.hasPrefix("com.apple.") ?? false) && !inputMethod)
        appNames[pid] = info
        return info
    }

    /// What each app says its windows are, for the lists of all devices.
    private static let answers = AppAnswers<[AXWindow.Facts]> { work in answerQueue.async(execute: work) }
    private static let answerQueue = DispatchQueue(label: "paperboat.catalog", qos: .userInitiated, attributes: .concurrent)
    private static let slowApps = SlowApps()
    private static let listIcons = ListIcons()

    /// Says in the log which app is slow to list its windows: once, until it
    /// has been quick again.
    private final class SlowApps {
        private let lock = NSLock()
        private var slow: Set<pid_t> = []

        func took(_ seconds: Double, answered: Bool, pid: pid_t) {
            let late = !answered || seconds > 1
            let news = lock.withLock {
                if !late { slow.remove(pid) }
                return late && slow.insert(pid).inserted
            }
            guard news else { return }
            let name = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "\(pid)"
            Log.info("windows: \(name) " + (answered ? "took" : "gave no answer in")
                     + String(format: " %.1f s to list its windows; listed as it was before until then", seconds))
        }
    }

    /// Every window the user could pull: the standard windows of ordinary apps,
    /// on any desktop, minimized ones included.
    static func catalog(stageBounds: CGRect?, iconSide: Int = 64) -> (windows: [WindowInfo], icons: [AppIcon]) {
        var windows: [WindowInfo] = []
        var icons: [AppIcon] = []
        let depths = depths()
        let apps = NSWorkspace.shared.runningApplications.filter {
            // Paperboat's own windows are not for taking; `pull` refuses them too.
            $0.activationPolicy == .regular && !OwnApps.contains($0.bundleIdentifier, families: ownFamilies)
        }
        // All apps at once, and not waited for long: a slow one (busy, asleep,
        // hung) is listed as it was before (`AppAnswers`).
        let said = answers.answers(of: apps.map(\.processIdentifier)) { pid in
            let asked = uptime()
            let list = AXWindow.facts(of: pid)
            slowApps.took(uptime() - asked, answered: list != nil, pid: pid)
            return list
        }
        var server: [pid_t: [ServerWindow]]?
        func onStage(_ frame: CGRect) -> Bool { stageBounds?.contains(CGPoint(x: frame.midX, y: frame.midY)) ?? false }
        let found = apps.map { app -> [WindowInfo] in
            let pid = app.processIdentifier
            func info(_ id: CGWindowID, _ title: String, _ frame: CGRect, minimized: Bool) -> WindowInfo {
                WindowInfo(id: id, pid: pid, app: app.localizedName ?? "", bundleID: app.bundleIdentifier,
                           title: title, width: frame.width, height: frame.height,
                           onStage: onStage(frame), minimized: minimized, depth: depths[id])
            }
            func infos(_ list: [AXWindow.Facts]) -> [WindowInfo] {
                list.map { info($0.id, $0.title, $0.frame, minimized: $0.minimized) }
            }
            let last: [WindowInfo]?
            switch said[pid] {
            case .now(let list): return infos(list)
            case .before(let list): last = infos(list)
            case .nothing, nil: last = nil
            }
            // Every window of the Mac: only when an app is late.
            let all = server ?? Dictionary(grouping: ServerWindow.all(), by: \.pid)
            server = all
            let bounds = Dictionary((all[pid] ?? []).map { ($0.id, $0.bounds) }, uniquingKeysWith: { first, _ in first })
            return StandInWindows.windows(last: last, seen: (all[pid] ?? []).map {
                StandInWindows.Seen(id: $0.id, bounds: $0.bounds, title: $0.title, ordinary: depths[$0.id] != nil && $0.alpha > 0.01)
            }) { info($0.id, $0.title, $0.bounds, minimized: false) }.map { window in
                var window = window
                if !window.minimized, let frame = bounds[window.id] { window.onStage = onStage(frame) }
                return window
            }
        }
        for (app, list) in zip(apps, found) where !list.isEmpty {
            windows += list
            if let png = listIcons.png(of: app, side: iconSide) {
                icons.append(AppIcon(pid: app.processIdentifier, png: png))
            }
        }
        listIcons.keep(apps)
        return (windows, icons)
    }

    /// How many ordinary windows lie in front of each one on screen.
    private static func depths() -> [CGWindowID: Int] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[CFString: Any]] ?? []
        let ids = list.filter { $0[kCGWindowLayer] as? Int == 0 }.compactMap { $0[kCGWindowNumber] as? CGWindowID }
        return Dictionary(zip(ids, 0...), uniquingKeysWith: { first, _ in first })
    }

    /// The windows of an app that can be fetched: standard windows and
    /// dialogs of some size, front to back.
    static func fetchable(of pid: pid_t) -> [AXWindow] {
        AXWindow.windows(of: pid).filter { window in
            guard window.windowID != nil, let frame = window.frame, frame.width >= 80, frame.height >= 60 else { return false }
            let subrole = window.subrole
            return subrole == kAXStandardWindowSubrole as String || subrole == kAXDialogSubrole as String
        }
    }

    /// An app's icon as a PNG of `side` pixels square.
    static func iconPNG(_ icon: NSImage?, side: Int) -> Data? {
        guard let icon else { return nil }
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        icon.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
    }

    // MARK: Pull and release

    enum PullError: Error, CustomStringConvertible {
        case notFound, notResponding, fullScreen, wouldNotMove, paperboats
        var description: String {
            switch self {
            case .paperboats: return "That window is Paperboat's own."
            case .notFound: return "That window no longer exists."
            case .notResponding: return "That app is not responding."
            case .fullScreen: return "The window is in full screen on the host. Leave full screen there first."
            case .wouldNotMove: return "The window refused to move to the stage."
            }
        }
    }

    /// A rectangle given in stage points, in global coordinates, kept inside
    /// the part of the stage windows may use.
    private func global(_ frame: CGRect) -> CGRect {
        let area = stage.visible.offsetBy(dx: stage.origin.x, dy: stage.origin.y)
        let size = CGSize(width: min(max(frame.width, 1), area.width), height: min(max(frame.height, 1), area.height))
        let wanted = frame.offsetBy(dx: stage.origin.x, dy: stage.origin.y).origin
        return CGRect(x: min(max(wanted.x, area.minX), area.maxX - size.width),
                      y: min(max(wanted.y, area.minY), area.maxY - size.height),
                      width: size.width, height: size.height).integral
    }

    /// Moves a window onto the stage: into `frame` (stage points) when the
    /// client names one, otherwise centered and shrunk to fit if needed.
    /// `home`: where it goes back to, when not where it is now (a window
    /// handed over by dragging it to the edge goes back to where the drag
    /// began).
    func pull(_ id: CGWindowID, focus: Bool, frame wanted: CGRect? = nil, home homeFrame: CGRect? = nil) throws {
        defer { lock.withLock { _ = expected.remove(id) } }
        let answers = wake(id)
        guard let window = locate(id) else { throw answers ? PullError.notFound : PullError.notResponding }
        // Not listed, but a client may still name it (an older list, a
        // made-up number): Paperboat's own windows never go.
        if Self.isOwnApp(window.pid) {
            Log.info("windows: \(id) is Paperboat's own; not pulled")
            throw PullError.paperboats
        }
        if window.isFullScreen { throw PullError.fullScreen }
        if let app = NSRunningApplication(processIdentifier: window.pid), app.isHidden {
            app.unhide()
            waitUntilShown(id)
        }
        if window.isMinimized {
            window.setMinimized(false)
            Thread.sleep(forTimeInterval: 0.4)
        }
        guard var frame = window.frame else { throw PullError.notFound }
        lock.lock()
        // The system may have moved it to the stage already, when the stage
        // appeared (see `before`): home is where it was before that.
        if let was = before[id] { frame = was.frame }
        let goesTo = home[id]?.frame ?? homeFrame ?? frame
        if home[id] == nil { home[id] = (window.pid, goesTo) }
        arranged.insert(id)
        absent[id] = nil
        placing.insert(id)
        lock.unlock()
        defer { lock.withLock { _ = placing.remove(id) } }
        // Pulling a window brings its app forward; the app in front before
        // the first gets the keyboard back once every stage is gone.
        if focus { HostShared.host.noteFront() }

        let target: CGRect
        if let wanted {
            target = global(wanted)
            look(at: target)
        } else {
            let area = stage.visible.offsetBy(dx: stage.origin.x, dy: stage.origin.y)
            let size = CGSize(width: min(frame.width, area.width), height: min(frame.height, area.height))
            target = CGRect(x: area.midX - size.width / 2, y: area.midY - size.height / 2,
                            width: size.width, height: size.height).integral
        }
        HomeKeeper.shared.hold(id, pid: window.pid, home: goesTo, size: target.size, by: owner)
        stage.opening?.moveBegins()
        window.setFrame(target)
        if wanted != nil { keepOnStage(window) }
        if focus { window.focus() }
        var moved = confirmedFrame(of: window, id: id)
        if moved == nil, holds(id), uptime() - created < 2 {
            // The stage is ready within a fraction of a second after it
            // appears. An app that has not heard of the new display yet may
            // keep its window on those it knows: ask it once more.
            Log.info("windows: \(id) did not come to the new stage; asked again")
            window.setFrame(target)
            if wanted != nil { keepOnStage(window) }
            moved = confirmedFrame(of: window, id: id)
        }
        guard let now = moved else {
            throw PullError.wouldNotMove
        }
        HomeKeeper.shared.saw([id: now.size], by: owner)
        stage.opening?.reached(.moved)
        let button = window.closeButton
        lock.lock()
        closeButtons[id] = button
        lock.unlock()
        Log.info("windows: pulled \(id) (\(window.title)) from \(frame) to \(now)")
    }

    /// Windows queue. Waits for a hidden app's window to be back on screen.
    /// They come back all at once and without an animation, so one that the
    /// window server has twice at the same place stays there. One on another
    /// Space, or minimized, does not come: 0.3 s is the longest wait.
    private func waitUntilShown(_ id: CGWindowID) {
        let deadline = uptime() + 0.3
        var last: CGRect?
        while uptime() < deadline {
            let now = ServerWindow.onScreen().first { $0.id == id && $0.alpha > 0.01 }?.bounds
            if let now, now == last { return }
            last = now
            Thread.sleep(forTimeInterval: 0.02)
        }
    }

    /// AX can still report the old display while WindowServer is already
    /// capturing the window on this stage. Only wait on the windows queue
    /// when the first AX read didn't confirm the move.
    private func confirmedFrame(of window: AXWindow, id: CGWindowID) -> CGRect? {
        let bounds = stage.bounds
        if let frame = window.frame, bounds.contains(CGPoint(x: frame.midX, y: frame.midY)) { return frame }
        let deadline = uptime() + 0.4
        while holds(id) {
            if let live = ServerWindow.lookup(id), live.pid == window.pid, live.alpha > 0.01,
               bounds.contains(CGPoint(x: live.bounds.midX, y: live.bounds.midY)) {
                return live.bounds
            }
            guard uptime() < deadline else { break }
            Thread.sleep(forTimeInterval: 0.025)
        }
        return nil
    }

    /// Gives a window on the stage another rectangle (stage points). Returns
    /// the rectangle it took, which its app may have had a say in, or nil
    /// when the window is gone.
    func place(_ id: CGWindowID, frame: CGRect) -> CGRect? {
        guard let window = locate(id), isHere(window) else { return nil }
        lock.lock()
        placing.insert(id)
        absent[id] = nil
        lock.unlock()
        defer {
            lock.lock()
            placing.remove(id)
            lock.unlock()
        }
        let target = global(frame)
        look(at: target)
        if window.frame != target { window.setFrame(target) }
        keepOnStage(window)
        guard let now = window.frame else { return nil }
        if now != target { Log.info("windows: \(id) asked to be \(target), is \(now)") }
        return now.offsetBy(dx: -stage.origin.x, dy: -stage.origin.y)
    }

    /// An app may refuse the size it was asked for. A window that came out
    /// larger than its rectangle would hang over the stage's right or bottom
    /// edge, where nothing is captured: move it back until all of it is on
    /// the stage, or its top-left corner is.
    private func keepOnStage(_ window: AXWindow) {
        guard let now = window.frame else { return }
        let area = stage.visible.offsetBy(dx: stage.origin.x, dy: stage.origin.y)
        let origin = CGPoint(x: max(min(now.minX, area.maxX - now.width), area.minX),
                             y: max(min(now.minY, area.maxY - now.height), area.minY))
        if origin != now.origin { window.setPosition(origin) }
    }

    private func look(at area: CGRect) {
        guard !wholeInSight else { return }
        lock.lock()
        lookedAt = area
        lock.unlock()
    }

    /// A window that opened by itself (a dialog, a settings window, a second
    /// document) appears where its app or the system puts it, which on a
    /// stage larger than the client's screen is usually out of its sight.
    /// Bring it over the window the client is looking at. Sheets stay with
    /// their window and menus with their click; neither is touched.
    private func bringIntoView(_ id: CGWindowID, pid: pid_t) {
        lock.lock()
        let area = lookedAt
        let fetched = home.filter { $0.value.pid == pid }
        lock.unlock()
        // It may have left the stage since it was seen there: sent back, or
        // moved away by its app.
        guard fetched[id] == nil, let area, let window = AXWindow.find(pid: pid, windowID: id), let frame = window.frame,
              stage.bounds.contains(CGPoint(x: frame.midX, y: frame.midY)),
              window.subrole != (kAXSheetRole as String), !holds(id) else { return }
        // A document window that opens with nothing done on the client just
        // before is a program's: an agent driving the browser opens one every
        // few seconds. Over the fetched window it would hide it, and the
        // client would draw back to show it. It goes to the Mac's own screen,
        // where its app's other windows are.
        lock.lock()
        let sinceAction = uptime() - lastAction
        lock.unlock()
        if window.subrole == (kAXStandardWindowSubrole as String), sinceAction > Self.userTime {
            sendOff(window, id: id, frame: frame, near: fetched.values.first?.frame)
            return
        }
        guard !area.contains(frame) else {
            Log.info("windows: \(id) (\(window.title)) opened at \(frame), in sight; left there")
            return
        }
        // Mostly in sight already, or lying over a fetched window of its own
        // app: a browser's address bar suggestions, a pop-up drawn as a
        // window, a bubble. Its app put it there on purpose, and moving it
        // tears it from what it belongs to; the app puts it back at once,
        // and the picture jumps both ways.
        let inSight = frame.intersection(area)
        let mostlyInSight = !inSight.isNull && inSight.width * inSight.height >= frame.width * frame.height / 2
        let overFetched = fetched.keys.contains { ServerWindow.lookup($0)?.bounds.intersects(frame) == true }
        guard !mostlyInSight, !overFetched else {
            Log.info("windows: \(id) (\(window.title)) opened at \(frame), \(overFetched ? "over its app's window" : "mostly in sight"); left there")
            return
        }
        // In the middle; when it is the larger one, corner on corner, so that
        // its title bar is the part in sight.
        let origin = CGPoint(x: frame.width <= area.width ? area.midX - frame.width / 2 : area.minX,
                             y: frame.height <= area.height ? area.midY - frame.height / 2 : area.minY)
        window.setPosition(CGPoint(x: origin.x.rounded(), y: origin.y.rounded()))
        Log.info("windows: \(id) (\(window.title)) opened at \(frame); moved into view at \(origin)")
    }

    /// How long after something done on the client a window that opens is
    /// taken as its doing: a link that opens a window, a new document.
    private static let userTime = StageStrays.userTime
    private var lastAction = -Double.infinity

    /// The client pressed, tapped, typed or opened an app at `time`.
    func acted(at time: Double) {
        lock.lock()
        lastAction = time
        lock.unlock()
    }

    /// Moves a window that opened on the stage by itself to the Mac's main
    /// screen: a step down and right of `near` (where its app's fetched
    /// window lives there) when that is on the screen, else in the middle.
    private func sendOff(_ window: AXWindow, id: CGWindowID, frame: CGRect, near: CGRect?) {
        // Fetched in the meantime: then the stage is its place.
        lock.lock()
        let fetched = home[id] != nil
        lock.unlock()
        guard !fetched else { return }
        let screen = CGDisplayBounds(CGMainDisplayID())
        var origin = CGPoint(x: screen.midX - frame.width / 2, y: screen.midY - frame.height / 2)
        if let near, screen.contains(CGPoint(x: near.minX + 22, y: near.minY + 22)) {
            origin = CGPoint(x: near.minX + 22, y: near.minY + 22)
        }
        origin.x = max(screen.minX, min(origin.x, screen.maxX - min(frame.width, screen.width)))
        origin.y = max(screen.minY + 25, min(origin.y, screen.maxY - min(frame.height, screen.height)))
        window.setPosition(CGPoint(x: origin.x.rounded(), y: origin.y.rounded()))
        Log.info("windows: \(id) (\(window.title)) opened at \(frame) with nothing done on the client; to the Mac's screen at \(origin)")
    }

    /// Puts a window back where it was before `pull`.
    func release(_ id: CGWindowID) {
        lock.lock()
        let saved = home.removeValue(forKey: id)
        absent[id] = nil
        lastSeen[id] = nil
        closeButtons[id] = nil
        // For the moment it is still on the stage and no longer a pulled
        // window; it is not one that opened by itself either.
        arranged.insert(id)
        // Nor is it one that came to the stage by itself: it is on its way
        // home already.
        before[id] = nil
        lock.unlock()
        guard let saved else { return }
        guard let window = AXWindow.find(pid: saved.pid, windowID: id) else {
            // One whose app does not answer is still where the stage was: a
            // host started soon after this one sends it home.
            if ServerWindow.lookup(id) == nil { HomeKeeper.shared.letGo(id, by: owner) }
            return
        }
        window.setFrame(saved.frame)
        HomeKeeper.shared.letGo(id, by: owner)
        Log.info("windows: released \(id) back to \(saved.frame)")
    }

    /// Sends home every window that was pulled, and moves anything else that
    /// ended up on the stage to the main display.
    func releaseAll() {
        lock.lock()
        let ids = Array(home.keys)
        lock.unlock()
        ids.forEach(release)
        let stageBounds = stage.bounds
        let main = CGDisplayBounds(CGMainDisplayID())
        for window in ServerWindow.onScreen() where window.layer == 0 && stageBounds.contains(CGPoint(x: window.bounds.midX, y: window.bounds.midY)) {
            // A window sent home just above may still be listed where it
            // was; moving it again would take it from its place.
            guard !ids.contains(window.id) else { continue }
            guard !appInfo(window.pid).chrome, let ax = AXWindow.find(pid: window.pid, windowID: window.id) else { continue }
            // One that was on the Mac before the stage goes where it was.
            if let was = lock.withLock({ before[window.id] }) {
                ax.setFrame(homePlace(was.frame))
            } else {
                ax.setPosition(CGPoint(x: main.minX + 40, y: main.minY + 60))
            }
        }
    }

    /// Where a window pulled here goes back to: its app and its frame there.
    typealias Home = (pid: pid_t, frame: CGRect)

    /// The windows pulled here and not home yet.
    var held: Set<CGWindowID> {
        lock.lock(); defer { lock.unlock() }
        return Set(home.keys)
    }

    /// The processes whose windows those are.
    var fetchedApps: Set<pid_t> {
        lock.lock(); defer { lock.unlock() }
        return Set(home.values.map(\.pid))
    }

    /// Another device's stage takes a window pulled here: it is forgotten
    /// without being sent home, and where home is goes with it. Nil when
    /// the window is not held here. On disk it stays until the other stage
    /// has written it down as its own, or this one has again.
    func surrender(_ id: CGWindowID) -> Home? {
        lock.lock(); defer { lock.unlock() }
        guard let saved = home.removeValue(forKey: id) else { return nil }
        absent[id] = nil
        lastSeen[id] = nil
        closeButtons[id] = nil
        // Not a stray of this stage to be sent home either.
        before[id] = nil
        // Still on this stage for a moment: not a window that opened here
        // by itself, to be brought into view or sent off.
        arranged.insert(id)
        return saved
    }

    /// The other stage could not take the window after all: it is held
    /// here again, going home to where it was going before.
    func takeBack(_ id: CGWindowID, _ saved: Home) {
        lock.withLock { home[id] = saved }
        HomeKeeper.shared.hold(id, pid: saved.pid, home: saved.frame, size: nil, by: owner)
    }

    func focus(_ id: CGWindowID) {
        guard let window = locate(id), isHere(window) else { return }
        window.focus()
    }

    /// Whether a window is this stage's: pulled here, or on the stage. One
    /// on another device's stage is left alone, whatever this device asks.
    private func isHere(_ window: AXWindow) -> Bool {
        if let id = window.windowID, holds(id) { return true }
        guard let frame = window.frame else { return false }
        return stage.bounds.contains(CGPoint(x: frame.midX, y: frame.midY))
    }

    /// Whether a window was pulled here and is not home yet.
    func holds(_ id: CGWindowID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return home[id] != nil
    }

    /// Windows queue. Whether the app of window `id` answers, after telling
    /// one that does not to go on. An app left alone for days may have been
    /// stopped (TextEdit, Typora and a test browser on the owner's Mac mini,
    /// 2026-12-30, by something not known): its window is still drawn and
    /// listed, but no question reaches it, and it looked as if the window
    /// were gone. SIGCONT does nothing to an app that runs. One that comes
    /// back is read from the disk first, which takes it a moment.
    private func wake(_ id: CGWindowID) -> Bool {
        let known = lock.withLock { home[id]?.pid }
        guard let pid = known ?? ServerWindow.lookup(id)?.pid else { return true }
        guard !AXWindow.answers(pid, within: 0.4) else { return true }
        let app = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "\(pid)"
        let start = uptime()
        kill(pid, SIGCONT)
        while uptime() - start < 4 {
            if AXWindow.answers(pid, within: 1) {
                Log.info("windows: \(app) did not answer; told to go on, it did after \(Int((uptime() - start) * 1000)) ms")
                return true
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        Log.error("windows: \(app) does not answer, not even told to go on")
        return false
    }

    private func locate(_ id: CGWindowID) -> AXWindow? {
        lock.lock()
        let knownPID = home[id]?.pid
        lock.unlock()
        if let pid = knownPID ?? ServerWindow.lookup(id)?.pid, let window = AXWindow.find(pid: pid, windowID: id) {
            return window
        }
        // Minimized windows and windows on another desktop are missing from
        // the window server's on-screen list; ask every app instead.
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            if let window = AXWindow.find(pid: app.processIdentifier, windowID: id) { return window }
        }
        return nil
    }

    /// The app owning the frontmost ordinary window on the stage.
    func frontStagePID() -> pid_t? {
        stageLayout().windows.first { $0.layer == 0 }?.pid
    }

    // MARK: Stage contents

    /// What is on the stage right now, front to back. Cheap enough to call for
    /// every captured picture.
    func stageLayout() -> StageLayout {
        let stageBounds = stage.bounds
        var result: [StageWindow] = []
        var foreign: Set<pid_t> = []
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        for window in ServerWindow.onScreen() {
            // Below 0 is the desktop; 24 and 25 are the menu bar and its
            // status items. 20 is the Dock's level, but not only the Dock's:
            // the bar of candidates an input method shows while one types
            // Chinese is a window of the app itself at that level (macOS
            // 27). The Dock's own windows are left out by their owner below.
            guard window.layer >= 0, window.layer != 24, window.layer != 25,
                  window.alpha > 0.01, window.bounds.width >= 2, window.bounds.height >= 2 else { continue }
            let inside = window.bounds.intersection(stageBounds)
            guard !inside.isNull, inside.width * inside.height >= window.bounds.width * window.bounds.height / 2 else { continue }
            let app = appInfo(window.pid)
            guard !app.chrome else { continue }
            if app.foreign { foreign.insert(window.pid) }
            result.append(StageWindow(
                id: window.id, pid: window.pid, layer: window.layer,
                frame: StageRect(window.bounds.offsetBy(dx: -stageBounds.minX, dy: -stageBounds.minY)),
                title: window.title, app: app.name))
        }
        lock.lock()
        let leftOutBefore = Capture.LeftOut(apps: overlayApps, windows: strays)
        sendHomeStrays(&result)
        for index in result.indices where home[result[index].id] != nil {
            result[index].pulled = true
            result[index].closeButton = closeButtons[result[index].id].map { StageRect($0) }
        }
        TitleBarControls.mark(&result)
        // Floating windows of an app with nothing fetched on the stage, and
        // not in front (where its windows are what the user is working
        // with), are not part of any window here.
        let fetchedApps = Set(result.filter { $0.pulled == true }.map(\.pid))
        var overlays: Set<pid_t> = []
        result.removeAll { window in
            guard window.layer > 0, window.pulled != true, window.controlsOf == nil, foreign.contains(window.pid),
                  !fetchedApps.contains(window.pid), window.pid != front else { return false }
            overlays.insert(window.pid)
            return true
        }
        var overlaysChanged: Set<pid_t>?
        if overlays != overlayApps {
            overlayApps = overlays
            overlaysChanged = overlays
        }
        if lookedAt != nil {
            if arranged.count > 400 { arranged = arranged.intersection(result.map(\.id)) }
            // Ordinary windows and panels; menus and the like float far higher.
            for window in result where window.pulled != true && window.controlsOf == nil && window.layer < 20
                && arranged.insert(window.id).inserted {
                absenceQueue.async { self.bringIntoView(window.id, pid: window.pid) }
            }
        }
        let leftOut = Capture.LeftOut(apps: overlayApps, windows: strays)
        lock.unlock()
        if leftOut != leftOutBefore { onLeftOutChanged?(leftOut) }
        if let overlaysChanged {
            let names = overlaysChanged.map { appInfo($0).name }.sorted()
            Log.info("windows: floating windows of \(names.isEmpty ? "no app" : names.joined(separator: ", ")) left out of the stage")
        }

        // A pulled window that has left the stage was either minimized or is
        // gone (closed, hidden, moved away). Telling which takes a question to
        // its app, which cannot be asked from here without risking a stall; so
        // the window is reported as still present until the answer is in.
        let now = uptime()
        let present = Set(result.map(\.id))
        var minimized: [UInt32] = []
        lock.lock()
        for window in result where home[window.id] != nil {
            lastSeen[window.id] = window
            absent[window.id] = nil
        }
        for (id, entry) in home where !present.contains(id) {
            guard let last = lastSeen[id] else { continue }
            if placing.contains(id) {
                result.append(last)
                continue
            }
            switch absent[id] {
            case nil:
                absent[id] = .checking(since: now)
                checkAbsence(id, pid: entry.pid, since: now)
                result.append(last)
            case .checking(let since):
                if now - since < 0.6 {
                    result.append(last)
                } else {
                    forget(id)
                }
            case .minimized(let checked):
                minimized.append(id)
                if now - checked > 1 {
                    absent[id] = .minimized(checked: now)
                    checkAbsence(id, pid: entry.pid, since: now)
                }
            }
        }
        let sizes = sizesToTell(now)
        lock.unlock()
        if let sizes { HomeKeeper.shared.saw(sizes, by: owner) }
        return StageLayout(windows: result, minimized: minimized.sorted())
    }

    /// Call with `lock` held. The sizes of the pulled windows, minimized ones
    /// included, when `HomeKeeper` is to hear of them: every ten seconds, so
    /// that a later host knows how long ago they were here, and within a
    /// second when one has changed.
    private func sizesToTell(_ now: Double) -> [CGWindowID: CGSize]? {
        guard !home.isEmpty, now - sizesTold.time > 1 else { return nil }
        var sizes: [CGWindowID: CGSize] = [:]
        for id in home.keys {
            if let frame = lastSeen[id]?.frame { sizes[id] = CGSize(width: frame.width, height: frame.height) }
        }
        guard !sizes.isEmpty, sizes != sizesTold.sizes || now - sizesTold.time > 10 else { return nil }
        sizesTold = (sizes, now)
        return sizes
    }

    /// Call with `lock` held.
    private func forget(_ id: CGWindowID) {
        home[id] = nil
        HomeKeeper.shared.letGo(id, by: owner)
        absent[id] = nil
        lastSeen[id] = nil
        closeButtons[id] = nil
    }

    private func checkAbsence(_ id: CGWindowID, pid: pid_t, since: Double) {
        absenceQueue.async {
            let minimized = AXWindow.find(pid: pid, windowID: id)?.isMinimized ?? false
            self.lock.lock()
            defer { self.lock.unlock() }
            // Ignore a late answer for an earlier disappearance. A negative
            // answer says only "not minimized". Let the 0.6 s grace expire
            // before treating a missing window as closed.
            switch self.absent[id] {
            case .checking(since):
                if minimized { self.absent[id] = .minimized(checked: uptime()) }
            case .minimized(since):
                if !minimized { self.forget(id) }
            default:
                break
            }
        }
    }
}
