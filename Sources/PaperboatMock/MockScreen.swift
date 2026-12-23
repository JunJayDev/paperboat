import AppKit
import PaperboatKit
import UniformTypeIdentifiers

/// The screen remote of the made-up Mac: made-up brightness and Keep Awake,
/// every command printed, and a screenshot drawn from its windows. Nothing
/// on this Mac is dimmed, locked, put to sleep or captured.
///
///   --brightness-keys    the built-in display's level cannot be read: the
///                        remote shows steps instead of a slider
///   --studio-display     a second display, "Studio Display", with a level
///                        of its own and a picture of its own in screenshots
///   --sleep-drops        after Sleep the connection ends, as a Mac going to
///                        sleep ends it
final class MockScreen {
    static let shared = MockScreen(arguments: CommandLine.arguments)

    private let keysOnly: Bool
    private let studio: Bool
    private let sleepDrops: Bool
    private var levels: [UInt32: Double] = [1: 0.62, 2: 0.8]
    private var keepAwake: KeepAwakeClock?
    private var asleep = false
    /// Entire Screen (entire-screen): the made-up displays are off.
    var displaysAsleep: Bool { asleep }
    private var timer: Timer?

    init(arguments: [String]) {
        keysOnly = arguments.contains("--brightness-keys")
        studio = arguments.contains("--studio-display")
        sleepDrops = arguments.contains("--sleep-drops")
    }

    private var displays: [ScreenDisplay] {
        var list = [ScreenDisplay(id: 1, name: "Built-in Retina Display", builtIn: true, brightness: keysOnly ? nil : levels[1])]
        if studio { list.append(ScreenDisplay(id: 2, name: "Studio Display", builtIn: false, brightness: levels[2])) }
        return list
    }

    private var state: ScreenState {
        if let clock = keepAwake, clock.expired(at: uptime()) { keepAwake = nil }
        return ScreenState(displays: displays, keepAwake: keepAwake.map { $0.state(at: uptime()) },
                           displaysAsleep: asleep)
    }

    /// Main queue, as the mock's every message.
    func handle(_ message: ClientMessage, for client: MockClient, windows: [MockWindow], demo: DemoWindows?) {
        switch message {
        case .screenStatus:
            print("mock: screen status")
        case .screenBrightness(let id, let level):
            guard displays.contains(where: { $0.id == id && $0.brightness != nil }), let level = Brightness.level(level) else {
                print("mock: brightness \(level) of display \(id) refused")
                break
            }
            levels[id] = level
            print(String(format: "mock: brightness of display %u to %.2f", id, level))
        case .screenBrightnessStep(let id, let up):
            guard let level = levels[id], displays.contains(where: { $0.id == id }) else {
                print("mock: no display \(id) to step")
                break
            }
            levels[id] = Brightness.step(from: level, up: up)
            print(String(format: "mock: brightness key %@ for display %u (now %.4f)", up ? "up" : "down", id, levels[id] ?? 0))
        case .screenAction(let action):
            switch action {
            case .displaySleep:
                asleep = true
                print("mock: display sleep")
            case .displayWake:
                asleep = false
                print("mock: display wake")
            case .lock: print("mock: lock")
            case .sleep:
                print("mock: sleep\(sleepDrops ? "; the connection ends in a second" : "")")
                if sleepDrops {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { client.connection.cancel() }
                }
            }
        case .screenKeepAwake(let on, let seconds):
            timer?.invalidate()
            timer = nil
            guard on else {
                keepAwake = nil
                print("mock: keep awake off")
                break
            }
            guard KeepAwake.accepts(seconds) else {
                print("mock: keep awake for \(String(describing: seconds)) s refused")
                break
            }
            keepAwake = KeepAwakeClock(started: uptime(), duration: seconds)
            print("mock: keep awake \(seconds.map { "for \(Int($0)) s" } ?? "until turned off")")
            if let seconds {
                timer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
                    self?.keepAwake = nil
                    print("mock: keep awake's time is up")
                }
            }
        case .screenshot(let id):
            return screenshot(id, for: client, windows: windows, demo: demo)
        case .screenPicture(let request):
            return picture(request, for: client, windows: windows, demo: demo)
        default:
            return
        }
        client.send(.screenState(state))
    }

    // MARK: Small pictures

    /// The part of the made-up desktop, or of a window, asked for, as small
    /// as asked for.
    private func picture(_ request: ScreenPictureRequest, for client: MockClient, windows: [MockWindow], demo: DemoWindows?) {
        let area = request.area.kept ?? .whole
        let size = Self.desktopSize
        let bounds = CGRect(origin: .zero, size: size)
        if let id = request.window {
            guard let window = windows.first(where: { $0.id == id }) else {
                print("mock: picture of window \(id): gone")
                return client.send(.screenPicture(ScreenPicture(id: request.id, state: .gone)))
            }
            // The window alone on the desktop, cut out of it.
            let drawn = demo?.picture(id, active: true)
            let frame = drawn == nil ? window.home.intersection(bounds) : window.home
            let part = CGRect(x: frame.minX + area.x * frame.width, y: frame.minY + area.y * frame.height,
                              width: area.width * frame.width, height: area.height * frame.height)
            let desktop = drawn.map { ($0, CGRect(origin: .zero, size: frame.size)) }
                ?? Self.desktop(windows: [window], demo: nil).map { ($0, bounds) }
            guard let (image, space) = desktop else { return client.send(.screenPicture(ScreenPicture(id: request.id, state: .failed))) }
            let origin = space == bounds ? CGPoint.zero : frame.origin
            let scale = Double(image.width) / space.width, down = Double(image.height) / space.height
            guard let cut = image.cropping(to: CGRect(x: (part.minX - origin.x) * scale, y: (part.minY - origin.y) * down,
                                                      width: part.width * scale, height: part.height * down).integral) else {
                return client.send(.screenPicture(ScreenPicture(id: request.id, state: .failed)))
            }
            let answer = ScreenPicture.answer(request, with: cut, of: area, aspect: frame.width / frame.height, windows: [])
            print(String(format: "mock: picture of window %u, %.2f,%.2f %.2fx%.2f: %@, %d bytes", id, area.x, area.y, area.width, area.height,
                         answer.state.rawValue, answer.data?.count ?? 0))
            return client.send(.screenPicture(answer))
        }
        guard let whole = Self.desktop(windows: windows, demo: demo),
              let part = whole.cropping(to: CGRect(x: area.x * Double(whole.width), y: area.y * Double(whole.height),
                                                   width: area.width * Double(whole.width), height: area.height * Double(whole.height)).integral)
        else { return client.send(.screenPicture(ScreenPicture(id: request.id, state: .failed))) }
        let answer = ScreenPicture.answer(request, with: part, of: area, aspect: size.width / size.height,
                                          windows: windows.compactMap { PictureArea($0.home, on: bounds) })
        print(String(format: "mock: picture of %.2f,%.2f %.2fx%.2f: %@, %d bytes", area.x, area.y, area.width, area.height,
                     answer.state.rawValue, answer.data?.count ?? 0))
        client.send(.screenPicture(answer))
    }

    // MARK: Screenshot

    /// A picture of each made-up display, sent as files under the device's id.
    private func screenshot(_ id: UInt32, for client: MockClient, windows: [MockWindow], demo: DemoWindows?) {
        print("mock: screenshot \(id)")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PaperboatMock-screenshot-\(id)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var pictures = [Self.desktop(windows: windows, demo: demo)]
        if studio { pictures.append(Self.secondDisplay()) }
        var urls: [URL] = []
        for (image, name) in zip(pictures.compactMap { $0 }, ScreenshotName.files(at: Date(), count: pictures.count)) {
            let url = folder.appendingPathComponent(name)
            guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { continue }
            CGImageDestinationAddImage(destination, image, nil)
            if CGImageDestinationFinalize(destination) { urls.append(url) }
        }
        guard !urls.isEmpty, let files = FileSender.list(urls) else {
            print("mock: screenshot \(id) could not be drawn")
            return client.send(.sendingFailed(id: id))
        }
        let drop = FileDrop(id: id, x: 0, y: 0, files: files)
        print("mock: sending screenshot \(id): \(files.map { "\($0.name) (\($0.size))" }.joined(separator: ", "))")
        client.send(.sendingFiles(drop))
        FileSender.send(urls, as: drop, over: client.connection, callbacks: .main, sent: { ok in
            print("mock: screenshot \(id) \(ok ? "sent" : "not sent")")
            try? FileManager.default.removeItem(at: folder)
            if !ok { client.send(.sendingFailed(id: id)) }
        })
    }

    private static let desktopSize = CGSize(width: 1194, height: 834)

    /// The made-up desktop as `sendDesktop` describes it (1194 by 834
    /// points, at twice that in pixels): a wallpaper, a menu bar, the
    /// windows where they are at home (the demo windows' own pictures with
    /// --demo), and a Dock.
    /// `size`, `seconds`: for Entire Screen (entire-screen), whose display
    /// can change size and whose clock runs.
    static func desktop(windows: [MockWindow], demo: DemoWindows?, size: CGSize? = nil, seconds: Bool = false) -> CGImage? {
        draw(size: size ?? desktopSize) { context, size in
            wallpaper(context, size, top: NSColor(srgbRed: 0.16, green: 0.29, blue: 0.55, alpha: 1),
                      bottom: NSColor(srgbRed: 0.42, green: 0.62, blue: 0.72, alpha: 1))
            // Back to front: the list is front first.
            for (index, window) in windows.enumerated().reversed() {
                let frame = window.home
                if let demo, let picture = demo.picture(window.id, active: index == 0) {
                    context.saveGState()
                    NSBezierPath(roundedRect: frame, xRadius: 12, yRadius: 12).addClip()
                    NSImage(cgImage: picture, size: frame.size).draw(in: frame, from: .zero, operation: .sourceOver, fraction: 1,
                                                                     respectFlipped: true, hints: nil)
                    context.restoreGState()
                    continue
                }
                let dark = window.color.brightnessComponent < 0.5
                window.color.setFill()
                NSBezierPath(roundedRect: frame, xRadius: 10, yRadius: 10).fill()
                (dark ? NSColor(white: 0.2, alpha: 1) : NSColor(white: 0.9, alpha: 1)).setFill()
                NSBezierPath(roundedRect: CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: 28), xRadius: 10, yRadius: 10).fill()
                for (offset, color) in [NSColor.systemRed, .systemYellow, .systemGreen].enumerated() {
                    color.setFill()
                    NSBezierPath(ovalIn: CGRect(x: frame.minX + 12 + Double(offset) * 20, y: frame.minY + 8, width: 12, height: 12)).fill()
                }
                text(window.title, at: CGPoint(x: frame.minX + 80, y: frame.minY + 6), size: 13, color: dark ? .white : .black)
                for row in 0..<Int((frame.height - 40) / 22) {
                    text("\(window.app) · \(row + 1)", at: CGPoint(x: frame.minX + 14, y: frame.minY + 38 + Double(row) * 22),
                         size: 13, color: (dark ? NSColor.white : .black).withAlphaComponent(0.7))
                }
            }
            // The menu bar.
            NSColor(white: 1, alpha: 0.75).setFill()
            CGRect(x: 0, y: 0, width: size.width, height: 24).fill()
            text("Paperboat Mock    File    Edit    View    Window    Help", at: CGPoint(x: 14, y: 4), size: 13, color: .black)
            let clock = DateFormatter()
            clock.dateFormat = seconds ? "EEE d MMM  HH:mm:ss" : "EEE d MMM  HH:mm"
            text(clock.string(from: Date()), at: CGPoint(x: size.width - (seconds ? 162 : 140), y: 4), size: 13, color: .black)
            // The Dock.
            let apps = Array(Set(windows.map(\.app))).sorted()
            let dock = CGRect(x: (size.width - Double(apps.count) * 58 - 12) / 2, y: size.height - 70, width: Double(apps.count) * 58 + 12, height: 64)
            NSColor(white: 1, alpha: 0.35).setFill()
            NSBezierPath(roundedRect: dock, xRadius: 18, yRadius: 18).fill()
            for (index, app) in apps.enumerated() {
                let tile = CGRect(x: dock.minX + 12 + Double(index) * 58, y: dock.minY + 8, width: 48, height: 48)
                let window = windows.first { $0.app == app }
                if let demo, let window, let png = demo.icon(pid: window.pid, side: 96), let icon = NSImage(data: png) {
                    icon.draw(in: tile, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                } else {
                    (window?.color ?? .systemGray).setFill()
                    NSBezierPath(roundedRect: tile, xRadius: 11, yRadius: 11).fill()
                    text(String(app.prefix(1)), at: CGPoint(x: tile.minX + 15, y: tile.minY + 10), size: 24, color: .white)
                }
            }
        }
    }

    /// The second display: its wallpaper and its name.
    static func secondDisplay() -> CGImage? {
        draw(size: CGSize(width: 1280, height: 720)) { context, size in
            wallpaper(context, size, top: NSColor(srgbRed: 0.35, green: 0.2, blue: 0.5, alpha: 1),
                      bottom: NSColor(srgbRed: 0.85, green: 0.5, blue: 0.45, alpha: 1))
            text("Studio Display", at: CGPoint(x: 40, y: size.height - 80), size: 32, color: .white)
        }
    }

    private static func wallpaper(_ context: CGContext, _ size: CGSize, top: NSColor, bottom: NSColor) {
        let gradient = NSGradient(starting: top, ending: bottom)
        gradient?.draw(in: CGRect(origin: .zero, size: size), angle: 90)
    }

    private static func text(_ string: String, at point: CGPoint, size: CGFloat, color: NSColor) {
        (string as NSString).draw(at: point, withAttributes: [.font: NSFont.systemFont(ofSize: size), .foregroundColor: color])
    }

    /// A picture `size` points big at twice as many pixels, drawn with the
    /// origin at the top left, y down, as a screen's.
    private static func draw(size: CGSize, _ body: (CGContext, CGSize) -> Void) -> CGImage? {
        let scale = 2.0
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context.cgContext, flipped: true)
        context.cgContext.translateBy(x: 0, y: CGFloat(rep.pixelsHigh))
        context.cgContext.scaleBy(x: scale, y: -scale)
        body(context.cgContext, size)
        NSGraphicsContext.restoreGraphicsState()
        return rep.cgImage
    }
}
