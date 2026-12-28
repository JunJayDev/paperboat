import XCTest
@testable import PaperboatKit

final class AudioWireTests: XCTestCase {
    func testHeaderRoundTrip() {
        let header = AudioFrameHeader(seq: 4_000_000_001, captureTime: 123_456_789_012, sampleRate: 48000,
                                      channels: 2, codec: .pcm16)
        let samples = Data([1, 2, 3, 4, 5, 6, 7, 8])
        let encoded = header.encoded(with: samples)
        XCTAssertEqual(encoded.count, AudioFrameHeader.size + samples.count)
        let decoded = AudioFrameHeader.decode(encoded)
        XCTAssertEqual(decoded?.0, header)
        XCTAssertEqual(decoded?.1, samples)
    }

    func testTruncatedHeaderAndUnknownCodecAreRejected() {
        let encoded = AudioFrameHeader(seq: 1, captureTime: 2, sampleRate: 48000, channels: 2, codec: .pcm16)
            .encoded(with: Data())
        XCTAssertNil(AudioFrameHeader.decode(encoded.prefix(AudioFrameHeader.size - 1)))
        var unknown = encoded
        unknown[AudioFrameHeader.size - 1] = 9
        XCTAssertNil(AudioFrameHeader.decode(unknown))
    }

    func testOpusIsNamedInTheHeaderAndOffered() {
        let header = AudioFrameHeader(seq: 7, captureTime: 8, sampleRate: 48000, channels: 2, codec: .opus)
        let decoded = AudioFrameHeader.decode(header.encoded(with: Data([1, 2, 3])))
        XCTAssertEqual(decoded?.0, header)
        XCTAssertEqual(decoded?.1, Data([1, 2, 3]))
        // What travels: a host of another version must read the same.
        XCTAssertEqual(AudioFrameHeader.Codec.playable.map(\.rawValue), [1])
    }

    func testAudioMessageRoundTrip() throws {
        let data = try JSONEncoder().encode(ClientMessage.audio(enabled: false))
        guard case .audio(let enabled) = try JSONDecoder().decode(ClientMessage.self, from: data) else {
            return XCTFail("wrong case")
        }
        XCTAssertFalse(enabled)
    }
}

final class PCMTests: XCTestCase {
    private func int16s(_ data: Data) -> [Int16] {
        stride(from: 0, to: data.count, by: 2).map { offset in
            Int16(littleEndian: data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: Int16.self) })
        }
    }

    func testNonInterleavedFloatsBecomeInterleavedS16() {
        let left: [Float] = [0, 0.5, 1, -1]
        let right: [Float] = [0.25, -0.5, 2, .nan]
        let data = left.withUnsafeBufferPointer { l in
            right.withUnsafeBufferPointer { r in PCM.s16(from: [l, r], channels: 2) }
        }
        // Out of range clips, NaN becomes silence.
        XCTAssertEqual(int16s(data!), [0, 8192, 16384, -16384, 32767, 32767, -32767, 0])
    }

    func testInterleavedFloatsKeepTheirOrder() {
        let samples: [Float] = [0.1, -0.1, 0.2, -0.2, 0.3, -0.3, 0.4]
        let data = samples.withUnsafeBufferPointer { PCM.s16(from: [$0], channels: 2) }
        // The odd sample at the end is not a whole frame.
        XCTAssertEqual(int16s(data!), [3277, -3277, 6553, -6553, 9830, -9830])
    }

    func testUnexpectedShapeIsRejected() {
        let samples: [Float] = [0, 0]
        let data = samples.withUnsafeBufferPointer { PCM.s16(from: [$0, $0, $0], channels: 2) }
        XCTAssertNil(data)
    }

    func testS16BackToFloats() {
        let source: [Float] = [0.5, -0.25, 1, -1]
        let encoded = source.withUnsafeBufferPointer { PCM.s16(from: [$0], channels: 2) }!
        XCTAssertEqual(PCM.frames(inS16: encoded, channels: 2), 2)
        var left = [Float](repeating: 9, count: 2), right = [Float](repeating: 9, count: 2)
        left.withUnsafeMutableBufferPointer { l in
            right.withUnsafeMutableBufferPointer { r in
                PCM.floats(fromS16: encoded, channels: 2, into: [l.baseAddress!, r.baseAddress!], frames: 2)
            }
        }
        for (got, want) in zip(left + right, [0.5, 1, -0.25, -1] as [Float]) {
            XCTAssertEqual(got, want, accuracy: 1.0 / 32767)
        }
    }

    func testMonoPlaysOnBothSides() {
        let encoded = ([0.5, -0.5] as [Float]).withUnsafeBufferPointer { PCM.s16(from: [$0], channels: 1) }!
        var left = [Float](repeating: 0, count: 2), right = [Float](repeating: 0, count: 2)
        left.withUnsafeMutableBufferPointer { l in
            right.withUnsafeMutableBufferPointer { r in
                PCM.floats(fromS16: encoded, channels: 1, into: [l.baseAddress!, r.baseAddress!], frames: 2)
            }
        }
        XCTAssertEqual(left, right)
        XCTAssertEqual(left[0], 0.5, accuracy: 1.0 / 32767)
    }
}

final class SoundBacklogTests: XCTestCase {
    func testNothingWaitingIsNeverLate() {
        var backlog = SoundBacklog()
        XCTAssertFalse(backlog.isLate(at: 100))
        // A fast link: each piece is gone before the next one comes.
        for piece in 0..<100 {
            let now = Double(piece) * 0.02
            XCTAssertFalse(backlog.isLate(at: now))
            backlog.handedOver(at: now)
            backlog.gone()
        }
        XCTAssertFalse(backlog.isLate(at: 1000))
    }

    func testLateOnceTheOldestPieceWaitsTooLong() {
        var backlog = SoundBacklog()
        backlog.handedOver(at: 10)
        backlog.handedOver(at: 10.3)
        XCTAssertFalse(backlog.isLate(at: 10.3))
        XCTAssertTrue(backlog.isLate(at: 10.5))
        // The link moves again: now the second piece is the oldest.
        backlog.gone()
        XCTAssertFalse(backlog.isLate(at: 10.5))
        XCTAssertTrue(backlog.isLate(at: 10.8))
        backlog.gone()
        XCTAssertFalse(backlog.isLate(at: 10.8))
        backlog.gone()
        XCTAssertFalse(backlog.isLate(at: 10.8))
    }
}

final class SoundCodecTests: XCTestCase {
    /// `count` pieces of a tone, `frames` long each, the same on every channel.
    private func pieces(_ count: Int, frames: Int, frequency: Double = 440, rate: Double = 48000,
                        channels: Int = 2) -> [Data] {
        var tone = ToneGenerator(frequency: frequency, amplitude: 0.25, sampleRate: rate)
        return (0..<count).map { _ in
            let samples = tone.next(frames).flatMap { [Float](repeating: $0, count: channels) }
            return samples.withUnsafeBufferPointer { PCM.s16(from: [$0], channels: channels)! }
        }
    }

    func testAToneSurvivesAtTheRateOfTheLink() throws {
        let encoder = try XCTUnwrap(SoundEncoder(channels: 2))
        let decoder = try XCTUnwrap(SoundDecoder(channels: 2))
        var meter = AudioMeter()
        var bytes = 0, packets = 0
        // Two seconds, in pieces that do not match the packets.
        for (index, piece) in pieces(94, frames: 1024).enumerated() {
            let captured = 5 + Double(index) * 1024 / 48000
            for packet in try XCTUnwrap(encoder.encode(piece, sampleRate: 48000, captured: captured)) {
                // Each packet names the time of its own first sample.
                XCTAssertEqual(packet.captured, 5 + Double(packets) * 0.02, accuracy: 0.0001)
                packets += 1
                bytes += packet.data.count
                meter.add(s16: try XCTUnwrap(decoder.decode(packet.data)), channels: 2, sampleRate: 48000)
            }
        }
        XCTAssertEqual(Double(packets), 100, accuracy: 1)
        XCTAssertEqual(Double(bytes * 8) / (Double(packets) * 0.02), 128_000, accuracy: 30_000)
        XCTAssertEqual(meter.seconds, 2, accuracy: 0.06)
        XCTAssertEqual(meter.frequency, 440, accuracy: 5)
        XCTAssertEqual(meter.rms, 0.25 / 2.0.squareRoot(), accuracy: 0.02)
    }

    func testOtherRatesAndMonoAreConverted() throws {
        for (rate, channels, frames) in [(44100.0, 2, 512), (96000.0, 2, 1024), (16000.0, 1, 320)] {
            let encoder = try XCTUnwrap(SoundEncoder(channels: channels))
            let decoder = try XCTUnwrap(SoundDecoder(channels: channels))
            var meter = AudioMeter()
            let count = Int(rate * 1.5) / frames
            for piece in pieces(count, frames: frames, rate: rate, channels: channels) {
                for packet in try XCTUnwrap(encoder.encode(piece, sampleRate: rate, captured: 0)) {
                    meter.add(s16: try XCTUnwrap(decoder.decode(packet.data)), channels: channels, sampleRate: 48000)
                }
            }
            XCTAssertEqual(meter.seconds, 1.5, accuracy: 0.08, "\(rate) Hz")
            XCTAssertEqual(meter.frequency, 440, accuracy: 5, "\(rate) Hz")
        }
    }

    func testMoreThanTwoChannelsAreLeftToPCM() {
        XCTAssertNil(SoundEncoder(channels: 6))
        XCTAssertNil(SoundEncoder(channels: 0))
        XCTAssertNil(SoundDecoder(channels: 6))
    }

    func testInvalidCaptureRatesDoNotReachTheConverter() throws {
        for rate in [Double.nan, .infinity, -.infinity, -1, 0, .leastNonzeroMagnitude, .greatestFiniteMagnitude] {
            let encoder = try XCTUnwrap(SoundEncoder(channels: 2))
            XCTAssertNil(encoder.encode(Data(count: 960 * 4), sampleRate: rate, captured: 0))
        }
    }

    func testNothingIsLeftOverAfterAPause() throws {
        let encoder = try XCTUnwrap(SoundEncoder(channels: 2))
        let decoder = try XCTUnwrap(SoundDecoder(channels: 2))
        // Ends in the middle of a packet.
        for piece in pieces(10, frames: 1000) {
            _ = try XCTUnwrap(encoder.encode(piece, sampleRate: 48000, captured: 1))
        }
        encoder.reset()
        var meter = AudioMeter()
        let silence = Data(count: 960 * 4)
        for index in 0..<10 {
            for packet in try XCTUnwrap(encoder.encode(silence, sampleRate: 48000, captured: 60 + Double(index) * 0.02)) {
                XCTAssertGreaterThanOrEqual(packet.captured, 59.999)
                meter.add(s16: try XCTUnwrap(decoder.decode(packet.data)), channels: 2, sampleRate: 48000)
            }
        }
        XCTAssertGreaterThan(meter.received, 0)
        XCTAssertLessThan(meter.rms, 0.001)
    }

    func testThePlayerMeasuresWhatItDecodesAndGoesOnAfterABadPacket() throws {
        let player = AudioPlayer(muted: true, name: "test")
        let encoder = try XCTUnwrap(SoundEncoder(channels: 2))
        var seq: UInt32 = 0
        for piece in pieces(100, frames: 960) {
            for packet in try XCTUnwrap(encoder.encode(piece, sampleRate: 48000, captured: 0)) {
                seq += 1
                let header = AudioFrameHeader(seq: seq, captureTime: 0, sampleRate: 48000, channels: 2, codec: .opus)
                if seq == 20 { player.receive(header, Data()) }
                player.receive(header, packet.data)
            }
        }
        let summary = player.summary
        XCTAssertEqual(summary["frames"] as? Int, Int(seq))
        XCTAssertEqual(summary["codec"] as? String, "opus")
        XCTAssertEqual(summary["seconds"] as? Double ?? 0, 2, accuracy: 0.06)
        XCTAssertEqual(summary["frequency"] as? Double ?? 0, 440, accuracy: 5)
    }

    func testAnEmptyPieceDoesNotKeepTheOutputOpen() {
        let player = AudioPlayer(muted: true, name: "test")
        let header = AudioFrameHeader(seq: 1, captureTime: 0, sampleRate: 48000, channels: 2, codec: .pcm16)
        player.receive(header, Data())
        let summary = player.summary
        XCTAssertEqual(summary["frames"] as? Int, 0)
        XCTAssertNil(summary["sinceLast"])
    }
}

final class JitterBufferTests: XCTestCase {
    func testWaitsForTargetBeforePlaying() {
        var buffer = JitterBuffer<String>(target: 30, limit: 100)
        XCTAssertTrue(buffer.push("a", frames: 10).chunks.isEmpty)
        XCTAssertTrue(buffer.push("b", frames: 10).chunks.isEmpty)
        XCTAssertFalse(buffer.playing)
        let step = buffer.push("c", frames: 10)
        XCTAssertTrue(buffer.playing)
        XCTAssertFalse(step.flush)
        XCTAssertEqual(step.chunks, ["a", "b", "c"])
        // Once playing, each piece goes straight to the output.
        XCTAssertEqual(buffer.push("d", frames: 10).chunks, ["d"])
        XCTAssertEqual(buffer.queuedFrames, 40)
    }

    func testUnderrunBuffersAgain() {
        var buffer = JitterBuffer<String>(target: 20, limit: 100)
        _ = buffer.push("a", frames: 10)
        _ = buffer.push("b", frames: 10)
        buffer.played()
        XCTAssertTrue(buffer.playing)
        buffer.played()
        XCTAssertFalse(buffer.playing)
        XCTAssertEqual(buffer.underruns, 1)
        XCTAssertEqual(buffer.queuedFrames, 0)
        // A lone late piece waits for company instead of playing by itself.
        XCTAssertTrue(buffer.push("c", frames: 10).chunks.isEmpty)
        XCTAssertEqual(buffer.push("d", frames: 10).chunks, ["c", "d"])
        XCTAssertTrue(buffer.playing)
    }

    func testOverflowDropsTheOldestDownToTarget() {
        var buffer = JitterBuffer<Int>(target: 30, limit: 100)
        for chunk in 0..<10 {
            XCTAssertFalse(buffer.push(chunk, frames: 10).flush)
        }
        XCTAssertEqual(buffer.queuedFrames, 100)
        let step = buffer.push(10, frames: 10)
        XCTAssertTrue(step.flush)
        XCTAssertEqual(step.chunks, [8, 9, 10])
        XCTAssertEqual(buffer.queuedFrames, 30)
        XCTAssertEqual(buffer.droppedFrames, 80)
        XCTAssertTrue(buffer.playing)
        // What the output was handed again is what it reports as played.
        buffer.played()
        XCTAssertEqual(buffer.queuedFrames, 20)
    }

    func testAChangedTargetCountsFromTheNextStart() {
        var buffer = JitterBuffer<Int>(target: 20, limit: 100)
        _ = buffer.push(1, frames: 10)
        XCTAssertEqual(buffer.push(2, frames: 10).chunks, [1, 2])
        buffer.target = 30
        XCTAssertEqual(buffer.push(3, frames: 10).chunks, [3])
        for _ in 0..<3 { buffer.played() }
        XCTAssertFalse(buffer.playing)
        XCTAssertTrue(buffer.push(4, frames: 10).chunks.isEmpty)
        XCTAssertTrue(buffer.push(5, frames: 10).chunks.isEmpty)
        XCTAssertEqual(buffer.push(6, frames: 10).chunks, [4, 5, 6])
    }

    func testResetForgetsEverything() {
        var buffer = JitterBuffer<Int>(target: 10, limit: 100)
        _ = buffer.push(1, frames: 10)
        buffer.reset()
        XCTAssertFalse(buffer.playing)
        XCTAssertEqual(buffer.queuedFrames, 0)
        XCTAssertTrue(buffer.push(2, frames: 5).chunks.isEmpty)
    }
}

final class BufferTargetTests: XCTestCase {
    /// A sender's sound in pieces of 20 ms, captured on a clock 1000 s ahead.
    private struct Sound {
        var target = BufferTarget()
        var now = 0.0

        mutating func play(_ seconds: Double) {
            for _ in 0..<Int((seconds / 0.02).rounded()) {
                target.arrived(at: now, captured: 1000 + now, duration: 0.02)
                now += 0.02
            }
        }

        /// The next piece comes `late` seconds after the queue ran dry.
        mutating func runShort(_ late: Double) {
            target.ranDry(at: now)
            target.arrived(at: now + late, captured: 1000 + now, duration: 0.02)
            now += 0.02
        }

        /// The sound ends, the queue drains, and another begins.
        mutating func pause(_ seconds: Double) {
            target.ranDry(at: now + 0.06)
            now += seconds
        }
    }

    func testASteadyLinkKeepsTheShortestWait() {
        var sound = Sound()
        sound.play(200)
        XCTAssertEqual(sound.target.seconds, 0.06)
    }

    func testTheEndOfASoundIsNoGap() {
        var sound = Sound()
        for length in [0.1, 0.5, 5, 60] {
            sound.play(1)
            sound.pause(length)
        }
        sound.play(1)
        XCTAssertEqual(sound.target.seconds, 0.06)
    }

    func testAGapInTheMiddleOfASoundGrowsItByWhatWasMissing() {
        var sound = Sound()
        sound.play(1)
        sound.runShort(0.05)
        XCTAssertEqual(sound.target.seconds, 0.13, accuracy: 0.0001)
        sound.runShort(0.04)
        XCTAssertEqual(sound.target.seconds, 0.18, accuracy: 0.0001)
        // Never beyond the most.
        sound.runShort(0.001)
        XCTAssertEqual(sound.target.seconds, 0.18, accuracy: 0.0001)
    }

    func testAGapNoWaitWouldCoverChangesNothing() {
        var sound = Sound()
        sound.play(1)
        sound.runShort(0.5)
        XCTAssertEqual(sound.target.seconds, 0.06)
    }

    func testItShrinksAStepAfterEachMinuteOfSoundWithoutAGap() {
        var sound = Sound()
        sound.play(1)
        sound.runShort(0.05)
        sound.play(59)
        XCTAssertEqual(sound.target.seconds, 0.13, accuracy: 0.0001)
        // Another gap: the minute starts over.
        sound.runShort(0.001)
        XCTAssertEqual(sound.target.seconds, 0.151, accuracy: 0.0001)
        sound.play(59)
        XCTAssertEqual(sound.target.seconds, 0.151, accuracy: 0.0001)
        sound.play(2)
        XCTAssertEqual(sound.target.seconds, 0.111, accuracy: 0.0001)
        sound.play(61)
        XCTAssertEqual(sound.target.seconds, 0.071, accuracy: 0.0001)
        sound.play(200)
        XCTAssertEqual(sound.target.seconds, 0.06)
    }
}

final class AudioMeterTests: XCTestCase {
    /// `seconds` of a stereo sine, as the host sends it: 1024-frame pieces.
    private func tone(frequency: Double, amplitude: Double, seconds: Double, rate: Double = 48000) -> [Data] {
        let frames = Int(rate * seconds)
        let samples = (0..<frames).flatMap { index -> [Float] in
            let value = Float(amplitude * sin(2 * Double.pi * frequency * Double(index) / rate))
            return [value, value]
        }
        return stride(from: 0, to: samples.count, by: 2048).map { start in
            samples[start..<min(start + 2048, samples.count)].withUnsafeBufferPointer {
                PCM.s16(from: [$0], channels: 2)!
            }
        }
    }

    func testToneLevelAndPitch() {
        var meter = AudioMeter()
        let pieces = tone(frequency: 440, amplitude: 0.05, seconds: 2)
        for piece in pieces { meter.add(s16: piece, channels: 2, sampleRate: 48000) }
        XCTAssertEqual(meter.received, pieces.count)
        XCTAssertEqual(meter.seconds, 2, accuracy: 0.001)
        XCTAssertEqual(meter.rms, 0.05 / 2.0.squareRoot(), accuracy: 0.001)
        XCTAssertEqual(meter.frequency, 440, accuracy: 3)
    }

    func testPitchFollowsTheLastSecond() {
        var meter = AudioMeter()
        for piece in tone(frequency: 440, amplitude: 0.05, seconds: 1.5) + tone(frequency: 1000, amplitude: 0.05, seconds: 1.5) {
            meter.add(s16: piece, channels: 2, sampleRate: 48000)
        }
        XCTAssertEqual(meter.frequency, 1000, accuracy: 5)
    }

    func testSilenceHasNoPitch() {
        var meter = AudioMeter()
        meter.add(s16: Data(count: 4096), channels: 2, sampleRate: 48000)
        XCTAssertEqual(meter.rms, 0)
        XCTAssertEqual(meter.frequency, 0)
    }
}
