#if os(macOS)
import CoreMedia
import VideoToolbox

/// When to try again with a new encoder after one has failed: at once the
/// first time, then at growing intervals, so that a failure that stays (the
/// hardware taken, a size it refuses) costs next to nothing.
public struct EncoderRetry {
    /// Failures with less than half a minute between them.
    public private(set) var failures = 0
    /// No picture goes to an encoder before this time.
    public private(set) var notBefore = -Double.infinity
    private var last = -Double.infinity

    public init() {}

    public mutating func failed(now: Double) {
        if now - last > 30 { failures = 0 }
        last = now
        failures += 1
        notBefore = failures == 1 ? now : now + min(10, 0.25 * Double(1 << min(failures - 2, 6)))
    }
}

/// Hardware HEVC encoder tuned for delay: no frame reordering, no lookahead,
/// one picture out for each picture in.
public final class Encoder {
    private var session: VTCompressionSession?
    private let width: Int
    private let height: Int
    private var lastFormat: VideoFormat?
    private var expectedFPS: Int

    public struct Output {
        public var picture: Data
        public var keyframe: Bool
        /// Set when the decoder setup changed; send it before the picture.
        public var format: VideoFormat?
    }

    public enum Outcome {
        case picture(Output)
        /// The encoder left this picture out to keep to its bit rate. The
        /// next one is encoded against the last picture that did come out.
        case dropped
        case failed
    }

    public init?(width: Int, height: Int, fps: Int, bitrate: Int) {
        self.width = width
        self.height = height
        expectedFPS = fps
        let base: [CFString: Any] = [
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true,
        ]
        var lowLatency = base
        lowLatency[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true

        var created: VTCompressionSession?
        var mode = "low-latency rate control"
        var status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: lowLatency as CFDictionary, imageBufferAttributes: nil,
            compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &created)
        if status != noErr || created == nil {
            mode = "standard rate control (low-latency mode refused: \(status))"
            status = VTCompressionSessionCreate(
                allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_HEVC,
                encoderSpecification: base as CFDictionary, imageBufferAttributes: nil,
                compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &created)
        }
        guard status == noErr, let session = created else {
            Log.error("encoder: could not create session: \(status)")
            return nil
        }
        self.session = session

        func set(_ key: CFString, _ value: Any) {
            let result = VTSessionSetProperty(session, key: key, value: value as CFTypeRef)
            if result != noErr { Log.info("encoder: property \(key) not accepted (\(result))") }
        }
        set(kVTCompressionPropertyKey_RealTime, true)
        set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_HEVC_Main_AutoLevel)
        set(kVTCompressionPropertyKey_AllowFrameReordering, false)
        // Keyframes are large and cause a visible hitch; send one only when
        // the client asks.
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, 1_000_000)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, fps)
        set(kVTCompressionPropertyKey_AverageBitRate, bitrate)
        VTCompressionSessionPrepareToEncodeFrames(session)
        Log.info("encoder: HEVC \(width)x\(height), \(bitrate / 1000) kbit/s, \(fps) fps, \(mode)")
    }

    deinit {
        if let session { VTCompressionSessionInvalidate(session) }
    }

    /// Changes the bit rate from the next picture on, without a keyframe.
    public func setBitrate(_ bitrate: Int) {
        guard let session else { return }
        let result = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate,
                                          value: bitrate as CFNumber)
        if result != noErr { Log.info("encoder: new bit rate not accepted (\(result))") }
    }

    public func setFrameRate(_ fps: Int) {
        guard fps != expectedFPS, fps > 0, let session else { return }
        let result = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate,
                                          value: fps as CFNumber)
        expectedFPS = fps
        if result != noErr { Log.info("encoder: new frame rate not accepted (\(result))") }
    }

    /// Encodes one picture. `completion` runs on a VideoToolbox thread, in
    /// submission order.
    public func encode(_ pixelBuffer: CVPixelBuffer, forceKeyframe: Bool, completion: @escaping (Outcome) -> Void) {
        guard let session else { return completion(.failed) }
        // Rate control spends bits per unit of media time. Frames are irregular
        // (including refresh passes), so count real submission time, not frames.
        let time = CMClockGetTime(CMClockGetHostTimeClock())
        let properties: CFDictionary? = forceKeyframe
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: pixelBuffer, presentationTimeStamp: time, duration: .invalid,
            frameProperties: properties, infoFlagsOut: nil
        ) { [weak self] status, flags, sampleBuffer in
            guard status == noErr else {
                Log.error("encoder: frame failed: \(status)")
                return completion(.failed)
            }
            guard let self, let sampleBuffer, let output = self.package(sampleBuffer) else {
                return completion(flags.contains(.frameDropped) || sampleBuffer == nil ? .dropped : .failed)
            }
            completion(.picture(output))
        }
        if status != noErr {
            Log.error("encoder: submit failed: \(status)")
            completion(.failed)
        }
    }

    private func package(_ sampleBuffer: CMSampleBuffer) -> Output? {
        guard let block = sampleBuffer.dataBuffer, let picture = try? block.dataBytes() else { return nil }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]]
        let keyframe = !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)

        var format: VideoFormat?
        if keyframe, let description = sampleBuffer.formatDescription {
            var sets: [Data] = []
            var count = 0
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                description, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
            for index in 0..<count {
                var pointer: UnsafePointer<UInt8>?
                var size = 0
                let status = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    description, parameterSetIndex: index, parameterSetPointerOut: &pointer,
                    parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                if status == noErr, let pointer { sets.append(Data(bytes: pointer, count: size)) }
            }
            let current = VideoFormat(codec: .hevc, width: UInt16(width), height: UInt16(height), parameterSets: sets)
            if current != lastFormat {
                lastFormat = current
                format = current
            }
        }
        return Output(picture: picture, keyframe: keyframe, format: format)
    }

    /// Blocks until every picture submitted so far has been delivered. Call
    /// before replacing this encoder, so its last pictures cannot arrive
    /// after the first picture of its successor.
    public func finish() {
        if let session {
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        }
    }

    /// Makes the next keyframe carry the decoder setup again, for a client
    /// that has just (re)connected.
    public func resendFormat() {
        lastFormat = nil
    }
}
#endif
