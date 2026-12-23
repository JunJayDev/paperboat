import AppKit
import IOKit
import IOKit.pwr_mgt
import PaperboatKit
import ScreenCaptureKit
import UniformTypeIdentifiers

/// The screen remote, for the devices whose hello says `screenRemote`: the
/// displays' brightness, turning them off, locking, sleep, Keep Awake, a
/// screenshot, and the slide keys of the presentation remote.
///
/// Each message is answered with how the screen is now (`screenState`); the
/// device asks again every few seconds while its remote is on screen, so
/// nothing here keeps a list of who watches.
final class ScreenRemote {
    static let shared = ScreenRemote()

    /// The sessions whose hello said `screenRemote`: only their slide keys
    /// are posted while they have no stage.
    private let lock = NSLock()
    private let joined = NSHashTable<AnyObject>.weakObjects()
    /// Main queue.
    private let keepAwake = KeepAwakeHold()
    private var shooting = false
    /// Displays take a moment to go off or on: until then, what was asked
    /// for is what a device is told.
    private var expected: (asleep: Bool, until: Double)?
    /// The displays while they were last on: none is active while off.
    private var lastDisplays: [ScreenDisplay] = []
    private var activity: IOPMAssertionID = 0
    private let keys = CGEventSource(stateID: .hidSystemState)

    /// Any queue. The session's device takes the screen remote's answers.
    func join(_ session: AnyObject) {
        lock.withLock { joined.add(session) }
    }

    /// Session queue. One of the screen remote's messages from a device.
    func handle(_ message: ClientMessage, over connection: PaperboatConnection) {
        DispatchQueue.main.async { self.perform(message, over: connection) }
    }

    /// Session queue. A key from a device that has no stage, and so no
    /// window to type into: the presentation remote's. Only the slide keys
    /// go through, without modifiers, to whatever app is in front.
    func slideKey(_ event: KeyEvent, from session: AnyObject) {
        guard SlideKey.isSlideKey(event.keyCode), !event.modifier,
              lock.withLock({ joined.contains(session) }),
              let key = CGEvent(keyboardEventSource: keys, virtualKey: event.keyCode, keyDown: event.down) else { return }
        key.flags = []
        key.postAsPaperboat()
        if event.down { Log.info("screen: slide key \(event.keyCode)") }
    }

    // MARK: Main queue

    private func perform(_ message: ClientMessage, over connection: PaperboatConnection) {
        switch message {
        case .screenStatus:
            break
        case .screenBrightness(let id, let level):
            guard let display = DisplayBrightness.displays().first(where: { $0.id == id }), display.brightness != nil,
                  let level = Brightness.level(level) else {
                Log.error("screen: brightness \(level) of display \(id) refused")
                break
            }
            DisplayBrightness.set(id, level)
        case .screenBrightnessStep(let id, let up):
            guard let display = DisplayBrightness.displays().first(where: { $0.id == id }) else {
                Log.error("screen: no display \(id) to make \(up ? "brighter" : "darker")")
                break
            }
            if let level = display.brightness {
                DisplayBrightness.set(id, Brightness.step(from: level, up: up))
            } else {
                DisplayBrightness.pressKey(up: up)
            }
        case .screenAction(let action):
            act(action)
        case .screenKeepAwake(let on, let seconds):
            if !on {
                keepAwake.end()
            } else if KeepAwake.accepts(seconds) {
                keepAwake.begin(for: seconds)
            } else {
                Log.error("screen: Keep Awake for \(String(describing: seconds)) s refused")
            }
        case .screenshot(let id):
            return screenshot(id, over: connection)
        default:
            return
        }
        connection.send(HostMessage.screenState(state()))
    }

    private func state() -> ScreenState {
        if let until = expected?.until, uptime() >= until { expected = nil }
        let displays = DisplayBrightness.displays()
        let off = DisplayBrightness.allAsleep()
        if !off { lastDisplays = displays }
        return ScreenState(displays: off ? lastDisplays : displays, keepAwake: keepAwake.state(),
                           displaysAsleep: expected?.asleep ?? off)
    }

    private func act(_ action: ScreenAction) {
        Log.info("screen: \(action.rawValue)")
        switch action {
        case .displaySleep:
            // `pmset displaysleepnow`: Apple's own tool, kept working on
            // every Mac it ships (Intel and Apple silicon, macOS 15 to 27),
            // and allowed without root. What it does inside (the display
            // wrangler's idle request) has changed hands before; the tool
            // is the stable part.
            let pmset = Process()
            pmset.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
            pmset.arguments = ["displaysleepnow"]
            pmset.terminationHandler = { process in
                if process.terminationStatus != 0 { Log.error("screen: pmset displaysleepnow ended with \(process.terminationStatus)") }
            }
            do {
                try pmset.run()
                expected = (true, uptime() + 3)
            } catch { Log.error("screen: pmset did not start: \(error)") }
        case .displayWake:
            // The public call for "someone is using this Mac" (`caffeinate
            // -u`): it turns the displays on, and they go off by themselves
            // again after the usual while.
            let result = IOPMAssertionDeclareUserActivity("Turn On Display, from a device using Paperboat" as CFString,
                                                          kIOPMUserActiveLocal, &activity)
            if result == kIOReturnSuccess {
                expected = (false, uptime() + 3)
            } else {
                Log.error("screen: displays not turned on (\(result))")
            }
        case .lock:
            // What the system's own Lock Screen calls (login.framework, the
            // same since macOS 10.13 and used by many lock utilities): it
            // locks whatever app is in front and whatever keys are held.
            // Without it, the Lock Screen shortcut (Control-Command-Q).
            if !SystemLock.lockNow() {
                Log.info("screen: no lock call; pressing Control-Command-Q")
                for down in [true, false] {
                    guard let event = CGEvent(keyboardEventSource: keys, virtualKey: 12, keyDown: down) else { continue }
                    event.flags = [.maskControl, .maskCommand]
                    event.postAsPaperboat()
                }
            }
        case .sleep:
            // IOPMSleepSystem: the public power management call that
            // `pmset sleepnow` makes, allowed for the user at the Mac without
            // root. A moment later, so the answer leaves before the network
            // goes; the device says itself that the connection will end.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                let port = IOPMFindPowerManagement(kIOMainPortDefault)
                guard port != 0 else { return Log.error("screen: no power management to sleep with") }
                let result = IOPMSleepSystem(port)
                IOServiceClose(port)
                if result != kIOReturnSuccess { Log.error("screen: sleep refused (\(result))") }
            }
        }
    }

    // MARK: Screenshot

    /// A picture of each of the Mac's own displays (not Paperboat's), sent
    /// as files under the id the device chose, as copied files are.
    private func screenshot(_ id: UInt32, over connection: PaperboatConnection) {
        guard !shooting else { return connection.send(HostMessage.sendingFailed(id: id)) }
        shooting = true
        let paperboat = Stage.paperboatDisplays()
        Log.info("screen: screenshot \(id)")
        func fail(_ why: String) {
            Log.error("screen: screenshot \(id): \(why)")
            DispatchQueue.main.async { self.shooting = false }
            connection.send(HostMessage.sendingFailed(id: id))
        }
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { content, error in
            guard let content else { return fail("no content: \(String(describing: error))") }
            let displays = content.displays
                .filter { !paperboat.contains($0.displayID) && CGDisplayMirrorsDisplay($0.displayID) == kCGNullDirectDisplay }
                .sorted { a, b in
                    let (mainA, mainB) = (CGDisplayIsMain(a.displayID) != 0, CGDisplayIsMain(b.displayID) != 0)
                    return mainA != mainB ? mainA : a.frame.minX < b.frame.minX
                }
            guard !displays.isEmpty else { return fail("no display of this Mac's own") }
            var images = [CGImage?](repeating: nil, count: displays.count)
            let lock = NSLock()
            let group = DispatchGroup()
            for (index, display) in displays.enumerated() {
                let filter = SCContentFilter(display: display, excludingWindows: [])
                let configuration = SCStreamConfiguration()
                let scale = CGFloat(filter.pointPixelScale)
                configuration.width = Int(filter.contentRect.width * scale)
                configuration.height = Int(filter.contentRect.height * scale)
                configuration.showsCursor = false
                configuration.captureResolution = .best
                group.enter()
                SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration) { image, error in
                    if let error { Log.error("screen: display \(display.displayID) not captured: \(error)") }
                    lock.withLock { images[index] = image }
                    group.leave()
                }
            }
            group.notify(queue: .global(qos: .userInitiated)) {
                let folder = FileManager.default.temporaryDirectory
                    .appendingPathComponent("Screenshot-\(UUID().uuidString)", isDirectory: true)
                let taken = images.compactMap { $0 }
                let names = ScreenshotName.files(at: Date(), count: taken.count)
                var urls: [URL] = []
                do {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    for (image, name) in zip(taken, names) {
                        let url = folder.appendingPathComponent(name)
                        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { continue }
                        CGImageDestinationAddImage(destination, image, nil)
                        if CGImageDestinationFinalize(destination) { urls.append(url) }
                    }
                } catch {
                    Log.error("screen: screenshot \(id): \(error)")
                }
                guard !urls.isEmpty, let files = FileSender.list(urls) else {
                    try? FileManager.default.removeItem(at: folder)
                    return fail("nothing to send")
                }
                let drop = FileDrop(id: id, x: 0, y: 0, files: files)
                connection.send(HostMessage.sendingFiles(drop))
                Log.info("screen: screenshot \(id): \(files.count) pictures, \(drop.totalSize) bytes")
                FileSender.send(urls, as: drop, over: connection, sent: { ok in
                    self.shooting = false
                    try? FileManager.default.removeItem(at: folder)
                    if !ok { connection.send(HostMessage.sendingFailed(id: id)) }
                })
            }
        }
    }
}

// MARK: - Brightness

/// The brightness of the Mac's displays.
///
/// Through DisplayServices, which the brightness keys and Control Center
/// use: a private framework, unchanged since macOS 10.12 and used by
/// brightness tools (MonitorControl, Lunar), loaded when needed so that a
/// Mac without it only loses the slider. It covers the built-in display and
/// Apple's own external ones on Apple silicon, where the public
/// `IODisplayGetFloatParameter` sees no display at all. Other external
/// monitors (DDC) are left out. A built-in display it cannot read is still
/// listed, without a level: the brightness keys step it.
enum DisplayBrightness {
    private typealias GetLevel = @convention(c) (UInt32, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetLevel = @convention(c) (UInt32, Float) -> Int32
    private typealias CanChange = @convention(c) (UInt32) -> Bool

    private static let library = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)
    private static let getLevel: GetLevel? = function("DisplayServicesGetBrightness")
    private static let setLevel: SetLevel? = function("DisplayServicesSetBrightness")
    private static let canChange: CanChange? = function("DisplayServicesCanChangeBrightness")

    private static func function<T>(_ name: String) -> T? {
        guard let library, let symbol = dlsym(library, name) else { return nil }
        return unsafeBitCast(symbol, to: T.self)
    }

    /// Main queue. The Mac's own active displays whose brightness can be
    /// changed: the built-in one first, then the main one.
    static func displays() -> [ScreenDisplay] {
        var count: UInt32 = 0
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        CGGetActiveDisplayList(16, &ids, &count)
        var found: [ScreenDisplay] = []
        for id in ids.prefix(Int(count)) where CGDisplayVendorNumber(id) != Stage.vendorID
            && CGDisplayMirrorsDisplay(id) == kCGNullDirectDisplay {
            let builtIn = CGDisplayIsBuiltin(id) != 0
            var level: Float = 0
            let readable = canChange?(id) == true && getLevel?(id, &level) == 0 && level.isFinite
            guard readable || builtIn else { continue }
            found.append(ScreenDisplay(id: id, name: name(of: id, builtIn: builtIn), builtIn: builtIn,
                                       brightness: readable ? Double(min(max(level, 0), 1)) : nil))
        }
        return found.sorted { a, b in
            if a.builtIn != b.builtIn { return a.builtIn }
            let (mainA, mainB) = (CGDisplayIsMain(a.id) != 0, CGDisplayIsMain(b.id) != 0)
            return mainA != mainB ? mainA : a.id < b.id
        }
    }

    /// Whether the Mac's own displays, if it has any, are all off. Those are
    /// online but no longer active.
    static func allAsleep() -> Bool {
        var count: UInt32 = 0
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        CGGetOnlineDisplayList(16, &ids, &count)
        let own = ids.prefix(Int(count)).filter { CGDisplayVendorNumber($0) != Stage.vendorID }
        return !own.isEmpty && own.allSatisfy { CGDisplayIsAsleep($0) != 0 }
    }

    static func set(_ id: CGDirectDisplayID, _ level: Double) {
        guard let setLevel else { return }
        let result = setLevel(id, Float(level))
        if result != 0 { Log.error("screen: brightness of display \(id) not set (\(result))") }
    }

    /// The brightness key, pressed and let go: steps the built-in display.
    static func pressKey(up: Bool) {
        // NX_KEYTYPE_BRIGHTNESS_UP and _DOWN (IOKit/hidsystem/ev_keymap.h),
        // sent as the keyboard sends them: a system-defined event of
        // subtype 8, the key in the top half of data1, down (0xa) or up (0xb).
        let key = up ? 2 : 3
        for state in [0xa, 0xb] {
            NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(state) << 8),
                               timestamp: 0, windowNumber: 0, context: nil, subtype: 8,
                               data1: (key << 16) | (state << 8), data2: -1)?.cgEvent?.postAsPaperboat()
        }
    }

    private static func name(of id: CGDirectDisplayID, builtIn: Bool) -> String {
        let screen = NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
        }
        return screen?.localizedName ?? (builtIn ? "Built-in Display" : "Display")
    }
}

// MARK: - Locking

enum SystemLock {
    private typealias LockNow = @convention(c) () -> Int32

    private static let lockNowFunction: LockNow? = {
        guard let library = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY),
              let symbol = dlsym(library, "SACLockScreenImmediate") else { return nil }
        return unsafeBitCast(symbol, to: LockNow.self)
    }()

    /// Locks the screen now; false when this Mac has no such call, or it failed.
    static func lockNow() -> Bool {
        guard let lockNowFunction else { return false }
        let result = lockNowFunction()
        if result != 0 { Log.error("screen: lock call returned \(result)") }
        return result == 0
    }
}

// MARK: - Keep Awake

/// Keeps the Mac and its display from sleeping by themselves while it is
/// on: two power assertions, as `caffeinate -di` takes. They end when the
/// time is up (the system itself releases them then, too), when turned off,
/// and with Paperboat Host: the system drops a process's assertions when it
/// ends, however it ends. Main queue.
final class KeepAwakeHold {
    private var assertions: [IOPMAssertionID] = []
    private var clock: KeepAwakeClock?
    private var timer: Timer?

    init() {
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            self?.end()
        }
    }

    func begin(for seconds: Double?) {
        end()
        for type in [kIOPMAssertPreventUserIdleDisplaySleep, kIOPMAssertPreventUserIdleSystemSleep] {
            var properties: [String: Any] = [
                kIOPMAssertionTypeKey: type,
                kIOPMAssertionNameKey: "Keep Awake, from a device using Paperboat",
                kIOPMAssertionLevelKey: kIOPMAssertionLevelOn,
            ]
            if let seconds {
                properties[kIOPMAssertionTimeoutKey] = seconds
                properties[kIOPMAssertionTimeoutActionKey] = kIOPMAssertionTimeoutActionRelease
            }
            var id: IOPMAssertionID = 0
            let result = IOPMAssertionCreateWithProperties(properties as CFDictionary, &id)
            if result == kIOReturnSuccess {
                assertions.append(id)
            } else {
                Log.error("screen: power assertion \(type) refused (\(result))")
            }
        }
        guard !assertions.isEmpty else { return }
        clock = KeepAwakeClock(started: uptime(), duration: seconds)
        Log.info("screen: Keep Awake \(seconds.map { "for \(Int($0)) s" } ?? "until turned off")")
        if let seconds {
            timer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
                Log.info("screen: Keep Awake's time is up")
                self?.end()
            }
        }
    }

    func end() {
        timer?.invalidate()
        timer = nil
        if clock != nil { Log.info("screen: Keep Awake off") }
        clock = nil
        for id in assertions { IOPMAssertionRelease(id) }
        assertions = []
    }

    func state() -> KeepAwakeState? {
        guard let clock, !clock.expired(at: uptime()) else { return nil }
        return clock.state(at: uptime())
    }
}
