import CoreMedia
import PaperboatKit

/// Capture → encode → send, plus the window layout that goes with each
/// picture.
final class VideoPipeline {
    private let stage: DisplayTarget
    /// Nil for a display of this Mac's (Entire Screen): the whole picture is
    /// sent, with no layout of windows.
    private let director: WindowDirector?
    private let content: Capture.Content
    /// Called on some queue when the capture ended by itself.
    var onCaptureStopped: ((Error?) -> Void)?
    private let connection: PaperboatConnection
    private let fps: Int
    private let queue = DispatchQueue(label: "paperboat.video", qos: .userInteractive)
    private var capture: Capture?
    private var encoder: Encoder?
    private var encoderSize = (width: 0, height: 0)
    private let cropper = PixelCropper()
    private var policy: RegionPolicy
    private var timer: DispatchSourceTimer?
    /// Called on the video queue with every layout sent to the client.
    var onLayout: ((StageLayout) -> Void)?

    private struct Picture {
        var buffer: CVPixelBuffer
        var captureTime: UInt64
        var layout: StageLayout
    }

    // All below: `queue` only.
    private var latest: Picture?
    /// `latest` has not been encoded yet.
    private var dirty = false
    private var inFlight = 0
    private var seq: UInt32 = 0
    private var wantKeyframe = true
    private var firstPicturePending = true
    private var sentLayout: StageLayout?
    private var lastSubmit = 0.0
    private var lastLayoutCheck = 0.0
    /// Since when the list of windows has had a window elsewhere than the
    /// last picture, with no new picture to show it there.
    private var movedSince: Double?
    /// Says where a window that is being moved is in a picture.
    private var matcher = LayoutMatcher()
    /// Extra passes over an unchanged picture still owed. The encoder spends
    /// its budget on motion first; once the stage is still, a few more passes
    /// over the same picture bring it up to full sharpness.
    private var refinesLeft = 0

    private static let refinePasses = 4

    /// The bit rate the link carries, found by watching how pictures get
    /// through.
    private var rate: RateControl
    /// The highest rate the encoder is ever given, and the client's caps.
    private let topRate: Int
    private var limits = VideoLimits()
    private var slowLink: SlowLink?
    private var rateChecked = uptime()
    private var bytesSinceCheck = 0
    private var stalledSinceCheck = 0
    /// How long pictures took from the encoder to the client's screen by the
    /// client's last report, the shortest that ever was, and when the last
    /// report came.
    private var clientDelay = 0.0
    private var shortestDelay = Double.infinity
    private var clientDelayAt = -Double.infinity
    /// How old the pictures sent since that report were when they left the
    /// encoder: time spent on this Mac, which no bit rate changes.
    private var ownDelaySum = 0.0
    private var ownDelayCount = 0
    /// What was waiting, and how late the client was, at the last check.
    private var pendingBefore = 0
    private var clientDelayBefore = 0.0
    /// Bits per second the link has been taking, smoothed.
    private var delivery = 0.0
    /// Pictures arriving this much later than they can is the link backing up
    /// somewhere this end cannot see.
    private static let lateness = 0.15

    private var stats = Stats()
    private struct Stats {
        var captured = 0, encoded = 0, stalled = 0, refined = 0, dropped = 0
        /// Pictures that had a window elsewhere than the list of windows.
        var behind = 0
        var bytes = 0
        var encodeSeconds = 0.0
        /// From the moment the stage showed a picture to its arrival here,
        /// and from there to the encoder.
        var captureSeconds = 0.0, waitSeconds = 0.0
        var since = uptime()
    }

    init(stage: DisplayTarget, director: WindowDirector?, connection: PaperboatConnection, fps: Int, bitrate: Int,
         content: Capture.Content = .stage) {
        self.stage = stage
        self.director = director
        self.content = content
        self.connection = connection
        self.fps = fps
        self.rate = RateControl(ceiling: bitrate, floor: 1_500_000, now: uptime(),
                                overTunnel: TailscaleAddress.contains(connection.nw.endpoint))
        self.topRate = bitrate
        self.policy = RegionPolicy(stageWidth: stage.pixelWidth, stageHeight: stage.pixelHeight)
    }

    func start(completion: @escaping (Error?) -> Void) {
        let capture = Capture(stage: stage, fps: fps, content: content)
        capture.onFrame = { [weak self] buffer, time in
            guard let self else { return }
            // Taken right as the picture arrives, so the layout matches it
            // as nearly as it can; `settle` sees to the rest.
            let layout = self.director?.stageLayout()
            let arrived = uptime()
            self.queue.async {
                self.stats.captured += 1
                self.stats.captureSeconds += max(0, arrived - Double(time) / 1e9)
                self.latest = Picture(buffer: buffer, captureTime: time,
                                      layout: layout.map { self.settle($0, in: buffer) } ?? Self.noWindows)
                self.movedSince = nil
                self.dirty = true
                self.pump()
            }
        }
        capture.onStopped = { [weak self] error in
            Log.error("video: capture ended: \(String(describing: error))")
            self?.onCaptureStopped?(error)
        }
        // A floating bar of an app that has nothing here (a dictation app's,
        // say) stays out of the picture, and so does a window that came to
        // the stage by itself. Asked once now, for the first picture: such a
        // window is usually there before the stage is ready.
        director?.onLeftOutChanged = { [weak capture] what in capture?.leaveOut(what) }
        _ = director?.stageLayout()
        queue.async {
            self.capture = capture
            if let slow = SlowLink.commandLineRate {
                Log.info("video: pretending the link carries \(slow / 1_000_000) Mbit/s")
                self.slowLink = SlowLink(connection: self.connection, bitsPerSecond: slow, queue: self.queue)
            }
        }
        capture.start { [weak self] error in
            guard let self else { return }
            if error == nil {
                self.queue.async { self.startTimer() }
            }
            completion(error)
        }
    }

    func stop() {
        EncoderShare.shared.forget(self)
        queue.async {
            self.timer?.cancel()
            self.timer = nil
            self.capture?.stop()
            self.capture = nil
            self.encoder = nil
            self.latest = nil
            self.slowLink = nil
        }
    }

    /// Entire Screen: the Mac's pointer in the picture, or not.
    func showPointer(_ shows: Bool) {
        queue.async { self.capture?.showPointer(shows) }
    }

    /// The layout of a display shown whole: none.
    private static let noWindows = StageLayout(windows: [], minimized: [])

    /// The client lost its place (new connection, decode error): start over
    /// with a picture that needs no predecessor.
    func requestKeyframe() {
        queue.async {
            self.wantKeyframe = true
            self.encoder?.resendFormat()
            if self.latest != nil {
                self.dirty = true
                self.pump()
            }
        }
    }

    /// The client's caps on frame rate and bit rate.
    func limit(_ limits: VideoLimits) {
        queue.async {
            guard limits != self.limits else { return }
            self.limits = limits
            self.rate.setCeiling(min(self.topRate, limits.bitrate ?? self.topRate), now: uptime())
            self.encoder?.setBitrate(self.rate.target)
            Log.info("video: the client caps pictures at \(limits.frameRate.map { "\($0) a second" } ?? "the stage's rate") and \(limits.bitrate.map { "\($0 / 1_000_000) Mbit/s" } ?? "what the link carries")")
        }
    }

    /// Pictures a second at most just now: the client's cap, the rate
    /// control's at a low bit rate, and this device's share of the encoder
    /// while other devices' pictures are being sent too.
    private var frameRateLimit: Int? {
        [limits.frameRate, rate.frameRateLimit, EncoderShare.shared.frameRateCap(for: self, now: uptime())]
            .compactMap { $0 }.min()
    }

    private func startTimer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(1000 / fps), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        self.timer = timer
    }

    /// The client says how long pictures took from capture to its screen.
    /// Only the part after the encoder says anything about the link: a
    /// picture that waited here (for the encoder to take it, for its turn at
    /// a limited frame rate) arrives late over the fastest link.
    func clientDelay(_ seconds: Double) {
        queue.async {
            let own = self.ownDelayCount > 0 ? self.ownDelaySum / Double(self.ownDelayCount) : 0
            self.ownDelaySum = 0
            self.ownDelayCount = 0
            self.clientDelay = max(0, seconds - own)
            self.shortestDelay = min(self.shortestDelay, self.clientDelay)
            self.clientDelayAt = uptime()
        }
    }

    /// Bytes on their way that the link has not taken yet.
    private var pending: Int { connection.pendingBytes + (slowLink?.pendingBytes ?? 0) }

    private func send(_ kind: FrameKind, _ payload: Data) {
        if let slowLink { slowLink.send(kind, payload) } else { connection.send(kind, payload) }
    }

    /// Twice a second: is the link keeping up, and what rate follows.
    private func checkRate(_ now: Double) {
        let span = now - rateChecked
        guard span >= 0.5 else { return }
        // Pictures waiting, or arriving late, mean the link is not keeping up
        // only while it is not getting better. Right after a cut both are
        // still there, on their way out; cutting again for them would end at
        // the lowest rate every time.
        let waiting = pending
        let backedUp = waiting > rate.backlogLimit / 2 && Double(waiting) > Double(pendingBefore) * 0.9
        // Consume each client sample once. A single spike can otherwise
        // cause repeated cuts, even after motion has stopped.
        let late = clientDelayAt > rateChecked && clientDelay - shortestDelay > Self.lateness
            && clientDelay > clientDelayBefore - 0.02
        let congested = backedUp || late
        // What the link took: what was handed over, less what piled up.
        let taken = Double(max(0, bytesSinceCheck - (waiting - pendingBefore))) * 8 / span
        delivery = delivery == 0 ? taken : delivery * 0.5 + taken * 0.5
        pendingBefore = waiting
        clientDelayBefore = clientDelay
        let before = rate.target
        let target = rate.update(congested: congested,
                                 delivered: !congested && bytesSinceCheck == 0 ? 0 : Int(delivery), now: now)
        rateChecked = now
        bytesSinceCheck = 0
        stalledSinceCheck = 0
        guard target != before else { return }
        encoder?.setBitrate(target)
        Log.info(String(format: "video: the link %@; now %.1f Mbit/s%@",
                        target < before ? "is not keeping up" : "has room",
                        Double(target) / 1e6, frameRateLimit.map { ", at most \($0) pictures a second" } ?? ""))
    }

    private func tick() {
        let now = uptime()
        checkRate(now)
        if dirty {
            pump()
        } else if let latest, inFlight == 0, refinesLeft > 0, now - lastSubmit > 0.12,
                  pending < rate.backlogLimit {
            refinesLeft -= 1
            stats.refined += 1
            submit(latest, refining: true)
        } else if let director, now - lastLayoutCheck > 0.05 {
            // A layout change with no change in pixels (a retitled window)
            // produces no picture, so check on a timer too.
            lastLayoutCheck = now
            let layout = director.stageLayout()
            if layout == sentLayout {
                movedSince = nil
            } else if Self.samePlaces(layout, sentLayout) {
                movedSince = nil
                sentLayout = layout
                latest?.layout = layout
                connection.send(HostMessage.geometry(Geometry(frameSeq: seq, windows: layout.windows,
                                                              minimized: layout.minimized)))
                onLayout?(layout)
            } else if movedSince == nil {
                // A window that has moved, come or gone changes the picture
                // too, and the picture brings its layout along. Sent ahead
                // of it, the client would cut the windows out of the old
                // picture at their new places: a window being dragged would
                // show everything in it a step off until the picture came.
                movedSince = now
            } else if now - movedSince! > 0.12 {
                // No picture came: nothing of it shows (it lies behind
                // another window), but the client must still know.
                movedSince = nil
                sentLayout = layout
                latest?.layout = layout
                connection.send(HostMessage.geometry(Geometry(frameSeq: seq, windows: layout.windows,
                                                              minimized: layout.minimized)))
                onLayout?(layout)
            }
        }
        if now - stats.since >= 5 { report(now) }
    }

    /// The same windows at the same places: what differs is a title or the like.
    private static func samePlaces(_ a: StageLayout, _ b: StageLayout?) -> Bool {
        guard let b, a.minimized == b.minimized, a.windows.count == b.windows.count else { return false }
        return zip(a.windows, b.windows).allSatisfy { $0.id == $1.id && $0.frame == $1.frame }
    }

    /// `layout` with every window where this picture has it (see `LayoutMatcher`).
    private func settle(_ layout: StageLayout, in buffer: CVPixelBuffer) -> StageLayout {
        guard CVPixelBufferGetPlaneCount(buffer) >= 1,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return layout }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return layout }
        let picture = LumaPicture(base: base.assumingMemoryBound(to: UInt8.self),
                                  bytesPerRow: CVPixelBufferGetBytesPerRowOfPlane(buffer, 0),
                                  width: CVPixelBufferGetWidthOfPlane(buffer, 0),
                                  height: CVPixelBufferGetHeightOfPlane(buffer, 0))
        let before = matcher.corrections
        let settled = matcher.settle(layout, in: picture, scale: stage.scale)
        if matcher.corrections != before { stats.behind += 1 }
        return settled
    }

    private func pump() {
        // One picture in the encoder at a time. The encoder works on one
        // after the other, so a second one handed over early only waits
        // inside it, growing old, and the call that hands it over does not
        // return until the first is done, which holds up the sending of
        // that one too. The picture to encode next is the newest there is
        // at the moment the encoder is free.
        guard dirty, let latest, inFlight == 0 else { return }
        if let limit = frameRateLimit, uptime() - lastSubmit < 1 / Double(limit) - 0.002 { return }
        // Never queue pictures faster than the link carries them: skipping
        // here costs frame rate, queueing would cost delay.
        guard rate.canSubmit(pending: pending, awaitingFirstPicture: firstPicturePending) else {
            stats.stalled += 1
            stalledSinceCheck += 1
            return
        }
        dirty = false
        refinesLeft = Self.refinePasses
        submit(latest)
    }

    /// The box around every window on the stage, in stage pixels.
    private func bounds(of windows: [StageWindow]) -> PixelRect? {
        var box = CGRect.null
        for window in windows { box = box.union(window.frame.cgRect) }
        box = box.intersection(CGRect(origin: .zero, size: stage.size))
        guard !box.isNull, box.width >= 1, box.height >= 1 else { return nil }
        let scale = stage.scale
        let x = Int((box.minX * scale).rounded(.down)), y = Int((box.minY * scale).rounded(.down))
        return PixelRect(x: x, y: y, width: Int((box.maxX * scale).rounded(.up)) - x,
                         height: Int((box.maxY * scale).rounded(.up)) - y)
    }

    /// `refining`: another pass over a picture that has been sent already.
    private func submit(_ picture: Picture, refining: Bool = false) {
        seq &+= 1
        let number = seq
        let region: PixelRect
        if director == nil {
            // A display of this Mac's: all of the picture, and no layout.
            region = PixelRect(x: 0, y: 0, width: CVPixelBufferGetWidth(picture.buffer),
                               height: CVPixelBufferGetHeight(picture.buffer))
        } else {
            if picture.layout != sentLayout {
                sentLayout = picture.layout
                connection.send(HostMessage.geometry(Geometry(frameSeq: number, windows: picture.layout.windows,
                                                              minimized: picture.layout.minimized)))
                onLayout?(picture.layout)
            }
            // An empty stage has nothing worth a picture.
            guard let box = bounds(of: picture.layout.windows) else { return }
            region = policy.region(around: box, now: uptime())
        }
        let expectedFPS = max(1, min(fps, frameRateLimit ?? fps))
        if encoder == nil || encoderSize != (region.width, region.height) {
            encoder?.finish()
            encoder = Encoder(width: region.width, height: region.height, fps: expectedFPS, bitrate: rate.target)
            encoderSize = (region.width, region.height)
        } else {
            encoder?.setFrameRate(expectedFPS)
        }
        guard let encoder, let cropped = cropper.crop(picture.buffer, to: region) else { return }

        let keyframe = wantKeyframe
        wantKeyframe = false
        inFlight += 1
        let started = uptime()
        lastSubmit = started
        EncoderShare.shared.sent(by: self, at: started)
        // The client measures how late pictures are from this time, and the
        // rate control reads lateness as a link that is not keeping up. A
        // further pass over a picture that stands still is not late by the
        // time the picture has stood still: it counts from now.
        let captureTime = refining ? UInt64(started * 1e9) : picture.captureTime
        if !refining { stats.waitSeconds += max(0, started - Double(picture.captureTime) / 1e9) }
        encoder.encode(cropped, forceKeyframe: keyframe) { [weak self] outcome in
            let finished = uptime()
            guard let self else { return }
            self.queue.async {
                self.inFlight -= 1
                switch outcome {
                case .picture(let output):
                    if self.firstPicturePending {
                        self.firstPicturePending = false
                        Log.info("video: first picture \(output.picture.count) bytes, \(self.pending) bytes ahead")
                    }
                    if let format = output.format {
                        self.send(.videoFormat, format.encoded())
                    }
                    let header = VideoFrameHeader(seq: number, keyframe: output.keyframe,
                                                  captureTime: captureTime,
                                                  encodeTime: UInt64(finished * 1e9),
                                                  originX: UInt16(region.x), originY: UInt16(region.y))
                    self.send(.video, header.encoded(with: output.picture))
                    self.stats.encoded += 1
                    self.stats.bytes += output.picture.count
                    self.bytesSinceCheck += output.picture.count
                    self.stats.encodeSeconds += finished - started
                    self.ownDelaySum += max(0, finished - Double(captureTime) / 1e9)
                    self.ownDelayCount += 1
                case .dropped:
                    // The client still shows what came before. Offer the
                    // newest picture again at once instead of waiting for
                    // the stage to change: after the last step of a scroll
                    // it does not, and the old picture would stay.
                    self.stats.dropped += 1
                    if keyframe { self.wantKeyframe = true }
                    if !refining { self.dirty = true }
                case .failed:
                    if keyframe { self.wantKeyframe = true }
                }
                self.pump()
            }
        }
    }

    private func report(_ now: Double) {
        let span = now - stats.since
        if stats.captured > 0 || stats.encoded > 0 {
            let ms = stats.encoded > 0 ? stats.encodeSeconds / Double(stats.encoded) * 1000 : 0
            let capture = stats.captured > 0 ? stats.captureSeconds / Double(stats.captured) * 1000 : 0
            let fresh = stats.encoded + stats.dropped - stats.refined
            let wait = fresh > 0 ? stats.waitSeconds / Double(fresh) * 1000 : 0
            Log.info(String(format: "video: %.0f fps captured, %.0f sent (%d refine), %d left out by the encoder, %d skipped for backlog, %dx%d, capture %.1f ms, to the encoder %.1f ms, encode %.1f ms, %.1f Mbit/s, backlog %d KB",
                            Double(stats.captured) / span, Double(stats.encoded) / span, stats.refined,
                            stats.dropped, stats.stalled, encoderSize.width, encoderSize.height, capture, wait, ms,
                            Double(stats.bytes) * 8 / span / 1e6, pending / 1000))
        }
        if stats.behind > 0 {
            Log.info("video: \(stats.behind) of \(stats.captured) pictures had a window a step behind the list of windows; sent as the picture had it")
        }
        stats = Stats()
    }

}
