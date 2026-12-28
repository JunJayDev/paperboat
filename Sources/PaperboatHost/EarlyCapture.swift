import CoreMedia
import PaperboatKit
import ScreenCaptureKit

/// The stream a device's pictures will come from, opened while `StageCheck`
/// still looks whether capturing the stage returns it. Opening one takes about
/// 0.2 s (2026-12), which the device would otherwise wait on top of the check.
///
/// Until the check has passed, the stream may show another display (see
/// `Stage.create`), so every picture taken before that moment is dropped as it
/// comes. The check's mark then leaves the stage, which gives a new one. It is
/// held until `Capture` takes the stream over, which `Stage.takeEarly` allows
/// only after the check.
final class EarlyCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    /// The queue its pictures arrive on, which becomes the capture's.
    let queue = DispatchQueue(label: "paperboat.capture", qos: .userInteractive)
    let configuration: SCStreamConfiguration
    private let fps: Int
    /// The stage as ScreenCaptureKit listed it when the stream was opened.
    private let display: SCDisplay

    // All below: `queue` only, but for `init`.
    private(set) var stream: SCStream?
    private var running = false
    private(set) var failure: Error?
    private var discarded = false
    /// When the check passed (`uptime()`): pictures from before are dropped.
    private var passed = Double.infinity
    /// The newest whole picture since then that nobody has had yet. A stage
    /// that stands still gives no other.
    private var held: CMSampleBuffer?
    /// Who gets the pictures. Nobody until `hand` is through.
    private weak var owner: Capture?
    private var whenOpened: (() -> Void)?

    /// `display`: the stage as `content` lists it, at the place it has now.
    init(stage: Stage, display: SCDisplay, in content: SCShareableContent) {
        let fps = Int(stage.refreshRate)
        self.fps = fps
        self.display = display
        let configuration = Capture.configuration(for: stage, fps: fps, content: .stage)
        self.configuration = configuration
        super.init()
        let stream = SCStream(filter: Capture.filter(for: display, in: content), configuration: configuration, delegate: self)
        self.stream = stream
        do {
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        } catch {
            failure = error
            return
        }
        stream.startCapture { error in self.queue.async { self.opened(error) } }
    }

    private func opened(_ error: Error?) {
        guard !discarded else {
            if error == nil { stream?.stopCapture { _ in } }
            stream = nil
            return
        }
        guard failure == nil else { return }
        if let error { failure = error } else { running = true }
        whenOpened?()
        whenOpened = nil
    }

    /// Main queue. The check has passed, just now.
    func checkPassed() {
        let now = uptime()
        queue.async { self.passed = now }
    }

    /// Capture queue. Whether it can become what `Capture` would open now:
    /// the stage has not been moved or resized since, the stream still
    /// lives, and there is nothing more to leave out. Changing the filter
    /// now would not take a stray window out of a picture already held.
    func fits(_ stage: DisplayTarget, fps: Int, leaving: Capture.LeftOut) -> Bool {
        failure == nil && !discarded && fps == self.fps && display.frame == stage.bounds
            && configuration.width == stage.pixelWidth && configuration.height == stage.pixelHeight
            && leaving == Capture.LeftOut()
    }

    /// Capture queue. Gives `owner` the pictures, the one held first, and
    /// word when the stream stops.
    /// `ready` is called just before, or with what went wrong.
    func hand(to owner: Capture, ready: @escaping (Error?) -> Void) {
        guard running || failure != nil else {
            whenOpened = { self.hand(to: owner, ready: ready) }
            return
        }
        guard failure == nil, let stream else { return ready(failure ?? Capture.CaptureError.stageNotFound) }
        self.owner = owner
        ready(nil)
        guard let held else { return }
        self.held = nil
        owner.stream(stream, didOutputSampleBuffer: held, of: .screen)
    }

    /// Any queue. Stops the stream and drops what it showed.
    func discard() {
        queue.async {
            self.discarded = true
            self.held = nil
            self.owner = nil
            self.whenOpened = nil
            // One still being opened is stopped by `opened`.
            guard self.running || self.failure != nil else { return }
            if self.running { self.stream?.stopCapture { _ in } }
            self.running = false
            self.stream = nil
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        // False as well for a picture without a valid time.
        let time = CMTimeGetSeconds(sampleBuffer.presentationTimeStamp)
        guard self.stream === stream, !discarded, time.isFinite, time >= passed else { return }
        if let owner {
            owner.stream(stream, didOutputSampleBuffer: sampleBuffer, of: type)
        } else if Capture.picture(in: sampleBuffer, of: type) != nil {
            held = sampleBuffer
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async {
            guard !self.discarded else { return }
            self.running = false
            self.failure = error
            self.stream = nil
            self.whenOpened?()
            self.whenOpened = nil
            if let owner = self.owner {
                owner.ended(stream, error)
            } else {
                Log.error("capture: the stream opened during the check stopped: \(error)")
            }
        }
    }
}
