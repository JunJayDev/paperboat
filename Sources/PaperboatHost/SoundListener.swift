import AppKit
import CoreAudio
import PaperboatKit
import PaperboatPrivate

/// Sends one device the sound of an app on this Mac, or all of the Mac's
/// sound, without a window and without a stage: a Core Audio process tap,
/// read through a private aggregate device and converted to the 16-bit
/// frames the stage's sound travels in (`AudioFrameHeader`).
///
/// A client plays one stream, so while the device listens this capture
/// also carries the sound of the apps on its stage, and the stage's own
/// capture (`AudioCapture`) takes none (`stageSound`): an app both on the
/// stage and listened to comes once. "Mute on Mac" is the tap's mute.
///
/// macOS counts a tap as recording, as it counts ScreenCaptureKit's sound
/// (see `AppSound`): the tap runs only while the device listens.
final class SoundListener {
    private let connection: PaperboatConnection
    /// Has the session route the stage's sound again; any queue.
    private let restage: () -> Void
    private let queue = DispatchQueue(label: "paperboat.listen", qos: .userInitiated)
    /// The tap's IO block runs here, and the sound is sent from here.
    private let io = DispatchQueue(label: "paperboat.listen.io", qos: .userInteractive)

    // Shared with the session's queue.
    private let lock = NSLock()
    private var listening = false
    private var app: pid_t?
    private var stage: Set<pid_t> = []

    // All below: `queue` only.
    private var request: SoundListen?
    private var tap: ProcessTap?
    /// What the tap was made for: made again when that changes.
    private var made: Made?
    private struct Made: Equatable {
        var plan: SoundTapPlan
        var mute: Bool
        var output: AudioDeviceID
    }
    private var problem: SoundListening.Problem?
    private var told: SoundListening?
    private var watch: AudioPropertyWatch?
    private var timer: DispatchSourceTimer?
    private var pending = false
    private var asked = false

    // `io` only.
    private var cutoff = QuietCutoff()
    private var seq: UInt32 = 0
    private var sent = 0, dropped = 0

    /// Sound is dropped rather than queued once this much waits to be sent,
    /// as for the stage's sound.
    private static let backlogLimit = 1_000_000

    init(connection: PaperboatConnection, restage: @escaping () -> Void) {
        self.connection = connection
        self.restage = restage
    }

    /// Any queue. The app listened to, if one is.
    var listenedApp: pid_t? { lock.withLock { app } }

    /// Session queue. What the stage's capture is to take of `apps` (the
    /// apps on the stage, when the device wants their sound): all of them,
    /// or none while this capture carries them.
    func stageSound(_ apps: Set<pid_t>) -> Set<pid_t> {
        let (on, changed) = lock.withLock { () -> (Bool, Bool) in
            defer { stage = apps }
            return (listening, stage != apps)
        }
        guard on else { return apps }
        if changed { queue.async { self.schedule() } }
        return []
    }

    /// Session queue. Listens to this, or stops (nil).
    func listen(_ listen: SoundListen?) {
        lock.withLock {
            listening = listen != nil
            app = listen?.app
        }
        queue.async {
            self.request = listen
            self.problem = nil
            // Every request is answered, also one that changes nothing: the
            // device counts the answers.
            self.told = nil
            self.reconcile()
        }
        restage()
        SoundHub.shared.listenedChanged()
    }

    /// Any queue. Tells the device again how it stands: the answer to a
    /// request refused.
    func repeatState() {
        queue.async {
            self.told = nil
            self.tell()
        }
    }

    // MARK: Keeping the tap to what is wanted

    private func schedule() {
        guard !pending else { return }
        pending = true
        queue.asyncAfter(deadline: .now() + 0.05) {
            self.pending = false
            self.reconcile()
        }
    }

    private func reconcile() {
        guard let request, !connection.isClosed else { return end() }
        if let app = request.app, NSRunningApplication(processIdentifier: app)?.isTerminated ?? true {
            Log.info("listen: pid \(app) quit")
            return end()
        }
        startWatching()
        switch AudioCapturePermission.status {
        case .denied:
            stopTap()
            problem = .notAllowed
            return tell()
        case .unknown:
            stopTap()
            problem = .notAllowed
            tell()
            guard !asked else { return }
            asked = true
            // The system asks on the Mac; the device says so meanwhile.
            Log.info("listen: asking macOS for permission to record the Mac's sound")
            return AudioCapturePermission.request { _ in self.queue.async { self.reconcile() } }
        case .allowed:
            if problem == .notAllowed { problem = nil }
        }

        let stage = lock.withLock { self.stage }
        let plan = SoundTapPlan.make(app: request.app, stage: stage, processes: SoundTap.processes(), own: getpid(),
                                     responsible: PaperboatResponsiblePID)
        guard plan != .none, let output = SoundOutputs.current else {
            // Nothing plays through a process of the app now; the watch of
            // the process list comes back when one does.
            stopTap()
            return tell()
        }
        let wanted = Made(plan: plan, mute: request.muteOnMac, output: output)
        if wanted != made {
            stopTap()
            made = wanted
            do {
                tap = try ProcessTap(plan: plan, mute: request.muteOnMac, output: output, queue: io) { [weak self] buffers, format in
                    self?.deliver(buffers, format)
                }
                problem = nil
                io.async { self.cutoff = QuietCutoff() }
                Log.info("listen: \(Self.describe(request)), \(plan), \(tap?.format.sampleRate ?? 0) Hz")
            } catch {
                problem = .failed
                Log.error("listen: could not capture \(Self.describe(request)): \(error)")
            }
        }
        tell()
    }

    private func end() {
        let was = request != nil || tap != nil
        request = nil
        lock.withLock {
            listening = false
            app = nil
        }
        stopTap()
        watch?.stop()
        watch = nil
        timer?.cancel()
        timer = nil
        if !connection.isClosed { tell() }
        guard was else { return }
        restage()
        SoundHub.shared.listenedChanged()
    }

    private func stopTap() {
        made = nil
        guard let tap else { return }
        self.tap = nil
        tap.stop()
        io.async {
            Log.info("listen: stopped; \(self.sent) pieces sent, \(self.dropped) dropped for backlog")
            self.sent = 0
            self.dropped = 0
        }
    }

    /// While listening: the processes coming and going (an app's helper
    /// starting to play), the output changing (the tap's clock), and the
    /// device going away.
    private func startWatching() {
        if watch == nil {
            let watch = AudioPropertyWatch(queue: queue) { [weak self] in self?.schedule() }
            watch.watch(AudioDevices.system, kAudioHardwarePropertyProcessObjectList)
            watch.watch(AudioDevices.system, kAudioHardwarePropertyDefaultOutputDevice)
            self.watch = watch
        }
        if timer == nil {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 1, repeating: 1)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                // A permission given on the Mac, a device gone.
                if self.connection.isClosed || self.problem == .notAllowed { self.reconcile() }
            }
            timer.resume()
            self.timer = timer
        }
    }

    private func tell() {
        let now = SoundListening(listen: request, problem: request == nil ? nil : problem)
        guard now != told, !connection.isClosed else { return }
        told = now
        connection.send(HostMessage.soundListening(now))
    }

    private static func describe(_ listen: SoundListen) -> String {
        let what = listen.app.map { NSRunningApplication(processIdentifier: $0)?.localizedName ?? "pid \($0)" } ?? "all of the Mac's sound"
        return what + (listen.muteOnMac ? ", muted on the Mac" : "")
    }

    // MARK: The sound

    /// `io`, in the tap's IO block.
    private func deliver(_ buffers: [UnsafeBufferPointer<Float>], _ format: TapFormat) {
        guard !connection.isClosed else {
            queue.async { self.end() }
            return
        }
        guard let samples = format.s16(from: buffers), !samples.isEmpty else { return }
        let frames = PCM.frames(inS16: samples, channels: format.channels)
        guard cutoff.send(silent: QuietCutoff.silent(samples), seconds: Double(frames) / format.sampleRate) else { return }
        seq &+= 1
        guard connection.pendingBytes < Self.backlogLimit else {
            dropped += 1
            return
        }
        let header = AudioFrameHeader(seq: seq, captureTime: UInt64(uptime() * 1e9),
                                      sampleRate: UInt32(format.sampleRate.rounded()),
                                      channels: UInt8(clamping: format.channels), codec: .pcm16)
        connection.send(.audio, header.encoded(with: samples))
        sent += 1
    }
}

// MARK: - The tap

/// The audio server's processes, as the plans for a tap and the list of
/// apps playing take them. From a queue of its own, never the main one.
enum SoundTap {
    static func processes() -> [SoundProcess] {
        AudioDevices.processObjects().compactMap { object in
            guard let pid = SoundOutputs.value(object, SoundOutputs.address(kAudioProcessPropertyPID), as: pid_t.self) else { return nil }
            let playing = SoundOutputs.value(object, SoundOutputs.address(kAudioProcessPropertyIsRunningOutput), as: UInt32.self) == 1
            return SoundProcess(object: object, pid: pid, playing: playing)
        }
    }
}

/// A Core Audio process tap and the private aggregate device it is read
/// through, running until `stop`.
final class ProcessTap {
    enum Failure: Error, CustomStringConvertible {
        case status(String, OSStatus)
        case format(AudioStreamBasicDescription)
        case nothing

        var description: String {
            switch self {
            case .status(let step, let status): return "\(step) failed (\(status))"
            case .format(let format): return "the tap's format is not one taken: \(format)"
            case .nothing: return "nothing to tap"
            }
        }
    }

    let format: TapFormat
    private var tapID: AudioObjectID
    private var aggregateID: AudioObjectID
    private var procID: AudioDeviceIOProcID?

    /// `output` is the Mac's output now, the aggregate device's clock.
    /// `deliver` runs on `queue` with the aggregate device's input buffers.
    init(plan: SoundTapPlan, mute: Bool, output: AudioDeviceID, queue: DispatchQueue,
         deliver: @escaping ([UnsafeBufferPointer<Float>], TapFormat) -> Void) throws {
        let description: CATapDescription
        switch plan {
        case .processes(let objects): description = CATapDescription(stereoMixdownOfProcesses: objects)
        case .allBut(let objects): description = CATapDescription(stereoGlobalTapButExcludeProcesses: objects)
        case .none: throw Failure.nothing
        }
        description.uuid = UUID()
        description.name = "Paperboat Host"
        description.isPrivate = true
        // Silent on the Mac only while it is read: if the host stops
        // reading, for whatever reason, the Mac plays it again.
        description.muteBehavior = mute ? .mutedWhenTapped : .unmuted

        var tap = AudioObjectID(kAudioObjectUnknown)
        var aggregate = AudioObjectID(kAudioObjectUnknown)
        var proc: AudioDeviceIOProcID?
        func undo() {
            if let proc { AudioDeviceDestroyIOProcID(aggregate, proc) }
            if aggregate != AudioObjectID(kAudioObjectUnknown) { AudioHardwareDestroyAggregateDevice(aggregate) }
            if tap != AudioObjectID(kAudioObjectUnknown) { AudioHardwareDestroyProcessTap(tap) }
        }
        func check(_ status: OSStatus, _ step: String) throws {
            guard status == noErr else {
                undo()
                throw Failure.status(step, status)
            }
        }

        try check(AudioHardwareCreateProcessTap(description, &tap), "creating the tap")
        var address = SoundOutputs.address(kAudioTapPropertyFormat)
        var stream = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &stream), "reading the tap's format")
        guard let format = TapFormat(stream) else {
            undo()
            throw Failure.format(stream)
        }
        guard let outputUID = AudioDevices.summary(output)?.uid else {
            undo()
            throw Failure.status("finding the output", OSStatus(kAudioHardwareBadDeviceError))
        }
        let aggregateDescription: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Paperboat Host",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true,
                                               kAudioSubTapUIDKey: description.uuid.uuidString]],
        ]
        try check(AudioHardwareCreateAggregateDevice(aggregateDescription as CFDictionary, &aggregate),
                  "creating the aggregate device")
        try check(AudioDeviceCreateIOProcIDWithBlock(&proc, aggregate, queue) { _, input, _, _, _ in
            let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            let buffers = list.map { buffer in
                UnsafeBufferPointer(start: buffer.mData?.assumingMemoryBound(to: Float.self),
                                    count: Int(buffer.mDataByteSize) / MemoryLayout<Float>.size)
            }
            deliver(buffers, format)
        }, "adding the reader")
        try check(AudioDeviceStart(aggregate, proc), "starting")

        self.format = format
        tapID = tap
        aggregateID = aggregate
        procID = proc
    }

    func stop() {
        if let procID {
            AudioDeviceStop(aggregateID, procID)
            AudioDeviceDestroyIOProcID(aggregateID, procID)
            self.procID = nil
        }
        if aggregateID != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }

    deinit { stop() }
}

/// Recording the Mac's sound needs its own permission (System Settings ›
/// Privacy & Security › Screen & System Audio Recording, "System Audio
/// Recording Only"), which macOS has no public call to read. Its privacy
/// database's own functions are looked up by name, as audio tools do; when
/// they are missing the tap is simply tried.
enum AudioCapturePermission {
    enum Status { case allowed, denied, unknown }

    private typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int
    private typealias Request = @convention(c) (CFString, CFDictionary?, @escaping @convention(block) (Bool) -> Void) -> Void
    private static let service = "kTCCServiceAudioCapture" as CFString
    private static let framework = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW)

    static var status: Status {
        guard let framework, let symbol = dlsym(framework, "TCCAccessPreflight") else { return .allowed }
        switch unsafeBitCast(symbol, to: Preflight.self)(service, nil) {
        case 0: return .allowed
        case 1: return .denied
        default: return .unknown
        }
    }

    /// Shows the system's question on the Mac. `done` on any queue.
    static func request(_ done: @escaping (Bool) -> Void) {
        guard let framework, let symbol = dlsym(framework, "TCCAccessRequest") else { return done(true) }
        unsafeBitCast(symbol, to: Request.self)(service, nil) { granted in done(granted) }
    }
}
