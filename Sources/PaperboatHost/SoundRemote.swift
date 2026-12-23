import AppKit
import AudioToolbox
import CoreAudio
import PaperboatKit
import PaperboatPrivate

// The Mac's sound, for the devices that ask (`Hello.soundRemote`): its
// volume, mute and output device, told to them now and whenever they change
// on the Mac; the keyboard's playback keys; the apps playing; and listening
// to one of them, or to all of the Mac's sound, without a window
// (`SoundListener`). Changing the volume, the output or pressing a key acts
// on the Mac: the device asks for the purchase and keeps to View Only
// before it sends them.

/// The devices' entry point, from `Session`: which session has which
/// device's sound, kept here so that `Session` holds nothing of it.
final class SoundRemote {
    static let shared = SoundRemote()

    private let lock = NSLock()
    private struct Entry {
        weak var session: Session?
        let client: SoundRemoteClient
    }
    private var entries: [ObjectIdentifier: Entry] = [:]

    /// Main queue, when the session begins. `restage` asks the session to
    /// route the stage's sound again (`stageSound`), from any queue.
    func attach(_ session: Session, connection: PaperboatConnection, restage: @escaping () -> Void) {
        let client = SoundRemoteClient(connection: connection, restage: restage)
        lock.withLock {
            entries = entries.filter { $0.value.session != nil && !$0.value.client.connection.isClosed }
            entries[ObjectIdentifier(session)] = Entry(session: session, client: client)
        }
    }

    private func client(of session: Session) -> SoundRemoteClient? {
        lock.withLock {
            guard let entry = entries[ObjectIdentifier(session)], entry.session === session else { return nil }
            return entry.client
        }
    }

    /// Session queue.
    func handle(_ message: ClientMessage, from session: Session) {
        guard let client = client(of: session) else {
            return Log.error("sound: a sound message from a client that did not ask for them")
        }
        client.handle(message)
    }

    /// Session queue. The apps whose sound the stage's capture is to take:
    /// none while this device listens without a window, whose capture then
    /// takes them in (a client plays one stream).
    func stageSound(_ apps: Set<pid_t>, of session: Session) -> Set<pid_t> {
        client(of: session)?.listener.stageSound(apps) ?? apps
    }

    /// Any queue. The apps some device listens to, listed even while quiet.
    var listened: Set<pid_t> {
        lock.withLock {
            Set(entries.values.filter { !$0.client.connection.isClosed }.compactMap { $0.client.listener.listenedApp })
        }
    }
}

/// One device's sound remote.
final class SoundRemoteClient {
    let connection: PaperboatConnection
    let listener: SoundListener
    /// Hub queue: the device watches, and the apps whose icons it has.
    var watching = false
    var icons: Set<pid_t> = []

    init(connection: PaperboatConnection, restage: @escaping () -> Void) {
        self.connection = connection
        listener = SoundListener(connection: connection, restage: restage)
    }

    /// Session queue. What crosses the wire is checked here.
    func handle(_ message: ClientMessage) {
        let hub = SoundHub.shared
        switch message {
        case .soundWatch(let on):
            hub.watch(self, on)
        case .soundVolume(let asked):
            guard let volume = SoundState.volume(asked) else { return Log.error("sound: volume \(asked) refused") }
            hub.act("volume \(String(format: "%.2f", volume))") { SoundOutputs.setVolume(volume) }
        case .soundMute(let muted):
            hub.act("mute \(muted ? "on" : "off")") { SoundOutputs.setMuted(muted) }
        case .soundOutput(let id):
            hub.act("output \(id)") { SoundOutputs.choose(id) }
        case .soundKey(let key):
            Log.info("sound: \(key.rawValue) key")
            MediaKeys.press(key)
        case .soundListen(let listen):
            if let app = listen?.app, app <= 0 || app == getpid() || !hub.listable(app) {
                Log.error("sound: listening to pid \(app) refused: not an app playing here")
                return listener.repeatState()
            }
            listener.listen(listen)
        default:
            break
        }
    }
}

// MARK: - What every device shares

/// One watch of the Mac's output and one of the apps playing, told to every
/// device that asked; nothing is watched while none does.
final class SoundHub {
    static let shared = SoundHub()

    /// The audio server can keep a call waiting: never the main queue.
    let queue = DispatchQueue(label: "paperboat.sound", qos: .userInitiated)

    // All below: `queue` only.
    private var clients: [SoundRemoteClient] = []
    private var outputWatch: AudioPropertyWatch?
    private var watchedDevice: AudioDeviceID?
    private var processWatch: AudioPropertyWatch?
    private var watchedProcesses: Set<AudioObjectID> = []
    private var timer: DispatchSourceTimer?
    private var state: SoundState?
    private var apps: [SoundApp]?
    private var statePending = false
    private var appsPending = false
    private var iconCache: [pid_t: Data] = [:]

    /// The apps last listed, for checking a device's choice from any queue.
    private let listedLock = NSLock()
    private var listed: Set<pid_t> = []

    /// The icons' size: rows on the device and its lock screen's artwork.
    private static let iconSide = 128

    func watch(_ client: SoundRemoteClient, _ on: Bool) {
        queue.async {
            self.clients.removeAll { $0 === client || $0.connection.isClosed }
            client.watching = on
            guard on else { return self.stopIfUnwatched() }
            self.clients.append(client)
            self.start()
            self.refreshState()
            self.refreshApps()
            // A device that comes in later is told what the others know.
            if let state = self.state { client.connection.send(HostMessage.soundState(state)) }
            if let apps = self.apps { self.send(apps, to: client) }
        }
    }

    /// Changes the Mac on the device's behalf; the watch tells everyone.
    func act(_ what: String, _ change: @escaping () -> Bool) {
        queue.async {
            let done = change()
            Log.info("sound: \(what)\(done ? "" : " not possible")")
            self.refreshState()
        }
    }

    /// Any queue. Whether a device may listen to this app: one that was
    /// listed as playing, or one listened to already.
    func listable(_ pid: pid_t) -> Bool {
        listedLock.withLock { listed.contains(pid) } || SoundRemote.shared.listened.contains(pid)
    }

    /// Any queue. Who is listened to changed: those apps stay listed.
    func listenedChanged() {
        queue.async { self.scheduleApps() }
    }

    private func start() {
        if outputWatch == nil {
            let watch = AudioPropertyWatch(queue: queue) { [weak self] in self?.scheduleState() }
            watch.watch(AudioDevices.system, kAudioHardwarePropertyDefaultOutputDevice)
            watch.watch(AudioDevices.system, kAudioHardwarePropertyDevices)
            outputWatch = watch
        }
        if processWatch == nil {
            processWatch = AudioPropertyWatch(queue: queue) { [weak self] in self?.scheduleApps() }
            processWatch?.watch(AudioDevices.system, kAudioHardwarePropertyProcessObjectList)
        }
        if timer == nil {
            // In case a change goes unannounced, and to let go of devices gone.
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 2, repeating: 2)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                self.clients.removeAll { $0.connection.isClosed }
                self.stopIfUnwatched()
                self.refreshState()
                self.refreshApps()
            }
            timer.resume()
            self.timer = timer
        }
    }

    private func stopIfUnwatched() {
        guard clients.isEmpty else { return }
        outputWatch?.stop()
        outputWatch = nil
        watchedDevice = nil
        processWatch?.stop()
        processWatch = nil
        watchedProcesses = []
        timer?.cancel()
        timer = nil
        state = nil
        apps = nil
    }

    // MARK: The output

    /// Changes come in bursts (a volume slider): one look after the burst.
    private func scheduleState() {
        guard !statePending else { return }
        statePending = true
        queue.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.statePending = false
            self?.refreshState()
        }
    }

    private func refreshState() {
        guard !clients.isEmpty else { return }
        let device = SoundOutputs.current
        if device != watchedDevice, let watch = outputWatch {
            if let old = watchedDevice { watch.forget([old]) }
            if let device {
                watch.watch(device, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: kAudioObjectPropertyScopeOutput)
                watch.watch(device, kAudioDevicePropertyVolumeScalar, scope: kAudioObjectPropertyScopeOutput)
                watch.watch(device, kAudioDevicePropertyMute, scope: kAudioObjectPropertyScopeOutput)
            }
            watchedDevice = device
        }
        let now = SoundOutputs.state()
        guard now != state else { return }
        state = now
        clients.removeAll { $0.connection.isClosed }
        for client in clients { client.connection.send(HostMessage.soundState(now)) }
    }

    // MARK: The apps playing

    private func scheduleApps() {
        guard !appsPending else { return }
        appsPending = true
        queue.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.appsPending = false
            self?.refreshApps()
        }
    }

    private func refreshApps() {
        guard !clients.isEmpty, let watch = processWatch else { return }
        let objects = Set(AudioDevices.processObjects())
        watch.forget(watchedProcesses.subtracting(objects))
        for object in objects.subtracting(watchedProcesses) {
            watch.watch(object, kAudioProcessPropertyIsRunningOutput)
        }
        watchedProcesses = objects
        let now = SoundApps.playing(SoundTap.processes(), own: getpid(), keep: SoundRemote.shared.listened,
                                    responsible: PaperboatResponsiblePID, info: Self.info)
        listedLock.withLock { listed = Set(now.map(\.pid)) }
        guard now != apps else { return }
        apps = now
        Log.info("sound: playing: \(now.map(\.name).joined(separator: ", "))")
        clients.removeAll { $0.connection.isClosed }
        for client in clients { send(now, to: client) }
    }

    /// Each app's icon goes to a device once.
    private func send(_ apps: [SoundApp], to client: SoundRemoteClient) {
        let list = apps.map { app -> SoundApp in
            var app = app
            if client.icons.insert(app.pid).inserted { app.icon = icon(app.pid) }
            return app
        }
        client.connection.send(HostMessage.soundApps(list))
    }

    private func icon(_ pid: pid_t) -> Data? {
        if let cached = iconCache[pid] { return cached }
        let png = WindowDirector.iconPNG(NSRunningApplication(processIdentifier: pid)?.icon, side: Self.iconSide)
        iconCache[pid] = png
        return png
    }

    private static func info(_ pid: pid_t) -> SoundAppInfo? {
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { return nil }
        let name = app.localizedName ?? app.bundleURL?.deletingPathExtension().lastPathComponent ?? "pid \(pid)"
        return SoundAppInfo(name: name, bundleID: app.bundleIdentifier, shown: app.activationPolicy != .prohibited)
    }
}

// MARK: - The output itself

/// Core Audio's view of the Mac's output. Every call asks the audio server:
/// from `SoundHub.queue` or a listener's queue, never the main one.
enum SoundOutputs {
    /// The output in use.
    static var current: AudioDeviceID? {
        guard let id = value(AudioDevices.system, address(kAudioHardwarePropertyDefaultOutputDevice), as: AudioDeviceID.self),
              id != AudioObjectID(kAudioObjectUnknown) else { return nil }
        return id
    }

    /// The devices macOS lets be the output, as Sound settings lists them.
    static func outputs() -> [SoundOutput] {
        AudioDevices.all().filter { device in
            device.outputChannels > 0
                && value(device.id, address(kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioObjectPropertyScopeOutput), as: UInt32.self) == 1
                && value(device.id, address(kAudioDevicePropertyIsHidden), as: UInt32.self) != 1
        }.map { SoundOutput(id: $0.uid, name: $0.name) }
    }

    static func state() -> SoundState {
        let device = current
        return SoundState(volume: device.flatMap(volume), muted: device.flatMap(muted),
                          output: device.flatMap { AudioDevices.summary($0)?.uid }, outputs: outputs())
    }

    /// The control that sets a device's volume: macOS's own (which keeps the
    /// balance between channels) when the device has it, else a main volume.
    private static func volumeControl(_ device: AudioDeviceID) -> AudioObjectPropertyAddress? {
        let candidates = [address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioObjectPropertyScopeOutput),
                          address(kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput)]
        return candidates.first { settable(device, $0) }
    }

    private static var muteControl: AudioObjectPropertyAddress {
        address(kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput)
    }

    static func volume(_ device: AudioDeviceID) -> Double? {
        volumeControl(device).flatMap { value(device, $0, as: Float32.self) }.map { Double(min(max($0, 0), 1)) }
    }

    static func muted(_ device: AudioDeviceID) -> Bool? {
        guard settable(device, muteControl) else { return nil }
        return value(device, muteControl, as: UInt32.self).map { $0 != 0 }
    }

    /// These change a system setting: only when a device asks.
    static func setVolume(_ volume: Double) -> Bool {
        guard let device = current, let control = volumeControl(device) else { return false }
        return set(device, control, Float32(volume))
    }

    static func setMuted(_ muted: Bool) -> Bool {
        guard let device = current, settable(device, muteControl) else { return false }
        return set(device, muteControl, UInt32(muted ? 1 : 0))
    }

    /// Only one of the outputs listed.
    static func choose(_ id: String) -> Bool {
        guard outputs().contains(where: { $0.id == id }), let device = AudioDevices.device(uid: id) else { return false }
        return set(AudioDevices.system, address(kAudioHardwarePropertyDefaultOutputDevice), device)
    }

    // MARK: Properties

    static func address(_ selector: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func settable(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress) -> Bool {
        var address = address
        guard AudioObjectHasProperty(object, &address) else { return false }
        var settable: DarwinBoolean = false
        return AudioObjectIsPropertySettable(object, &address, &settable) == noErr && settable.boolValue
    }

    static func value<T>(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress, as type: T.Type) -> T? {
        var address = address
        guard AudioObjectHasProperty(object, &address) else { return nil }
        var size = UInt32(MemoryLayout<T>.size)
        let result = UnsafeMutableRawPointer.allocate(byteCount: MemoryLayout<T>.size, alignment: MemoryLayout<T>.alignment)
        defer { result.deallocate() }
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, result) == noErr,
              size == MemoryLayout<T>.size else { return nil }
        return result.load(as: T.self)
    }

    private static func set<T>(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress, _ value: T) -> Bool {
        var address = address
        return withUnsafeBytes(of: value) { bytes in
            guard let base = bytes.baseAddress else { return false }
            return AudioObjectSetPropertyData(object, &address, 0, nil, UInt32(bytes.count), base) == noErr
        }
    }
}

/// The keyboard's playback keys, posted as the keyboard posts them, so that
/// whatever plays on the Mac answers. Needs Accessibility, which the host
/// has to serve anyone.
enum MediaKeys {
    static func press(_ key: MediaKey) {
        DispatchQueue.main.async {
            for down in [true, false] {
                let event = NSEvent.otherEvent(with: .systemDefined, location: .zero,
                                               modifierFlags: NSEvent.ModifierFlags(rawValue: MediaKey.eventFlags(down: down)),
                                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0, context: nil,
                                               subtype: MediaKey.eventSubtype, data1: key.eventData(down: down), data2: -1)
                event?.cgEvent?.post(tap: .cghidEventTap)
            }
        }
    }
}
