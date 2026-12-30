import CryptoKit
import Network
import XCTest
@testable import PaperboatKit

func temporaryDirectory() -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("paperboat-tests-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func randomKey() -> Data {
    SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
}

/// Connects to `port` on 127.0.0.1, sends one frame and waits for it to come
/// back. True only if the handshake succeeded and the echo arrived.
private func echoes(port: UInt16, parameters: NWParameters, timeout: TimeInterval = 5) -> Bool {
    let queue = DispatchQueue(label: "test.client")
    let nw = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: parameters)
    let connection = PaperboatConnection(nw, queue: queue)
    let done = DispatchSemaphore(value: 0)
    var result = false
    let payload = Data("ping \(UUID().uuidString)".utf8)
    connection.onReady = { connection.send(.control, payload) }
    connection.onFrame = { kind, data in
        result = kind == .control && data == payload
        done.signal()
    }
    connection.onClosed = { _ in done.signal() }
    connection.start()
    _ = done.wait(timeout: .now() + timeout)
    connection.cancel()
    return result
}

/// Echoes every frame back on whatever connects.
private final class EchoServer {
    let queue = DispatchQueue(label: "test.server")
    let listener: SessionListener
    private(set) var connections: [PaperboatConnection] = []
    private let ready = DispatchSemaphore(value: 0)

    init() {
        listener = SessionListener(port: 0, service: nil, queue: queue)
        listener.onReady = { [weak self] _ in self?.ready.signal() }
        listener.onConnection = { [weak self] nw in
            let connection = PaperboatConnection(nw, queue: self!.queue)
            connection.onFrame = { kind, data in connection.send(kind, data) }
            self?.connections.append(connection)
            connection.start()
        }
    }

    /// True once a listener with `keys` is up.
    func start(_ keys: [PaperboatSecurity.PreSharedKey], timeout: TimeInterval = 5) -> Bool {
        queue.sync { listener.start(keys: keys) }
        return ready.wait(timeout: .now() + timeout) == .success
    }

    var port: UInt16 { queue.sync { listener.port } }

    func stop() { queue.sync { listener.stop() } }
}

final class SessionListenerTests: XCTestCase {
    func testSharingWaitsForBothPortsAndRecoversAfterConflicts() throws {
        let occupied = try (0..<2).map { _ in try NWListener(using: .tcp, on: .any) }
        let reservations = expectation(description: "both temporary ports reserved")
        reservations.expectedFulfillmentCount = occupied.count
        for blocker in occupied {
            blocker.newConnectionHandler = { $0.cancel() }
            blocker.stateUpdateHandler = { if case .ready = $0 { reservations.fulfill() } }
            blocker.start(queue: .main)
        }
        defer { occupied.forEach { $0.cancel() } }
        wait(for: [reservations], timeout: 5)
        let session = SessionListener(port: try XCTUnwrap(occupied[0].port).rawValue, service: nil)
        let host = TestMac("Test Host")
        let pairing = try PairingServer(identity: host.identity, store: host.store,
                                        port: try XCTUnwrap(occupied[1].port).rawValue)
        defer { session.stop(); pairing.stop() }
        let conflicts = expectation(description: "each listener detects address in use")
        conflicts.expectedFulfillmentCount = 2
        let sessionReady = expectation(description: "session recovered")
        let pairingReady = expectation(description: "pairing recovered")
        session.onStateChange = { if $0 == .portInUse { conflicts.fulfill() } }
        pairing.onStateChange = { if $0 == .portInUse { conflicts.fulfill() } }
        session.onReady = { _ in sessionReady.fulfill() }
        pairing.onReady = { _ in pairingReady.fulfill() }
        session.start(keys: [])
        pairing.start()
        wait(for: [conflicts], timeout: 5)
        let conflictMessage = try XCTUnwrap(SharingListeners(session: session.state, pairing: pairing.state).statusMessage)
        XCTAssertTrue(conflictMessage.contains("7420"))
        XCTAssertTrue(conflictMessage.contains("7421"))
        occupied[0].cancel()
        wait(for: [sessionReady], timeout: 6)
        XCTAssertEqual(pairing.state, .portInUse)
        XCTAssertNotNil(SharingListeners(session: session.state, pairing: pairing.state).statusMessage)
        occupied[1].cancel()
        wait(for: [pairingReady], timeout: 8)
        XCTAssertNil(SharingListeners(session: session.state, pairing: pairing.state).statusMessage)
    }

    func testEveryKeyIsAcceptedByItsIdentityAndNothingElse() {
        let a = PaperboatSecurity.PreSharedKey(identity: UUID().uuidString, secret: randomKey())
        let b = PaperboatSecurity.PreSharedKey(identity: UUID().uuidString, secret: randomKey())
        let legacy = PaperboatSecurity.PreSharedKey.legacy(Data(String(repeating: "5f", count: 32).utf8))
        let server = EchoServer()
        defer { server.stop() }
        XCTAssertTrue(server.start([a, b, legacy]))
        let port = server.port

        XCTAssertTrue(echoes(port: port, parameters: PaperboatSecurity.parameters(keys: [a])))
        XCTAssertTrue(echoes(port: port, parameters: PaperboatSecurity.parameters(keys: [b])))
        XCTAssertTrue(echoes(port: port, parameters: PaperboatSecurity.parameters(secret: legacy.secret)))
        // A known identity with the wrong key, a known key under another identity.
        XCTAssertFalse(echoes(port: port, parameters: PaperboatSecurity.parameters(
            keys: [.init(identity: a.identity, secret: randomKey())])))
        XCTAssertFalse(echoes(port: port, parameters: PaperboatSecurity.parameters(
            keys: [.init(identity: b.identity, secret: a.secret)])))
        XCTAssertFalse(echoes(port: port, parameters: PaperboatSecurity.parameters(
            keys: [.init(identity: UUID().uuidString, secret: a.secret)])))
    }

    func testRestartAppliesNewKeysAndKeepsRunningConnections() {
        let a = PaperboatSecurity.PreSharedKey(identity: UUID().uuidString, secret: randomKey())
        let b = PaperboatSecurity.PreSharedKey(identity: UUID().uuidString, secret: randomKey())
        let server = EchoServer()
        defer { server.stop() }
        XCTAssertTrue(server.start([a]))
        let port = server.port

        // A session made with `a` stays open across the restart.
        let queue = DispatchQueue(label: "test.session")
        let nw = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!,
                              using: PaperboatSecurity.parameters(keys: [a]))
        let session = PaperboatConnection(nw, queue: queue)
        let ready = expectation(description: "ready")
        var echoed: [Data] = []
        var echo: XCTestExpectation?
        session.onReady = { ready.fulfill() }
        session.onFrame = { _, data in queue.async { echoed.append(data); echo?.fulfill() } }
        session.start()
        wait(for: [ready], timeout: 5)

        XCTAssertFalse(echoes(port: port, parameters: PaperboatSecurity.parameters(keys: [b])))
        XCTAssertTrue(server.start([b]))
        XCTAssertEqual(server.port, port)
        XCTAssertTrue(echoes(port: port, parameters: PaperboatSecurity.parameters(keys: [b])))
        XCTAssertFalse(echoes(port: port, parameters: PaperboatSecurity.parameters(keys: [a])))

        let first = expectation(description: "echo after restart")
        queue.sync { echo = first }
        session.send(.control, Data("still here".utf8))
        wait(for: [first], timeout: 5)
        XCTAssertEqual(queue.sync { echoed }, [Data("still here".utf8)])
        session.cancel()
    }

    func testTheSameKeysDoNotRestartTheListener() {
        let a = PaperboatSecurity.PreSharedKey(identity: UUID().uuidString, secret: randomKey())
        let server = EchoServer()
        defer { server.stop() }
        XCTAssertTrue(server.start([a]))
        XCTAssertFalse(server.start([a], timeout: 0.5))
        XCTAssertTrue(echoes(port: server.port, parameters: PaperboatSecurity.parameters(keys: [a])))
    }

    func testListenerWithoutKeysStartsAndRefusesEveryone() {
        let server = EchoServer()
        defer { server.stop() }
        XCTAssertTrue(server.start([]))
        XCTAssertFalse(echoes(port: server.port, parameters: PaperboatSecurity.parameters(
            keys: [.init(identity: UUID().uuidString, secret: randomKey())])))
    }
}

final class DiscoveryTests: XCTestCase {
    func testAdvertisedRecordNamesTheHost() throws {
        let identity = DeviceIdentity(id: UUID().uuidString, name: "Mac mini")
        let service = Discovery.service(for: identity)
        XCTAssertEqual(service.type, "_ferry._tcp")
        let txt = try XCTUnwrap(service.txtRecordObject)
        let found = try XCTUnwrap(DiscoveredHost(txt: txt))
        XCTAssertEqual(found.id, identity.id)
        XCTAssertEqual(found.name, "Mac mini")
        XCTAssertTrue(found.address.hasSuffix(".local"))
    }

    func testRecordsWithoutAnIdOrAddressAreIgnored() {
        var txt = NWTXTRecord()
        txt["name"] = "Mac"
        txt["host"] = "mac.local"
        XCTAssertNil(DiscoveredHost(txt: txt))
        txt["id"] = "not-a-uuid"
        XCTAssertNil(DiscoveredHost(txt: txt))
        txt["id"] = UUID().uuidString
        XCTAssertNotNil(DiscoveredHost(txt: txt))
        txt["host"] = nil
        XCTAssertNil(DiscoveredHost(txt: txt))
    }

    func testAddressesCompareWithoutCaseOrTrailingDot() {
        XCTAssertEqual(Discovery.normalized(" Mac-Mini.local. "), Discovery.normalized("mac-mini.local"))
    }
}

/// One side of a pairing, with its own store in a temporary directory.
struct TestMac {
    let identity: DeviceIdentity
    let store: PairingStore

    init(_ name: String) {
        identity = DeviceIdentity(id: UUID().uuidString, name: name)
        store = PairingStore(directory: temporaryDirectory().appendingPathComponent("paired"))
    }
}

func assertPairingError(_ expected: PairingError, _ body: () throws -> Any?,
                                file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertThrowsError(try body(), file: file, line: line) {
        XCTAssertEqual($0 as? PairingError, expected, file: file, line: line)
    }
}

final class PairingProtocolTests: XCTestCase {
    let client = TestMac("MacBook")
    let host = TestMac("Mac mini")
    lazy var initiator = PairingInitiator(identity: client.identity, store: client.store)
    lazy var responder = PairingResponder(identity: host.identity, store: host.store)

    func testPairingEndToEnd() throws {
        let hostKey = try XCTUnwrap(try responder.receive(initiator.begin()))
        let reveal = try XCTUnwrap(try initiator.receive(hostKey))
        XCTAssertNil(try responder.receive(reveal))

        let code = try XCTUnwrap(initiator.code)
        XCTAssertEqual(code.count, 6)
        XCTAssertTrue(code.allSatisfy(\.isNumber))
        XCTAssertEqual(responder.code, code)
        XCTAssertEqual(responder.clientName, "MacBook")
        XCTAssertEqual(initiator.hostName, "Mac mini")
        // Nothing is kept before the host's user agrees.
        XCTAssertEqual(client.store.all(), [])
        XCTAssertEqual(host.store.all(), [])

        let result = try XCTUnwrap(responder.answer(accept: true))
        let done = try XCTUnwrap(try initiator.receive(result))
        XCTAssertNil(try responder.receive(done))

        let onClient = try XCTUnwrap(client.store.device(id: host.identity.id))
        let onHost = try XCTUnwrap(host.store.device(id: client.identity.id))
        XCTAssertEqual(onClient.name, "Mac mini")
        XCTAssertEqual(onHost.name, "MacBook")
        XCTAssertEqual(onClient.key.count, 32)
        XCTAssertEqual(onClient.key, onHost.key)
        XCTAssertEqual(initiator.paired?.key, onClient.key)
        XCTAssertEqual(responder.paired?.key, onHost.key)
        XCTAssertEqual(client.store.all().count, 1)
        XCTAssertEqual(host.store.all().count, 1)
    }

    func testEachPairingGetsItsOwnCodeAndKey() throws {
        func pair() throws -> (String, Data) {
            let initiator = PairingInitiator(identity: client.identity, store: client.store)
            let responder = PairingResponder(identity: host.identity, store: host.store)
            let reveal = try initiator.receive(try responder.receive(initiator.begin())!)!
            _ = try responder.receive(reveal)
            _ = try responder.receive(try initiator.receive(responder.answer(accept: true)!)!)
            return (initiator.code!, initiator.paired!.key)
        }
        let first = try pair(), second = try pair()
        XCTAssertNotEqual(first.1, second.1)
        XCTAssertEqual(client.store.device(id: host.identity.id)?.key, second.1)
    }

    func testSwappedPublicKeyGivesDifferentCodes() throws {
        // Someone in the middle hands the client a key of its own instead of the host's.
        guard case .hostKey(let id, let name, _, _) = try responder.receive(initiator.begin()) else {
            return XCTFail("expected the host's key")
        }
        let intruder = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let reveal = try XCTUnwrap(try initiator.receive(.hostKey(deviceID: id, name: name, publicKey: intruder)))
        XCTAssertNil(try responder.receive(reveal))
        XCTAssertNotNil(initiator.code)
        XCTAssertNotNil(responder.code)
        XCTAssertNotEqual(initiator.code, responder.code)

        // Even if the host's user allowed it, the client sees the keys differ.
        let result = try XCTUnwrap(responder.answer(accept: true))
        assertPairingError(.confirmationMismatch) { try self.initiator.receive(result) }
        XCTAssertEqual(client.store.all(), [])
    }

    func testWrongCommitmentIsRefused() throws {
        let hostKey = try XCTUnwrap(try responder.receive(initiator.begin()))
        guard case .reveal(_, let nonce) = try initiator.receive(hostKey) else { return XCTFail("expected reveal") }
        // A key chosen after seeing the host's does not match what the client committed to.
        let intruder = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        assertPairingError(.commitmentMismatch) { try self.responder.receive(.reveal(publicKey: intruder, nonce: nonce)) }
        XCTAssertNil(responder.code)
        XCTAssertNil(responder.answer(accept: true))
        XCTAssertEqual(host.store.all(), [])
    }

    func testRefusalByTheUser() throws {
        let reveal = try XCTUnwrap(try initiator.receive(try XCTUnwrap(try responder.receive(initiator.begin()))))
        _ = try responder.receive(reveal)
        let result = try XCTUnwrap(responder.answer(accept: false))
        XCTAssertEqual(result, .result(accepted: false, confirm: nil))
        assertPairingError(.refused) { try self.initiator.receive(result) }
        // The answer cannot be changed afterwards.
        XCTAssertNil(responder.answer(accept: true))
        XCTAssertEqual(client.store.all(), [])
        XCTAssertEqual(host.store.all(), [])
    }

    func testForgedConfirmationIsRefused() throws {
        let reveal = try XCTUnwrap(try initiator.receive(try XCTUnwrap(try responder.receive(initiator.begin()))))
        _ = try responder.receive(reveal)
        _ = responder.answer(accept: true)
        assertPairingError(.confirmationMismatch) { try self.responder.receive(.done(confirm: randomKey())) }
        XCTAssertEqual(host.store.all(), [])
    }

    func testMessagesOutOfOrderOrMalformedAreRefused() {
        assertPairingError(.unexpected) { try self.responder.receive(.done(confirm: randomKey())) }
        let fresh = PairingResponder(identity: host.identity, store: host.store)
        assertPairingError(.invalidDevice) {
            try fresh.receive(.begin(deviceID: "../../secret", name: "x", commitment: randomKey()))
        }
        assertPairingError(.unexpected) {
            try self.initiator.receive(.result(accepted: true, confirm: randomKey()))
        }
    }

    func testMessagesSurviveJSON() throws {
        let message = initiator.begin()
        let decoded = try JSONDecoder().decode(PairingMessage.self, from: JSONEncoder().encode(message))
        XCTAssertEqual(decoded, message)
    }

    func testCodeDisplay() {
        XCTAssertEqual(PairingCode.display("012345"), "012 345")
    }
}

final class PairingStoreTests: XCTestCase {
    let store = PairingStore(directory: temporaryDirectory().appendingPathComponent("paired"))

    func testAddListRemove() throws {
        XCTAssertEqual(store.all(), [])
        let added = Date(timeIntervalSince1970: 1_800_000_000)
        let mini = PairedDevice(id: UUID().uuidString, name: "Mac mini", key: randomKey(), added: added)
        let imac = PairedDevice(id: UUID().uuidString, name: "iMac", key: randomKey(), added: added)
        try store.add(mini)
        try store.add(imac)
        XCTAssertEqual(store.all(), [imac, mini])
        XCTAssertEqual(store.device(id: mini.id), mini)

        let file = store.directory.appendingPathComponent("\(mini.id).json")
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o600)

        // Pairing again with the same Mac replaces the old entry.
        var again = mini
        again.key = randomKey()
        try store.add(again)
        XCTAssertEqual(store.all().count, 2)
        XCTAssertEqual(store.device(id: mini.id)?.key, again.key)

        try store.remove(id: mini.id)
        XCTAssertEqual(store.all(), [imac])
        XCTAssertNil(store.device(id: mini.id))
    }

    func testIdsThatAreNotUUIDsNeverBecomeFileNames() {
        assertPairingError(.invalidDevice) {
            try self.store.add(PairedDevice(id: "../identity", name: "x", key: randomKey()))
        }
        assertPairingError(.invalidDevice) { try self.store.remove(id: "../identity") }
        XCTAssertNil(store.device(id: "../identity"))
    }

    func testIdentityIsCreatedOnceAndKept() {
        let directory = temporaryDirectory()
        let first = DeviceIdentity.current(in: directory)
        XCTAssertNotNil(UUID(uuidString: first.id))
        XCTAssertFalse(first.name.isEmpty)
        XCTAssertEqual(DeviceIdentity.current(in: directory), first)
    }
}

final class PairingTransportTests: XCTestCase {
    func testFramingOverPlainTCP() throws {
        let listener = try NWListener(using: PairingTransport.parameters(), on: .any)
        var accepted: [PaperboatConnection] = []
        listener.newConnectionHandler = { nw in
            let connection = PaperboatConnection(nw, queue: .main)
            connection.onFrame = { kind, data in connection.send(kind, data) }
            accepted.append(connection)
            connection.start()
        }
        let listening = expectation(description: "listening")
        listener.stateUpdateHandler = { if case .ready = $0 { listening.fulfill() } }
        listener.start(queue: .main)
        wait(for: [listening], timeout: 5)
        defer { listener.cancel() }

        let nw = NWConnection(host: "127.0.0.1", port: listener.port!, using: PairingTransport.parameters())
        let connection = PaperboatConnection(nw, queue: .main)
        let sent: [(FrameKind, Data)] = [
            (.control, Data("{}".utf8)), (.video, Data()), (.videoFormat, Data(repeating: 7, count: 100_000)),
            (.control, Data((0..<255).map { UInt8($0) })),
        ]
        var received: [(FrameKind, Data)] = []
        let all = expectation(description: "all frames back")
        connection.onReady = { sent.forEach { connection.send($0.0, $0.1) } }
        connection.onFrame = { kind, data in
            received.append((kind, data))
            if received.count == sent.count { all.fulfill() }
        }
        connection.start()
        wait(for: [all], timeout: 5)
        XCTAssertEqual(received.map(\.0), sent.map(\.0))
        XCTAssertEqual(received.map(\.1), sent.map(\.1))

        // A peer that has not proven anything may not make the other end
        // wait for a large frame.
        let closed = expectation(description: "closed")
        accepted.first?.frameLimit = 1000
        accepted.first?.onClosed = { error in
            if case WireError.oversizedFrame(5000)? = error { closed.fulfill() }
        }
        connection.send(.control, Data(count: 5000))
        wait(for: [closed], timeout: 5)
        connection.cancel()
    }

    private func startServer(_ host: TestMac) throws -> (PairingServer, UInt16) {
        let server = try PairingServer(identity: host.identity, store: host.store, port: 0)
        var port: UInt16 = 0
        let ready = expectation(description: "pairing server ready")
        server.onReady = { port = $0; ready.fulfill() }
        server.start()
        wait(for: [ready], timeout: 5)
        return (server, port)
    }

    func testPairingOverTCP() throws {
        let client = TestMac("MacBook"), host = TestMac("Mac mini")
        let (server, port) = try startServer(host)
        defer { server.stop() }

        var shown: String?
        var asked: PairingRequest?
        server.onRequest = { request in
            asked = request
            XCTAssertEqual(request.clientName, "MacBook")
            XCTAssertEqual(request.code, shown, "the client shows its number before the host asks")
            request.answer(true)
        }
        let hostPaired = expectation(description: "host stored the client")
        server.onPaired = { device in
            XCTAssertEqual(device.id, client.identity.id)
            hostPaired.fulfill()
        }

        let pairing = PairingClient(host: "127.0.0.1", port: port, identity: client.identity, store: client.store)
        let finished = expectation(description: "client finished")
        pairing.onCode = { code, hostName in
            shown = code
            XCTAssertEqual(hostName, "Mac mini")
        }
        pairing.onFinished = { result in
            XCTAssertEqual(try? result.get().id, host.identity.id)
            finished.fulfill()
        }
        pairing.start()
        wait(for: [hostPaired, finished], timeout: 10)

        XCTAssertNotNil(asked)
        let onClient = try XCTUnwrap(client.store.device(id: host.identity.id))
        let onHost = try XCTUnwrap(host.store.device(id: client.identity.id))
        XCTAssertEqual(onClient.key, onHost.key)

        // The pairing key now opens the session port, under the client's id.
        let session = EchoServer()
        defer { session.stop() }
        XCTAssertTrue(session.start([.init(identity: onHost.id, secret: onHost.key)]))
        XCTAssertTrue(echoes(port: session.port, parameters: PaperboatSecurity.parameters(
            keys: [.init(identity: client.identity.id, secret: onClient.key)])))
    }

    func testRefusalOverTCP() throws {
        let client = TestMac("MacBook"), host = TestMac("Mac mini")
        let (server, port) = try startServer(host)
        defer { server.stop() }
        server.onRequest = { $0.answer(false) }
        server.onPaired = { _ in XCTFail("refused, yet paired") }

        let pairing = PairingClient(host: "127.0.0.1", port: port, identity: client.identity, store: client.store)
        let finished = expectation(description: "client finished")
        pairing.onFinished = { result in
            guard case .failure(PairingError.refused) = result else { return XCTFail("\(result)") }
            finished.fulfill()
        }
        pairing.start()
        wait(for: [finished], timeout: 10)
        XCTAssertEqual(client.store.all(), [])
        XCTAssertEqual(host.store.all(), [])
    }

    func testClientGivesUpAndTheHostStopsAsking() throws {
        let client = TestMac("MacBook"), host = TestMac("Mac mini")
        let (server, port) = try startServer(host)
        defer { server.stop() }
        let cancelled = expectation(description: "request cancelled on the host")
        var pending: PairingRequest?
        server.onRequest = { request in
            pending = request
            request.onOver = { cancelled.fulfill() }
        }

        let pairing = PairingClient(host: "127.0.0.1", port: port, identity: client.identity, store: client.store)
        let finished = expectation(description: "client finished")
        pairing.onFinished = { result in
            guard case .failure(PairingError.timedOut) = result else { return XCTFail("\(result)") }
            finished.fulfill()
        }
        pairing.start(timeout: 1)
        wait(for: [finished, cancelled], timeout: 10)
        // A late answer goes nowhere.
        pending?.answer(true)
        XCTAssertEqual(host.store.all(), [])

        // And the port is free for the next request.
        server.onRequest = { $0.answer(false) }
        let again = PairingClient(host: "127.0.0.1", port: port, identity: client.identity, store: client.store)
        let refused = expectation(description: "second request answered")
        again.onFinished = { result in
            if case .failure(PairingError.refused) = result { refused.fulfill() }
        }
        again.start()
        wait(for: [refused], timeout: 10)
    }

    func testAConnectionThatSaysNothingDoesNotKeepOthersOut() throws {
        let client = TestMac("MacBook"), host = TestMac("Mac mini")
        let (server, port) = try startServer(host)
        defer { server.stop() }
        server.onRequest = { $0.answer(true) }

        // What the losing route of a client's connection attempt looks like.
        let idle = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: PairingTransport.parameters())
        let connected = expectation(description: "idle connection up")
        idle.stateUpdateHandler = { if case .ready = $0 { connected.fulfill() } }
        idle.start(queue: .main)
        defer { idle.cancel() }
        wait(for: [connected], timeout: 5)

        let pairing = PairingClient(host: "127.0.0.1", port: port, identity: client.identity, store: client.store)
        let finished = expectation(description: "client finished")
        pairing.onFinished = { result in
            XCTAssertEqual(try? result.get().id, host.identity.id)
            finished.fulfill()
        }
        pairing.start()
        wait(for: [finished], timeout: 10)
        XCTAssertNotNil(host.store.device(id: client.identity.id))
    }

    func testAHostSaysWhoItIsWithoutAskingItsUser() throws {
        let host = TestMac("Mac mini")
        let (server, port) = try startServer(host)
        defer { server.stop() }
        server.onRequest = { _ in XCTFail("asking who a host is must not ask its user") }

        let probe = HostProbe(host: "127.0.0.1", port: port)
        let answered = expectation(description: "identity")
        probe.start { identity in
            XCTAssertEqual(identity, host.identity)
            answered.fulfill()
        }
        wait(for: [answered], timeout: 5)

        // And the port still pairs afterwards.
        let client = TestMac("MacBook")
        server.onRequest = { $0.answer(true) }
        let pairing = PairingClient(host: "127.0.0.1", port: port, identity: client.identity, store: client.store)
        let finished = expectation(description: "client finished")
        pairing.onFinished = { result in
            XCTAssertEqual(try? result.get().id, host.identity.id)
            finished.fulfill()
        }
        pairing.start()
        wait(for: [finished], timeout: 10)
    }

    func testAskingWhoAHostIsDoesNotDisturbAPairingUnderWay() throws {
        let client = TestMac("MacBook"), host = TestMac("Mac mini")
        let (server, port) = try startServer(host)
        defer { server.stop() }
        var pending: PairingRequest?
        let asked = expectation(description: "host asks its user")
        server.onRequest = { pending = $0; asked.fulfill() }

        let pairing = PairingClient(host: "127.0.0.1", port: port, identity: client.identity, store: client.store)
        let finished = expectation(description: "client finished")
        pairing.onFinished = { result in
            XCTAssertEqual(try? result.get().id, host.identity.id)
            finished.fulfill()
        }
        pairing.start()
        wait(for: [asked], timeout: 5)

        let probe = HostProbe(host: "127.0.0.1", port: port)
        let answered = expectation(description: "identity")
        probe.start { identity in
            XCTAssertEqual(identity?.id, host.identity.id)
            answered.fulfill()
        }
        wait(for: [answered], timeout: 5)

        pending?.answer(true)
        wait(for: [finished], timeout: 10)
    }

    func testAnAddressThatIsNoPaperboatHostGivesNoIdentity() throws {
        // What a host from before the question existed does: it hangs up.
        let listener = try NWListener(using: PairingTransport.parameters(), on: .any)
        let ready = expectation(description: "listening")
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        listener.newConnectionHandler = { $0.cancel() }
        listener.start(queue: .main)
        defer { listener.cancel() }
        wait(for: [ready], timeout: 5)

        let probe = HostProbe(host: "127.0.0.1", port: listener.port!.rawValue)
        let answered = expectation(description: "no identity")
        probe.start(timeout: 2) { identity in
            XCTAssertNil(identity)
            answered.fulfill()
        }
        wait(for: [answered], timeout: 5)
    }

    func testAProbeLetGoOfStillAnswers() throws {
        let (server, port) = try startServer(TestMac("Mac mini"))
        defer { server.stop() }
        let answered = expectation(description: "answered")
        var probe: HostProbe? = HostProbe(host: "127.0.0.1", port: port)
        probe?.start { identity in
            XCTAssertNil(identity)
            answered.fulfill()
        }
        probe = nil
        wait(for: [answered], timeout: 5)
    }

    func testNothingButPairingIsAcceptedOnThePairingPort() throws {
        let (server, port) = try startServer(TestMac("Mac mini"))
        defer { server.stop() }
        server.onRequest = { _ in XCTFail("not a pairing request") }
        let nw = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: PairingTransport.parameters())
        let connection = PaperboatConnection(nw, queue: .main)
        let closed = expectation(description: "closed by the host")
        connection.onReady = { connection.send(ClientMessage.listWindows) }
        connection.onClosed = { _ in closed.fulfill() }
        connection.start()
        wait(for: [closed], timeout: 5)
    }
}
