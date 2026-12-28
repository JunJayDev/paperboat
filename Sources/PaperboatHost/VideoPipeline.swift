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
    private var encoderRetry = EncoderRetry()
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
    /// Extra passes over an unchanged picture, until it is sharp.
    private var refinement = Refinement()

    /// The bit rate the link carries, found by watching how pictures get
    /// through.
    private var rate: RateControl
    /// The highest rate the encoder is ever given, and the client's caps.
    private let topRate: Int
    private let overTunnel: Bool
    private var linkNoted = uptime()
    private var limits = VideoLimits()
    private var slowLink: SlowLink?
    /// Whether the link keeps up, by the client's receipts or its reports.
    private var link: LinkWatch
    /// How old the pictures sent since the client's last report were when
    /// they left the encoder: time spent on this Mac, which no bit rate
    /// changes.
    private var ownDelaySum = 0.0
    private var ownDelayCount = 0

    private var stats = Stats()
    private struct Stats {
        var captured = 0, encoded = 0, stalled = 0, refined = 0, dropped = 0
        /// Pictures that had a window elsewhere than the list of windows.
        var behind = 0
        var bytes = 0, refinedBytes = 0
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
        // What the link to this device carried the last time, if that is not
        // long ago, is a better start than a guess.
        let overTunnel = TailscaleAddress.contains(connection.nw.endpoint)
        let known = SlowLink.commandLineRate == nil
            ? connection.device.flatMap { LinkMemory.shared.record(device: $0, overTunnel: overTunnel) } : nil
        let start = known?.start(overTunnel: overTunnel, usual: overTunnel ? RateControl.tunnelStart : bitrate,
                                 at: Date().timeIntervalSince1970)
        if let start { Log.info("video: starting at \(start / 1000) kbit/s, by what this link carried before") }
        self.overTunnel = overTunnel
        self.rate = RateControl(ceiling: bitrate, floor: 1_500_000, now: uptime(), overTunnel: overTunnel, start: start)
        self.topRate = bitrate
        self.link = LinkWatch(sentBefore: connection.videoBytesSent, now: uptime())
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
                guard self.capture != nil else { return }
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
            self.queue.async {
                guard self.capture != nil else { return }
                if error == nil { self.startTimer() }
                completion(error)
            }
        }
    }

    /// Main queue. The next display can start as soon as this returns: its
    /// first picture must follow our last, and it starts at the rate we learnt.
    func stop() {
        queue.sync {
            EncoderShare.shared.forget(self)
            self.noteLink(uptime())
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
            self.link.clientDelay(max(0, seconds - own), rate: self.rate, now: uptime())
        }
    }

    /// The client says how many bytes of pictures have reached it on this
    /// connection (compare `PaperboatConnection.videoBytesSent`).
    func clientReceived(_ bytes: Int) {
        let now = uptime()
        queue.async { self.link.received(bytes, now: now) }
    }

    /// Bytes the network stack has not taken yet.
    private var pending: Int { connection.pendingBytes + (slowLink?.pendingBytes ?? 0) }

    /// Bytes that wait for the link, as far as this end can tell.
    private var waiting: Int { link.waiting(pending: pending, target: rate.target, now: uptime()) }

    private func send(_ kind: FrameKind, _ payload: Data) {
        if let slowLink { slowLink.send(kind, payload) } else { connection.send(kind, payload) }
        if kind == .video {
            link.sent(total: connection.videoBytesSent + (slowLink?.pendingVideoBytes ?? 0), now: uptime())
        }
    }

    /// A few times a second: is the link keeping up, and what rate follows.
    private func checkRate(_ now: Double) {
        let picturesWaiting = connection.pendingVideoBytes + (slowLink?.pendingVideoBytes ?? 0)
        guard let verdict = link.check(pending: picturesWaiting, rate: rate, now: now) else { return }
        let before = rate.target
        let target = rate.update(congested: verdict.congested, delivered: verdict.delivered, now: now)
        guard target != before else { return }
        encoder?.setBitrate(target)
        let pictures = frameRateLimit.map { ", at most \($0) pictures a second" } ?? ""
        let source = link.byReceipts(now: now) ? "receipts" : "the backlog and the client's delay"
        Log.info(String(format: "video: the link %@; now %.1f Mbit/s%@ (it took %.1f Mbit/s, %d KB waiting, by %@)",
                        target < before ? "is not keeping up" : "has room", Double(target) / 1e6, pictures,
                        Double(verdict.delivered) / 1e6, waiting / 1000, source))
    }

    /// Remembers what the link has proved to carry, for the next time.
    private func noteLink(_ now: Double) {
        let news = rate.proven > 0 && rate.provenAt > linkNoted
        linkNoted = now
        guard news, let device = connection.device, SlowLink.commandLineRate == nil else { return }
        let time = Date().timeIntervalSince1970 - (now - rate.provenAt)
        LinkMemory.shared.note(LinkRecord(rate: rate.proven, full: rate.full, time: time),
                               reached: rate.target, device: device, overTunnel: overTunnel)
    }

    private func tick() {
        guard capture != nil else { return }
        let now = uptime()
        checkRate(now)
        if dirty {
            pump()
        } else if let latest, inFlight == 0, refinement.wanted, now - lastSubmit > 0.12,
                  waiting < rate.backlogLimit / 4 {
            // Only once the link is about free again, so that a new picture
            // does not stand in line behind this one.
            refinement.pass()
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
        // Not only at the end, which a Mac that goes to sleep never sees.
        if now - linkNoted >= 60 { noteLink(now) }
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
        guard dirty, let latest, inFlight == 0, uptime() >= encoderRetry.notBefore else { return }
        if let limit = frameRateLimit, uptime() - lastSubmit < 1 / Double(limit) - 0.002 { return }
        // Never queue pictures faster than the link carries them: skipping
        // here costs frame rate, queueing would cost delay.
        guard rate.canSubmit(pending: waiting, awaitingFirstPicture: firstPicturePending) else {
            stats.stalled += 1
            return
        }
        dirty = false
        refinement.newPicture()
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
            if encoder == nil { return replaceEncoder() }
        } else {
            encoder?.setFrameRate(expectedFPS)
        }
        guard let encoder, let cropped = cropper.crop(picture.buffer, to: region) else { return }

        let keyframe = wantKeyframe
        wantKeyframe = false
        // The last picture's callback uses the remembered format too. Only
        // here, with nothing in flight, is it ours to change.
        if keyframe { encoder.resendFormat() }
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
                guard self.capture != nil else { return }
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
                    if refining {
                        self.stats.refinedBytes += output.picture.count
                        self.refinement.passed(bytes: output.picture.count, pixels: region.area)
                    }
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
                    self.replaceEncoder()
                }
                self.pump()
            }
        }
    }

    /// The encoder failed, and one that has failed usually fails from then
    /// on: the next picture gets a new one, at once or after a while if this
    /// happens again and again. The new one knows nothing of the pictures the
    /// client has, so it starts with one that needs none.
    private func replaceEncoder() {
        // Stopped meanwhile: the encoder went with the rest.
        guard latest != nil else { return }
        let now = uptime()
        encoderRetry.failed(now: now)
        Log.error(String(format: "video: the encoder failed (%d in a row); a new one in %.2f s",
                         encoderRetry.failures, encoderRetry.notBefore - now))
        encoder = nil
        wantKeyframe = true
        dirty = true
    }

    private func report(_ now: Double) {
        let span = now - stats.since
        if stats.captured > 0 || stats.encoded > 0 {
            let ms = stats.encoded > 0 ? stats.encodeSeconds / Double(stats.encoded) * 1000 : 0
            let capture = stats.captured > 0 ? stats.captureSeconds / Double(stats.captured) * 1000 : 0
            let fresh = stats.encoded + stats.dropped - stats.refined
            let wait = fresh > 0 ? stats.waitSeconds / Double(fresh) * 1000 : 0
            Log.info(String(format: "video: %.0f fps captured, %.0f sent (%d refine, %d KB), %d left out by the encoder, %d skipped for backlog, %dx%d, capture %.1f ms, to the encoder %.1f ms, encode %.1f ms, %.1f Mbit/s, backlog %d KB",
                            Double(stats.captured) / span, Double(stats.encoded) / span, stats.refined,
                            stats.refinedBytes / 1000, stats.dropped, stats.stalled, encoderSize.width, encoderSize.height, capture, wait, ms,
                            Double(stats.bytes) * 8 / span / 1e6, waiting / 1000))
        }
        if stats.behind > 0 {
            Log.info("video: \(stats.behind) of \(stats.captured) pictures had a window a step behind the list of windows; sent as the picture had it")
        }
        stats = Stats()
    }

}
