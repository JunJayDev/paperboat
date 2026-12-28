import CoreMedia
import PaperboatKit
import ScreenCaptureKit

/// Captures a display: the stage, or one of this Mac's own (Entire Screen).
/// Pictures arrive only when something on it changed, so an idle display
/// costs nothing.
final class Capture: NSObject, SCStreamOutput, SCStreamDelegate {
    /// What of the display is in the picture.
    enum Content: Equatable {
        /// The stage: everything on it but the Dock and what is left out,
        /// and no pointer, which the client draws.
        case stage
        /// A display of this Mac's as it is, Dock and menu bar included,
        /// with or without the Mac's pointer (Entire Screen).
        case wholeDisplay(pointer: Bool)
    }

    private let stage: DisplayTarget
    private let fps: Int
    private var content: Content
    /// Capture queue, as everything below that changes.
    private var stream: SCStream?
    /// A stream can give its first picture, or end, before the start answers.
    private var starting: SCStream?
    private var startError: Error?
    /// The running stream's settings, for changing one of them.
    private var configuration: SCStreamConfiguration?
    private let queue: DispatchQueue
    /// The stream opened while the stage was checked. Kept while it is the
    /// one in use: it passes the pictures on.
    private var early: EarlyCapture?
    private var stopped = false
    /// Since when `stream` runs; nil until one has.
    private var ranSince: Double?
    /// For a stage: the tries left to open a stream that ended by itself.
    private var restarts = CaptureRestarts()
    /// Until the first picture of the window that was asked for.
    private var opening: OpeningTimer?

    /// Called on the capture queue with each changed picture and the host
    /// `uptime()` in nanoseconds at which it was captured.
    var onFrame: ((CVPixelBuffer, UInt64) -> Void)?
    /// Called when the capture ended by itself: for a stage, only once
    /// opening it again has been given up.
    var onStopped: ((Error?) -> Void)?

    /// What of the stage is captured: everything on it but the Dock. The
    /// Dock should never be there (see `DockKeeper`); if it is, for the
    /// moment it takes to call it back, it is not in the picture, over the
    /// bottom of every window.
    ///
    /// `leaving`: apps whose floating windows are on the stage without
    /// belonging to any window there (see `WindowDirector.overlayApps`), and
    /// windows that came to it by themselves (`StageStrays`).
    static func filter(for display: SCDisplay, in content: SCShareableContent,
                       leaving: LeftOut = LeftOut()) -> SCContentFilter {
        let left = content.applications.filter { $0.bundleIdentifier == "com.apple.dock" || leaving.apps.contains($0.processID) }
        let gone = Set(left.map(\.processID))
        // An excepted window is left out when its app is not, and shown when
        // its app is left out.
        let windows = content.windows.filter {
            leaving.windows.contains($0.windowID) && !gone.contains($0.owningApplication?.processID ?? 0)
        }
        return SCContentFilter(display: display, excludingApplications: left, exceptingWindows: windows)
    }

    struct LeftOut: Equatable {
        var apps: Set<pid_t> = []
        var windows: Set<CGWindowID> = []
    }

    /// What is to be left out of the picture. Capture queue.
    private var leaving = LeftOut()
    /// What the running stream was last told to leave out. Capture queue.
    private var leftOut = LeftOut()

    /// Leaves these out of the picture from now on. Any queue.
    func leaveOut(_ what: LeftOut) {
        queue.async {
            guard what != self.leaving else { return }
            self.leaving = what
            self.updateFilter()
        }
    }

    /// Capture queue. Has the running stream leave out what it should, if it
    /// does not already. What changes while a stream is being opened is seen
    /// to once it runs.
    private func updateFilter() {
        guard content == .stage, let stream, leaving != leftOut else { return }
        let what = leaving
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { content, _ in
            self.queue.async {
                guard what == self.leaving, self.stream === stream, let content,
                      let display = content.displays.first(where: { $0.displayID == self.stage.displayID }) else { return }
                self.leftOut = what
                stream.updateContentFilter(Self.filter(for: display, in: content, leaving: what)) { error in
                    if let error { Log.error("capture: could not change what is left out: \(error)") }
                }
            }
        }
    }

    /// For a stage, on the main queue: the stream opened during its check
    /// comes along.
    init(stage: DisplayTarget, fps: Int, content: Content = .stage) {
        self.stage = stage
        self.fps = fps
        self.content = content
        let own = content == .stage ? stage as? Stage : nil
        let early = own?.takeEarly()
        self.early = early
        opening = own?.opening
        queue = early?.queue ?? DispatchQueue(label: "paperboat.capture", qos: .userInteractive)
    }

    /// Entire Screen: the Mac's pointer in the picture from now on, or no
    /// longer. Any queue.
    func showPointer(_ shows: Bool) {
        queue.async {
            guard case .wholeDisplay(let pointer) = self.content, pointer != shows else { return }
            self.content = .wholeDisplay(pointer: shows)
            guard let stream = self.stream, let configuration = self.configuration else { return }
            configuration.showsCursor = shows
            stream.updateConfiguration(configuration) { error in
                if let error { Log.error("capture: could not change whether the pointer shows: \(error)") }
            }
        }
    }

    /// `completion` is not called once `stop` has been.
    func start(completion: @escaping (Error?) -> Void) {
        queue.async {
            guard let early = self.early else { return self.open(attemptsLeft: 30, completion: completion) }
            let without = self.leaving
            if let error = early.failure, (error as? SCStreamError)?.code == .userStopped {
                return completion(error)
            }
            guard early.fits(self.stage, fps: self.fps, leaving: without) else {
                Log.info("capture: opening a new stream; the one opened during the check does not fit")
                return self.replaceEarly(completion)
            }
            early.hand(to: self) { error in
                guard !self.stopped else { return }
                if let error, (error as? SCStreamError)?.code == .userStopped { return completion(error) }
                guard error == nil, let stream = early.stream, without == self.leaving else {
                    Log.error("capture: opening a new stream; the one opened during the check failed: \(String(describing: error))")
                    return self.replaceEarly(completion)
                }
                self.runs(stream, early.configuration, without: without)
                completion(nil)
            }
        }
    }

    /// Capture queue. Opens a stream in place of the one from the check.
    private func replaceEarly(_ completion: @escaping (Error?) -> Void) {
        early?.discard()
        early = nil
        open(attemptsLeft: 30, completion: completion)
    }

    /// Capture queue. `stream` runs, leaving out `without`.
    private func runs(_ stream: SCStream, _ configuration: SCStreamConfiguration, without: LeftOut) {
        self.stream = stream
        self.configuration = configuration
        leftOut = without
        ranSince = uptime()
        Log.info("capture: started \(configuration.width)x\(configuration.height) at up to \(fps) fps\(early == nil ? "" : ", opened during the check")")
        opening?.reached(.capturing)
        updateFilter()
    }

    static func configuration(for stage: DisplayTarget, fps: Int, content: Content) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = stage.pixelWidth
        config.height = stage.pixelHeight
        // Half the frame time: the stage refreshes at `fps` anyway, and an
        // interval of exactly one frame drops every picture that arrives a
        // hair early.
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps * 2))
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        config.colorSpaceName = CGColorSpace.sRGB
        config.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        // The client draws its own pointer; the host's must not be baked in.
        config.showsCursor = false
        if case .wholeDisplay(let pointer) = content {
            config.showsCursor = pointer
            // The picture may be smaller than the display (`EntireScreenPicture`).
            config.scalesToFit = true
        }
        config.queueDepth = 4
        config.capturesAudio = false
        config.captureResolution = .best
        return config
    }

    /// Capture queue.
    private func open(attemptsLeft: Int, completion: @escaping (Error?) -> Void) {
        guard !stopped else { return }
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { content, error in
            self.queue.async { self.open(content, error, attemptsLeft: attemptsLeft, completion: completion) }
        }
    }

    /// Capture queue. `listed`: what ScreenCaptureKit can capture just now.
    private func open(_ listed: SCShareableContent?, _ error: Error?, attemptsLeft: Int,
                      completion: @escaping (Error?) -> Void) {
        guard !stopped else { return }
        guard let listed else { return completion(error ?? CaptureError.stageNotFound) }
        // A display that has only just appeared can be listed with the
        // position it had before the system arranged it. A stream started
        // from that entry captures whatever is at the old position — the
        // main display. Wait until ScreenCaptureKit agrees with the window
        // server about where the stage is.
        let expected = stage.bounds
        guard let display = listed.displays.first(where: { $0.displayID == self.stage.displayID }),
              display.frame == expected else {
            let seen = listed.displays.first(where: { $0.displayID == self.stage.displayID })?.frame
            guard attemptsLeft > 0 else {
                Log.error("capture: stage listed at \(String(describing: seen)), expected \(expected)")
                return completion(CaptureError.stageNotFound)
            }
            Log.info("capture: waiting for the stage to settle (listed at \(String(describing: seen)), expected \(expected))")
            queue.asyncAfter(deadline: .now() + 0.1) {
                self.open(attemptsLeft: attemptsLeft - 1, completion: completion)
            }
            return
        }
        // A display of this Mac's is shown as it is: nothing is left out.
        let whole = content != .stage
        let without = leaving
        let filter = whole ? SCContentFilter(display: display, excludingWindows: [])
            : Self.filter(for: display, in: listed, leaving: without)
        Log.info("capture: \(whole ? "display \(display.displayID)" : "stage") listed at \(display.frame), filter rect \(filter.contentRect), scale \(filter.pointPixelScale)")
        let config = Self.configuration(for: stage, fps: fps, content: content)

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        do {
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        } catch {
            return completion(error)
        }
        starting = stream
        startError = nil
        stream.startCapture { error in
            self.queue.async {
                self.starting = nil
                guard !self.stopped else {
                    if error == nil { stream.stopCapture { _ in } }
                    return
                }
                if let failed = self.startError { return completion(failed) }
                if error == nil { self.runs(stream, config, without: without) }
                completion(error)
            }
        }
    }

    /// Any queue.
    func stop() {
        queue.async {
            self.stopped = true
            if let early = self.early { early.discard() } else { self.stream?.stopCapture { _ in } }
            self.early = nil
            self.stream = nil
            self.configuration = nil
        }
    }

    /// The picture in a sample, if it is a whole new one.
    static func picture(in sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) -> CVPixelBuffer? {
        guard type == .screen, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: rawStatus) == .complete else { return nil }
        return sampleBuffer.imageBuffer
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard self.stream === stream || starting === stream && startError == nil else { return }
        take(sampleBuffer, of: type)
    }

    /// Capture queue. Passes a picture on.
    func take(_ sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard !stopped, let pixelBuffer = Self.picture(in: sampleBuffer, of: type) else { return }
        // A frame without a valid time gives NaN, which no integer can hold.
        let seconds = CMTimeGetSeconds(sampleBuffer.presentationTimeStamp)
        onFrame?(pixelBuffer, seconds.isFinite ? UInt64(max(seconds, 0) * 1e9) : 0)
        if let opening, opening.picture(captured: seconds) { self.opening = nil }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        ended(stream, error)
    }

    /// Any queue. `stream` has ended by itself.
    func ended(_ stream: SCStream, _ error: Error) {
        Log.error("capture: stopped: \(error)")
        queue.async {
            // One that was stopped here has nothing more to say.
            guard !self.stopped else { return }
            if self.starting === stream {
                self.startError = error
                return
            }
            guard self.stream === stream else { return }
            guard self.content == .stage, let since = self.ranSince else {
                self.early = nil
                self.stream = nil
                self.onStopped?(error)
                return
            }
            self.early = nil
            self.stream = nil
            self.openAgain(after: error, ran: uptime() - since)
        }
    }

    /// Capture queue. The stage's stream ended by itself, or could not be
    /// opened again: another try after a pause, or none.
    ///
    /// The displays may have changed, which can be what ended the stream, and
    /// whether capturing the stage still returns the stage is then as open as
    /// it was at first. So each try begins with the check, and nothing is
    /// shown without it. What is left out of the picture is as it was:
    /// `open` goes by `leaving`.
    private func openAgain(after error: Error, ran: Double) {
        // Ended by hand, in the menu macOS shows while the screen is being
        // recorded: that is for the person at this Mac to decide.
        let byHand = (error as? SCStreamError)?.code == .userStopped
        guard !byHand, let own = stage as? Stage, CGDisplayIsOnline(own.displayID) != 0,
              let pause = restarts.pause(ran: ran) else {
            Log.error("capture: the stage's stream is not opened again")
            onStopped?(error)
            return
        }
        Log.info("capture: opening the stage's stream again in \(pause) s")
        queue.asyncAfter(deadline: .now() + pause) {
            guard !self.stopped else { return }
            DispatchQueue.main.async {
                StageCheck.run(stage: own) { captured, stopped in
                    self.queue.async { self.openAgain(checked: captured, after: stopped ?? error) }
                }
            }
        }
    }

    /// Capture queue. The check before a try is over.
    private func openAgain(checked captured: Bool, after error: Error) {
        guard !stopped else { return }
        guard captured else { return openAgain(after: error, ran: 0) }
        open(attemptsLeft: 30) { failed in
            if let failed { self.openAgain(after: failed, ran: 0) }
        }
    }

    enum CaptureError: Error { case stageNotFound }
}
