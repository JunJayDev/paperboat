import Network
import PaperboatClientKit
import PaperboatKit
import PaperboatWired
import PeerTalkUSB
import XCTest

/// Both ends of the cable in one process: `WiredBridge` reaching `WiredLink`
/// directly at a loopback port, as it does the app in the iOS simulator, and
/// two stand-ins for the host's session and pairing ports.
final class WiredTests: XCTestCase {
    func testGreeting() {
        let greeting = Wired.Greeting(id: UUID().uuidString, name: "Made-up Mac")
        let data = Wired.greeting(greeting)
        XCTAssertEqual(data.last, 0x0A)
        XCTAssertEqual(Wired.greeting(from: data), greeting)
        XCTAssertNil(Wired.greeting(from: data.dropLast()))
        XCTAssertNil(Wired.greeting(from: Data("ferry-psk-v1 {}\n".utf8)))
        XCTAssertNil(Wired.greeting(from: Wired.greeting(Wired.Greeting(id: "not an id", name: "Mac"))))
    }

    func testConnectionsCrossTheCable() throws {
        let session = try Stand(prefix: "session:")
        let pairing = try Stand(prefix: "pairing:")
        waitUntil("the stand-ins listen") { session.port != nil && pairing.port != nil }

        let devicePort = UInt16.random(in: 42000...48000)
        let link = WiredLink(port: devicePort)
        link.start()
        waitUntil("the device's relays listen") { link.sessionPort != nil && link.pairingPort != nil }
        XCTAssertNil(link.host)

        let id = UUID().uuidString
        let bridge = WiredBridge(greeting: Wired.Greeting(id: id, name: "Made-up Mac"),
                                 sessionPort: session.port!, pairingPort: pairing.port!,
                                 route: .direct(address: "127.0.0.1", port: devicePort))
        bridge.start()
        waitUntil("the Mac is at the other end") { link.host != nil }
        XCTAssertEqual(link.host, DiscoveredHost(id: id, name: "Made-up Mac", address: WiredLink.address))

        // Each kind reaches its own port, several at once.
        let first = Exchange(port: link.sessionPort!, sending: Data("one".utf8), expecting: "session:one".count)
        let second = Exchange(port: link.pairingPort!, sending: Data("two".utf8), expecting: "pairing:two".count)
        let third = Exchange(port: link.sessionPort!, sending: Data("three".utf8), expecting: "session:three".count)
        waitUntil("three answers") { first.done && second.done && third.done }
        XCTAssertEqual(String(decoding: first.received, as: UTF8.self), "session:one")
        XCTAssertEqual(String(decoding: second.received, as: UTF8.self), "pairing:two")
        XCTAssertEqual(String(decoding: third.received, as: UTF8.self), "session:three")

        // A large one arrives whole and in order, both ways.
        let bytes = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 % 251) })
        let large = Exchange(port: link.sessionPort!, sending: bytes, expecting: "session:".count + bytes.count)
        waitUntil("3 MB there and back", timeout: 20) { large.done }
        XCTAssertEqual(large.received, Data("session:".utf8) + bytes)

        // Spares are opened again as they are used.
        let later = Exchange(port: link.sessionPort!, sending: Data("four".utf8), expecting: "session:four".count)
        waitUntil("a fifth connection") { later.done }
        XCTAssertEqual(String(decoding: later.received, as: UTF8.self), "session:four")

        // The Mac goes: so does the link's host, once its spares are gone.
        bridge.stop()
        waitUntil("the Mac gone", timeout: 8) { link.host == nil }
        link.stop()
        session.stop()
        pairing.stop()
    }

    func testNoMacNoConnection() throws {
        let link = WiredLink(port: UInt16.random(in: 48001...49151))
        link.start()
        waitUntil("the device's relays listen") { link.sessionPort != nil }
        let lonely = Exchange(port: link.sessionPort!, sending: Data("hello".utf8), expecting: 1)
        waitUntil("given up", timeout: 8) { lonely.ended }
        XCTAssertTrue(lonely.received.isEmpty)
        link.stop()
    }

    /// PeerTalk against this Mac's own usbmuxd, without touching a device:
    /// a connection to one that does not exist is refused as such.
    func testUsbmuxdAnswers() throws {
        try XCTSkipUnless(FileManager.default.fileExists(atPath: "/var/run/usbmuxd"), "no usbmuxd")
        var answer: NSError?
        var answered = false
        PTUSBHub.shared().connect(toDevice: NSNumber(value: 987_654), port: Int32(Paperboat.wiredPort), onStart: { error, channel in
            answer = error as NSError?
            answered = true
            XCTAssertNil(channel)
        }, onEnd: nil)
        waitUntil("usbmuxd's answer") { answered }
        XCTAssertEqual(answer?.domain, PTUSBHubErrorDomain)
        XCTAssertEqual(answer?.code, Int(PTUSBHubErrorBadDevice.rawValue))
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 5, _ condition: @escaping () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertTrue(condition(), "timed out waiting for \(what)")
    }
}

/// Stands for one of the host's ports: says its prefix, then sends back
/// whatever comes.
private final class Stand {
    private let listener: NWListener
    private var connections: [NWConnection] = []
    var port: UInt16? { listener.state == .ready ? listener.port?.rawValue : nil }

    init(prefix: String) throws {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        listener = try NWListener(using: parameters, on: .any)
        listener.newConnectionHandler = { [weak self] connection in
            self?.connections.append(connection)
            connection.start(queue: .main)
            connection.send(content: Data(prefix.utf8), completion: .contentProcessed { _ in })
            Self.echo(connection)
        }
        listener.start(queue: .main)
    }

    private static func echo(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { data, _, complete, error in
            if let data, !data.isEmpty { connection.send(content: data, completion: .contentProcessed { _ in }) }
            if error == nil, !complete { echo(connection) }
        }
    }

    func stop() {
        listener.cancel()
        connections.forEach { $0.cancel() }
    }
}

/// A connection from the app's side to a relay: sends, then reads until
/// `expecting` bytes have come or the connection ends.
private final class Exchange {
    private let connection: NWConnection
    private let expecting: Int
    private(set) var received = Data()
    private(set) var ended = false
    var done: Bool { received.count >= expecting }

    init(port: UInt16, sending: Data, expecting: Int) {
        self.expecting = expecting
        connection = NWConnection(host: NWEndpoint.Host(WiredLink.address), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        connection.start(queue: .main)
        connection.send(content: sending, completion: .contentProcessed { _ in })
        read()
    }

    private func read() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [self] data, _, complete, error in
            if let data { received += data }
            if done { return connection.cancel() }
            if error != nil || complete { ended = true } else { read() }
        }
    }
}
