import Foundation
import Synchronization

extension Tailnet {
    /// A port on this device's loopback that leads to a port of a device on
    /// the tailnet: connect to 127.0.0.1:`localPort` and the bytes go to
    /// `host`:`port` and back, unchanged. Made by `Tailnet.forward(host:port:)`.
    ///
    /// Every connection accepted is one connection of its own through the
    /// tailnet; any number can be open at once. A connection whose other side
    /// cannot be reached is closed without a byte. The first connection waits
    /// until the device has shown that it knows this node, three seconds at
    /// most (see `FirstContact`).
    ///
    /// It listens until `close()`, or until the node it belongs to stops or
    /// signs out.
    public final class Forward: Sendable {
        /// The device on the tailnet, as it was given.
        public let host: String
        /// The port on that device.
        public let port: UInt16
        /// The port on 127.0.0.1 to connect to.
        public let localPort: UInt16

        private let engine: Engine
        private let target: String
        private let isRunning: @Sendable () -> Bool
        private let firstContact: FirstContact
        private let queue: DispatchQueue
        private let shared: Mutex<Shared>

        private struct Shared {
            var closed = false
            var source: (any DispatchSourceRead)?
            var pipes: [Int: Pipe] = [:]
            var next = 0
        }

        init(engine: Engine, host: String, port: UInt16, isRunning: @escaping @Sendable () -> Bool) throws {
            self.engine = engine
            self.host = host
            self.port = port
            self.isRunning = isRunning
            firstContact = FirstContact(engine: engine, host: host)
            target = Self.address(host: host, port: port)
            queue = DispatchQueue(label: "paperboat.tailnet.forward.\(port)")

            let listener = socket(AF_INET, SOCK_STREAM, 0)
            guard listener >= 0 else { throw TailnetError.listener(errno) }
            var address = Socket.loopbackAddress(port: 0)
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let bound = withUnsafeMutablePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(listener, $0, length) == 0 && Darwin.listen(listener, 16) == 0 && getsockname(listener, $0, &length) == 0
                }
            }
            guard bound, fcntl(listener, F_SETFL, O_NONBLOCK) == 0 else {
                let code = errno
                Darwin.close(listener)
                throw TailnetError.listener(code)
            }
            _ = fcntl(listener, F_SETFD, FD_CLOEXEC)
            localPort = UInt16(bigEndian: address.sin_port)

            // The listener belongs to the source: cancelling it closes the socket,
            // after the last handler that could still be using it.
            let source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: queue)
            source.setCancelHandler { Darwin.close(listener) }
            shared = Mutex(Shared(source: source))
            source.setEventHandler { [weak self] in self?.accept(from: listener) }
            source.resume()
        }

        deinit {
            close()
        }

        /// Whether `close()` was called or the node stopped.
        public var isClosed: Bool {
            shared.withLock { $0.closed }
        }

        /// Stops listening and ends the connections that are open. Safe to call again.
        public func close() {
            let (source, pipes) = shared.withLock { shared -> ((any DispatchSourceRead)?, [Pipe]) in
                shared.closed = true
                defer { shared.source = nil; shared.pipes = [:] }
                return (shared.source, Array(shared.pipes.values))
            }
            source?.cancel()
            for pipe in pipes { pipe.cancel() }
        }

        /// "mac-mini:7420", "100.64.0.2:7420", "[fd7a::2]:7420".
        static func address(host: String, port: UInt16) -> String {
            var host = host.trimmingCharacters(in: .whitespaces)
            if host.hasSuffix(".") { host.removeLast() }
            if host.contains(":"), !host.hasPrefix("[") { host = "[\(host)]" }
            return "\(host):\(port)"
        }

        /// Takes every connection that is waiting.
        private func accept(from listener: Int32) {
            while true {
                let client = Darwin.accept(listener, nil, nil)
                if client < 0 {
                    if errno == EINTR || errno == ECONNABORTED { continue }
                    return
                }
                // An accepted socket inherits the listener's non-blocking mode; the pipe blocks.
                _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) & ~O_NONBLOCK)
                _ = fcntl(client, F_SETFD, FD_CLOEXEC)
                Socket.noSignal(client)
                Socket.noDelay(client)

                let pipe = Pipe(client)
                let number = shared.withLock { shared -> Int? in
                    guard !shared.closed else { return nil }
                    shared.next += 1
                    shared.pipes[shared.next] = pipe
                    return shared.next
                }
                guard let number else {
                    Darwin.close(client)
                    return
                }
                pipe.run { [engine, target, isRunning, firstContact] in
                    // A node that is not running would keep the dial waiting until it is.
                    guard isRunning() else { return nil }
                    firstContact.make()
                    guard let remote = engine.dial(target) else { return nil }
                    Socket.noSignal(remote)
                    // Room for a burst of the Mac's pictures between the Go side and this one.
                    Socket.set(remote, SO_RCVBUF, 512 * 1024)
                    return remote
                } finished: { [weak self] in
                    self?.shared.withLock { _ = $0.pipes.removeValue(forKey: number) }
                }
            }
        }
    }
}

/// The first packets to a device are easily lost when this node has only just
/// started: until the device hears from the control server where this node now
/// is, it ignores them or answers to where the node was before, and WireGuard
/// lets five seconds pass before it tries again. So before a forward's first
/// connection the device is pinged with Tailscale's own ping, which a device
/// answers only once it knows this node as it now is, until it answers; for
/// three seconds at most, after which the connection is tried all the same.
/// With a node that has been running for a while the answer comes at once.
private final class FirstContact: Sendable {
    private let engine: Engine
    private let host: String
    private let made = Mutex(false)

    init(engine: Engine, host: String) {
        self.engine = engine
        self.host = host
    }

    /// Returns when the device has answered or the time is up. Connections
    /// that arrive in the meantime wait here for the same answer.
    func make() {
        made.withLock { made in
            guard !made else { return }
            made = true
            // Not a device of the tailnet (or not by this name): nothing to ping.
            guard let address = try? engine.status().address(of: host) else { return }
            let clock = ContinuousClock()
            let end = clock.now + .seconds(3)
            while clock.now < end {
                switch LocalAPI.ping(engine, address: address, milliseconds: 500) {
                case .answered, .unavailable: return
                case .silent: continue
                case .refused: usleep(150_000)
                }
            }
        }
    }
}
