import AppKit
import PaperboatKit
import PaperboatPrivate
import ScreenCaptureKit

/// The virtual display that ferried windows live on.
///
/// A window is moved here when the client pulls it. The stage has nothing else
/// on it, so nothing can cover the window, and it can be as large as the
/// client's screen however small the host's real screen is.
final class Stage {
    /// Nil once the stage has been taken down.
    private var display: CGVirtualDisplay?
    /// See `Stage.create`: a display that exists only to take the brunt of a
    /// system fault.
    private var decoy: CGVirtualDisplay?
    let displayID: CGDirectDisplayID
    /// The display's serial number, its own among the stages up.
    let slot: UInt32
    let scale: Double
    let refreshRate: Double
    /// Full size in points.
    private(set) var size: CGSize = .zero
    /// The area windows may occupy, in stage points (top-left origin).
    private(set) var visible: CGRect = .zero

    /// Times this opening for the log. Nil for a stage no device asked for
    /// (the tests of the command line).
    let opening: OpeningTimer?
    /// Main queue. The stream the pictures will come from, opened while the
    /// check still runs; see `EarlyCapture`.
    private var early: EarlyCapture?
    /// Main queue. The check has seen the stage's own picture.
    private var verified = false

    /// Top-left corner of the stage in the global coordinate space events and
    /// accessibility use.
    var origin: CGPoint { CGDisplayBounds(displayID).origin }
    var bounds: CGRect { CGDisplayBounds(displayID) }
    /// The stage and, while there is one, the decoy: Paperboat's displays.
    var displayIDs: [CGDirectDisplayID] { [displayID] + (decoy.map { [$0.displayID] } ?? []) }
    var pixelWidth: Int { Int((size.width * scale).rounded()) }
    var pixelHeight: Int { Int((size.height * scale).rounded()) }

    var screen: NSScreen? { Self.screen(of: displayID) }

    private static func screen(of id: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
        }
    }

    private init(display: CGVirtualDisplay, decoy: CGVirtualDisplay?, slot: UInt32, scale: Double, refreshRate: Double,
                 opening: OpeningTimer?) {
        self.opening = opening
        self.display = display
        self.decoy = decoy
        self.slot = slot
        self.displayID = display.displayID
        self.scale = scale
        self.refreshRate = refreshRate
    }

    /// Room left above the requested size for the stage's own menu bar. The
    /// real height is measured after the display comes up, and remembered
    /// for the next stage (`StageMenuBar`), for each scale by itself.
    private static let chromeAllowance = 120.0
    private static func menuBarDefaultsKey(_ factor: Double) -> String { "stageMenuBarHeight@\(Int(factor))x" }
    private static let companyDefaultsKey = "stageCompany"
    /// What versions that knew only one use for the decoy remembered.
    private static let decoyDefaultsKey = "stageNeedsDecoy"

    /// Whether the stage is the only display Paperboat makes, or is made after
    /// or before a small unused one, the decoy.
    enum Company: String, CaseIterable {
        case alone, afterDecoy, beforeDecoy
    }

    /// Creates a stage whose usable area is exactly `visibleSize` points, and
    /// proves that capturing it returns its own contents.
    /// Must be called on the main thread; `completion` runs there too.
    ///
    /// About the decoy. On a Mac whose displays are mirrored (for example a
    /// virtual screen mirrored to an iPad through Sidecar), the system's
    /// capture stream for one of the virtual displays created afterwards
    /// delivers the mirrored main display instead of that display. Which one
    /// is not fixed. For weeks it was the first: a stage made alone got the
    /// main display's picture, a stage made after a decoy its own. On
    /// 2026-11-24, after the iPad had been connected anew, it was the second:
    /// the stage made after a decoy got the main display's picture, and the
    /// decoy's stream showed the decoy. Waiting, arranging the displays again
    /// and every kind of capture filter gave the same wrong picture.
    ///
    /// So nothing is assumed. The stage is always checked with `StageCheck`,
    /// and one that fails is taken down and built again in the next company,
    /// until one passes. What passed is remembered and tried first next time.
    ///
    /// With several devices there are several stages, but they are built one
    /// at a time: building one rearranges the displays, puts their modes back
    /// and checks the capture, and two of those interleaved would undo each
    /// other. A second waits for the first. `verify` false leaves out the
    /// capture check: only for `--stage-test` on a Mac where this program may
    /// not record the screen, which a check would ask the user about.
    /// `opening`: given when a device waits for the stage. Its steps are
    /// timed, and the stream for its pictures is opened during the check.
    static func create(visibleSize: CGSize, scale: Double, refreshRate: Double, verify: Bool = true,
                       opening: OpeningTimer? = nil, needed: @escaping () -> Bool = { true },
                       completion: @escaping (Stage?) -> Void) {
        Stage.oneAtATime { done in
            startBuilding(visibleSize: visibleSize, scale: scale, refreshRate: refreshRate, verify: verify,
                          opening: opening, needed: needed) { stage in
                completion(stage)
                done()
            }
        }
    }

    /// Main queue. Builds waiting for the one under way.
    private static var building = false
    private static var waiting: [(@escaping () -> Void) -> Void] = []

    private static func oneAtATime(_ work: @escaping (@escaping () -> Void) -> Void) {
        guard !building else { return waiting.append(work) }
        building = true
        work {
            building = false
            guard !waiting.isEmpty else { return }
            oneAtATime(waiting.removeFirst())
        }
    }

    private static func startBuilding(visibleSize: CGSize, scale: Double, refreshRate: Double, verify: Bool,
                                      opening: OpeningTimer?, needed: @escaping () -> Bool,
                                      completion: @escaping (Stage?) -> Void) {
        var online: UInt32 = 0, active: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &online)
        CGGetActiveDisplayList(0, nil, &active)
        let mirroring = online > active
        let defaults = UserDefaults.standard
        var order: [Company] = mirroring ? [.afterDecoy, .alone, .beforeDecoy] : [.alone, .afterDecoy, .beforeDecoy]
        let remembered = defaults.string(forKey: companyDefaultsKey).flatMap(Company.init)
            ?? (defaults.bool(forKey: decoyDefaultsKey) ? .afterDecoy : nil)
        if let remembered {
            order.removeAll { $0 == remembered }
            order.insert(remembered, at: 0)
        }
        build(visibleSize: visibleSize, scale: scale, refreshRate: refreshRate, order: verify ? order : [order[0]],
              verify: verify, opening: opening, needed: needed, completion: completion)
    }

    /// The mode every display is in right now.
    private static func currentModes() -> [CGDirectDisplayID: CGDisplayMode] {
        var count: UInt32 = 0
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        CGGetOnlineDisplayList(16, &ids, &count)
        var modes: [CGDirectDisplayID: CGDisplayMode] = [:]
        for id in ids.prefix(Int(count)) {
            modes[id] = CGDisplayCopyDisplayMode(id)
        }
        return modes
    }

    /// Adding a display makes the system renegotiate the others, and a
    /// display that mirrors another (an iPad on Sidecar) can come out of that
    /// at a lower resolution than it had. Put every display back into the
    /// mode it was in before the stage appeared.
    private static func restore(_ before: [CGDirectDisplayID: CGDisplayMode]) {
        for (id, wanted) in before {
            guard CGDisplayIsOnline(id) != 0, let now = CGDisplayCopyDisplayMode(id),
                  now.pixelWidth != wanted.pixelWidth || now.pixelHeight != wanted.pixelHeight
                    || now.width != wanted.width || now.height != wanted.height else { continue }
            let options = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
            let all = (CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode]) ?? []
            let match = all.first {
                $0.pixelWidth == wanted.pixelWidth && $0.pixelHeight == wanted.pixelHeight
                    && $0.width == wanted.width && $0.height == wanted.height
                    && abs($0.refreshRate - wanted.refreshRate) < 1
            } ?? all.first {
                $0.pixelWidth == wanted.pixelWidth && $0.pixelHeight == wanted.pixelHeight
                    && $0.width == wanted.width && $0.height == wanted.height
            }
            guard let match else {
                Log.info("stage: display \(id) went from \(wanted.pixelWidth)x\(wanted.pixelHeight) to \(now.pixelWidth)x\(now.pixelHeight) and no longer offers the old mode (\(all.count) modes)")
                continue
            }
            let result = CGDisplaySetDisplayMode(id, match, nil)
            Log.info("stage: display \(id) went from \(wanted.pixelWidth)x\(wanted.pixelHeight) to \(now.pixelWidth)x\(now.pixelHeight); set back, result \(result.rawValue)")
        }
    }

    /// Builds the stage in the first company of `order`; if capturing it
    /// then returns something else, in the next.
    private static func build(visibleSize: CGSize, scale: Double, refreshRate: Double, order: [Company],
                              verify: Bool, opening: OpeningTimer?, needed: @escaping () -> Bool,
                              remember: Bool = true, completion: @escaping (Stage?) -> Void) {
        // The device may have left while another stage was being built.
        guard needed() else { return completion(nil) }
        guard let company = order.first else {
            Log.error("stage: capturing the stage returns another display, whatever it is made with")
            return completion(nil)
        }
        let modesBefore = currentModes()
        // The lowest serial number no stage up has: the first stage is 1, as
        // it always was, and a device coming back finds its number again.
        let taken = Set(live.compactMap { $0.stage?.slot })
        let slot = (1...).first { !taken.contains($0) }!
        let decoy = company == .afterDecoy ? makeDecoy(slot: slot) : nil
        // Creation order is what matters, so let a decoy register first.
        whenRegistered(decoy) {
            guard needed() else { return completion(nil) }
            let factor = scale >= 2 ? 2.0 : 1.0
            let menuBar = StageMenuBar.height(remembered: UserDefaults.standard.object(forKey: menuBarDefaultsKey(factor)) as? Double)
            let descriptor = makeDescriptor(
                name: "Paperboat Stage", product: 1, slot: slot,
                points: CGSize(width: visibleSize.width, height: visibleSize.height + menuBar),
                pixels: CGSize(width: visibleSize.width * factor,
                               height: (visibleSize.height + chromeAllowance) * factor))
            descriptor.terminationHandler = { _, _ in
                Log.info("stage: display terminated by the system")
            }
            guard let display = CGVirtualDisplay(descriptor: descriptor), display.displayID != 0 else {
                Log.error("stage: CGVirtualDisplay could not be created")
                return completion(nil)
            }
            let stage = Stage(display: display, decoy: decoy, slot: slot, scale: factor, refreshRate: refreshRate,
                              opening: opening)
            live.append(Held(stage: stage))

            let wanted = CGSize(width: visibleSize.width, height: visibleSize.height + menuBar)
            stage.apply(size: wanted) { ok in
                guard ok else {
                    stage.destroy()
                    return completion(nil)
                }
                opening?.reached(.displayUp)
                if company == .beforeDecoy { stage.decoy = makeDecoy(slot: slot) }
                Log.info("stage: created display \(stage.displayID), \(company.rawValue)\(stage.decoy.map { " \($0.displayID)" } ?? "")")
                whenRegistered(company == .beforeDecoy ? stage.decoy : nil) {
                    stage.arrange()
                    // The arrangement change and the menu bar take a moment to settle.
                    stage.settle(visibleHeight: visibleSize.height, attempts: 3) {
                        restore(modesBefore)
                        guard needed() else {
                            stage.destroy()
                            return completion(nil)
                        }
                        Log.info("stage: size \(stage.size), visible \(stage.visible), origin \(stage.origin)")
                        stage.reportHeldBack()
                        stage.rememberMenuBar(visibleHeight: visibleSize.height)
                        opening?.reached(.settled)
                        guard verify else {
                            Log.info("stage: ready, capture not checked")
                            return completion(stage)
                        }
                        StageCheck.run(stage: stage) { captured, stopped in
                            guard stopped == nil, needed() else {
                                stage.destroy()
                                return completion(nil)
                            }
                            if captured {
                                stage.verified = true
                                stage.early?.checkPassed()
                                Log.info("stage: ready, capture verified")
                                if remember { UserDefaults.standard.set(company.rawValue, forKey: companyDefaultsKey) }
                                if order.count == Company.allCases.count { silentBefore = false }
                                // Once more, now that the settling is
                                // shorter: a display may lose its mode only
                                // a moment after the stage has come to rest.
                                restore(modesBefore)
                                opening?.reached(.checked)
                                return completion(stage)
                            }
                            stage.destroy()
                            // No picture at all, on a Mac that had too much
                            // to do (2026-12-28), says nothing about how the
                            // stage was made: what passes next is remembered,
                            // and slower for good with a decoy, only if the
                            // opening before went the same way.
                            let chance = stage.silent && !silentBefore
                            if stage.silent { silentBefore = true }
                            Log.info(stage.silent ? "stage: no picture with the stage \(company.rawValue)"
                                     : "stage: capture returned another display with the stage \(company.rawValue)")
                            opening?.rebuilt()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                                build(visibleSize: visibleSize, scale: scale, refreshRate: refreshRate,
                                      order: Array(order.dropFirst()), verify: verify, opening: opening,
                                      needed: needed, remember: remember && !chance, completion: completion)
                            }
                        }
                    }
                }
            }
        }
    }

    /// How both displays are described to the system: `points` of desktop at
    /// about 109 points per inch, the density of Apple's own displays, with
    /// sRGB primaries.
    ///
    /// The description matters. macOS 27 takes some newly connected displays
    /// for a television: it keeps them out of the desktop and puts up a
    /// dialog, "What do you want to show on …?". A display of 640x400 pixels
    /// on 150x94 mm got that treatment every time; one described as below
    /// never did.
    ///
    /// Vendor, product and serial number name a display: macOS refuses a
    /// second one under a name already taken (the second stage of
    /// 2026-12-13: "could not be created" at once). Each stage therefore
    /// has a serial number of its own, `slot`; the decoy is another product.
    private static func makeDescriptor(name: String, product: UInt32, slot: UInt32, points: CGSize,
                                   pixels: CGSize) -> CGVirtualDisplayDescriptor {
        let descriptor = CGVirtualDisplayDescriptor()
        descriptor.queue = DispatchQueue.main
        descriptor.name = name
        descriptor.maxPixelsWide = UInt32(pixels.width)
        descriptor.maxPixelsHigh = UInt32(pixels.height)
        descriptor.sizeInMillimeters = CGSize(width: points.width / 109 * 25.4, height: points.height / 109 * 25.4)
        descriptor.vendorID = vendorID
        descriptor.productID = product
        descriptor.serialNum = slot
        descriptor.redPrimary = CGPoint(x: 0.64, y: 0.33)
        descriptor.greenPrimary = CGPoint(x: 0.30, y: 0.60)
        descriptor.bluePrimary = CGPoint(x: 0.15, y: 0.06)
        descriptor.whitePoint = CGPoint(x: 0.3127, y: 0.3290)
        return descriptor
    }

    private static func makeDecoy(slot: UInt32) -> CGVirtualDisplay? {
        let points = CGSize(width: 1280, height: 720)
        let descriptor = makeDescriptor(name: "Paperboat (unused)", product: 2, slot: slot, points: points,
                                    pixels: CGSize(width: points.width * 2, height: points.height * 2))
        guard let display = CGVirtualDisplay(descriptor: descriptor), display.displayID != 0 else { return nil }
        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = 1
        settings.modes = [CGVirtualDisplayMode(width: UInt(points.width), height: UInt(points.height), refreshRate: 60)]
        _ = display.apply(settings)
        return display
    }

    /// Main queue. Goes on once a decoy just made is registered: the window
    /// server has it online in its mode, and AppKit has been told of it,
    /// which happens after the display has its number in the order. One the
    /// system holds back never gets that far; 0.3 s is the longest wait.
    /// At once without a decoy.
    private static func whenRegistered(_ decoy: CGVirtualDisplay?, _ body: @escaping () -> Void) {
        guard let decoy else { return DispatchQueue.main.async(execute: body) }
        let deadline = uptime() + 0.3
        func poll() {
            let id = decoy.displayID
            let there = CGDisplayIsOnline(id) != 0 && CGDisplayCopyDisplayMode(id) != nil && screen(of: id) != nil
            guard !there, uptime() < deadline else { return body() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.01, execute: poll)
        }
        DispatchQueue.main.async(execute: poll)
    }

    /// A display the system took for a television is not part of the desktop:
    /// it is not online. Say so in the log, because the system is then also
    /// showing its dialog on the main display.
    private func reportHeldBack() {
        for (name, id) in [("stage", displayID), ("decoy", decoy?.displayID ?? 0)] where id != 0 {
            if CGDisplayIsOnline(id) == 0 {
                Log.error("stage: the system is holding the \(name) display back and asking the user what to show on it")
            }
        }
    }

    /// Removes the decoy and keeps the stage.
    func dropDecoy() {
        guard decoy != nil else { return }
        decoy = nil
        Log.info("stage: decoy removed")
    }

    /// Removes the display from the system. Anything still on it is moved to
    /// another display by macOS.
    func destroy() {
        guard display != nil else { return }
        early?.discard()
        early = nil
        display = nil
        decoy = nil
        Log.info("stage: display \(displayID) removed")
        Stage.live.removeAll { $0.stage === self || $0.stage == nil }
        // A stage past this one's corner hangs in the air now, and the
        // system would pull it against whatever it chooses, perhaps along a
        // real display's edge. Close the chain again once the display is gone.
        guard !Stage.live.isEmpty else { return }
        Stage.oneAtATime { done in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                Stage.live.compactMap(\.stage).forEach { $0.arrange() }
                done()
            }
        }
    }

    /// Stages up, in the order they were made: each is arranged past the
    /// ones before it. Main queue.
    private struct Held { weak var stage: Stage? }
    private static var live: [Held] = []

    /// Switches the display to a single mode of `size` points and waits for it.
    private func apply(size: CGSize, completion: @escaping (Bool) -> Void) {
        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = scale >= 2 ? 1 : 0
        settings.modes = [CGVirtualDisplayMode(width: UInt(size.width), height: UInt(size.height),
                                                refreshRate: refreshRate)]
        guard let display, display.apply(settings) else {
            Log.error("stage: applySettings failed for \(size)")
            return completion(false)
        }
        let deadline = Date().addingTimeInterval(4)
        func poll() {
            let online = CGDisplayIsOnline(displayID) != 0
            let mode = CGDisplayCopyDisplayMode(displayID)
            let matches = mode.map { Double($0.width) == size.width && Double($0.height) == size.height } ?? false
            if online, matches, self.screen != nil {
                self.size = size
                if let mode {
                    Log.info("stage: mode \(mode.width)x\(mode.height) points, \(mode.pixelWidth)x\(mode.pixelHeight) pixels, \(mode.refreshRate) Hz")
                }
                return completion(true)
            }
            if Date() > deadline {
                Log.error("stage: display did not reach \(size); online \(online), mode \(mode.map { "\($0.width)x\($0.height) px \($0.pixelWidth)x\($0.pixelHeight)" } ?? "none"), screen \(self.screen != nil)")
                return completion(false)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.01, execute: poll)
        }
        poll()
    }

    /// Keeps the stage out of any mirror set and parks it past the bottom-right
    /// corner of the real displays, touching them along a single point of
    /// edge. Someone using the host's own screen therefore cannot slide the
    /// pointer or drag a window onto the stage by accident. The decoy goes
    /// past the stage the same way. A second stage, for another device, goes
    /// past the corner of the first (or of its decoy): the stages run
    /// diagonally away from the real displays, which touch only the first.
    private func arrange() {
        var count: UInt32 = 0
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        CGGetOnlineDisplayList(16, &ids, &count)
        // The real displays, and the stages made before this one.
        let earlier = Stage.live.prefix { $0.stage !== self }.compactMap(\.stage).flatMap(\.displayIDs)
        let others = ids.prefix(Int(count)).filter {
            CGDisplayVendorNumber($0) != Stage.vendorID || earlier.contains($0)
        }
        guard let anchor = others.map({ CGDisplayBounds($0) }).max(by: { $0.maxX < $1.maxX }) else { return }
        let target = CGPoint(x: anchor.maxX, y: anchor.maxY - 1)
        let mirrored = CGDisplayIsInMirrorSet(displayID) != 0
        let current = CGDisplayBounds(displayID).origin
        let decoyTarget = CGPoint(x: target.x + size.width, y: target.y + size.height - 1)
        // The system moves a display one point down to meet the corner
        // exactly; that is in place. Arranging again for nothing would
        // reconfigure every display, and another device's stage with them.
        func near(_ a: CGPoint, _ b: CGPoint) -> Bool { abs(a.x - b.x) <= 1 && abs(a.y - b.y) <= 1 }
        let decoyPlaced = decoy.map { near(CGDisplayBounds($0.displayID).origin, decoyTarget) } ?? true
        guard mirrored || !near(current, target) || !decoyPlaced else { return }

        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return }
        CGConfigureDisplayMirrorOfDisplay(config, displayID, kCGNullDirectDisplay)
        CGConfigureDisplayOrigin(config, displayID, Int32(target.x), Int32(target.y))
        if let decoy {
            CGConfigureDisplayMirrorOfDisplay(config, decoy.displayID, kCGNullDirectDisplay)
            CGConfigureDisplayOrigin(config, decoy.displayID, Int32(decoyTarget.x), Int32(decoyTarget.y))
        }
        let result = CGCompleteDisplayConfiguration(config, .forSession)
        Log.info("stage: arranged at \(target) (was \(current), mirrored \(mirrored)), result \(result.rawValue), now \(CGDisplayBounds(displayID).origin)")
    }

    /// Measures the usable area and, if the menu bar is not the guessed height,
    /// resizes the display so the usable area comes out exactly as requested.
    ///
    /// How it knows that the arrangement and the menu bar have settled is
    /// said at `StageSettling`. On a Mac with mirrored displays the whole of
    /// the old wait stays: there the other displays are given new modes in
    /// this time, which `restore` then puts back, and nothing says when the
    /// system is through with that.
    private func settle(visibleHeight: Double, attempts: Int, completion: @escaping () -> Void) {
        var settling = StageSettling(size: size, visibleHeight: visibleHeight, since: uptime(), quick: !Stage.anyMirrored)
        func look() {
            self.measure()
            let seen = StageSettling.Look(bounds: self.bounds, screen: self.screenBounds, visible: self.visible)
            guard settling.settled(seen, now: uptime()) else {
                return DispatchQueue.main.asyncAfter(deadline: .now() + 0.01, execute: look)
            }
            let error = self.visible.height - visibleHeight
            guard abs(error) >= 1, attempts > 0 else { return completion() }
            let corrected = CGSize(width: self.size.width, height: self.size.height - error)
            Log.info("stage: usable height \(self.visible.height), want \(visibleHeight); resizing to \(corrected)")
            self.apply(size: corrected) { _ in
                self.arrange()
                self.settle(visibleHeight: visibleHeight, attempts: attempts - 1, completion: completion)
            }
        }
        DispatchQueue.main.async(execute: look)
    }

    /// Whether any display shows the same as another one.
    private static var anyMirrored: Bool {
        var count: UInt32 = 0
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        CGGetOnlineDisplayList(16, &ids, &count)
        return ids.prefix(Int(count)).contains { CGDisplayIsInMirrorSet($0) != 0 }
    }

    /// AppKit's rectangle for the stage in global coordinates, which count
    /// from the top of the main display; AppKit's own count from its bottom.
    /// It lags behind `bounds` until AppKit has heard of a change.
    private var screenBounds: CGRect? {
        guard let frame = screen?.frame, let main = NSScreen.screens.first?.frame else { return nil }
        return CGRect(x: frame.minX, y: main.maxY - frame.maxY, width: frame.width, height: frame.height)
    }

    /// Main queue, once settled: the menu bar's height is the next stage's
    /// guess, if the usable area came out as it should.
    private func rememberMenuBar(visibleHeight: Double) {
        guard abs(visible.height - visibleHeight) < 1,
              let height = StageMenuBar.measured(visible: visible, size: size) else { return }
        let key = Stage.menuBarDefaultsKey(scale)
        guard (UserDefaults.standard.object(forKey: key) as? Double) != height else { return }
        UserDefaults.standard.set(height, forKey: key)
        Log.info("stage: the menu bar is \(height) points high; remembered for the next stage")
    }

    /// The check of this stage ended without a single picture. Main queue.
    var silent = false
    /// The last opening's first stage gave no picture. Main queue.
    private static var silentBefore = false

    // MARK: The stream for the pictures

    /// Main queue, while the check runs: opens the stream a device's
    /// pictures will come from. `display` is the stage as ScreenCaptureKit
    /// lists it. Only for a stage a device waits for, and once.
    func openEarly(_ display: SCDisplay, in content: SCShareableContent) {
        guard opening != nil, early == nil, !verified, self.display != nil else { return }
        early = EarlyCapture(stage: self, display: display, in: content)
    }

    /// Main queue. Hands that stream over, once, and never before the check
    /// has passed: until then it may show another display.
    func takeEarly() -> EarlyCapture? {
        guard verified else { return nil }
        defer { early = nil }
        return early
    }

    private func measure() {
        guard let screen else {
            visible = CGRect(origin: .zero, size: size)
            return
        }
        let frame = screen.frame
        let usable = screen.visibleFrame
        visible = CGRect(x: usable.minX - frame.minX, y: frame.maxY - usable.maxY,
                         width: usable.width, height: usable.height)
    }

    /// How many points of the stage's bottom edge the pointer stays out of.
    /// A pointer pushed against a display's bottom edge calls the Dock over
    /// to that display; see `DockKeeper`.
    var pointerMargin = 0.0

    /// Converts a stage point to the global space events and accessibility
    /// use, kept inside the stage so a stray coordinate cannot land on a real
    /// display.
    func global(_ point: CGPoint) -> CGPoint {
        let o = origin
        return CGPoint(x: o.x + min(max(point.x, 0), size.width - 1),
                       y: o.y + min(max(point.y, 0), size.height - 1 - pointerMargin))
    }

    /// The vendor number Paperboat's displays carry: how they are told from the
    /// Mac's own.
    static let vendorID: UInt32 = 0xF3E1

    /// Every display Paperboat has made: the stages of all devices and their
    /// decoys.
    static func paperboatDisplays() -> Set<CGDirectDisplayID> {
        var count: UInt32 = 0
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        CGGetOnlineDisplayList(16, &ids, &count)
        return Set(ids.prefix(Int(count)).filter { CGDisplayVendorNumber($0) == vendorID })
    }

    /// The box around all displays, and around those that are not Paperboat's.
    static func desktop() -> HostDesktop {
        var count: UInt32 = 0
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        CGGetActiveDisplayList(16, &ids, &count)
        var box = CGRect.null, own = CGRect.null
        for id in ids.prefix(Int(count)) {
            let bounds = CGDisplayBounds(id)
            box = box.union(bounds)
            if CGDisplayVendorNumber(id) != vendorID { own = own.union(bounds) }
        }
        if own.isNull { own = box }
        return HostDesktop(box: StageRect(box), own: StageRect(own))
    }

    static func describeDisplays() -> String {
        var count: UInt32 = 0
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        CGGetOnlineDisplayList(16, &ids, &count)
        return ids.prefix(Int(count)).map { id in
            let b = CGDisplayBounds(id)
            let mode = CGDisplayCopyDisplayMode(id)
            let px = mode.map { "\($0.pixelWidth)x\($0.pixelHeight)px" } ?? "?"
            let flags = [CGDisplayIsMain(id) != 0 ? "main" : nil,
                         CGDisplayIsInMirrorSet(id) != 0 ? "mirror(of \(CGDisplayMirrorsDisplay(id)))" : nil,
                         CGDisplayIsBuiltin(id) != 0 ? "builtin" : nil].compactMap { $0 }.joined(separator: ",")
            return "\(id): \(Int(b.minX)),\(Int(b.minY)) \(Int(b.width))x\(Int(b.height)) \(px) [\(flags)]"
        }.joined(separator: " | ")
    }
}
