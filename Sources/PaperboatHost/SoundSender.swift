import Foundation
import PaperboatKit

/// Sends captured sound to one device, the way agreed on for its connection
/// (`PaperboatConnection.soundCodec`): as it is, or as Opus packets.
///
/// All of it on a queue of its own: macOS waits for the tap's callback
/// (`ProcessTap`) on its audio thread, so nothing is encoded there.
final class SoundSender {
    struct Stats {
        var sent = 0, dropped = 0
        var seconds = 0.0
    }

    /// For the log: whose sound it is.
    private let name: String
    private let connection: PaperboatConnection
    private let queue: DispatchQueue

    // All below: `queue` only.
    private var encoder: SoundEncoder?
    private var backlog = SoundBacklog()
    private var seq: UInt32 = 0
    private var stats = Stats()

    init(name: String, connection: PaperboatConnection) {
        self.name = name
        self.connection = connection
        queue = DispatchQueue(label: "paperboat.\(name).send", qos: .userInteractive)
    }

    /// Any queue, always the same one. Interleaved 16-bit samples, the first
    /// of them captured at `captured`, in `uptime()` seconds.
    func send(_ samples: Data, channels: Int, sampleRate: Double, captured: Double) {
        guard captured.isFinite, let hz = UInt32(exactly: sampleRate.rounded()), hz > 0 else { return }
        queue.async {
            if let packets = self.encoded(samples, channels: channels, sampleRate: sampleRate, captured: captured) {
                for packet in packets {
                    self.send(packet.data, .opus, frames: SoundEncoder.packetFrames, channels: channels,
                              sampleRate: SoundEncoder.sampleRate, captured: packet.captured)
                }
            } else {
                self.send(samples, .pcm16, frames: PCM.frames(inS16: samples, channels: channels), channels: channels,
                          sampleRate: sampleRate, captured: captured)
            }
        }
    }

    /// The sound stops here: what comes after must not begin with what the
    /// encoder still holds of it.
    func pause() {
        queue.async { self.encoder?.reset() }
    }

    /// What was sent since the last call; `use` runs on a queue of the
    /// sender's.
    func takeStats(_ use: @escaping (Stats) -> Void) {
        queue.async {
            use(self.stats)
            self.stats = Stats()
        }
    }

    /// Nil when the samples are to go out as they are.
    private func encoded(_ samples: Data, channels: Int, sampleRate: Double, captured: Double) -> [SoundEncoder.Packet]? {
        guard connection.soundCodec == .opus else { return nil }
        if encoder?.channels != channels {
            encoder = SoundEncoder(channels: channels)
            if let encoder { Log.info("\(name): sending Opus, \(encoder.bitRate / 1000) kbit/s") }
        }
        if let packets = encoder?.encode(samples, sampleRate: sampleRate, captured: captured) { return packets }
        Log.error("\(name): cannot encode \(sampleRate) Hz, \(channels) channels as Opus; sending it uncompressed")
        encoder = nil
        connection.soundCodec = .pcm16
        return nil
    }

    private func send(_ data: Data, _ codec: AudioFrameHeader.Codec, frames: Int, channels: Int, sampleRate: Double,
                      captured: Double) {
        // Counted also when dropped: a gap in the numbers is sound left out.
        seq &+= 1
        let now = uptime()
        guard !backlog.isLate(at: now) else {
            stats.dropped += 1
            return
        }
        guard let time = UInt64(exactly: (max(captured, 0) * 1e9).rounded(.towardZero)) else { return }
        let header = AudioFrameHeader(seq: seq, captureTime: time,
                                      sampleRate: UInt32(sampleRate.rounded()), channels: UInt8(clamping: channels),
                                      codec: codec)
        backlog.handedOver(at: now)
        connection.send(.audio, header.encoded(with: data)) { [weak self] in
            self?.queue.async { self?.backlog.gone() }
        }
        stats.sent += 1
        stats.seconds += Double(frames) / sampleRate
    }
}
