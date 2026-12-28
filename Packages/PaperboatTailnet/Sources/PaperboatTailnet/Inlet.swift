import Foundation
import Synchronization

extension Tailnet {
    /// The other direction of a `Forward`: a port of this device on the
    /// tailnet that leads to a port on its loopback, so that a server here
    /// that listens there is reached from the tailnet. Made by
    /// `Tailnet.listen(port:to:)`.
    ///
    /// Every connection taken is one connection of its own to the loopback;
    /// one that nobody takes there is closed without a byte. Nothing but the
    /// ports listened on is reachable: the node hands nothing else to the
    /// device it runs on.
    ///
    /// It listens until `close()`, or until the node it belongs to stops or
    /// signs out.
    public final class Inlet: Sendable {
        /// The port on the tailnet.
        public let port: UInt16
        /// The port on 127.0.0.1 it leads to.
        public let localPort: UInt16

        /// A connection from the tailnet, as the server on the loopback sees it.
        public struct Arrival: Sendable, Equatable {
            /// The port on 127.0.0.1 it comes from, as long as it lasts.
            public let sourcePort: UInt16
            /// The device's address on the tailnet.
            public let address: String?
        }

        private let engine: Engine
        private let listener: Int32
        private let opens: @Sendable (Arrival) -> Void
        private let closes: @Sendable (Arrival) -> Void
        private let queue: DispatchQueue
        private let shared: Mutex<Shared>

        private struct Shared {
            var closed = false
            var source: (any DispatchSourceRead)?
            var pipes: [Int: Pipe] = [:]
            var next = 0
        }

        init(engine: Engine, listener: Int32, port: UInt16, localPort: UInt16,
             opens: @escaping @Sendable (Arrival) -> Void, closes: @escaping @Sendable (Arrival) -> Void) {
            self.engine = engine
            self.listener = listener
            self.port = port
            self.localPort = localPort
            self.opens = opens
            self.closes = closes
            queue = DispatchQueue(label: "paperboat.tailnet.inlet.\(port)")
            // The listener belongs to the source: cancelling it closes the
            // descriptor, which is how the node learns that it is done with.
            let source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: queue)
            source.setCancelHandler { [listener] in Darwin.close(listener) }
            shared = Mutex(Shared(source: source))
            source.setEventHandler { [weak self] in self?.accept() }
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

        /// There is a connection to take, or the node has gone.
        private func accept() {
            guard !isClosed else { return }
            guard let arrived = engine.accept(listener) else { return close() }
            let connection = arrived.connection
            Socket.noSignal(connection)
            let pipe = Pipe(connection)
            let number = shared.withLock { shared -> Int? in
                guard !shared.closed else { return nil }
                shared.next += 1
                shared.pipes[shared.next] = pipe
                return shared.next
            }
            guard let number else {
                Darwin.close(connection)
                return
            }
            let arrival = Mutex<Arrival?>(nil)
            pipe.run { [localPort, opens] in
                Socket.connect(toLoopback: localPort) { source in
                    let opened = Arrival(sourcePort: source, address: arrived.address)
                    arrival.withLock { $0 = opened }
                    opens(opened)
                }
            } finished: { [weak self, closes] in
                if let opened = arrival.withLock({ $0 }) { closes(opened) }
                self?.shared.withLock { _ = $0.pipes.removeValue(forKey: number) }
            }
        }
    }
}
