import AppKit
import PaperboatClientKit
import PaperboatKit

/// Runs a scripted sequence against the host, for tests. The script is a JSON
/// array of steps, run in order:
///
///     {"wait": 0.5}                          pause, seconds
///     {"pull": "TextEdit"}                   pull the first matching window
///     {"pull": "TextEdit", "quiet": true}    …without taking the host's keyboard
///     {"open": "Maps"}                       what a click on that app does in the
///                                            list's part for the other Mac's apps
///     {"scope": "apps"}                      the list shows the other Mac's apps
///                                            ("windows": its open windows)
///     {"search": "ma"}                       type this into the list's search field
///     {"release": "TextEdit"}                send that window back
///     {"list": true}                         show the window list
///     {"handle": "sendBack"}                 press the bar outside the window
///     {"handle": "show", "in": "TextEdit"}   show the bar on that window even when
///                                            Paperboat is not the frontmost app
///     {"away": true}                         press the list's remote access button; once
///                                            more goes back to the windows
///     {"closeClick": "TextEdit"}             a real click on that window's close
///                                            button, where the host says it is
///     {"undock": "TextEdit"}                 take its local window out of the Dock
///     {"tile": "TextEdit"}                   what a click on that app's own icon
///                                            in this Mac's Dock does
///     {"move": [x, y]}                       pointer to a stage point
///     {"move": [x, y], "delta": [dx, dy]}    …said to have moved this far, as a
///                                            pointer pushed against an edge does
///     {"click": [x, y], "count": 2}          press and release there
///     {"down": [x, y]} / {"up": [x, y]} / {"drag": [x, y]}
///     {"key": 0, "flags": 0}                 press and release a key code
///     {"type": "hello"}                      type plain ASCII text
///     {"scroll": [dx, dy], "at": [x, y]}     scroll by pixels
///     {"click": [x, y], "in": "Probe"}       the same, measured from the top-left
///                                            corner of the first matching window;
///                                            later drag/up steps without "in"
///                                            keep using that corner
///     {"localDown": [x, y], "in": "Probe"}   a real AppKit mouse event delivered to
///     {"localDrag": [x, y]}                  the local mirrored window, through the
///     {"localUp": [x, y]}                    same path as the user's own mouse.
///                                            Points are measured from where the
///                                            window's top-left corner was at
///                                            localDown, so a drag path stays put
///                                            on screen while the window moves
///     {"activate": "Probe"}                  bring Paperboat forward and give that
///                                            mirrored window the keyboard
///     {"localKey": 0, "flags": 0}            a real AppKit key press and release,
///                                            delivered the way the keyboard's are
///     {"logFrame": "tag"}                    log the local frame of that window
///     {"dropFiles": ["/a", "/b"], "at": [x, y]}  send those files to be dropped
///                                            there, as letting them go on a
///                                            fetched window does
///     {"place": [x, y, w, h], "in": "Probe"}  give that window this rectangle of
///                                            the stage, as a phone does
///     {"gesture": "magnify", "value": 0.1, "phase": 2, "at": [x, y]}
///                                            a trackpad gesture event, built the
///                                            way the system builds them; gesture
///                                            is magnify, rotate or smartZoom;
///                                            phase 1 began, 2 changed, 4 ended
///     {"scroll": [dx, dy], "phase": 1, "momentum": 0, "at": [x, y]}
///                                            a trackpad scroll with its phases
///     {"replay": "/path/events.jsonl", "at": [x, y], "count": 13, "clear": [39, 40]}
///                                            events recorded on a real Mac (one JSON
///                                            object per line, the serialized event
///                                            in base64 under "data"), sent as they
///                                            were; "clear" zeroes those event fields
///     {"menus": true}                        ask for the front app's menu bar
///     {"menu": ["Edit", "Select All"]}       choose a menu item by its titles
///     {"clipboard": "text"}                  send this text as the clipboard
///     {"inputSource": "com.apple.keylayout.ABC"}   switch the host's input source
///     {"dump": "name"}                       write picture + state to --dump
///     {"windowShot": "name", "in": "Probe"}  a picture of that local window as it is
///                                            on this Mac's screen, to --dump: the
///                                            remote picture with what Paperboat draws
///                                            over it, and the bar outside the
///                                            window when it is that window's
///     {"shots": "name"}                      a picture of each of Paperboat's windows on
///                                            the screen (the list, the fetched windows,
///                                            the bar), each alone with its transparent
///                                            corners and no shadow, and where each is,
///                                            to --dump (ClientApp.shootWindows)
///     {"settings": true}                     open the Settings window
///     {"pointerAt": "left"}                  the pointer seen at this Mac's left (or
///                                            right) outer edge, as when it comes over
///                                            from the other Mac (CrossingWatcher)
///     {"sharingShown": true}                 Settings shows sharing's rows as if it
///                                            were on (for settingsShot)
///     {"switch": "sound", "on": false}       a switch in Settings (SettingsModel.Switch)
///     {"settingsShot": "name"}               a picture of the Settings window, to --dump
///     {"disconnect": true}                   what Switch Mac → Disconnect does (later
///                                            steps that need no host still run)
///     {"listStyle": "list"}                  the window list as a list ("grid": pictures)
///     {"snapshot": "name"}                   write the window list as name.png to --dump
///     {"pickerShot": "name"}                 a picture of the window list as the screen
///                                            shows it (a sheet on it included), to
///                                            --dump as name.png
///     {"microphone": false}                  what the menu's microphone item does
///     {"microphoneHelp": true}               what the menu's item for a host without a
///                                            virtual microphone does
///     {"quit": true}
///
/// Several Macs (`--host a --port p --host b --port q`, or "connect"):
///
///     {"connect": "127.0.0.1", "port": 27442}   connect another Mac, as choosing it
///                                            in the list does (pairing if needed)
///     {"use": "Mock B"}                      later steps without "mac" are about that
///                                            Mac: its name, address, address:port or port
///     {…, "mac": "Mock B"}                   this step is about that Mac. Without
///                                            either, a step that names a window ("pull",
///                                            "in", "release" …) finds it on any Mac, the
///                                            first connected first, and the others go to
///                                            the Mac in front, else the first
///     {"until": "connected", "count": 2, "timeout": 30}
///                                            wait until that many Macs are connected
///     {"until": "connected", "mac": "Mock B"}  wait until that Mac is ("notConnected":
///                                            until it is not); "windows" with "count":
///                                            until that many of its (or all) windows
///                                            are on the screen. The timeout is 30 s
///     {"disconnect": true, "mac": "Mock B"}  leave that Mac only
///
/// Steps talk to the host directly, exactly as the windows' own event
/// handlers do.
final class Automation {
    private let steps: [[String: Any]]
    private weak var app: ClientApp?
    private var index = 0
    /// The Mac later steps are about ("use").
    private var using: String?
    /// Top-left corner, on the stage, of the window the last "in" named,
    /// and that window's Mac: later pointer steps go there.
    private var anchor = CGPoint.zero
    private weak var anchorLink: MacLink?
    /// For local events: the window and where its top-left corner was on the
    /// local screen at `localDown`.
    private weak var localWindow: MirrorWindow?
    private var localAnchor = CGPoint.zero
    private var eventNumber = 0

    init?(script: URL, app: ClientApp) {
        guard let data = try? Data(contentsOf: script),
              let steps = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            Log.error("automation: cannot read \(script.path)")
            return nil
        }
        self.steps = steps
        self.app = app
    }

    func start() {
        Log.info("automation: \(steps.count) steps")
        next()
    }

    private func next() {
        guard index < steps.count, let app else { return }
        let step = steps[index]
        index += 1
        var delay = 0.03

        // The Mac this step names, else the one "use" chose, if either.
        let named = (step["mac"] as? String ?? using).map { name -> MacLink? in
            let link = app.link(matching: name)
            if link == nil { Log.error("automation: no Mac matches \(name)") }
            return link
        } ?? nil
        if let name = step["in"] as? String, step["localDown"] == nil {
            if let (link, origin) = app.stageOrigin(ofWindowMatching: name, on: named) {
                anchor = origin
                anchorLink = link
            } else {
                Log.error("automation: no mirrored window matches \(name)")
            }
        } else if step["down"] != nil || step["click"] != nil || step["move"] != nil {
            anchor = .zero
            anchorLink = nil
        }
        // Where input and requests go: the Mac named, else the one of the
        // window last named, else the one "use" chose, else the one in front.
        let target = named ?? anchorLink ?? app.link(matching: nil)
        let session = target?.session
        func point(_ key: String) -> CGPoint? {
            guard let pair = step[key] as? [Double], pair.count == 2 else { return nil }
            return CGPoint(x: anchor.x + pair[0], y: anchor.y + pair[1])
        }
        func mouse(_ kind: MouseKind, _ p: CGPoint, count: Int = 1, button: Int = 0) {
            let delta = kind == .move ? (step["delta"] as? [Double]) ?? [] : []
            session?.send(.mouse(MouseEvent(kind: kind, button: button, x: p.x, y: p.y, clickCount: count,
                                           flags: UInt64((step["flags"] as? Int) ?? 0),
                                           dx: delta.count == 2 ? delta[0] : 0, dy: delta.count == 2 ? delta[1] : 0,
                                           pressure: kind == .down || kind == .drag ? 1 : 0, time: uptime())))
        }
        func key(_ code: UInt16, flags: UInt64) {
            for down in [true, false] {
                session?.send(.key(KeyEvent(keyCode: code, down: down, modifier: false, flags: flags,
                                           isRepeat: false, keyboardType: 0, time: uptime())))
            }
        }

        func local(_ type: NSEvent.EventType, _ key: String) {
            guard let pair = step[key] as? [Double], pair.count == 2 else { return }
            if type == .leftMouseDown, let name = step["in"] as? String, let window = app.mirrorWindow(matching: name, on: named) {
                localWindow = window
                localAnchor = CGPoint(x: window.frame.minX, y: window.frame.maxY)
            }
            guard let window = localWindow else {
                Log.error("automation: no local window for \(key)")
                return
            }
            let screen = CGPoint(x: localAnchor.x + pair[0], y: localAnchor.y - pair[1])
            eventNumber += 1
            if let event = NSEvent.mouseEvent(
                with: type, location: window.convertPoint(fromScreen: screen), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: eventNumber, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) {
                NSApp.postEvent(event, atStart: false)
            }
        }

        if let seconds = step["wait"] as? Double {
            delay = seconds
        } else if let what = step["until"] as? String {
            let timeout = step["timeout"] as? Double ?? 30
            waitUntil(what, count: step["count"] as? Int, mac: step["mac"] as? String, deadline: uptime() + timeout, since: uptime())
            return
        } else if let address = step["connect"] as? String {
            let port = (step["port"] as? Int).flatMap { UInt16(exactly: $0) }
            Log.info("automation: connecting to \(address)\(port.map { ":\($0)" } ?? "")")
            app.connect(address: address, port: port, mayReplace: false, pairIfNeeded: true)
        } else if let name = step["use"] as? String {
            using = name
            Log.info("automation: steps are about \(app.link(matching: name)?.name ?? "no Mac matching \(name)") now")
        } else if let name = step["activate"] as? String {
            NSApp.activate(ignoringOtherApps: true)
            app.mirrorWindow(matching: name, on: named)?.makeKeyAndOrderFront(nil)
        } else if let code = step["localKey"] as? Int {
            let flags = NSEvent.ModifierFlags(rawValue: UInt((step["flags"] as? Int) ?? 0))
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                if let event = NSEvent.keyEvent(
                    with: type, location: .zero, modifierFlags: flags,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: NSApp.keyWindow?.windowNumber ?? 0,
                    context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false,
                    keyCode: UInt16(code)) {
                    NSApp.postEvent(event, atStart: false)
                }
            }
        } else if step["localDown"] != nil {
            local(.leftMouseDown, "localDown")
        } else if step["localDrag"] != nil {
            local(.leftMouseDragged, "localDrag")
        } else if step["localUp"] != nil {
            local(.leftMouseUp, "localUp")
        } else if let frame = step["place"] as? [Double], frame.count == 4, let name = step["in"] as? String {
            if let window = app.mirrorWindow(matching: name, on: named) {
                session?.send(.place(windowID: window.remoteID,
                                    frame: StageRect(x: frame[0], y: frame[1], width: frame[2], height: frame[3])))
            } else {
                Log.error("automation: no mirrored window matches \(name)")
            }
        } else if let paths = step["dropFiles"] as? [String], let at = point("at") {
            let id = session?.sendFiles(paths.map { RemoteSession.OutgoingFile(url: URL(fileURLWithPath: $0)) }, at: at,
                                        sent: { ok in Log.info("automation: files sent: \(ok)") })
            Log.info("automation: drop \(id.map(String.init) ?? "refused") of \(paths.count) files at \(at)")
        } else if let tag = step["logFrame"] as? String {
            if let window = localWindow {
                Log.info("automation: \(tag): local frame \(window.frame), stage frame \(window.info.frame.cgRect)")
            }
        } else if let text = step["pull"] as? String {
            let needle = text.lowercased()
            if let (link, match) = app.catalog(on: named)
                .first(where: { $0.1.app.lowercased().contains(needle) || $0.1.title.lowercased().contains(needle) }) {
                link.pull(match, focus: step["quiet"] as? Bool != true)
            } else {
                Log.error("automation: nothing matches \(text)")
            }
        } else if let scope = step["scope"] as? String {
            app.picker.scope = PickerModel.Scope(rawValue: scope) ?? .windows
        } else if let text = step["search"] as? String {
            app.picker.search = text
        } else if let text = step["open"] as? String {
            if let (link, match) = app.launchable(on: named).first(where: { $0.1.matches(text) }) {
                app.picker.onOpenApp?(link.id, match)
            } else {
                Log.error("automation: no app matches \(text)")
            }
        } else if let text = step["undock"] as? String {
            app.takeOutOfDock(matching: text, on: named)
        } else if let text = step["tile"] as? String {
            app.clickTile(matching: text, on: named)
        } else if let text = step["release"] as? String {
            app.release(matching: text, on: named)
        } else if step["list"] != nil {
            app.showPicker()
        } else if step["away"] != nil {
            app.toggleAway()
        } else if step["handle"] as? String == "sendBack" {
            app.pressHandleSendBack()
        } else if step["handle"] as? String == "show", let name = step["in"] as? String {
            app.pinHandle(matching: name, on: named)
        } else if let name = step["closeClick"] as? String {
            if let (link, window) = app.fetchedWindow(matching: name, on: named), let button = window.info.closeButton?.cgRect {
                let screen = CGPoint(x: window.frame.minX + button.midX, y: window.frame.maxY - button.midY)
                // The click goes to whichever local window is in front there,
                // as the user's own would.
                let target = app.frontWindow(at: screen, on: link) ?? window
                Log.info("automation: close click lands on \(target.remoteID), fetched window \(window.remoteID)")
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    eventNumber += 1
                    if let event = NSEvent.mouseEvent(
                        with: type, location: target.convertPoint(fromScreen: screen), modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: target.windowNumber,
                        context: nil, eventNumber: eventNumber, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) {
                        NSApp.postEvent(event, atStart: false)
                    }
                }
            } else {
                Log.error("automation: \(name) has no known close button")
            }
        } else if let p = point("move") {
            mouse(.move, p, count: 0)
        } else if let p = point("click") {
            let count = step["count"] as? Int ?? 1
            let button = step["button"] as? Int ?? 0
            mouse(.move, p, count: 0)
            for n in 1...count {
                mouse(.down, p, count: n, button: button)
                mouse(.up, p, count: n, button: button)
            }
        } else if let p = point("down") {
            mouse(.move, p, count: 0)
            mouse(.down, p)
        } else if let p = point("drag") {
            mouse(.drag, p)
        } else if let p = point("up") {
            mouse(.up, p)
        } else if let code = step["key"] as? Int {
            key(UInt16(code), flags: UInt64((step["flags"] as? Int) ?? 0))
        } else if let text = step["type"] as? String {
            for character in text {
                guard let (code, shift) = MacKey.key(for: character) else { continue }
                key(code, flags: shift ? CGEventFlags.maskShift.rawValue : 0)
            }
        } else if let delta = step["scroll"] as? [Double], delta.count == 2 {
            let p = point("at") ?? .zero
            mouse(.move, p, count: 0)
            if let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                   wheel1: Int32(delta[1]), wheel2: Int32(delta[0]), wheel3: 0) {
                if let phase = step["phase"] as? Int {
                    event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                    event.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase))
                }
                if let momentum = step["momentum"] as? Int {
                    event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                    event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(momentum))
                }
                if let data = event.data as Data? {
                    session?.send(.raw(RawEvent(data: data, x: p.x, y: p.y, time: uptime())))
                }
            }
        } else if let path = step["replay"] as? String {
            let p = point("at") ?? .zero
            mouse(.move, p, count: 0)
            let clear = (step["clear"] as? [Int]) ?? []
            let lines = (try? String(contentsOfFile: path, encoding: .utf8))?.split(separator: "\n") ?? []
            // Sent with the spacing they were recorded with ("t", seconds).
            var first: Double?
            var count = 0
            for line in lines.prefix(step["count"] as? Int ?? .max) {
                guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let text = object["data"] as? String, let data = Data(base64Encoded: text),
                      let event = CGEvent(withDataAllocator: nil, data: data as CFData) else { continue }
                for field in clear {
                    if let field = CGEventField(rawValue: UInt32(field)) { event.setIntegerValueField(field, value: 0) }
                }
                guard let out = event.data as Data? else { continue }
                let recorded = object["t"] as? Double ?? 0
                let offset = recorded - (first ?? recorded)
                first = first ?? recorded
                count += 1
                DispatchQueue.main.asyncAfter(deadline: .now() + offset) {
                    session?.send(.raw(RawEvent(data: out, x: p.x, y: p.y, time: uptime())))
                }
                delay = max(delay, offset + 0.05)
            }
            Log.info("automation: replaying \(count) recorded events over \(String(format: "%.2f", delay)) s")
        } else if let gesture = step["gesture"] as? String {
            let p = point("at") ?? .zero
            mouse(.move, p, count: 0)
            // Gesture events have no public constructor. These are the fields
            // the system itself fills in: 55 the event type (29, gesture), 110
            // the kind of gesture, 113 its amount, 132 its phase.
            if let event = CGEvent(source: nil) {
                let kind: Int64 = gesture == "magnify" ? 8 : gesture == "rotate" ? 5 : 22
                event.type = CGEventType(rawValue: 29)!
                event.setIntegerValueField(CGEventField(rawValue: 110)!, value: kind)
                event.setDoubleValueField(CGEventField(rawValue: 113)!, value: step["value"] as? Double ?? 0)
                event.setIntegerValueField(CGEventField(rawValue: 132)!, value: Int64(step["phase"] as? Int ?? 0))
                if let data = event.data as Data? {
                    session?.send(.raw(RawEvent(data: data, x: p.x, y: p.y, time: uptime())))
                }
            }
        } else if step["menus"] != nil {
            session?.send(.requestMenus)
        } else if let titles = step["menu"] as? [String] {
            if !app.chooseMenu(titles: titles, on: named) {
                Log.error("automation: no menu item \(titles)")
            }
        } else if let text = step["clipboard"] as? String {
            session?.send(.clipboard(ClipboardContent(items: [NSPasteboard.PasteboardType.string.rawValue: Data(text.utf8)])))
        } else if let id = step["inputSource"] as? String {
            session?.send(.inputSource(id: id))
        } else if let name = step["dump"] as? String {
            app.dump(name: name)
        } else if let name = step["windowShot"] as? String, let window = step["in"] as? String {
            app.windowShot(named: name, matching: window, on: named)
        } else if let name = step["shots"] as? String {
            app.shootWindows(named: name)
        } else if let name = step["snapshot"] as? String {
            app.snapshotPicker(named: name)
        } else if let name = step["pickerShot"] as? String {
            app.shootPicker(named: name)
        } else if step["disconnect"] != nil {
            if step["mac"] == nil { app.disconnect() } else if let named { app.disconnect(named) }
        } else if let name = step["settingsShot"] as? String {
            app.shootSettings(named: name)
        } else if step["settings"] != nil {
            app.showSettings()
        } else if let side = step["pointerAt"] as? String {
            // As if the pointer had come onto this Mac at that edge and
            // rested there: the host is told it arrived, and soon that it
            // left.
            if let edge = ScreenEdge(rawValue: side), let point = app.crossings.edgePoint(edge) {
                app.crossings.moved(to: point)
            } else {
                Log.error("automation: no \(side) edge")
            }
        } else if step["sharingShown"] != nil {
            // For a picture: the Settings window as on a Mac that shares,
            // without turning sharing on (which would start this copy's
            // Paperboat Host next to the real one).
            app.settings.canShare = true
            app.settings.sharing = true
        } else if let state = step["pairingPassword"] as? String {
            // For a picture: "choosing" one, one "set", or "none".
            app.settings.choosingPassword = state == "choosing"
            app.settings.hasPairingPassword = state == "set"
        } else if let name = step["switch"] as? String, let which = SettingsModel.Switch(rawValue: name) {
            app.setSetting(which, step["on"] as? Bool ?? true)
        } else if let style = step["listStyle"] as? String {
            app.picker.listStyle = PickerModel.ListStyle(rawValue: style) ?? .grid
        } else if let on = step["microphone"] as? Bool {
            app.setShareMicrophone(on)
        } else if step["microphoneHelp"] != nil {
            app.showMicrophoneHelp()
        } else if step["quit"] != nil {
            Log.flush()
            app.quit()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.next() }
    }

    /// Checks five times a second until the condition holds or time is up,
    /// then goes on with the next step either way.
    private func waitUntil(_ what: String, count: Int?, mac: String?, deadline: Double, since: Double) {
        guard let app else { return }
        let link = mac.flatMap(app.link(matching:))
        let met: Bool
        switch what {
        case "connected":
            met = mac == nil ? app.readyCount >= (count ?? 1) : link?.isReady == true
        case "notConnected":
            met = link?.isReady != true
        case "windows":
            met = app.shownMirrorCount(on: mac == nil ? nil : link) >= (count ?? 1)
        default:
            Log.error("automation: cannot wait until \(what)")
            met = true
        }
        let waited = String(format: "%.1f", uptime() - since)
        if met || uptime() >= deadline {
            Log.info("automation: until \(what)\(mac.map { " of \($0)" } ?? "")\(count.map { " (\($0))" } ?? ""): \(met ? "met" : "timed out") after \(waited) s")
            next()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.waitUntil(what, count: count, mac: mac, deadline: deadline, since: since)
        }
    }
}
