import Foundation
import Testing
@testable import PaperboatTailnet

/// The tailnet Tests/servers/tailnet/run.sh runs on this Mac, as its
/// build/env.json describes it. Nothing here ever reaches another one.
struct TestTailnet: Decodable, Sendable {
    var controlURL: URL
    /// A reusable pre-authentication key.
    var authKey: String
    var user: String
    /// What MagicDNS names end in.
    var domain: String
    /// The stand-in for a Mac.
    var peer: Peer
    var ports: Ports
    /// The headscale command line with its configuration.
    var headscale: [String]

    struct Peer: Decodable, Sendable {
        var hostName: String
        var dnsName: String
        var addresses: [String]
    }

    struct Ports: Decodable, Sendable {
        /// Lead to the mock host's ports on this Mac, when it runs.
        var session: UInt16
        var pairing: UInt16
        /// Sends back what it receives.
        var echo: UInt16
    }

    /// nil while the servers are not running: the tests are skipped then. So
    /// are they without Tailscale's own switch that keeps a node from asking
    /// the router of this Mac's network to open a port: it is read when the
    /// process starts, too early for a test to set it.
    static let running: TestTailnet? = {
        guard ProcessInfo.processInfo.environment["TS_DISABLE_PORTMAPPER"] == "1" else { return nil }
        let file = ProcessInfo.processInfo.environment["PAPERBOAT_TAILNET_ENV"].map(URL.init(fileURLWithPath:))
            ?? URL(fileURLWithPath: #filePath)  // …/Packages/PaperboatTailnet/Tests/PaperboatTailnetTests/TestTailnet.swift
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Tests/servers/tailnet/build/env.json")
        guard let data = try? Data(contentsOf: file),
              let tailnet = try? JSONDecoder().decode(TestTailnet.self, from: data),
              let host = tailnet.controlURL.host, let port = tailnet.controlURL.port else { return nil }
        // The file outlives a crash of the servers; the port does not.
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(descriptor) }
        return Socket.connect(descriptor, host: host, port: UInt16(port)) ? tailnet : nil
    }()

    static let skipped: Comment = "needs Tests/servers/tailnet/run.sh start, and TS_DISABLE_PORTMAPPER=1 swift test"

    /// A folder and a name for one node of one test.
    func node(_ label: String, logged: Bool = false) -> (tailnet: Tailnet, name: String, directory: URL) {
        let name = "pb-\(label)-\(String(UInt32.random(in: 0...0xFFFF), radix: 16))"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("paperboat-tailnet-tests/\(name)")
        let log = ProcessInfo.processInfo.environment["PAPERBOAT_TAILNET_TEST_LOG"] != nil
            ? directory.appendingPathExtension("log") : nil
        return (Tailnet(stateDirectory: directory, hostName: name, controlURL: controlURL, logFile: log), name, directory)
    }

    /// Runs the test server's command line and gives back what it printed.
    @discardableResult
    func headscale(_ arguments: String...) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: headscale[0])
        process.arguments = Array(headscale.dropFirst()) + arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = Pipe()
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw Problem("headscale \(arguments.joined(separator: " ")) failed") }
        return String(decoding: data, as: UTF8.self)
    }

    /// What the control server knows of a node, by the name it was given.
    func registered(_ hostName: String) throws -> Registered? {
        let list = try JSONDecoder().decode([Registered]?.self, from: Data(headscale("nodes", "list", "-o", "json").utf8)) ?? []
        return list.first { $0.name == hostName }
    }

    /// Takes a node off the control server's list when its test is done, so
    /// that the list holds the stand-in Mac and whoever else is testing.
    func forget(_ hostName: String) {
        guard let id = try? registered(hostName)?.id else { return }
        _ = try? headscale("nodes", "delete", "--identifier", String(id), "--force")
    }

    struct Registered: Decodable {
        var id: UInt64
        var name: String
        var online: Bool?
        var expiry: Expiry?

        struct Expiry: Decodable { var seconds: Int64? }

        /// Signed out: the control server has put an end to the node's key.
        var isExpired: Bool {
            guard let seconds = expiry?.seconds, seconds > 0 else { return false }
            return Double(seconds) <= Date().timeIntervalSince1970
        }
    }
}

struct Problem: Error, CustomStringConvertible {
    var description: String
    init(_ description: String) { self.description = description }
}

/// Waits for a state, at most so long; a node that fails ends the wait at once.
func wait<T: Sendable>(for what: String, on tailnet: Tailnet, seconds: Double = 40,
                       _ match: @escaping @Sendable (Tailnet.State) -> T?) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask {
            for await state in tailnet.states {
                if case .failed(let message) = state { throw Problem("the node failed: \(message)") }
                if let value = match(state) { return value }
            }
            throw Problem("the states ended while waiting for \(what)")
        }
        group.addTask {
            try await Task.sleep(for: .seconds(seconds))
            throw Problem("no \(what) after \(seconds) s; the state is \(tailnet.state)")
        }
        defer { group.cancelAll() }
        return try await group.next()!
    }
}

func running(_ tailnet: Tailnet) async throws -> Tailnet.Node {
    try await wait(for: "running", on: tailnet) { state in
        if case .running(let node) = state { return node }
        return nil
    }
}

/// A plain TCP client, as the app's own would be: blocking calls, made off Swift's threads.
enum Client {
    /// Connects to a port on the loopback; nil when nothing listens there.
    static func connect(_ port: UInt16, timeout: Int = 30) -> Int32? {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        Socket.noSignal(descriptor)
        var wait = timeval(tv_sec: timeout, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
        guard Socket.connect(descriptor, host: "127.0.0.1", port: port) else {
            close(descriptor)
            return nil
        }
        return descriptor
    }

    /// Everything the other side sends until it closes; nil on an error or a timeout.
    static func readToEnd(_ descriptor: Int32) -> [UInt8]? {
        var received = [UInt8]()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = read(descriptor, &buffer, buffer.count)
            if count > 0 {
                received.append(contentsOf: buffer[..<count])
            } else if count == 0 {
                return received
            } else if errno != EINTR {
                return nil
            }
        }
    }

    /// Sends the bytes, says it is done sending, and gives back all that came
    /// back until the other side closed: through an echo, the same bytes.
    static func exchange(_ port: UInt16, _ bytes: [UInt8]) async throws -> [UInt8] {
        try await blocking {
            Result {
                guard let descriptor = connect(port) else { throw Problem("nothing listens on \(port)") }
                defer { close(descriptor) }
                let writer = Thread {
                    _ = Socket.writeAll(descriptor, bytes)
                    shutdown(descriptor, SHUT_WR)
                }
                writer.start()
                guard let received = readToEnd(descriptor) else { throw Problem("reading from \(port) failed: \(errno)") }
                return received
            }
        }.get()
    }

    static func randomBytes(_ count: Int) -> [UInt8] {
        var generator = SystemRandomNumberGenerator()
        return (0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) }
    }
}
