import Foundation
import Synchronization

/// A connection and its other half, one of the two through the tailnet: two
/// threads, one per direction, each reading from one side and writing to the
/// other until the reading side ends.
///
/// When one side has said all it had to say (it closed its sending half), the
/// other side is told the same and may still answer; the pipe is over when
/// both directions are. An error on either side ends both at once.
final class Pipe: Sendable {
    private struct Ends {
        var first: Int32
        var second: Int32 = -1
        var cancelled = false
        var copying = 0
    }

    private let ends: Mutex<Ends>

    /// `first`: the connection that is there already. The pipe closes it.
    init(_ first: Int32) {
        ends = Mutex(Ends(first: first))
    }

    /// `reach` opens the other half, on a thread where it may block; nil when
    /// it cannot be reached, and then the first is closed without a byte.
    func run(reach: @escaping @Sendable () -> Int32?, finished: @escaping @Sendable () -> Void) {
        Thread.detachNewThread { [self] in
            Thread.current.name = "paperboat.tailnet.pipe"
            guard let second = reach() else {
                closeAll()
                finished()
                return
            }
            let first = ends.withLock { ends -> Int32? in
                guard !ends.cancelled else { return nil }
                ends.second = second
                ends.copying = 2
                return ends.first
            }
            guard let first else {
                Darwin.close(second)
                closeAll()
                finished()
                return
            }
            Thread.detachNewThread { [self] in
                Thread.current.name = "paperboat.tailnet.pipe"
                copy(from: second, to: first)
                done(finished)
            }
            copy(from: first, to: second)
            done(finished)
        }
    }

    /// Ends the pipe from outside: both threads fall out of their reads and close up.
    func cancel() {
        ends.withLock { ends in
            ends.cancelled = true
            if ends.first >= 0 { shutdown(ends.first, SHUT_RDWR) }
            if ends.second >= 0 { shutdown(ends.second, SHUT_RDWR) }
        }
    }

    private func copy(from source: Int32, to destination: Int32) {
        let size = 64 * 1024
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
        defer { buffer.deallocate() }
        while true {
            let count = read(source, buffer, size)
            if count > 0 {
                if !Socket.writeAll(destination, buffer, count) { break }
            } else if count == 0 {
                // The reading side is done sending: pass that on, and leave the other direction alone.
                shutdown(destination, SHUT_WR)
                return
            } else if errno != EINTR {
                break
            }
        }
        shutdown(source, SHUT_RDWR)
        shutdown(destination, SHUT_RDWR)
    }

    /// A descriptor is closed only here, when no thread reads or writes it any more.
    private func done(_ finished: @Sendable () -> Void) {
        let last = ends.withLock { ends -> Bool in
            ends.copying -= 1
            return ends.copying == 0
        }
        if last {
            closeAll()
            finished()
        }
    }

    private func closeAll() {
        ends.withLock { ends in
            if ends.first >= 0 { Darwin.close(ends.first) }
            if ends.second >= 0 { Darwin.close(ends.second) }
            ends.first = -1
            ends.second = -1
        }
    }
}
