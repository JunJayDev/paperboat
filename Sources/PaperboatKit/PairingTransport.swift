import Foundation
import Network

extension Paperboat {
    /// Pairing has its own port next to the session's, without TLS: there is
    /// no shared secret yet.
    public static let pairingPort = defaultPort + 1
}

enum PairingTransport {
    /// Pairing messages are a few hundred bytes; nothing larger is read
    /// from a peer nobody has vouched for.
    static let frameLimit = 16 << 10

    static func parameters() -> NWParameters {
        let parameters = NWParameters(tls: nil, tcp: PaperboatSecurity.tcpOptions())
        parameters.allowLocalEndpointReuse = true
        return parameters
    }

    static func decode(_ kind: FrameKind, _ data: Data) -> PairingMessage? {
        guard kind == .control else { return nil }
        return try? JSONDecoder().decode(PairingMessage.self, from: data)
    }
}

/// A pairing request the host's user is shown.
public final class PairingRequest {
    public let clientName: String
    public let code: String
    /// The number is typed on the client: the host's user has only to read
    /// it, and may refuse. Otherwise they compare the two and allow it.
    public let isTyped: Bool
    fileprivate var decide: ((Bool) -> Void)?
    /// Called on the server's queue when the request needs no showing any
    /// more without an answer from here: the number was typed, or the client
    /// went away.
    public var onOver: (() -> Void)?

    fileprivate init(clientName: String, code: String, isTyped: Bool) {
        self.clientName = clientName
        self.code = code
        self.isTyped = isTyped
    }

    fileprivate func end() {
        guard decide != nil else { return }
        decide = nil
        onOver?()
    }

    /// Call on the server's queue. Only the first answer counts.
    public func answer(_ accept: Bool) {
        let decide = self.decide
        self.decide = nil
        decide?(accept)
    }
}

/// The host's pairing port. Nothing but the pairing exchange is accepted on
/// it, and only one exchange at a time.
public final class PairingServer {
    /// Longer than the client waits, so the client is the one to give up.
    public static let timeout: TimeInterval = 90
    /// The same where the client's user types.
    static let typingTimeout: TimeInterval = PairingClient.typingTimeout + 30

    private let identity: DeviceIdentity
    private let store: PairingStore
    private let queue: DispatchQueue
    private let socket: ListeningPort
    public var state: ListeningState { socket.state }
    public var onStateChange: ((ListeningState) -> Void)? { didSet { socket.onStateChange = onStateChange } }
    private var current: PaperboatConnection?
    private var request: PairingRequest?
    /// Connected, nothing said yet. A client's system tries several routes
    /// to the host at once and keeps one, so a connection is a pairing only
    /// once it speaks.
    private var silent: [PaperboatConnection] = []
    private static let silentLimit = 8

    /// All called on `queue`.
    public var onReady: ((UInt16) -> Void)?
    public var onRequest: ((PairingRequest) -> Void)?
    public var onPaired: ((PairedDevice) -> Void)?

    /// What a client that can ask its user is told to ask for, for each
    /// pairing anew. Nil: numbers are compared and allowed here, as with
    /// clients that cannot ask.
    public var typed: (() -> PairingResponder.Typed?)?
    private var limit = PairingLimit()

    /// The host's own: its password if one is set, else a number to show.
    public static func usual(password: Data? = PairingPassword.kept()) -> PairingResponder.Typed {
        password.map { .password($0) } ?? .number(PairingCode.random())
    }

    /// Port 0 picks a free one.
    public init(identity: DeviceIdentity, store: PairingStore, port: UInt16 = Paperboat.pairingPort,
                queue: DispatchQueue = .main) throws {
        self.identity = identity
        self.store = store
        self.queue = queue
        socket = ListeningPort(port: port, queue: queue)
    }

    public func start() {
        socket.onReady = { [weak self] port in self?.onReady?(port) }
        socket.onConnection = { [weak self] nw in self?.accept(nw) }
        socket.start { port in
            try NWListener(using: PairingTransport.parameters(), on: NWEndpoint.Port(rawValue: port) ?? .any)
        }
    }

    public func stop() {
        current?.cancel()
        silent.forEach { $0.cancel() }
        silent.removeAll()
        socket.stop()
    }

    private func accept(_ nw: NWConnection) {
        guard silent.count < Self.silentLimit else { return nw.cancel() }
        let connection = PaperboatConnection(nw, queue: queue)
        connection.frameLimit = PairingTransport.frameLimit
        silent.append(connection)
        let responder = PairingResponder(identity: identity, store: store, typed: typed?())
        responder.onTry = { [weak self] right in
            Log.info("pairing: what was typed is \(right ? "right" : "wrong")")
            guard let self else { return }
            right ? self.limit.right() : self.limit.wrong()
            if right { self.request?.end() }
        }

        connection.onFrame = { [weak self, weak connection] kind, data in
            guard let self, let connection else { return }
            guard let message = PairingTransport.decode(kind, data) else {
                Log.info("pairing: not a pairing message; closing")
                return connection.cancel()
            }
            if case .identify = message, self.current !== connection {
                // Answered on the side: it is no pairing and keeps none out.
                // The asker hangs up, or the wait for silent ones does.
                return connection.send(PairingMessage.identity(deviceID: self.identity.id, name: self.identity.name))
            }
            if case .begin(_, _, _, true) = message, self.current !== connection, let seconds = self.limit.wait() {
                Log.info("pairing: \(nw.endpoint) turned away for \(seconds) s, too many wrong tries")
                // As with `identify`: no pairing, and the client hangs up.
                return connection.send(PairingMessage.wait(seconds: seconds))
            }
            if self.current !== connection {
                self.silent.removeAll { $0 === connection }
                guard self.current == nil else {
                    Log.info("pairing: \(nw.endpoint) turned away, another pairing is under way")
                    return connection.cancel()
                }
                Log.info("pairing: request from \(nw.endpoint)")
                self.current = connection
                var patience = Self.timeout
                if case .begin(_, _, _, true) = message { patience = Self.typingTimeout }
                self.queue.asyncAfter(deadline: .now() + patience) { [weak self, weak connection] in
                    guard let self, let connection, self.current === connection else { return }
                    Log.info("pairing: timed out")
                    connection.cancel()
                }
            }
            do {
                if let reply = try responder.receive(message) { connection.send(reply) }
            } catch {
                Log.info("pairing: \(error); closing")
                return connection.cancel()
            }
            if responder.isOver, responder.paired == nil {
                // Its last try was wrong. It hangs up when it has read that.
                self.request?.end()
                return self.queue.asyncAfter(deadline: .now() + 2) { [weak connection] in connection?.cancel() }
            }
            if let device = responder.paired {
                Log.info("pairing: paired with \(device.name) (\(device.id))")
                connection.cancel()
                self.onPaired?(device)
            } else if let code = responder.code, self.request == nil {
                let request = PairingRequest(clientName: responder.clientName ?? "Mac", code: code,
                                             isTyped: responder.asks != nil)
                request.decide = { [weak connection] accept in
                    guard let connection, let reply = responder.answer(accept: accept) else { return }
                    Log.info("pairing: the user \(accept ? "allowed" : "refused") it")
                    connection.send(reply)
                }
                self.request = request
                // Whoever asks the user must return at once and answer
                // later. This queue also carries the connection's reads,
                // which is how the client leaving is noticed, so nothing may
                // wait on it; a modal alert would.
                self.queue.async {
                    guard request.decide != nil else { return }
                    self.onRequest?(request)
                }
            }
        }
        connection.onClosed = { [weak self, weak connection] _ in
            guard let self, let connection else { return }
            self.silent.removeAll { $0 === connection }
            guard self.current === connection else { return }
            self.current = nil
            let request = self.request
            self.request = nil
            request?.end()
        }
        // Whoever connects and says nothing is not kept for long.
        queue.asyncAfter(deadline: .now() + 10) { [weak self, weak connection] in
            guard let self, let connection, self.silent.contains(where: { $0 === connection }) else { return }
            self.silent.removeAll { $0 === connection }
            connection.cancel()
        }
        connection.start()
    }
}

/// The client's side of one pairing, over the host's pairing port.
public final class PairingClient {
    /// How long the host's user has to compare the numbers.
    public static let timeout: TimeInterval = 60
    /// How long this device's user has for each try: the Mac may be in
    /// another room.
    public static let typingTimeout: TimeInterval = 180

    public let host: String
    private let identity: DeviceIdentity
    private let store: PairingStore
    private lazy var initiator = PairingInitiator(identity: identity, store: store, types: onAsk != nil)
    private let connection: PaperboatConnection
    private let queue: DispatchQueue
    private var finished = false
    private var deadline = 0
    /// Set once our last message is sent; the host closes when it has it.
    private var device: PairedDevice?

    /// All called on `queue`. `onCode` comes first, with the number to show
    /// and the host's name; `onFinished` comes once.
    public var onCode: ((String, String) -> Void)?
    /// Set before `start` by whoever can ask the user to type: comes instead
    /// of `onCode`, with what the host wants typed and its name, and again
    /// after a wrong try, with how many are left. `enter` answers it.
    public var onAsk: ((PairingAsk, String, Int?) -> Void)?
    public var onFinished: ((Result<PairedDevice, Error>) -> Void)?

    public init(host: String, port: UInt16 = Paperboat.pairingPort, identity: DeviceIdentity,
                store: PairingStore, queue: DispatchQueue = .main) {
        self.host = host
        self.queue = queue
        self.identity = identity
        self.store = store
        let nw = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port) ?? .any,
                              using: PairingTransport.parameters())
        connection = PaperboatConnection(nw, queue: queue)
        connection.frameLimit = PairingTransport.frameLimit
    }

    public func start(timeout: TimeInterval = PairingClient.timeout) {
        connection.onReady = { [weak self] in
            guard let self else { return }
            self.connection.send(self.initiator.begin())
        }
        connection.onFrame = { [weak self] kind, data in
            guard let self, !self.finished else { return }
            guard let message = PairingTransport.decode(kind, data) else { return self.finish(.failure(PairingError.unexpected)) }
            do {
                let reply = try self.initiator.receive(message)
                if let reply { self.connection.send(reply) }
                if let device = self.initiator.paired {
                    self.device = device
                    // Stored here already; don't wait long for the host to hang up.
                    self.queue.asyncAfter(deadline: .now() + 3) { [weak self] in self?.finish(.success(device)) }
                } else if let code = self.initiator.code {
                    self.onCode?(code, self.initiator.hostName ?? self.host)
                } else if let asks = self.initiator.asks, reply == nil {
                    self.giveUp(after: Self.typingTimeout)
                    self.onAsk?(asks, self.initiator.hostName ?? self.host, self.initiator.triesLeft)
                }
            } catch {
                self.finish(.failure(error))
            }
        }
        connection.onClosed = { [weak self] error in
            guard let self else { return }
            if let device = self.device {
                self.finish(.success(device))
            } else {
                self.finish(.failure(error ?? PairingError.interrupted))
            }
        }
        giveUp(after: timeout)
        connection.start()
    }

    /// Replaces an earlier deadline.
    private func giveUp(after timeout: TimeInterval) {
        deadline += 1
        queue.asyncAfter(deadline: .now() + timeout) { [weak self, deadline] in
            guard let self, self.device == nil, self.deadline == deadline else { return }
            self.finish(.failure(PairingError.timedOut))
        }
    }

    /// What the user typed when asked (`onAsk`).
    public func enter(_ text: String) {
        guard !finished else { return }
        do {
            if let message = try initiator.enter(text) { connection.send(message) }
        } catch {
            finish(.failure(error))
        }
    }

    public func cancel() {
        finished = true
        connection.cancel()
    }

    private func finish(_ result: Result<PairedDevice, Error>) {
        guard !finished else { return }
        finished = true
        connection.cancel()
        onFinished?(result)
    }
}

/// Asks the Mac at an address who it is, on its pairing port. Nothing shows
/// on that Mac. A host from before this question existed hangs up instead.
public final class HostProbe {
    public let host: String
    private let connection: PaperboatConnection
    private let queue: DispatchQueue
    private var completion: ((DeviceIdentity?) -> Void)?

    public init(host: String, port: UInt16 = Paperboat.pairingPort, queue: DispatchQueue = .main) {
        self.host = host
        self.queue = queue
        let nw = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port) ?? .any,
                              using: PairingTransport.parameters())
        connection = PaperboatConnection(nw, queue: queue)
        connection.frameLimit = PairingTransport.frameLimit
    }

    /// `completion` is called once on the queue, with nil when the address
    /// does not answer as a Paperboat Host within `timeout`.
    public func start(timeout: TimeInterval = 3, completion: @escaping (DeviceIdentity?) -> Void) {
        self.completion = completion
        connection.onReady = { [weak self] in self?.connection.send(PairingMessage.identify) }
        connection.onFrame = { [weak self] kind, data in
            guard case .identity(let id, let name)? = PairingTransport.decode(kind, data),
                  UUID(uuidString: id) != nil, !name.isEmpty, name.count <= 255 else {
                self?.finish(nil)
                return
            }
            self?.finish(DeviceIdentity(id: id, name: name))
        }
        connection.onClosed = { [weak self] _ in self?.finish(nil) }
        queue.asyncAfter(deadline: .now() + timeout) { [weak self] in self?.finish(nil) }
        connection.start()
    }

    public func cancel() {
        completion = nil
        connection.cancel()
    }

    /// Let go of before it ended: whoever waits is told, not left waiting.
    deinit {
        connection.cancel()
        if let completion {
            queue.async { completion(nil) }
        }
    }

    private func finish(_ identity: DeviceIdentity?) {
        guard let completion else { return }
        self.completion = nil
        connection.cancel()
        completion(identity)
    }
}
