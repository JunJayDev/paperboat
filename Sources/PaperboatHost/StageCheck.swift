import AppKit
import CoreMedia
import PaperboatKit
import ScreenCaptureKit

/// Proves that capturing the stage returns the stage.
///
/// It shows a small magenta square at a known spot on the stage, captures the
/// stage, and looks for the square. On a Mac with mirrored displays the system
/// can hand back the main display instead (see `Stage.create`), and nothing in
/// the capture API says so; the only way to know is to look.
final class StageCheck: NSObject, SCStreamOutput, SCStreamDelegate {
    /// The checks under way: one per stage being built, and `--stage-test`
    /// checks several stages at once.
    private static var running: [ObjectIdentifier: StageCheck] = [:]

    private let stage: Stage
    private let completion: (Bool, Error?) -> Void
    private var marker: NSWindow?
    private var stream: SCStream?
    private var finished = false
    private let queue = DispatchQueue(label: "paperboat.stagecheck")
    /// Centre of the marker in stage points.
    private var probePoint = CGPoint.zero
    /// When the marker was put up.
    private var markedAt = 0.0

    /// Main queue in, main queue out. A stop by hand goes back to the
    /// caller: it must not try another display or another stream.
    static func run(stage: Stage, completion: @escaping (Bool, Error?) -> Void) {
        let check = StageCheck(stage: stage, completion: completion)
        running[ObjectIdentifier(check)] = check
        check.begin()
    }

    static func cancel(_ opening: OpeningTimer) {
        for check in running.values where check.stage.opening === opening { check.finish(false) }
    }

    private init(stage: Stage, completion: @escaping (Bool, Error?) -> Void) {
        self.stage = stage
        self.completion = completion
    }

    private func begin() {
        guard let screen = stage.screen else { return finish(false) }
        let side = 48.0
        let inset = 24.0
        let top = stage.visible.minY + inset
        probePoint = CGPoint(x: inset + side / 2, y: top + side / 2)
        let frame = NSRect(x: screen.frame.minX + inset, y: screen.frame.maxY - top - side, width: side, height: side)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.backgroundColor = NSColor(srgbRed: 1, green: 0, blue: 1, alpha: 1)
        window.hasShadow = false
        window.level = .floating
        window.ignoresMouseEvents = true
        window.orderFrontRegardless()
        marker = window
        markedAt = uptime()
        attempt(1)
    }

    /// Main queue. Goes on once the square is on the screen: the window
    /// server lists it there, on the stage. It may be drawn a moment later
    /// still, but that changes the stage and so gives another picture, and
    /// the square may be in any picture up to the verdict. 0.15 s is the
    /// longest wait.
    private func whenMarked(_ body: @escaping () -> Void) {
        guard !finished, let marker else { return }
        let id = CGWindowID(max(marker.windowNumber, 0))
        let listed = CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]]
        let there = listed?.first?[kCGWindowIsOnscreen as String] as? Bool == true
            && ServerWindow.lookup(id).map { stage.bounds.contains($0.bounds) } == true
        guard !there, uptime() - markedAt < 0.15 else { return body() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { self.whenMarked(body) }
    }

    /// Pictures that arrived from the stream now running, and what the last
    /// one showed where the square should be. Capture queue.
    private weak var checking: SCStream?
    private var pictures = 0
    private var lastSeen = ""
    private var sawMark = false
    private static let attempts = 3
    /// The attempt under way. Main queue.
    private var current = 0

    /// Main queue. Opens the stream and gives its verdict. A stream that
    /// shows something else does so from its first picture, so that verdict
    /// comes after a second (that a mark will not come cannot be seen any
    /// sooner). One that delivers nothing at all is given longer and opened
    /// again: the stage may not have been ready for it.
    private func attempt(_ number: Int) {
        guard !finished else { return }
        current = number
        queue.sync {
            checking = nil
            pictures = 0
            lastSeen = ""
            sawMark = false
        }
        findStage(until: uptime() + Self.listingPatience) { display, content in
            self.whenMarked { self.startStream(display, in: content, attempt: number) }
        }
    }

    /// Main queue. The stream has been asked for: when to look at what it
    /// brought.
    private func awaitVerdict(_ number: Int) {
        func look(final: Bool) {
            guard !finished, current == number, stream != nil else { return }
            let (count, seen, found) = queue.sync { (pictures, lastSeen, sawMark) }
            // A picture can have arrived while this timer waited its turn.
            if found { return finish(true) }
            if count > 0 {
                Log.info("stagecheck: \(count) pictures, none with the mark; last saw \(seen)")
                return finish(false)
            }
            guard final else { return }
            if number < Self.attempts {
                Log.info("stagecheck: no picture from the stage (attempt \(number)); opening the stream again")
                stream?.stopCapture { _ in }
                stream = nil
                return attempt(number + 1)
            }
            Log.error("stagecheck: the stage's stream delivered no picture")
            stage.silent = true
            finish(false)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { look(final: false) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { look(final: true) }
    }

    /// How long ScreenCaptureKit may take to list the stage where it is.
    private static let listingPatience = 3.0

    /// Main queue. Finds the stage among the displays that can be captured,
    /// at the place the window server has it. One that has only just been
    /// arranged can still be listed where it was before, and a stream opened
    /// from that entry shows what is there: the main display (see
    /// `Capture`). So the list is asked for again until the two agree. The
    /// mark goes up meanwhile.
    private func findStage(until deadline: Double, _ found: @escaping (SCDisplay, SCShareableContent) -> Void) {
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { content, error in
            DispatchQueue.main.async {
                guard !self.finished else { return }
                guard let content else {
                    Log.error("stagecheck: no list of what can be captured: \(String(describing: error))")
                    return self.finish(false)
                }
                let display = content.displays.first { $0.displayID == self.stage.displayID }
                if let display, display.frame == self.stage.bounds { return found(display, content) }
                guard uptime() < deadline else {
                    Log.error("stagecheck: the stage is not among the displays that can be captured, or not where it is: listed at \(String(describing: display?.frame)), is at \(self.stage.bounds)")
                    return self.finish(false)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { self.findStage(until: deadline, found) }
            }
        }
    }

    /// Main queue.
    private func startStream(_ display: SCDisplay, in content: SCShareableContent, attempt number: Int) {
        let config = SCStreamConfiguration()
        config.width = stage.pixelWidth
        config.height = stage.pixelHeight
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = false
        let stream = SCStream(filter: Capture.filter(for: display, in: content), configuration: config, delegate: self)
        try? stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        self.stream = stream
        queue.sync { checking = stream }
        stream.startCapture { error in
            guard let error else { return }
            DispatchQueue.main.async {
                guard !self.finished, self.stream === stream else { return }
                Log.error("stagecheck: capture did not start (attempt \(number)): \(error)")
                if (error as? SCStreamError)?.code == .userStopped { return self.finish(false, stopped: error) }
                guard number < Self.attempts else { return self.finish(false) }
                // The stage is asked for sooner after it appeared than it
                // used to be, and may not be ready: after a moment, again.
                self.stream = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self.attempt(number + 1) }
            }
        }
        awaitVerdict(number)
        // The check's stream first, so that nothing holds it up; the one
        // for the client's pictures gets ready beside it. No one is given
        // its pictures unless this check passes.
        stage.openEarly(display, in: content)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard checking === stream, type == .screen, let buffer = sampleBuffer.imageBuffer,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
        let x = Int(probePoint.x * stage.scale), y = Int(probePoint.y * stage.scale)
        guard x >= 0, y >= 0, x < CVPixelBufferGetWidth(buffer), y < CVPixelBufferGetHeight(buffer) else { return }
        let pixel = base.advanced(by: y * CVPixelBufferGetBytesPerRow(buffer) + x * 4)
            .assumingMemoryBound(to: UInt8.self)
        let (blue, green, red) = (pixel[0], pixel[1], pixel[2])
        pictures += 1
        // What the picture is like, without keeping any of it: how many of a
        // grid of points are black, and how many different colours they have.
        var black = 0
        var colours = Set<UInt32>()
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        for row in 0..<12 {
            for column in 0..<16 {
                let at = base.advanced(by: (height * (2 * row + 1) / 24) * CVPixelBufferGetBytesPerRow(buffer)
                                           + (width * (2 * column + 1) / 32) * 4).assumingMemoryBound(to: UInt8.self)
                if at[0] < 8, at[1] < 8, at[2] < 8 { black += 1 }
                colours.insert(UInt32(at[0] >> 3) << 16 | UInt32(at[1] >> 3) << 8 | UInt32(at[2] >> 3))
            }
        }
        lastSeen = "red \(red) green \(green) blue \(blue) at the mark in \(width)x\(height); of 192 points \(black) black, \(colours.count) colours"
        if red > 200, green < 70, blue > 200 {
            sawMark = true
            DispatchQueue.main.async {
                guard self.stream === stream else { return }
                self.finish(true)
            }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async {
            // One that was closed to be opened again is not the verdict.
            guard stream === self.stream else { return }
            Log.error("stagecheck: the stream stopped: \(error)")
            self.finish(false, stopped: (error as? SCStreamError)?.code == .userStopped ? error : nil)
        }
    }

    private func finish(_ found: Bool, stopped: Error? = nil) {
        guard !finished else { return }
        finished = true
        stream?.stopCapture { _ in }
        stream = nil
        marker?.orderOut(nil)
        marker = nil
        Self.running[ObjectIdentifier(self)] = nil
        completion(found, stopped)
    }
}
