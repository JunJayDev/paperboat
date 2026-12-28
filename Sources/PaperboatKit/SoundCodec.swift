import AVFoundation
import CoreAudioTypes

/// Opus as it travels (`AudioFrameHeader.Codec.opus`): one packet of 20 ms at
/// 48 kHz to a frame. The frame's length is the packet's, and the header names
/// the channels, which is all a decoder needs.
///
/// Opus because its packets are short and its encoder adds only about 6.5 ms,
/// where AAC-LC adds about 44 ms and AAC-ELD's decoder has to be sent a magic
/// cookie first, and Core Audio encodes and decodes it on every system
/// Paperboat runs on.
enum OpusSound {
    static let sampleRate = 48000.0
    static let packetFrames = 960
    static let packetSeconds = Double(packetFrames) / sampleRate
    static let bitsPerChannel = 64_000
    /// More than any packet of 20 ms takes (RFC 6716: 1275 bytes a frame).
    static let largestPacket = 1500

    static func format(channels: Int) -> AVAudioFormat? {
        guard (1...2).contains(channels) else { return nil }
        var description = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(packetFrames), mBytesPerFrame: 0, mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 0, mReserved: 0)
        return AVAudioFormat(streamDescription: &description)
    }

    /// Samples as `PCM` has them: 16-bit, interleaved.
    static func pcm(sampleRate: Double, channels: Int) -> AVAudioFormat? {
        AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: AVAudioChannelCount(channels),
                      interleaved: true)
    }

    /// `format`: one of `pcm(sampleRate:channels:)`.
    static func buffer(_ samples: Data, _ format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let channels = Int(format.channelCount)
        let frames = PCM.frames(inS16: samples, channels: channels)
        guard frames > 0, let count = AVAudioFrameCount(exactly: frames),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count),
              let target = buffer.int16ChannelData else { return nil }
        buffer.frameLength = count
        samples.withUnsafeBytes { raw in
            UnsafeMutableRawPointer(target[0]).copyMemory(from: raw.baseAddress!, byteCount: frames * channels * 2)
        }
        return buffer
    }

    static func samples(_ buffer: AVAudioPCMBuffer) -> Data? {
        guard let source = buffer.int16ChannelData else { return nil }
        return Data(bytes: source[0], count: Int(buffer.frameLength) * Int(buffer.format.channelCount) * 2)
    }

    /// Hands the converter `input` once, and takes what it has ready. False
    /// when it failed.
    static func convert(_ converter: AVAudioConverter, _ input: AVAudioBuffer, to output: AVAudioBuffer) -> Bool {
        var given = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, state in
            if given {
                // More next time; the converter keeps its state.
                state.pointee = .noDataNow
                return nil
            }
            given = true
            state.pointee = .haveData
            return input
        }
        return status != .error
    }
}

/// Captured sound to Opus packets, about 64 kbit/s a channel. Not thread-safe.
public final class SoundEncoder {
    public struct Packet {
        public var data: Data
        /// When the packet's first sample was captured, on the clock `encode`
        /// is given.
        public var captured: Double
    }

    public static let sampleRate = OpusSound.sampleRate
    public static let packetFrames = OpusSound.packetFrames

    public let channels: Int
    private let input: AVAudioFormat
    private let output: AVAudioFormat
    private let converter: AVAudioConverter
    /// For sound captured at another rate.
    private var resampler: AVAudioConverter?
    /// Samples at 48 kHz too few for a packet yet.
    private var waiting = Data()
    /// Frames taken that no packet has carried yet.
    private var held = 0
    /// Whether it took sound since it was made or reset.
    private var used = false

    /// Nil for more than two channels, or when the system has no encoder.
    public init?(channels: Int) {
        guard let output = OpusSound.format(channels: channels),
              let input = OpusSound.pcm(sampleRate: OpusSound.sampleRate, channels: channels),
              let converter = AVAudioConverter(from: input, to: output) else { return nil }
        // Packets of one size: a loud moment must not take more of the link.
        converter.bitRateStrategy = AVAudioBitRateStrategy_Constant
        converter.bitRate = OpusSound.bitsPerChannel * channels
        self.channels = channels
        self.input = input
        self.output = output
        self.converter = converter
    }

    /// What the encoder says it was set to, in bits per second.
    public var bitRate: Int { converter.bitRate }

    /// The packets that are full with these interleaved 16-bit samples, the
    /// first of which was captured at `captured`: none, one or several. Nil
    /// when the encoder failed; it is of no use after that.
    public func encode(_ samples: Data, sampleRate: Double, captured: Double) -> [Packet]? {
        guard PCM.frames(inS16: samples, channels: channels) > 0 else { return [] }
        used = true
        guard let samples = resample(samples, from: sampleRate) else { return nil }
        var start = captured - Double(held) / OpusSound.sampleRate
        held += PCM.frames(inS16: samples, channels: channels)
        waiting.append(samples)
        let size = OpusSound.packetFrames * channels * 2
        var packets: [Packet] = []
        var offset = 0
        while waiting.count - offset >= size {
            let packet = AVAudioCompressedBuffer(format: output, packetCapacity: 1,
                                                 maximumPacketSize: max(converter.maximumOutputPacketSize, OpusSound.largestPacket))
            guard let piece = OpusSound.buffer(waiting.subdata(in: offset..<offset + size), input),
                  OpusSound.convert(converter, piece, to: packet) else { return nil }
            offset += size
            guard packet.packetCount > 0, packet.byteLength > 0 else { continue }
            packets.append(Packet(data: Data(bytes: packet.data, count: Int(packet.byteLength)), captured: start))
            start += OpusSound.packetSeconds
            held -= OpusSound.packetFrames
        }
        waiting = waiting.subdata(in: offset..<waiting.count)
        // An encoder that takes sound and gives nothing back has failed too.
        return held < OpusSound.packetFrames * 5 ? packets : nil
    }

    /// Forgets what it holds, so that the next sound does not begin with the
    /// end of this one.
    public func reset() {
        guard used else { return }
        used = false
        waiting = Data()
        held = 0
        converter.reset()
        resampler?.reset()
    }

    private func resample(_ samples: Data, from rate: Double) -> Data? {
        guard rate != OpusSound.sampleRate else { return samples }
        guard let hz = UInt32(exactly: rate.rounded()), hz > 0 else { return nil }
        // Room for what the converter held back from the last call as well.
        let frames = PCM.frames(inS16: samples, channels: channels)
        let needed = Double(frames) * OpusSound.sampleRate / rate
        guard let capacity = AVAudioFrameCount(exactly: needed.rounded(.down) + 64) else { return nil }
        if resampler?.inputFormat.sampleRate != rate {
            guard let format = OpusSound.pcm(sampleRate: rate, channels: channels) else { return nil }
            resampler = AVAudioConverter(from: format, to: input)
        }
        guard let resampler, let piece = OpusSound.buffer(samples, resampler.inputFormat) else { return nil }
        guard let result = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: capacity),
              OpusSound.convert(resampler, piece, to: result) else { return nil }
        return OpusSound.samples(result)
    }
}

/// Opus packets back to 16-bit samples at 48 kHz. Not thread-safe.
public final class SoundDecoder {
    public static let sampleRate = OpusSound.sampleRate

    public let channels: Int
    private let input: AVAudioFormat
    private let output: AVAudioFormat
    private let converter: AVAudioConverter

    /// Nil for a channel count Opus does not carry here.
    public init?(channels: Int) {
        guard let input = OpusSound.format(channels: channels),
              let output = OpusSound.pcm(sampleRate: OpusSound.sampleRate, channels: channels),
              let converter = AVAudioConverter(from: input, to: output) else { return nil }
        self.channels = channels
        self.input = input
        self.output = output
        self.converter = converter
    }

    /// The packet's samples, interleaved. Nil for one that cannot be decoded;
    /// the next one can be all the same.
    public func decode(_ packet: Data) -> Data? {
        guard !packet.isEmpty, packet.count <= OpusSound.largestPacket else { return nil }
        let piece = AVAudioCompressedBuffer(format: input, packetCapacity: 1, maximumPacketSize: packet.count)
        packet.withUnsafeBytes { piece.data.copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
        piece.byteLength = UInt32(packet.count)
        piece.packetCount = 1
        piece.packetDescriptions?.pointee = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0,
                                                                         mDataByteSize: UInt32(packet.count))
        // Room for a packet and for what the converter may have held back.
        guard let result = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: AVAudioFrameCount(OpusSound.packetFrames * 2))
        else { return nil }
        guard OpusSound.convert(converter, piece, to: result) else {
            converter.reset()
            return nil
        }
        return OpusSound.samples(result)
    }
}
