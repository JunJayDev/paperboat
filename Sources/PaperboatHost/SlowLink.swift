import PaperboatKit
import Foundation

/// A stand-in for a slow link, for trying the rate control on a network that
/// is fast: pictures handed to it reach the real connection no faster than a
/// given rate, and wait in line meanwhile, as they would in front of a slow
/// link. Started with `--slow-link-mbit <n>`; never in ordinary use.
final class SlowLink {
    private let connection: PaperboatConnection
    private let bytesPerSecond: Double
    private let queue: DispatchQueue
    private var waiting: [(kind: FrameKind, payload: Data)] = []
    private var waitingBytes = 0
    /// Bytes that may go out now. Never more than a tenth of a second's worth.
    private var budget = 0.0
    private var lastDrain = uptime()
    private var timer: DispatchSourceTimer?

    /// The rate named on the command line, if any.
    static let commandLineRate: Double? = {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: "--slow-link-mbit"), arguments.count > index + 1,
              let megabits = Double(arguments[index + 1]), megabits > 0 else { return nil }
        return megabits * 1_000_000
    }()

    /// `queue` is the one every call comes from.
    init(connection: PaperboatConnection, bitsPerSecond: Double, queue: DispatchQueue) {
        self.connection = connection
        self.bytesPerSecond = bitsPerSecond / 8
        self.queue = queue
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(5))
        timer.setEventHandler { [weak self] in self?.drain() }
        timer.resume()
        self.timer = timer
    }

    deinit { timer?.cancel() }

    var pendingBytes: Int { waitingBytes }
    /// Those of pictures, which `PaperboatConnection.videoBytesSent` does not
    /// count yet.
    var pendingVideoBytes: Int {
        waiting.reduce(0) { $1.kind == .video ? $0 + $1.payload.count : $0 }
    }

    func send(_ kind: FrameKind, _ payload: Data) {
        waiting.append((kind, payload))
        waitingBytes += payload.count
        drain()
    }

    private func drain() {
        let now = uptime()
        budget = min(bytesPerSecond / 10, budget + (now - lastDrain) * bytesPerSecond)
        lastDrain = now
        // A picture goes out once the budget is positive and puts it in debt
        // by its size, so large pictures pass too, and are paid for after.
        while let first = waiting.first, budget > 0 {
            waiting.removeFirst()
            waitingBytes -= first.payload.count
            budget -= Double(first.payload.count)
            connection.send(first.kind, first.payload)
        }
    }
}
