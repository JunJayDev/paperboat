import CryptoKit
import Network
import XCTest
@testable import PaperboatKit

/// Pairing by typing on the client what the host shows, or its password.
final class TypedPairingTests: XCTestCase {
    private let client = TestMac("Apple Vision Pro")
    private let host = TestMac("Mac mini")

    private func sides(_ typed: PairingResponder.Typed) -> (PairingInitiator, PairingResponder) {
        (PairingInitiator(identity: client.identity, store: client.store, types: true),
         PairingResponder(identity: host.identity, store: host.store, typed: typed))
    }

    /// Types `text`: what the host says to it.
    private func type(_ text: String, _ initiator: PairingInitiator, _ responder: PairingResponder) throws -> PairingMessage {
        let share = try XCTUnwrap(try initiator.enter(text))
        let answer = try XCTUnwrap(try responder.receive(share))
        let proof = try XCTUnwrap(try initiator.receive(answer))
        return try XCTUnwrap(try responder.receive(proof))
    }

    func testTheRightNumberPairs() throws {
        let (initiator, responder) = sides(.number("012345"))
        XCTAssertNil(try initiator.receive(try XCTUnwrap(try responder.receive(initiator.begin()))))
        XCTAssertEqual(initiator.asks, .number)
        XCTAssertEqual(initiator.hostName, "Mac mini")
        XCTAssertNil(initiator.code, "the client does not know the number")
        XCTAssertEqual(responder.code, "012345")
        XCTAssertEqual(responder.clientName, "Apple Vision Pro")

        let result = try type("012 345", initiator, responder)
        XCTAssertEqual(host.store.all(), [])
        XCTAssertNil(try responder.receive(try XCTUnwrap(try initiator.receive(result))))
        let onClient = try XCTUnwrap(client.store.device(id: host.identity.id))
        XCTAssertEqual(onClient.key.count, 32)
        XCTAssertEqual(onClient.key, host.store.device(id: client.identity.id)?.key)
    }

    func testAWrongNumberCanBeTypedAgainTwice() throws {
        let (initiator, responder) = sides(.number("111111"))
        var tries: [Bool] = []
        responder.onTry = { tries.append($0) }
        _ = try initiator.receive(try XCTUnwrap(try responder.receive(initiator.begin())))
        for left in [2, 1] {
            let answer = try type("222222", initiator, responder)
            XCTAssertEqual(answer, .wrong(left: left))
            XCTAssertNil(try initiator.receive(answer))
            XCTAssertEqual(initiator.triesLeft, left)
        }
        _ = try responder.receive(try XCTUnwrap(try initiator.receive(try type("111111", initiator, responder))))
        XCTAssertEqual(tries, [false, false, true])
        XCTAssertNotNil(host.store.device(id: client.identity.id))
    }

    func testThreeWrongNumbersEndIt() throws {
        let (initiator, responder) = sides(.number("111111"))
        _ = try initiator.receive(try XCTUnwrap(try responder.receive(initiator.begin())))
        for _ in 0..<2 { _ = try initiator.receive(try type("222222", initiator, responder)) }
        let last = try type("222222", initiator, responder)
        XCTAssertEqual(last, .wrong(left: 0))
        XCTAssertTrue(responder.isOver)
        assertPairingError(.wrongCode) { try initiator.receive(last) }
        XCTAssertNil(try initiator.enter("111111"))
        assertPairingError(.unexpected) { try responder.receive(.share(Data(count: 32))) }
        XCTAssertEqual(client.store.all() + host.store.all(), [])
    }

    func testThePassword() throws {
        // Written with a combining accent on one side; a space a keyboard added.
        let kept = PairingPassword.secret("cafe\u{301} 42", hostID: host.identity.id)
        XCTAssertNotEqual(kept, PairingPassword.secret("café 42", hostID: client.identity.id))
        let (initiator, responder) = sides(.password(kept))
        _ = try initiator.receive(try XCTUnwrap(try responder.receive(initiator.begin())))
        XCTAssertEqual(initiator.asks, .password)
        XCTAssertNil(responder.code, "nothing to show on the host")
        XCTAssertEqual(try type("café 43", initiator, responder), .wrong(left: 2))
    }

    func testThePasswordPairsWhateverWayItWasTyped() throws {
        let kept = PairingPassword.secret("cafe\u{301} 42", hostID: host.identity.id)
        let (initiator, responder) = sides(.password(kept))
        _ = try initiator.receive(try XCTUnwrap(try responder.receive(initiator.begin())))
        _ = try responder.receive(try XCTUnwrap(try initiator.receive(try type("café 42 ", initiator, responder))))
        XCTAssertEqual(client.store.device(id: host.identity.id)?.key, host.store.device(id: client.identity.id)?.key)
        XCTAssertNotNil(responder.paired)
    }

    func testThePasswordIsKeptForThisUserOnlyAndNotAsItIs() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        XCTAssertNil(PairingPassword.kept(in: directory))
        assertPairingError(.wrongCode) { try PairingPassword.set(" 12345 ", hostID: "host", in: directory) }
        try PairingPassword.set("open sesame", hostID: "host", in: directory)
        XCTAssertEqual(PairingPassword.kept(in: directory), PairingPassword.secret("open sesame", hostID: "host"))
        let file = directory.appendingPathComponent("pairing-password.json")
        XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains("sesame"))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
        guard case .password = PairingServer.usual(password: PairingPassword.kept(in: directory)) else { return XCTFail("asks for a number") }
        try PairingPassword.set(nil, hostID: "host", in: directory)
        XCTAssertNil(PairingPassword.kept(in: directory))
        guard case .number(let number) = PairingServer.usual(password: nil) else { return XCTFail("asks for a password") }
        XCTAssertEqual(number.count, 6)
    }

    /// Someone in the middle who passes everything on but one thing changed:
    /// the right number no longer fits.
    func testWhateverIsChangedOnTheWayTheNumberNoLongerFits() throws {
        let changes: [(String, (PairingMessage) -> PairingMessage)] = [
            ("the client's name", { if case .begin(let id, _, let c, let t) = $0 { .begin(deviceID: id, name: "Phone", commitment: c, types: t) } else { $0 } }),
            ("the client's id", { if case .begin(_, let n, let c, let t) = $0 { .begin(deviceID: UUID().uuidString, name: n, commitment: c, types: t) } else { $0 } }),
            ("the host's name", { if case .hostKey(let id, _, let k, let a) = $0 { .hostKey(deviceID: id, name: "Other", publicKey: k, asks: a) } else { $0 } }),
            ("what is asked for", { if case .hostKey(let id, let n, let k, _) = $0 { .hostKey(deviceID: id, name: n, publicKey: k, asks: .password) } else { $0 } }),
            ("the shares", { if case .share = $0 { .share(Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation) } else { $0 } }),
        ]
        for (what, change) in changes {
            let (initiator, responder) = sides(.number("123456"))
            _ = try initiator.receive(change(try XCTUnwrap(try responder.receive(change(initiator.begin())))))
            let share = change(try XCTUnwrap(try initiator.enter("123456")))
            let proof = try XCTUnwrap(try initiator.receive(change(try XCTUnwrap(try responder.receive(share)))))
            XCTAssertEqual(try responder.receive(proof), .wrong(left: 2), what)
        }
        XCTAssertEqual(client.store.all() + host.store.all(), [])
    }

    func testAHostThatDoesNotKnowTheNumberIsNotBelieved() throws {
        let (initiator, responder) = sides(.number("123456"))
        _ = try initiator.receive(try XCTUnwrap(try responder.receive(initiator.begin())))
        let share = try XCTUnwrap(try initiator.enter("123456"))
        _ = try initiator.receive(try XCTUnwrap(try responder.receive(share)))
        assertPairingError(.confirmationMismatch) { try initiator.receive(.result(accepted: true, confirm: Data(count: 32))) }
        XCTAssertEqual(client.store.all(), [])
    }

    /// Either side from before numbers were typed: both show the number of
    /// the key agreement and the host's user allows it, as before.
    func testWithAnOlderDeviceTheNumbersAreCompared() throws {
        let pairs = [(PairingInitiator(identity: client.identity, store: client.store),
                      PairingResponder(identity: host.identity, store: host.store, typed: .number("123456"))),
                     (PairingInitiator(identity: client.identity, store: client.store, types: true),
                      PairingResponder(identity: host.identity, store: host.store))]
        for (initiator, responder) in pairs {
            _ = try responder.receive(try XCTUnwrap(try initiator.receive(try XCTUnwrap(try responder.receive(initiator.begin())))))
            XCTAssertNil(initiator.asks)
            XCTAssertNotNil(initiator.code)
            XCTAssertEqual(initiator.code, responder.code)
            _ = try responder.receive(try XCTUnwrap(try initiator.receive(try XCTUnwrap(responder.answer(accept: true)))))
            XCTAssertNotNil(responder.paired)
        }
    }

    /// What older ones send is read, and what they are sent has nothing new.
    func testMessagesOfOlderDevices() throws {
        let begin = #"{"begin":{"deviceID":"a","name":"b","commitment":"AA=="}}"#
        XCTAssertEqual(try JSONDecoder().decode(PairingMessage.self, from: Data(begin.utf8)),
                       .begin(deviceID: "a", name: "b", commitment: Data([0])))
        let sent = try JSONEncoder().encode(PairingMessage.hostKey(deviceID: "a", name: "b", publicKey: Data()))
        XCTAssertFalse(String(decoding: sent, as: UTF8.self).contains("asks"))
    }

    func testWaitsGrowWithWrongTries() {
        var limit = PairingLimit()
        let now = Date()
        for _ in 1..<PairingLimit.free { limit.wrong(at: now) }
        XCTAssertNil(limit.wait(at: now))
        limit.wrong(at: now)
        XCTAssertEqual(limit.wait(at: now), 60)
        XCTAssertNil(limit.wait(at: now.addingTimeInterval(61)))
        limit.wrong(at: now)
        XCTAssertEqual(limit.wait(at: now), 120)
        for _ in 0..<20 { limit.wrong(at: now) }
        XCTAssertEqual(limit.wait(at: now), 3600)
        limit.right()
        XCTAssertNil(limit.wait(at: now))
    }

    // MARK: Over the network

    private func server(_ typed: PairingResponder.Typed) throws -> (PairingServer, UInt16) {
        let server = try PairingServer(identity: host.identity, store: host.store, port: 0)
        server.typed = { typed }
        var port: UInt16 = 0
        let ready = expectation(description: "ready")
        server.onReady = { port = $0; ready.fulfill() }
        server.start()
        wait(for: [ready], timeout: 5)
        return (server, port)
    }

    /// Pairs, typing these one after the other.
    private func pair(port: UInt16, typing texts: [String]) -> Result<PairedDevice, Error>? {
        let pairing = PairingClient(host: "127.0.0.1", port: port, identity: client.identity, store: client.store)
        var texts = texts
        let finished = expectation(description: "finished")
        var outcome: Result<PairedDevice, Error>?
        pairing.onCode = { _, _ in XCTFail("nothing to compare") }
        pairing.onAsk = { [weak pairing] _, name, _ in
            XCTAssertEqual(name, "Mac mini")
            if !texts.isEmpty { pairing?.enter(texts.removeFirst()) }
        }
        pairing.onFinished = { outcome = $0; finished.fulfill() }
        pairing.start()
        wait(for: [finished], timeout: 10)
        return outcome
    }

    func testOverTheNetworkTheNumberGoesFromTheHostsScreenOnceTyped() throws {
        let (server, port) = try server(.number("654321"))
        defer { server.stop() }
        let shown = expectation(description: "shown"), gone = expectation(description: "taken down")
        let paired = expectation(description: "host paired")
        server.onRequest = { request in
            XCTAssertTrue(request.isTyped)
            XCTAssertEqual(request.code, "654321")
            request.onOver = { gone.fulfill() }
            shown.fulfill()
        }
        server.onPaired = { _ in paired.fulfill() }
        let outcome = pair(port: port, typing: ["123456", "654321"])
        wait(for: [shown, gone, paired], timeout: 5)
        XCTAssertEqual(try outcome?.get().key, host.store.device(id: client.identity.id)?.key)
    }

    func testOverTheNetworkAPasswordAsksNobodyAtTheHost() throws {
        let (server, port) = try server(.password(PairingPassword.secret("open sesame", hostID: host.identity.id)))
        defer { server.stop() }
        server.onRequest = { _ in XCTFail("nobody is asked") }
        XCTAssertNotNil(try pair(port: port, typing: ["open sesame"])?.get())
    }

    func testOverTheNetworkGuessingIsStopped() throws {
        let (server, port) = try server(.number("654321"))
        defer { server.stop() }
        for _ in 0..<2 {
            guard case .failure(PairingError.wrongCode)? = pair(port: port, typing: ["1", "2", "3"]) else { return XCTFail("not refused") }
            // The host hears that the client hung up.
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        }
        guard case .failure(PairingError.tooManyTries(let seconds))? = pair(port: port, typing: ["654321"]) else { return XCTFail("still taken") }
        XCTAssertTrue((55...60).contains(seconds))
        XCTAssertEqual(host.store.all(), [])
    }

    func testOverTheNetworkTheHostsUserCanRefuse() throws {
        let (server, port) = try server(.number("654321"))
        defer { server.stop() }
        server.onRequest = { $0.answer(false) }
        guard case .failure(PairingError.refused)? = pair(port: port, typing: []) else { return XCTFail("not refused") }
    }
}
