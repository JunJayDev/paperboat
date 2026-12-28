import Foundation
import Synchronization
import Testing
@testable import PaperboatTailnet

/// A node of this package on the local test tailnet, beside the stand-in Mac.
@Suite(.serialized, .enabled(if: TestTailnet.running != nil, TestTailnet.skipped))
struct TailnetTests {
    let local = TestTailnet.running!

    /// Signs in with a key, sees the Mac, and reaches its ports through forwards.
    @Test(.timeLimit(.minutes(3)))
    func keyPeersAndForwards() async throws {
        let (tailnet, name, _) = local.node("key")
        #expect(tailnet.state == .stopped)
        await #expect(throws: TailnetError.notStarted) { try await tailnet.peers() }

        await tailnet.start(authKey: local.authKey)
        let node = try await running(tailnet)
        #expect(node.name == name)
        #expect(node.dnsName == "\(name).\(local.domain)")
        #expect(node.addresses.count == 2)
        #expect(node.addresses.first?.hasPrefix("100.64.") == true)
        #expect(try local.registered(name)?.online == true)

        // The stand-in Mac is among the peers, with everything the app shows of it.
        let mac = try #require(try await tailnet.peers().first { $0.name == local.peer.hostName })
        #expect(mac.dnsName == local.peer.dnsName)
        #expect(mac.addresses == local.peer.addresses)
        #expect(mac.isOnline)
        #expect(mac.operatingSystem == "macOS")

        // Its echo port, by every way of naming the Mac: the same bytes come back.
        // The very first connection of a node that has only just joined is not
        // kept waiting by a lost first packet (WireGuard's five seconds).
        let clock = ContinuousClock()
        let joined = clock.now
        for host in [mac.dnsName, mac.name, mac.addresses[0], mac.addresses[1], mac.dnsName.uppercased() + "."] {
            let forward = try await tailnet.forward(host: host, port: local.ports.echo)
            let sent = Client.randomBytes(300_000)
            let back = try await Client.exchange(forward.localPort, sent)
            #expect(back == sent, "through \(host)")
            forward.close()
        }
        #expect(clock.now - joined < .seconds(4))

        // Several connections at once through one forward, each with bytes of its own.
        let forward = try await tailnet.forward(host: mac.name, port: local.ports.echo)
        try await withThrowingTaskGroup(of: Bool.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    let sent = Client.randomBytes(1_000_000)
                    return try await Client.exchange(forward.localPort, sent) == sent
                }
            }
            for try await same in group { #expect(same) }
        }

        // A port nobody listens on, on the Mac: the connection is taken and closed without a byte.
        let nowhere = try await tailnet.forward(host: mac.name, port: 9)
        #expect(try await Client.exchange(nowhere.localPort, []) == [])

        // Closing a forward ends its connections and its listener.
        let open = try #require(Client.connect(forward.localPort))
        defer { close(open) }
        #expect(Socket.writeAll(open, [42]))
        var byte: UInt8 = 0
        #expect(read(open, &byte, 1) == 1 && byte == 42)
        forward.close()
        #expect(forward.isClosed)
        #expect(await blocking { Client.readToEnd(open) } == [])
        try await Task.sleep(for: .milliseconds(200))
        #expect(Client.connect(forward.localPort) == nil)

        // Stopped, the node keeps who it is: it comes back without a key.
        await tailnet.stop()
        #expect(tailnet.state == .stopped)
        #expect(nowhere.isClosed)
        await #expect(throws: TailnetError.notStarted) { try await tailnet.forward(host: mac.name, port: local.ports.echo) }
        await tailnet.start()
        #expect(try await running(tailnet).addresses == node.addresses)
        // Nor is the first connection after coming back, when the Mac still
        // has the node's earlier whereabouts.
        let back = clock.now
        let again = try await tailnet.forward(host: mac.name, port: local.ports.echo)
        #expect(try await Client.exchange(again.localPort, [7, 7, 7]) == [7, 7, 7])
        #expect(clock.now - back < .seconds(4))

        // Signed out, the control server knows, and the next start asks to sign in.
        await tailnet.signOut()
        #expect(tailnet.state == .stopped)
        #expect(again.isClosed)
        #expect(try local.registered(name).map(\.isExpired) ?? true)
        await tailnet.start()
        _ = try await wait(for: "an address to sign in at", on: tailnet) { state in
            if case .needsSignIn(let address) = state { return address }
            return nil
        }
        await tailnet.stop()
        local.forget(name)
    }

    /// Signs in the way a person does: the node shows an address, someone
    /// approves the device there, and it is on the tailnet.
    @Test(.timeLimit(.minutes(3)))
    func signInByAddress() async throws {
        let (tailnet, name, _) = local.node("web")
        await tailnet.start()
        let address = try await wait(for: "an address to sign in at", on: tailnet) { state in
            if case .needsSignIn(let address) = state { return address }
            return nil
        }
        #expect(address.absoluteString.hasPrefix(local.controlURL.absoluteString))
        #expect(try local.registered(name) == nil)

        // What the page at that address tells the tailnet's admin to run.
        try local.headscale("auth", "register", "--auth-id", address.lastPathComponent, "--user", local.user)
        let node = try await running(tailnet)
        #expect(node.name == name)
        #expect(try local.registered(name)?.online == true)

        let forward = try await tailnet.forward(host: local.peer.dnsName, port: local.ports.echo)
        let sent = Client.randomBytes(100_000)
        #expect(try await Client.exchange(forward.localPort, sent) == sent)

        await tailnet.signOut()
        #expect(tailnet.state == .stopped)
        #expect(try local.registered(name).map(\.isExpired) ?? true)

        // Signing out again, with no node running and nobody signed in, is quiet.
        await tailnet.signOut()
        #expect(tailnet.state == .stopped)
        local.forget(name)
    }

    /// A Mac that shares its windows, as Paperboat Host is on the tailnet: its
    /// port there leads to a server on its loopback, which is told of each
    /// connection before it gets it, and to nothing else.
    @Test(.timeLimit(.minutes(3)))
    func inlet() async throws {
        let server = try Echo()
        let (host, hostName, _) = local.node("host")
        let (device, deviceName, _) = local.node("device")
        await #expect(throws: TailnetError.notStarted) { try await host.listen(port: 7420, to: server.port) }
        await host.start(authKey: local.authKey)
        let seen = Seen()
        let inlet = try await host.listen(port: 7420, to: server.port, opens: seen.opened, closes: seen.closed)
        #expect(inlet.port == 7420 && inlet.localPort == server.port && !inlet.isClosed)
        // The same port twice is refused.
        await #expect(throws: TailnetError.self) { try await host.listen(port: 7420, to: server.port) }
        // One that leads to a port nobody listens on.
        let nowhere = try await host.listen(port: 7421, to: 9)

        await device.start(authKey: local.authKey)
        let hostNode = try await running(host), deviceNode = try await running(device)
        let forward = try await device.forward(host: hostNode.dnsName, port: 7420)
        try await withThrowingTaskGroup(of: Bool.self) { group in
            for _ in 0..<4 {
                group.addTask {
                    let sent = Client.randomBytes(1_000_000)
                    return try await Client.exchange(forward.localPort, sent) == sent
                }
            }
            for try await same in group { #expect(same) }
        }
        // Each was announced with the port the server saw it come from, by the
        // device's address on the tailnet, and its end was told as well.
        #expect(seen.all.count == 4)
        #expect(Set(seen.all.map(\.sourcePort)) == Set(server.sources))
        #expect(seen.all.allSatisfy { deviceNode.addresses.contains($0.address ?? "") }, "\(seen.all)")
        try await Task.sleep(for: .milliseconds(300))
        #expect(seen.open.isEmpty)

        // Nobody listens there, or nothing is opened there at all, though this
        // Mac itself listens on that port: closed without a byte.
        let toNowhere = try await device.forward(host: hostNode.name, port: nowhere.port)
        #expect(try await Client.exchange(toNowhere.localPort, []) == [])
        let toServer = try await device.forward(host: hostNode.name, port: server.port)
        #expect(try await Client.exchange(toServer.localPort, []) == [])
        #expect(server.sources.count == 4)

        // Closing it ends the connection that is open, and frees the port.
        let open = try #require(Client.connect(forward.localPort))
        defer { close(open) }
        #expect(Socket.writeAll(open, [42]))
        var byte: UInt8 = 0
        #expect(read(open, &byte, 1) == 1 && byte == 42)
        inlet.close()
        #expect(inlet.isClosed)
        #expect(await blocking { Client.readToEnd(open) } == [])
        try await Task.sleep(for: .milliseconds(300))
        let second = try await host.listen(port: 7420, to: server.port)
        #expect(try await Client.exchange(forward.localPort, [1, 2, 3]) == [1, 2, 3])

        // Stopped, the node takes its ports along; started again, they are opened again.
        await host.stop()
        #expect(second.isClosed && nowhere.isClosed)
        await host.start()
        #expect(try await running(host).addresses == hostNode.addresses)
        _ = try await host.listen(port: 7420, to: server.port)
        #expect(try await Client.exchange(forward.localPort, [4, 5, 6]) == [4, 5, 6])

        await device.signOut()
        await host.signOut()
        local.forget(deviceName)
        local.forget(hostName)
    }

    /// Two followers of the states both see every step, in order.
    @Test(.timeLimit(.minutes(2)))
    func statesReachEveryFollower() async throws {
        let (tailnet, name, _) = local.node("states")
        let first = Task { await Self.steps(of: tailnet) }
        let second = Task { await Self.steps(of: tailnet) }
        try await Task.sleep(for: .milliseconds(100))
        await tailnet.start(authKey: local.authKey)
        _ = try await running(tailnet)
        await tailnet.signOut()
        for steps in [await first.value, await second.value] {
            #expect(steps == ["stopped", "signingIn", "running", "stopped"])
        }
        local.forget(name)
    }

    /// The states up to the second "stopped", by name.
    private static func steps(of tailnet: Tailnet) async -> [String] {
        var steps = [String]()
        for await state in tailnet.states {
            switch state {
            case .stopped: steps.append("stopped")
            case .signingIn: steps.append("signingIn")
            case .needsSignIn: steps.append("needsSignIn")
            case .needsApproval: steps.append("needsApproval")
            case .running: steps.append("running")
            case .failed: steps.append("failed")
            }
            if steps.count > 1, steps.last == "stopped" { break }
        }
        return steps
    }
}

/// What needs no tailnet.
struct ForwardAddressTests {
    @Test func addresses() {
        #expect(Tailnet.Forward.address(host: "mac-mini", port: 7420) == "mac-mini:7420")
        #expect(Tailnet.Forward.address(host: " Mac-Mini.example.ts.net. ", port: 7421) == "Mac-Mini.example.ts.net:7421")
        #expect(Tailnet.Forward.address(host: "100.64.0.2", port: 7420) == "100.64.0.2:7420")
        #expect(Tailnet.Forward.address(host: "fd7a:115c:a1e0::2", port: 7420) == "[fd7a:115c:a1e0::2]:7420")
        #expect(Tailnet.Forward.address(host: "[fd7a:115c:a1e0::2]", port: 7420) == "[fd7a:115c:a1e0::2]:7420")
    }

    @Test func statusBecomesStates() throws {
        func state(_ json: String) throws -> Tailnet.State {
            try JSONDecoder().decode(Status.self, from: Data(json.utf8)).state
        }
        #expect(try state(#"{"BackendState":"NoState","AuthURL":"","Self":null,"Peer":null,"User":null}"#) == .signingIn)
        #expect(try state(#"{"BackendState":"NeedsLogin","AuthURL":""}"#) == .signingIn)
        #expect(try state(#"{"BackendState":"NeedsLogin","AuthURL":"https://login.tailscale.com/a/1"}"#)
            == .needsSignIn(URL(string: "https://login.tailscale.com/a/1")!))
        #expect(try state(#"{"BackendState":"NeedsMachineAuth"}"#) == .needsApproval)
        #expect(try state(#"{"BackendState":"Starting"}"#) == .signingIn)
        let running = #"""
            {"BackendState":"Running","Self":{"ID":"n1","HostName":"Ada's iPhone","DNSName":"paperboat-on-iphone.example.ts.net.",
            "OS":"iOS","UserID":7,"TailscaleIPs":["100.64.0.3","fd7a:115c:a1e0::3"],"Online":true},
            "User":{"7":{"LoginName":"ada@example.com"}},"CurrentTailnet":{"Name":"example.com"},
            "Peer":{"nodekey:b":{"ID":"n2","HostName":"Mac mini","DNSName":"mac-mini.example.ts.net.","OS":"macOS",
            "TailscaleIPs":["100.64.0.2"],"Online":true},
            "nodekey:a":{"ID":"n3","HostName":"box","DNSName":"","OS":"","TailscaleIPs":null,"Online":false}}}
            """#
        #expect(try state(running) == .running(Tailnet.Node(
            name: "paperboat-on-iphone", dnsName: "paperboat-on-iphone.example.ts.net",
            addresses: ["100.64.0.3", "fd7a:115c:a1e0::3"], account: "ada@example.com", tailnet: "example.com")))
        let status = try JSONDecoder().decode(Status.self, from: Data(running.utf8))
        #expect(status.address(of: "mac-mini") == "100.64.0.2")
        #expect(status.address(of: " MAC-mini.Example.ts.net. ") == "100.64.0.2")
        #expect(status.address(of: "100.64.0.2") == "100.64.0.2")
        #expect(status.address(of: "box") == nil)
        #expect(status.address(of: "paperboat-on-iphone") == nil)
        #expect(status.address(of: "") == nil)
        let peers = status.peerList
        #expect(peers == [
            Tailnet.Peer(id: "n3", name: "box", hostName: "box", dnsName: "", addresses: [], isOnline: false, operatingSystem: nil),
            Tailnet.Peer(id: "n2", name: "mac-mini", hostName: "Mac mini", dnsName: "mac-mini.example.ts.net",
                         addresses: ["100.64.0.2"], isOnline: true, operatingSystem: "macOS"),
        ])
    }
}

/// What an inlet told of.
private final class Seen: Sendable {
    private let lists = Mutex<(all: [Tailnet.Inlet.Arrival], open: [Tailnet.Inlet.Arrival])>(([], []))
    var all: [Tailnet.Inlet.Arrival] { lists.withLock { $0.all } }
    var open: [Tailnet.Inlet.Arrival] { lists.withLock { $0.open } }
    @Sendable func opened(_ arrival: Tailnet.Inlet.Arrival) { lists.withLock { $0.all.append(arrival); $0.open.append(arrival) } }
    @Sendable func closed(_ arrival: Tailnet.Inlet.Arrival) { lists.withLock { $0.open.removeAll { $0 == arrival } } }
}

/// A server on this Mac's loopback that sends back what it receives and
/// remembers which ports its connections came from.
private final class Echo: Sendable {
    let port: UInt16
    private let listener: Int32
    private let seen = Mutex<[UInt16]>([])
    var sources: [UInt16] { seen.withLock { $0 } }

    init() throws {
        listener = socket(AF_INET, SOCK_STREAM, 0)
        var address = Socket.loopbackAddress(port: 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let listener = listener
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, length) == 0 && listen(listener, 16) == 0 && getsockname(listener, $0, &length) == 0
            }
        }
        guard bound else { throw Problem("no port for the echo server: \(errno)") }
        port = UInt16(bigEndian: address.sin_port)
        Thread.detachNewThread { [self] in serve() }
    }

    private func serve() {
        while true {
            var from = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let client = withUnsafeMutablePointer(to: &from) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(listener, $0, &length) }
            }
            guard client >= 0 else { return }
            seen.withLock { $0.append(UInt16(bigEndian: from.sin_port)) }
            Socket.noSignal(client)
            Thread.detachNewThread {
                var buffer = [UInt8](repeating: 0, count: 64 * 1024)
                while true {
                    let count = read(client, &buffer, buffer.count)
                    guard count > 0, Socket.writeAll(client, Array(buffer[..<count])) else { break }
                }
                close(client)
            }
        }
    }
}
