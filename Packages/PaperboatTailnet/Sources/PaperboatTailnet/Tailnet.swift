import Foundation
import Synchronization

/// This app as a device on the user's own tailnet.
///
/// An embedded Tailscale node: it runs inside the app, in user space, and
/// needs no VPN profile and no network extension. Only what the app sends
/// through it travels the tailnet; the rest of the device is untouched.
///
///     let tailnet = Tailnet(stateDirectory: folder, hostName: "Paperboat on iPhone")
///     await tailnet.start()
///     for await state in tailnet.states {
///         switch state {
///         case .needsSignIn(let address): …open it in a browser…
///         case .running(let node): …
///         …
///         }
///     }
///     let forward = try await tailnet.forward(host: "mac-mini", port: 7420)
///     // connect to 127.0.0.1:forward.localPort as to the Mac itself
///
/// The node keeps who is signed in under `stateDirectory`; a later `start()`
/// connects again without asking. `signOut()` forgets it.
///
/// Things to know:
/// - Nothing here survives the app being suspended for long: iOS takes the
///   sockets of a suspended app away. After coming back to the foreground, if
///   connections no longer get through, `stop()` and `start()` again and open
///   new forwards.
/// - A forward listens on 127.0.0.1, where any app on the device can connect.
///   What keeps a stranger out is what the Mac's port itself asks for.
public actor Tailnet {
    /// Where the node stands.
    public enum State: Sendable, Equatable {
        /// Not started, stopped, or signed out.
        case stopped
        /// On its way: starting, waiting for the control server, or connecting
        /// again as the device it already is. Also the moment between the
        /// browser step and `running`.
        case signingIn
        /// Nobody is signed in. Open this address in a browser; when the user
        /// has signed in there, the state moves on by itself.
        case needsSignIn(URL)
        /// Signed in, but the tailnet asks an admin to approve new devices and
        /// this one is waiting for that.
        case needsApproval
        /// On the tailnet.
        case running(Node)
        /// The node could not be started or stopped answering. The text is
        /// Tailscale's own, in English: for a log, not for the user. It stays
        /// this way until asked again: `stop()`, then `start()`.
        case failed(String)

        public var isRunning: Bool {
            if case .running = self { return true }
            return false
        }
    }

    /// This device on the tailnet.
    public struct Node: Sendable, Equatable {
        /// The name the tailnet knows it by: the first part of `dnsName`.
        public let name: String
        /// Its MagicDNS name, "paperboat-on-iphone.example.ts.net"; empty when the tailnet has none.
        public let dnsName: String
        /// Its addresses on the tailnet, the 100.x one first.
        public let addresses: [String]
        /// Who is signed in, as the tailnet shows them ("ada@example.com").
        public let account: String?
        /// The tailnet's name.
        public let tailnet: String?
    }

    /// Another device on the tailnet.
    public struct Peer: Sendable, Equatable, Identifiable {
        /// Stays the same for as long as the device is on the tailnet.
        public let id: String
        /// The name the tailnet knows it by (the first part of `dnsName`).
        /// `forward(host:port:)` takes it.
        public let name: String
        /// The name the device calls itself; not necessarily unique.
        public let hostName: String
        /// Its MagicDNS name, "mac-mini.example.ts.net"; empty when the tailnet has none.
        public let dnsName: String
        /// Its addresses on the tailnet, the 100.x one first.
        public let addresses: [String]
        /// Whether it is connected to the control server right now.
        public let isOnline: Bool
        /// "macOS", "iOS", "linux", "windows", …, as the device reports it.
        public let operatingSystem: String?
    }

    private let stateDirectory: URL
    private let hostName: String
    private let controlURL: URL?
    private let logFile: URL?
    private let board = StateBoard()

    private var engine: Engine?
    /// Counts the nodes this object has had: what a slow answer from an
    /// earlier one is recognised by.
    private var generation = 0
    private var watcher: Task<Void, Never>?
    private var forwards: [Forward] = []
    private var inlets: [Inlet] = []
    /// The last of the start, stop and sign-out requests, which run one after another.
    private var lastRequest: Task<Void, Never>?
    private var failedStatusReads = 0
    private var waitingForAddressSince: ContinuousClock.Instant?
    private var askedForAddress: ContinuousClock.Instant?

    /// - Parameters:
    ///   - stateDirectory: A folder of this node's own; made if missing. It
    ///     holds the device's key for the tailnet, so keep it where only the app
    ///     reads. It is kept out of backups.
    ///   - hostName: What the device is called on the tailnet ("Paperboat on iPhone").
    ///   - controlURL: nil for Tailscale's own control server; a tailnet run
    ///     with other software (Headscale) has its own address.
    ///   - logFile: For finding faults: Tailscale's own log is appended to
    ///     this file, which only ever grows. nil for no log.
    public init(stateDirectory: URL, hostName: String, controlURL: URL? = nil, logFile: URL? = nil) {
        self.stateDirectory = stateDirectory
        self.hostName = hostName
        self.controlURL = controlURL
        self.logFile = logFile
    }

    deinit {
        watcher?.cancel()
        for forward in forwards { forward.close() }
        for inlet in inlets { inlet.close() }
        if let engine {
            DispatchQueue.global(qos: .utility).async { engine.close() }
        }
        board.finish()
    }

    /// The state right now.
    public nonisolated var state: State { board.current }

    /// The state now and every change after it. Each caller gets a sequence of
    /// its own; it ends when this object goes away.
    public nonisolated var states: AsyncStream<State> { board.stream() }

    /// Starts the node. Returns once it runs inside the app; how it gets on
    /// from there (`needsSignIn`, `running`, `failed`) comes through `states`.
    /// Does nothing when it is already started.
    ///
    /// - Parameter authKey: A pre-authentication key of the tailnet, which
    ///   signs the device in without a browser. Only used when nobody is
    ///   signed in yet.
    public func start(authKey: String? = nil) async {
        await inTurn { await $0.startNow(authKey: authKey) }
    }

    /// Stops the node and closes its forwards and inlets. Whoever is signed in stays
    /// signed in: `start()` connects again.
    public func stop() async {
        await inTurn { await $0.stopNow() }
    }

    /// Signs out: tells the control server this device is gone, forgets the
    /// device's key, and stops. `start()` then asks to sign in again.
    ///
    /// Works whether the node is started or not. When the control server
    /// cannot be reached the key is forgotten all the same; the device then
    /// stays listed in the tailnet's admin console until its key expires or
    /// someone removes it there.
    public func signOut() async {
        await inTurn { await $0.signOutNow() }
    }

    /// The other devices on the tailnet, sorted by name. Throws
    /// `TailnetError.notStarted` before `start()` and after `stop()`.
    public func peers() async throws -> [Peer] {
        guard let engine else { throw TailnetError.notStarted }
        return try await blocking { Result { try engine.status().peerList } }.get()
    }

    /// Opens a port on 127.0.0.1 whose every connection is carried through
    /// the tailnet to `port` on `host`, bytes unchanged in both directions.
    ///
    /// - Parameter host: A device on the tailnet: its MagicDNS name
    ///   ("mac-mini.example.ts.net"), the short form of it ("mac-mini", a
    ///   `Peer.name`), or one of its addresses ("100.64.0.2").
    ///
    /// The forward can be opened as soon as the node is started; connections
    /// get through once it is `running`. Throws `TailnetError.notStarted`
    /// without a node and `TailnetError.listener` when no port could be opened.
    public func forward(host: String, port: UInt16) throws -> Forward {
        guard let engine else { throw TailnetError.notStarted }
        forwards.removeAll { $0.isClosed }
        let forward = try Forward(engine: engine, host: host, port: port) { [board] in board.current.isRunning }
        forwards.append(forward)
        return forward
    }

    /// Opens `port` of this device on the tailnet and leads every connection
    /// to it to `localPort` on 127.0.0.1, bytes unchanged in both directions.
    ///
    /// It can be opened as soon as the node is started; devices get through
    /// once it is `running`. A node that has to start over by itself (its key
    /// ran out, say) closes its inlets, as `stop()` does: look at `isClosed`
    /// when it is `running` again. Throws `TailnetError.notStarted` without a
    /// node and `TailnetError.node` when the port is taken already.
    ///
    /// - Parameters:
    ///   - opens: Told of each connection just before the server on the
    ///     loopback gets it. Any thread.
    ///   - closes: Told when that connection is over. Any thread.
    public func listen(port: UInt16, to localPort: UInt16, opens: @escaping @Sendable (Inlet.Arrival) -> Void = { _ in },
                       closes: @escaping @Sendable (Inlet.Arrival) -> Void = { _ in }) async throws -> Inlet {
        guard let engine else { throw TailnetError.notStarted }
        let generation = generation
        let listener = try await blocking { Result { try engine.listen(port: port) } }.get()
        guard generation == self.generation else {
            Darwin.close(listener)
            throw TailnetError.notStarted
        }
        inlets.removeAll { $0.isClosed }
        let inlet = Inlet(engine: engine, listener: listener, port: port, localPort: localPort, opens: opens, closes: closes)
        inlets.append(inlet)
        return inlet
    }

    // MARK: - Start, stop, sign out: one at a time, in the order asked

    private func inTurn(_ request: @escaping @Sendable (isolated Tailnet) async -> Void) async {
        let before = lastRequest
        let mine = Task {
            await before?.value
            await request(self)
        }
        lastRequest = mine
        await mine.value
    }

    private func options(authKey: String?) -> Engine.Options {
        Engine.Options(directory: stateDirectory.path, hostName: hostName, controlURL: controlURL?.absoluteString,
                       authKey: authKey, logPath: logFile?.path)
    }

    private func startNow(authKey: String?) async {
        guard engine == nil else { return }
        board.set(.signingIn)
        do {
            try FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            // The key in here is this device's alone: a copy restored onto another
            // device would be the same device twice.
            var folder = stateDirectory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? folder.setResourceValues(values)
        } catch {
            board.set(.failed("could not make \(stateDirectory.path): \(error.localizedDescription)"))
            return
        }
        let options = options(authKey: authKey)
        switch await blocking({ Result { try Engine.start(options) } }) {
        case .success(let engine):
            adopt(engine)
        case .failure(let error):
            board.set(.failed((error as? TailnetError)?.text ?? "\(error)"))
        }
    }

    /// Takes a started node as this object's node and begins to watch it.
    private func adopt(_ engine: Engine) {
        self.engine = engine
        generation += 1
        failedStatusReads = 0
        waitingForAddressSince = nil
        askedForAddress = nil
        let generation = generation
        watcher = Task { [weak self] in
            while !Task.isCancelled {
                guard let pause = await self?.look(at: engine, generation) else { return }
                try? await Task.sleep(for: pause)
            }
        }
    }

    /// Closes what leads through the node, and stops watching it.
    private func letGo() {
        watcher?.cancel()
        watcher = nil
        generation += 1
        for forward in forwards { forward.close() }
        forwards = []
        for inlet in inlets { inlet.close() }
        inlets = []
    }

    /// Lets go of the node without a word in `states`, and shuts it down.
    private func release() async {
        letGo()
        if let engine {
            self.engine = nil
            await blocking { engine.close() }
        }
    }

    private func stopNow() async {
        await release()
        board.set(.stopped)
    }

    private func signOutNow() async {
        letGo()
        let running = engine
        engine = nil
        let options = options(authKey: nil)
        // Signing out is said to the control server by a node, through a
        // listener the node opens on the loopback. The node that runs is asked
        // first. When none runs, or its listener no longer answers (iOS takes
        // the sockets of a suspended app away), a fresh node is started for it.
        let told = await blocking {
            if let running {
                defer { running.close() }
                if LocalAPI.post(running, "logout") { return true }
            }
            guard let fresh = try? Engine.start(options) else { return false }
            defer { fresh.close() }
            // Nobody signed in: nothing to tell anyone.
            if let status = try? fresh.status(), status.haveNodeKey != true { return true }
            return LocalAPI.post(fresh, "logout")
        }
        if !told {
            // Nobody answered. The key goes all the same, so this device is signed out.
            try? FileManager.default.removeItem(at: stateDirectory.appendingPathComponent("tailscaled.state"))
        }
        board.set(.stopped)
    }

    // MARK: - Watching the node

    /// Reads the node's status once and says how long to wait before the next
    /// look; nil when the node is no longer this object's.
    private func look(at engine: Engine, _ generation: Int) async -> Duration? {
        guard generation == self.generation else { return nil }
        let result = await blocking { Result { try engine.status() } }
        guard generation == self.generation else { return nil }
        switch result {
        case .success(let status):
            failedStatusReads = 0
            board.set(status.state)
            if status.needsSignIn, status.signInURL == nil {
                await askForAddress(engine, generation)
            } else {
                waitingForAddressSince = nil
            }
        case .failure(let error):
            // One slow answer is nothing; a node that stays silent is gone.
            failedStatusReads += 1
            if failedStatusReads == 10 {
                board.set(.failed((error as? TailnetError)?.text ?? "\(error)"))
            }
        }
        // Quick while the user waits for something to happen, slow once it runs.
        return board.current.isRunning ? .seconds(2) : .milliseconds(300)
    }

    /// A node that is signed out without an address to sign in at is waiting
    /// to be asked for one. A start asks by itself; a key that ran out while
    /// running, or an address that went stale, needs this.
    private func askForAddress(_ engine: Engine, _ generation: Int) async {
        let now = ContinuousClock.now
        guard let since = waitingForAddressSince else {
            waitingForAddressSince = now
            return
        }
        guard now - since > .seconds(5), askedForAddress.map({ now - $0 > .seconds(20) }) ?? true else { return }
        askedForAddress = now
        let asked = await blocking { LocalAPI.post(engine, "login-interactive") }
        guard !asked, generation == self.generation else { return }
        // The loopback listener is gone (see signOutNow): a fresh node asks as it starts.
        await inTurn { tailnet in
            guard generation == tailnet.generation else { return }
            await tailnet.release()
            await tailnet.startNow(authKey: nil)
        }
    }
}

/// What a call can fail with.
public enum TailnetError: Error, Sendable, Equatable {
    /// There is no node: `start()` was not called, or it was stopped.
    case notStarted
    /// The Tailscale node reported an error. The text is its own, in English.
    case node(String)
    /// No listening port could be opened on the loopback; the number is the system's error code.
    case listener(Int32)

    var text: String {
        switch self {
        case .notStarted: "the Tailscale node is not started"
        case .node(let message): message
        case .listener(let code): "no local port could be opened: \(String(cString: strerror(code)))"
        }
    }
}

extension TailnetError: LocalizedError {
    public var errorDescription: String? { text }
}

/// The current state, and everyone who is following it.
private final class StateBoard: Sendable {
    private struct Contents {
        var state = Tailnet.State.stopped
        var followers: [Int: AsyncStream<Tailnet.State>.Continuation] = [:]
        var next = 0
    }

    private let contents = Mutex(Contents())

    var current: Tailnet.State {
        contents.withLock { $0.state }
    }

    /// Tells the followers, unless nothing changed.
    func set(_ state: Tailnet.State) {
        contents.withLock { contents in
            guard contents.state != state else { return }
            contents.state = state
            for follower in contents.followers.values { follower.yield(state) }
        }
    }

    func stream() -> AsyncStream<Tailnet.State> {
        AsyncStream { continuation in
            let number = contents.withLock { contents -> Int in
                contents.next += 1
                contents.followers[contents.next] = continuation
                continuation.yield(contents.state)
                return contents.next
            }
            continuation.onTermination = { [weak self] _ in
                self?.contents.withLock { _ = $0.followers.removeValue(forKey: number) }
            }
        }
    }

    func finish() {
        let followers = contents.withLock { contents in
            defer { contents.followers = [:] }
            return Array(contents.followers.values)
        }
        for follower in followers { follower.finish() }
    }
}
