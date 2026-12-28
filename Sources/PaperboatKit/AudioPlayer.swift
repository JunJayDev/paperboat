import AVFoundation
#if os(macOS)
import CoreAudio
#endif

/// Plays sound that arrives over the network: the remote apps' sound on a
/// client, the client's microphone on the host.
///
/// Pieces of sound pass through a `JitterBuffer` to an `AVAudioPlayerNode`,
/// at the sample rate and channel count their header names. The engine is
/// brought up when sound arrives and taken down after a few quiet seconds, so
/// it holds no audio device while there is nothing to play. Everything
/// received is also measured, for tests; when `muted`, it is only measured.
public final class AudioPlayer {
    /// For the log: what is being played.
    private let name: String
    private let muted: Bool
    /// Output level, 0 to 1, when not the full one. For tests that must run
    /// the real output without being heard.
    private let volume: Float?
    #if os(macOS)
    /// The device to play to, by its unique ID; nil for the system's output.
    private let deviceUID: String?
    #endif
    /// The wait before playing follows the link (`BufferTarget`): for the
    /// remote Mac's sound. The microphone played on the host keeps the wait
    /// it always had.
    private let adapts: Bool
    private let queue: DispatchQueue

    // All below: `queue` only.
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    /// Someone else's engine to play through instead of one of its own
    /// (`playThrough`).
    private var borrowed: AVAudioEngine?
    private var observer: NSObjectProtocol?
    /// What the player node takes: the sample rate of the sound, and at least
    /// two channels, so that mono plays on both sides.
    private var format: AVAudioFormat?
    private var jitter = JitterBuffer<AVAudioPCMBuffer>(target: 0, limit: 0)
    /// How much sound waits before playback starts.
    private var target = BufferTarget()
    /// Bumped whenever the player is flushed, so that the completions of the
    /// buffers it dropped are not taken for played ones.
    private var generation = 0
    private var meter = AudioMeter()
    private var lastHeader: AudioFrameHeader?
    private var lastArrival: Double?
    private var lastStartAttempt = -Double.infinity
    private var startFailing = false
    private var formatReported = false
    /// For sound that arrives as Opus packets, made for the first one.
    private var decoder: SoundDecoder?
    private var undecodableReported = false
    private var lastReport = uptime()

    private static let idleTimeout = 5.0
    /// The most sound that may wait.
    private static let bufferLimit = 0.25

    /// Plays to the system's output.
    public init(muted: Bool, volume: Float? = nil, name: String = "audio") {
        self.name = name
        self.muted = muted
        self.volume = volume
        adapts = true
        #if os(macOS)
        deviceUID = nil
        #endif
        queue = DispatchQueue(label: "paperboat.\(name)", qos: .userInteractive)
    }

    #if os(macOS)
    /// Plays to the device with this unique ID.
    public init(name: String, deviceUID: String) {
        self.name = name
        muted = false
        volume = nil
        adapts = false
        self.deviceUID = deviceUID
        queue = DispatchQueue(label: "paperboat.\(name)", qos: .userInteractive)
    }
    #endif

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    /// Any queue.
    public func receive(_ header: AudioFrameHeader, _ samples: Data) {
        queue.async { self.handle(header, samples) }
    }

    /// Plays through `engine`, which belongs to the caller, from now on; nil
    /// goes back to an engine of its own. Sound played through an engine with
    /// voice processing is what its echo cancellation removes from the
    /// microphone, and it is not lowered as other audio is. The caller starts
    /// and stops that engine, and calls this with nil before stopping it.
    public func playThrough(_ engine: AVAudioEngine?) {
        queue.sync {
            tearDown()
            borrowed = engine
        }
    }

    private func handle(_ header: AudioFrameHeader, _ piece: Data) {
        let channels = Int(header.channels)
        let now = uptime()
        lastHeader = header
        guard let samples = decoded(header, piece) else {
            if !undecodableReported {
                undecodableReported = true
                Log.error("\(name): could not decode \(piece.count) bytes of \(header.codec), "
                    + "\(header.sampleRate) Hz, \(channels) channels; leaving such pieces out")
            }
            return
        }
        let frames = PCM.frames(inS16: samples, channels: channels)
        guard frames > 0, header.sampleRate > 0 else { return }
        lastArrival = now
        meter.add(s16: samples, channels: channels, sampleRate: Double(header.sampleRate))
        if now - lastReport >= 5 { report() }
        guard !muted else { return }
        guard header.sampleRate > 0, channels > 0,
              let wanted = AVAudioFormat(standardFormatWithSampleRate: Double(header.sampleRate),
                                         channels: AVAudioChannelCount(max(channels, 2))) else {
            if !formatReported {
                formatReported = true
                Log.error("\(name): cannot play \(header.sampleRate) Hz, \(channels) channels")
            }
            return
        }
        if format != wanted {
            if format != nil { Log.info("\(name): now \(header.sampleRate) Hz, \(channels) channels") }
            tearDown()
            format = wanted
            jitter = JitterBuffer(target: Int(target.seconds * wanted.sampleRate),
                                  limit: Int(Self.bufferLimit * wanted.sampleRate))
        }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: wanted, frameCapacity: AVAudioFrameCount(frames)),
              let planes = buffer.floatChannelData else { return }
        PCM.floats(fromS16: samples, channels: channels,
                   into: (0..<Int(wanted.channelCount)).map { planes[$0] }, frames: frames)
        buffer.frameLength = AVAudioFrameCount(frames)
        let opening = engine == nil
        guard startEngine(wanted) else { return }
        if adapts {
            let before = target.seconds
            target.arrived(at: now, captured: Double(header.captureTime) / 1e9, duration: Double(frames) / wanted.sampleRate)
            if target.seconds != before {
                jitter.target = Int(target.seconds * wanted.sampleRate)
                Log.info(String(format: "%@: %@; %.0f ms wait before playing", name,
                                target.seconds > before ? "sound came late" : "no gaps for a while", target.seconds * 1000))
            }
        }
        perform(jitter.push(buffer, frames: frames))
        // A sound shorter than the wait never starts, so no completion
        // comes to close the output or discard those samples.
        if opening, !jitter.playing { checkIdle() }
    }

    /// The piece as interleaved 16-bit samples; nil when it cannot be decoded.
    private func decoded(_ header: AudioFrameHeader, _ piece: Data) -> Data? {
        switch header.codec {
        case .pcm16:
            return piece
        case .opus:
            guard Double(header.sampleRate) == SoundDecoder.sampleRate else { return nil }
            let channels = Int(header.channels)
            if decoder?.channels != channels { decoder = SoundDecoder(channels: channels) }
            return decoder?.decode(piece)
        }
    }

    /// True once an engine and the player are running.
    private func startEngine(_ format: AVAudioFormat) -> Bool {
        if let borrowed { return join(borrowed, format) }
        if let engine, engine.isRunning { return true }
        // A missing or broken output device fails every time; do not hammer it.
        let now = uptime()
        guard now - lastStartAttempt >= 1 else { return false }
        lastStartAttempt = now

        let engine = self.engine ?? AVAudioEngine()
        if self.engine == nil {
            #if os(macOS)
            if let deviceUID {
                // Before anything is connected to the output, which then
                // takes this device's format.
                guard let device = AudioDevices.device(uid: deviceUID), AudioDevices.setOutput(of: engine, to: device) else {
                    if !startFailing { Log.error("\(name): the device \(deviceUID) cannot be used") }
                    startFailing = true
                    return false
                }
            }
            #endif
            let player = AVAudioPlayerNode()
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)
            if let volume { player.volume = volume }
            // A different output device, or a new sample rate on this one,
            // stops the engine. A fresh one picks up whatever is current.
            observer = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
                self?.queue.async {
                    guard let self, self.engine === engine else { return }
                    Log.info("\(self.name): the output changed; starting over")
                    self.tearDown()
                }
            }
            self.engine = engine
            self.player = player
        }
        do {
            try engine.start()
        } catch {
            if !startFailing { Log.error("\(name): the output did not start: \(error)") }
            startFailing = true
            return false
        }
        startFailing = false
        player?.play()
        Log.info("\(name): playing")
        return true
    }

    /// Joins a borrowed engine once it runs.
    private func join(_ borrowed: AVAudioEngine, _ format: AVAudioFormat) -> Bool {
        guard borrowed.isRunning else { return false }
        if engine !== borrowed {
            let player = AVAudioPlayerNode()
            borrowed.attach(player)
            borrowed.connect(player, to: borrowed.mainMixerNode, format: format)
            if let volume { player.volume = volume }
            engine = borrowed
            self.player = player
            player.play()
            Log.info("\(name): playing through the microphone's engine")
        }
        return true
    }

    private func perform(_ step: JitterBuffer<AVAudioPCMBuffer>.Step) {
        guard let player, engine?.isRunning == true else { return }
        if step.flush {
            generation += 1
            player.stop()
            player.play()
        }
        let generation = self.generation
        for buffer in step.chunks {
            player.scheduleBuffer(buffer, completionCallbackType: .dataConsumed) { [weak self] _ in
                self?.queue.async { self?.consumed(generation) }
            }
        }
    }

    private func consumed(_ generation: Int) {
        guard generation == self.generation, jitter.playing else { return }
        jitter.played()
        if !jitter.playing {
            target.ranDry(at: uptime())
            checkIdle()
        }
    }

    /// Takes the engine down once no sound has arrived for a while.
    private func checkIdle() {
        guard engine != nil, !jitter.playing else { return }
        let quiet = uptime() - (lastArrival ?? 0)
        guard quiet < Self.idleTimeout else {
            Log.info("\(name): no sound for \(Int(Self.idleTimeout)) s; output closed")
            return tearDown()
        }
        queue.asyncAfter(deadline: .now() + Self.idleTimeout - quiet) { [weak self] in self?.checkIdle() }
    }

    private func tearDown() {
        generation += 1
        player?.stop()
        if let engine, let player, engine === borrowed {
            engine.detach(player)
        } else {
            engine?.stop()
        }
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        player = nil
        engine = nil
        jitter.reset()
    }

    private var sampleRate: Double { format?.sampleRate ?? 48000 }

    private func report() {
        lastReport = uptime()
        Log.info(String(format: "%@: %.1f s received in %d frames, level %.3f, queue %.0f ms, %d underruns, %.0f ms dropped%@",
                        name, meter.seconds, meter.received, meter.rms,
                        Double(jitter.queuedFrames) / sampleRate * 1000, jitter.underruns,
                        Double(jitter.droppedFrames) / sampleRate * 1000, muted ? " (muted)" : ""))
    }

    /// For tests: what arrived and how it was played.
    public var summary: [String: Any] {
        queue.sync {
            var result: [String: Any] = [
                "muted": muted,
                "frames": meter.received,
                "seconds": meter.seconds,
                "rms": meter.rms,
                "frequency": meter.frequency,
                "playing": jitter.playing,
                "queuedMs": Double(jitter.queuedFrames) / sampleRate * 1000,
                "targetMs": target.seconds * 1000,
                "underruns": jitter.underruns,
                "droppedMs": Double(jitter.droppedFrames) / sampleRate * 1000,
                "engineRunning": engine?.isRunning == true,
            ]
            if let header = lastHeader {
                result["seq"] = Int(header.seq)
                result["codec"] = "\(header.codec)"
                result["sampleRate"] = Int(header.sampleRate)
                result["channels"] = Int(header.channels)
            }
            if let lastArrival { result["sinceLast"] = uptime() - lastArrival }
            if let player, let engine, engine.isRunning, let time = player.lastRenderTime,
               let played = player.playerTime(forNodeTime: time) {
                result["playedSeconds"] = Double(played.sampleTime) / played.sampleRate
            }
            return result
        }
    }
}
