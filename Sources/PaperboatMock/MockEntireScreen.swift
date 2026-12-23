import AppKit
import CoreVideo
import PaperboatKit

/// Entire Screen for the made-up Mac: its made-up displays shown live, as
/// Paperboat Host shows a Mac's own. Nothing of this Mac is captured or
/// touched. The desktop is the one the screenshots show (a wallpaper, a
/// menu bar with a running clock, the windows where they are at home, a
/// Dock), and it answers what it is sent so that a client's input can be
/// checked by looking at the client: a click leaves a mark and brings the
/// window under it to the front, a drag leaves a trail, what is typed
/// appears in a bar along the bottom, a scroll moves a counter, and the
/// last things received are listed in the top right corner. Everything
/// received is also printed, one line each.
///
///   --studio-display     a second display, "Studio Display", to choose
///   --desktop-picture <png>  a still Retina desktop on the first display, without input marks
///   --mac-locked         the Mac is locked, and stays so
///   --mac-locked-for <s> locked for that long after a device starts looking
///   --no-entire-screen   the welcome does not offer it, as an older host's
///
/// The display is off after Turn Off Display (the screen remote's) and on
/// again after Turn On Display. SIGUSR1 unplugs the display shown (a second
/// one gives way to the first; the only one ends it), SIGUSR2 makes the
/// first display smaller and back, as one whose resolution was changed.
final class MockEntireScreen {
    static let shared = MockEntireScreen(arguments: CommandLine.arguments)

    let offered: Bool
    private let studio: Bool
    private let desktopPicture: CGImage?
    private let lockedAlways: Bool
    private let lockedFor: Double?
    private var studioPlugged = true
    private var small = false
    private var signals: [DispatchSourceSignal] = []

    /// One device looking at a display.
    private final class Watcher {
        let client: MockClient
        var request: EntireScreenRequest
        var display: UInt32
        var size = (width: 0, height: 0)
        var encoder: Encoder?
        var seq: UInt32 = 0
        var wantKeyframe = true
        var dirty = true
        var state = EntireScreenInfo.State.live
        let since = uptime()
        var pointer = CGPoint(x: 200, y: 200)
        var marks: [(point: CGPoint, label: String)] = []
        var typed = ""
        var scrolled = CGPoint.zero
        var log: [String] = []
        var buttonsDown = 0
        var sent: EntireScreenInfo?

        init(client: MockClient, request: EntireScreenRequest, display: UInt32) {
            self.client = client
            self.request = request
            self.display = display
        }

        func note(_ line: String) {
            log.append(line)
            if log.count > 7 { log.removeFirst(log.count - 7) }
            dirty = true
        }
    }

    private var watchers: [Int: Watcher] = [:]
    private var timer: Timer?
    private var second = 0

    init(arguments: [String]) {
        offered = !arguments.contains("--no-entire-screen")
        studio = arguments.contains("--studio-display")
        if let index = arguments.firstIndex(of: "--desktop-picture") {
            guard arguments.indices.contains(index + 1),
                  let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: arguments[index + 1]) as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
                  image.width >= 16, image.height >= 16 else {
                fputs("mock: --desktop-picture needs a readable image at least 16 pixels on each side\n", stderr)
                exit(2)
            }
            desktopPicture = image
        } else {
            desktopPicture = nil
        }
        lockedAlways = arguments.contains("--mac-locked")
        lockedFor = arguments.firstIndex(of: "--mac-locked-for").flatMap { arguments.count > $0 + 1 ? Double(arguments[$0 + 1]) : nil }
    }

    /// The signals that change the displays, as someone at the Mac would.
    /// Not with a made-up microphone, whose recordings they start and stop.
    func listenForSignals() {
        guard !CommandLine.arguments.contains("--microphone"), signals.isEmpty else { return }
        for number in [SIGUSR1, SIGUSR2] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { [weak self] in
                if number == SIGUSR1 { self?.unplug() } else { self?.resize() }
            }
            source.resume()
            signals.append(source)
        }
    }

    private var displays: [HostDisplay] {
        let first = desktopPicture.map { CGSize(width: Double($0.width) / 2, height: Double($0.height) / 2) }
            ?? (small ? CGSize(width: 1024, height: 640) : CGSize(width: 1194, height: 834))
        var list = [HostDisplay(id: 1, name: "Built-in Retina Display", width: first.width, height: first.height, scale: 2, main: true)]
        if studio, studioPlugged { list.append(HostDisplay(id: 2, name: "Studio Display", width: 1280, height: 720, scale: 2, main: false)) }
        return list
    }

    func isWatching(_ client: MockClient) -> Bool { watchers[client.number] != nil }

    // MARK: Messages

    /// A device asks to look, or to stop. Its fetched windows have gone
    /// home already (the caller's part, as the host's).
    func show(_ request: EntireScreenRequest?, to client: MockClient) {
        guard let request else {
            print("mock: entire screen: \(client.name) stops looking")
            return stop(client)
        }
        guard let chosen = HostDisplay.choose(request.display, among: displays) else { return }
        print("mock: entire screen: \(client.name) looks at \(chosen.name), max side \(request.maxSide.map(String.init) ?? "none"), pointer \(request.pointer ? "in the picture" : "drawn by the device")")
        if let watcher = watchers[client.number] {
            if watcher.display != chosen.id || watcher.request.maxSide != request.maxSide {
                watcher.encoder = nil
                watcher.wantKeyframe = true
                watcher.marks = []
            }
            watcher.request = request
            watcher.display = chosen.id
            watcher.dirty = true
            tell(watcher, force: true)
        } else {
            let watcher = Watcher(client: client, request: request, display: chosen.id)
            watchers[client.number] = watcher
            tell(watcher, force: true)
        }
        if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.tick() }
        }
    }

    func stop(_ client: MockClient) {
        guard watchers.removeValue(forKey: client.number) != nil else { return }
        if watchers.isEmpty {
            timer?.invalidate()
            timer = nil
        }
    }

    /// Input from a device that looks at a display; false for a message
    /// that is not input, or from a device that does not look. `admitted`:
    /// the mock's rule between several devices.
    func take(_ message: ClientMessage, from client: MockClient, windows: inout [MockWindow],
              admitted: (InputArbiter<MockClient>.Input, String) -> Bool) -> Bool {
        guard let watcher = watchers[client.number] else { return false }
        func drop(_ what: String) -> Bool {
            guard watcher.state == .live else {
                print("mock: entire screen: \(what) left out: the display is \(watcher.state.rawValue)")
                return true
            }
            return false
        }
        switch message {
        case .tap(let tap):
            guard !drop("tap"), admitted(.action, "tap") else { return true }
            print(String(format: "mock: entire screen: tap button %d count %d at %.1f,%.1f reach %.1f flags %llx", tap.button, tap.clickCount, tap.x, tap.y, tap.reach, tap.flags))
            let point = CGPoint(x: tap.x, y: tap.y)
            watcher.pointer = point
            watcher.marks.append((point, tap.button == 1 ? "right" : tap.clickCount > 1 ? "×\(tap.clickCount)" : "●"))
            watcher.note(String(format: "%@ %.0f,%.0f", tap.button == 1 ? "right click" : tap.clickCount > 1 ? "double click" : "click", tap.x, tap.y))
            raise(at: point, on: watcher, windows: &windows)
        case .mouse(let event):
            let input: InputArbiter<MockClient>.Input
            switch event.kind {
            case .move: input = .move
            case .down: input = .press(button: event.button)
            case .drag: input = .drag(button: event.button)
            case .up: input = .release(button: event.button)
            }
            guard !drop("mouse \(event.kind.rawValue)"), admitted(input, "mouse \(event.kind.rawValue)") else { return true }
            print(String(format: "mock: entire screen: mouse %@ button %d at %.1f,%.1f flags %llx", event.kind.rawValue, event.button, event.x, event.y, event.flags))
            let point = CGPoint(x: event.x, y: event.y)
            watcher.pointer = point
            switch event.kind {
            case .move: break
            case .down:
                watcher.buttonsDown += 1
                watcher.marks.append((point, "↓"))
                watcher.note(String(format: "press %.0f,%.0f", event.x, event.y))
                raise(at: point, on: watcher, windows: &windows)
            case .drag:
                watcher.marks.append((point, "·"))
            case .up:
                watcher.buttonsDown = max(0, watcher.buttonsDown - 1)
                watcher.marks.append((point, "↑"))
                watcher.note(String(format: "release %.0f,%.0f", event.x, event.y))
            }
            watcher.dirty = true
        case .scroll(let scroll):
            guard !drop("scroll"), admitted(.action, "scroll") else { return true }
            print(String(format: "mock: entire screen: scroll %@ %.1f,%.1f at %.1f,%.1f", scroll.phase.rawValue, scroll.dx, scroll.dy, scroll.x, scroll.y))
            watcher.scrolled.x += scroll.dx
            watcher.scrolled.y += scroll.dy
            watcher.pointer = CGPoint(x: scroll.x, y: scroll.y)
            if scroll.phase == .began { watcher.note(String(format: "scroll at %.0f,%.0f", scroll.x, scroll.y)) }
            watcher.dirty = true
        case .magnify(let pinch):
            guard !drop("magnify"), admitted(.action, "magnify") else { return true }
            print(String(format: "mock: entire screen: magnify %@ %.3f at %.1f,%.1f", pinch.phase.rawValue, pinch.magnification, pinch.x, pinch.y))
        case .text(let text):
            guard !drop("text"), admitted(.action, "text") else { return true }
            print("mock: entire screen: text \(text.debugDescription)")
            watcher.typed += text
            watcher.note("text \(text.debugDescription)")
        case .key(let key):
            guard !drop("key"), admitted(key.down ? .keyDown(key.keyCode) : .keyUp(key.keyCode), "key \(key.keyCode)") else { return true }
            print(String(format: "mock: entire screen: key %d %@ flags %llx%@", key.keyCode, key.down ? "down" : "up", key.flags, key.isRepeat ? " repeat" : ""))
            guard key.down else { return true }
            if key.keyCode == MacKey.delete, !watcher.typed.isEmpty { watcher.typed.removeLast() }
            if key.keyCode == MacKey.returnKey { watcher.typed += "⏎" }
            watcher.note(String(format: "key %d%@", key.keyCode, key.flags == 0 ? "" : String(format: " flags %llx", key.flags)))
        case .requestMenus:
            // The menus of the app in front on the made-up Mac.
            guard let front = windows.first else { return true }
            func item(_ title: String, key: String? = nil) -> MenuEntry {
                MenuEntry(title: title, enabled: true, mark: nil, key: key, modifiers: key == nil ? 0 : 1 << 20, separator: false, children: nil)
            }
            func menu(_ title: String, _ items: [MenuEntry]) -> MenuEntry {
                MenuEntry(title: title, enabled: true, mark: nil, key: nil, modifiers: 0, separator: false, children: items)
            }
            client.send(.menus(MenuBar(pid: front.pid, app: front.app, menus: [
                menu(front.app, [item("About \(front.app)"), item("Quit \(front.app)", key: "q")]),
                menu("Edit", [item("Undo", key: "z"), item("Copy", key: "c"), item("Paste", key: "v"), item("Select All", key: "a")]),
            ])))
        case .chooseMenu(_, let path, let titles):
            guard !drop("menu"), admitted(.action, "menu") else { return true }
            print("mock: entire screen: menu \(titles.joined(separator: " › ")) \(path)")
            watcher.note("menu \(titles.last ?? "")")
            if titles.last == "Copy" {
                client.send(.clipboard(ClipboardContent(items: ["public.utf8-plain-text": Data(watcher.typed.utf8)])))
            }
        case .requestKeyframe:
            watcher.wantKeyframe = true
            watcher.dirty = true
        default:
            return false
        }
        return true
    }

    /// A click on a window brings it to the front, as on a Mac.
    private func raise(at point: CGPoint, on watcher: Watcher, windows: inout [MockWindow]) {
        guard desktopPicture == nil, watcher.display == 1,
              let index = windows.firstIndex(where: { $0.home.contains(point) }), index != 0 else { return }
        let window = windows.remove(at: index)
        windows.insert(window, at: 0)
        base[1] = nil
    }

    // MARK: What happens to a display

    private func unplug() {
        if studio, studioPlugged {
            studioPlugged = false
            print("mock: entire screen: Studio Display unplugged")
        } else if studio {
            studioPlugged = true
            print("mock: entire screen: Studio Display plugged in again")
        } else {
            print("mock: entire screen: the only display is gone")
            for watcher in Array(watchers.values) {
                watcher.client.send(.entireScreen(EntireScreenInfo(state: .ended, display: nil, displays: [])))
                stop(watcher.client)
            }
            return
        }
        for watcher in watchers.values {
            if !displays.contains(where: { $0.id == watcher.display }) {
                watcher.display = 1
                watcher.encoder = nil
                watcher.wantKeyframe = true
                watcher.marks = []
            }
            watcher.dirty = true
            tell(watcher, force: true)
        }
    }

    private func resize() {
        guard desktopPicture == nil else { return }
        small.toggle()
        base[1] = nil
        print("mock: entire screen: the first display is \(small ? "1024x640" : "1194x834") now")
        for watcher in watchers.values where watcher.display == 1 {
            watcher.encoder = nil
            watcher.wantKeyframe = true
            watcher.marks = []
            watcher.dirty = true
            tell(watcher, force: true)
        }
    }

    private func state(for watcher: Watcher) -> EntireScreenInfo.State {
        if MockScreen.shared.displaysAsleep { return .asleep }
        if lockedAlways { return .locked }
        if let lockedFor, uptime() - watcher.since < lockedFor { return .locked }
        return .live
    }

    private func pictureSize(of watcher: Watcher) -> (width: Int, height: Int) {
        guard let display = displays.first(where: { $0.id == watcher.display }) else { return (0, 0) }
        return EntireScreenPicture.size(pixels: CGSize(width: display.width * display.scale, height: display.height * display.scale),
                                        maxSide: watcher.request.maxSide)
    }

    private func tell(_ watcher: Watcher, force: Bool) {
        watcher.state = state(for: watcher)
        let size = pictureSize(of: watcher)
        let asleep = watcher.state == .asleep
        let info = EntireScreenInfo(state: watcher.state, display: displays.first { $0.id == watcher.display }, displays: displays,
                                    pixelWidth: asleep ? 0 : size.width, pixelHeight: asleep ? 0 : size.height)
        guard force || info != watcher.sent else { return }
        if info.state != watcher.sent?.state { print("mock: entire screen: \(info.state.rawValue) for \(watcher.client.name)") }
        watcher.sent = info
        watcher.client.send(.entireScreen(info))
        if info.state == .live {
            watcher.wantKeyframe = true
            watcher.dirty = true
        }
    }

    // MARK: Pictures

    /// The desktops without what a device did to them, drawn once a second
    /// (the clock) and when the windows change places.
    private var base: [UInt32: CGImage] = [:]
    var windowsNow: () -> [MockWindow] = { [] }
    var demo: DemoWindows?

    private func tick() {
        let now = Int(Date().timeIntervalSince1970)
        if now != second {
            second = now
            base = [:]
            for watcher in watchers.values { watcher.dirty = true }
        }
        for watcher in watchers.values {
            tell(watcher, force: false)
            render(watcher)
        }
    }

    private func render(_ watcher: Watcher) {
        let connection = watcher.client.connection
        guard watcher.state != .asleep, watcher.dirty, connection.pendingBytes < 600_000,
              let display = displays.first(where: { $0.id == watcher.display }) else { return }
        watcher.dirty = false
        let size = pictureSize(of: watcher)
        guard size.width >= 16, size.height >= 16, let buffer = picture(of: display, for: watcher, size: size) else { return }
        if watcher.encoder == nil || watcher.size != size {
            watcher.encoder?.finish()
            watcher.encoder = Encoder(width: size.width, height: size.height, fps: 30, bitrate: 20_000_000)
            watcher.size = size
            watcher.wantKeyframe = true
        }
        watcher.seq &+= 1
        let number = watcher.seq, keyframe = watcher.wantKeyframe
        watcher.wantKeyframe = false
        let captured = UInt64(uptime() * 1e9)
        watcher.encoder?.encode(buffer, forceKeyframe: keyframe) { [weak self, weak watcher] outcome in
            DispatchQueue.main.async {
                guard let self, let watcher, self.watchers[watcher.client.number] === watcher, case .picture(let output) = outcome else { return }
                if let format = output.format { connection.send(.videoFormat, format.encoded()) }
                let header = VideoFrameHeader(seq: number, keyframe: output.keyframe, captureTime: captured,
                                              encodeTime: UInt64(uptime() * 1e9), originX: 0, originY: 0)
                connection.send(.video, header.encoded(with: output.picture))
            }
        }
    }

    private func picture(of display: HostDisplay, for watcher: Watcher, size: (width: Int, height: Int)) -> CVPixelBuffer? {
        if base[display.id] == nil {
            base[display.id] = display.id == 1
                ? desktopPicture ?? MockScreen.desktop(windows: windowsNow(), demo: demo, size: display.size, seconds: true)
                : MockScreen.secondDisplay()
        }
        var created: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                                           kCVPixelBufferCGBitmapContextCompatibilityKey: true]
        CVPixelBufferCreate(nil, size.width, size.height, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &created)
        guard let buffer = created else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: size.width, height: size.height, bitsPerComponent: 8,
                                      bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        if let image = base[display.id] {
            context.draw(image, in: CGRect(x: 0, y: 0, width: size.width, height: size.height))
        }
        if desktopPicture != nil, display.id == 1, watcher.state == .live { return buffer }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        // Display points, top-left origin, y down.
        context.translateBy(x: 0, y: CGFloat(size.height))
        context.scaleBy(x: Double(size.width) / display.width, y: -Double(size.height) / display.height)
        func text(_ string: String, at point: CGPoint, size: CGFloat, color: NSColor, mono: Bool = false) {
            let font = mono ? NSFont.monospacedSystemFont(ofSize: size, weight: .regular) : NSFont.systemFont(ofSize: size)
            (string as NSString).draw(at: point, withAttributes: [.font: font, .foregroundColor: color])
        }
        if watcher.state == .locked {
            // What a locked Mac shows: nothing of the desktop.
            NSColor(white: 0.08, alpha: 1).setFill()
            CGRect(origin: .zero, size: display.size).fill()
            text("Locked", at: CGPoint(x: display.width / 2 - 40, y: display.height / 2 - 14), size: 24, color: .white)
        } else {
            // What arrived last, top right, under the menu bar.
            let panel = CGRect(x: display.width - 260, y: 34, width: 248, height: 22 + 18 * 7)
            NSColor(white: 0, alpha: 0.55).setFill()
            NSBezierPath(roundedRect: panel, xRadius: 10, yRadius: 10).fill()
            text(String(format: "received · scrolled %.0f,%.0f", watcher.scrolled.x, watcher.scrolled.y),
                 at: CGPoint(x: panel.minX + 10, y: panel.minY + 4), size: 11, color: NSColor(white: 1, alpha: 0.6))
            for (row, line) in watcher.log.enumerated() {
                text(line, at: CGPoint(x: panel.minX + 10, y: panel.minY + 22 + Double(row) * 18), size: 12, color: .white, mono: true)
            }
            // What was typed, above the Dock.
            if !watcher.typed.isEmpty {
                let bar = CGRect(x: 20, y: display.height - 118, width: display.width - 40, height: 32)
                NSColor(white: 0, alpha: 0.7).setFill()
                NSBezierPath(roundedRect: bar, xRadius: 8, yRadius: 8).fill()
                text("> " + String(watcher.typed.suffix(90)) + "▏", at: CGPoint(x: bar.minX + 10, y: bar.minY + 7), size: 14, color: .white, mono: true)
            }
            for mark in watcher.marks.suffix(80) {
                NSColor.systemPink.setFill()
                NSBezierPath(ovalIn: CGRect(x: mark.point.x - 5, y: mark.point.y - 5, width: 10, height: 10)).fill()
                if mark.label != "·" { text(mark.label, at: CGPoint(x: mark.point.x + 8, y: mark.point.y - 8), size: 11, color: .systemPink) }
            }
            // A one-point frame, to see that no edge of the display is cut off.
            NSColor.systemYellow.setStroke()
            let frame = NSBezierPath(rect: CGRect(origin: .zero, size: display.size).insetBy(dx: 0.5, dy: 0.5))
            frame.lineWidth = 1
            frame.stroke()
            if watcher.request.pointer {
                // The Mac's pointer, in the picture as the host draws it.
                let tip = watcher.pointer
                let arrow = NSBezierPath()
                arrow.move(to: tip)
                arrow.line(to: CGPoint(x: tip.x, y: tip.y + 16))
                arrow.line(to: CGPoint(x: tip.x + 3.8, y: tip.y + 12.4))
                arrow.line(to: CGPoint(x: tip.x + 6.4, y: tip.y + 18))
                arrow.line(to: CGPoint(x: tip.x + 8.9, y: tip.y + 16.9))
                arrow.line(to: CGPoint(x: tip.x + 6.4, y: tip.y + 11.4))
                arrow.line(to: CGPoint(x: tip.x + 11.6, y: tip.y + 11.4))
                arrow.close()
                NSColor.white.setStroke()
                arrow.lineWidth = 2
                arrow.stroke()
                NSColor.black.setFill()
                arrow.fill()
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        return buffer
    }
}
