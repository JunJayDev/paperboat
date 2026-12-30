import Foundation
import PaperboatKit
import PaperboatWired
import Network

/// Listens for clients: up to `Paperboat.maxDevices` devices at once, each
/// with a session and a stage of its own. A device connecting again
/// replaces its own earlier connection; one more than that is turned away.
final class Server {
    let port: UInt16
    private let listener: SessionListener
    private let pairing: PairingServer
    /// iPhones and iPads connected to this Mac by cable reach both through it.
    private let wired: WiredBridge
    var listening: SharingListeners { SharingListeners(session: listener.state, pairing: pairing.state) }
    private let store = PairingStore()
    private var storeWatcher: DispatchSourceFileSystemObject?
    /// The devices served, one session each.
    private var devices = DeviceTable<Session>()
    private var candidates: [Session] = []
    private let microphone: VirtualMicrophone
    var onSessionChange: (() -> Void)?
    /// A connected client's pointer crossed one of its edges. Main queue.
    var onCrossing: ((PointerCrossing) -> Void)?
    /// A Mac asks to pair; answer on the main queue.
    var onPairingRequest: ((PairingRequest) -> Void)?

    init(microphone: VirtualMicrophone) throws {
        self.microphone = microphone
        port = Paperboat.defaultPort
        let identity = DeviceIdentity.current()
        listener = SessionListener(port: port, service: Discovery.service(for: identity))
        pairing = try PairingServer(identity: identity, store: store)
        wired = WiredBridge(greeting: Wired.Greeting(id: identity.id, name: identity.name),
                            sessionPort: port, pairingPort: Paperboat.pairingPort)
    }

    /// The Macs whose clients may connect, besides, in a development build,
    /// one holding the Scripts/deploy.sh secret.
    var pairedDevices: [PairedDevice] { store.all() }

    func unpair(_ device: PairedDevice) {
        do {
            try store.remove(id: device.id)
            Log.info("server: removed the pairing with \(device.name) (\(device.id))")
        } catch {
            Log.error("server: could not remove the pairing with \(device.name): \(error)")
        }
        listener.start(keys: keys())
    }

    private func keys() -> [PaperboatSecurity.PreSharedKey] {
        var keys = store.all().map { PaperboatSecurity.PreSharedKey(identity: $0.id, secret: $0.key) }
            .sorted { $0.identity < $1.identity }
        if let development = PaperboatSecurity.developmentKey() { keys.append(development) }
        return keys
    }

    /// Paperboat on this Mac shares the store: a pairing it makes with another
    /// Mac lets that Mac's client in here as well.
    private func watchStore() {
        try? FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        let fd = open(store.directory.path, O_EVTONLY)
        guard fd >= 0 else { return Log.error("server: cannot watch \(store.directory.path)") }
        let watcher = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
        watcher.setEventHandler { [weak self] in
            guard let self else { return }
            self.listener.start(keys: self.keys())
        }
        watcher.setCancelHandler { close(fd) }
        watcher.resume()
        storeWatcher = watcher
    }

    /// The connected devices' names, in the order they came.
    var clientNames: [String] { devices.members.compactMap(\.clientName) }

    func start() {
        listener.onStateChange = { [weak self] _ in self?.onSessionChange?() }
        pairing.onStateChange = { [weak self] _ in self?.onSessionChange?() }
        listener.onConnection = { [weak self] connection in self?.accept(connection) }
        listener.start(keys: keys())
        watchStore()
        pairing.onRequest = { [weak self] request in self?.onPairingRequest?(request) }
        if !CommandLine.arguments.contains("--pairing-signal") {
            // Read for each pairing: Paperboat's settings change the password.
            pairing.typed = { PairingServer.usual() }
        }
        pairing.onPaired = { [weak self] _ in
            guard let self else { return }
            self.listener.start(keys: self.keys())
            self.onSessionChange?()
        }
        pairing.start()
        wired.start()
    }

    /// `completion` runs once the client's windows are back where they came
    /// from and the stage is gone.
    func stop(completion: (() -> Void)? = nil) {
        let ending = devices.members
        devices = DeviceTable()
        candidates.forEach { $0.close(reason: "host quitting") }
        candidates.removeAll()
        listener.stop()
        pairing.stop()
        wired.stop()
        storeWatcher?.cancel()
        let done = DispatchGroup()
        for session in ending {
            done.enter()
            session.end(reason: "host quitting", farewell: .quitting) { done.leave() }
        }
        done.notify(queue: .main) { completion?() }
    }

    var hasSession: Bool { !devices.isEmpty }

    /// Where a window dragged to the edge goes: the device at the keyboard
    /// when it takes such windows, else the last one to come that does.
    private var handOverSession: Session? {
        let takers = devices.members.filter(\.takesHandOver)
        if let typing = HostShared.host.keyboardHolder, takers.contains(where: { $0 === typing }) { return typing }
        return takers.last
    }

    /// That device: its name and its displays' UUIDs.
    var handOverClient: (name: String, displays: [String])? {
        guard let session = handOverSession, let name = session.clientName else { return nil }
        return (name, session.clientDisplays)
    }

    func handOver(_ over: HandOver, home: CGRect) {
        handOverSession?.handOver(over, home: home)
    }

    private func accept(_ connection: NWConnection) {
        Log.info("server: connection from \(connection.endpoint)")
        // Not the session yet. The client's network stack may open several
        // connections at once (one per interface) and keep only the first to
        // succeed; the losers arrive here too and must not displace it.
        let candidate = Session(connection: connection, microphone: microphone)
        candidates.append(candidate)
        candidate.onHello = { [weak self, weak candidate] hello in
            guard let self, let candidate else { return }
            self.promote(candidate, hello)
        }
        candidate.onEnded = { [weak self, weak candidate] in
            guard let self, let candidate else { return }
            self.candidates.removeAll { $0 === candidate }
            if self.devices.contains(candidate) {
                self.devices.remove(candidate)
                self.onSessionChange?()
            }
        }
        candidate.onChange = { [weak self] in self?.onSessionChange?() }
        candidate.onCrossing = { [weak self, weak candidate] crossing in
            guard let self, let candidate, self.devices.contains(candidate) else { return }
            self.onCrossing?(crossing)
        }
        candidate.start()
    }

    /// Main queue. Tells the clients what changed about the virtual microphone.
    func microphoneChanged(_ state: MicrophoneState) {
        devices.members.forEach { $0.microphoneChanged(state) }
    }

    private func promote(_ candidate: Session, _ hello: Hello) {
        candidates.removeAll { $0 === candidate }
        // The proof only tells which device this is, among those the TLS
        // handshake has already let in (`DeviceKey.of`).
        let proved = DeviceProof.key(proving: hello.proof, on: candidate.nw, among: keys())
        guard let key = DeviceKey.of(hello, proved: proved) else {
            Log.error("server: \(hello.clientName) sent a proof that none of this Mac's keys made; hanging up")
            return candidate.close(reason: "proof matches no key")
        }
        let begin = {
            Log.info("server: serving \(self.devices.members.map { $0 === candidate ? hello.clientName : $0.clientName ?? "?" }.joined(separator: ", "))")
            candidate.begin(hello)
            self.onSessionChange?()
        }
        switch devices.admission(for: key) {
        case .join:
            devices.add(candidate, as: key)
            begin()
        case .replace(let old):
            devices.add(candidate, as: key)
            // The same device again: its windows go home from the old
            // stage before they can come to the new one.
            old.end(reason: "replaced by the same device connecting again (\(key))", farewell: .replaced, completion: begin)
        case .full:
            Log.info("server: \(hello.clientName) turned away: \(Paperboat.maxDevices) devices already")
            candidate.refuse(DeviceNotice.full(chinese: hello.language == "zh"), reason: "too many devices")
        }
    }
}
