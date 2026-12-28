import CoreMedia
import PaperboatKit
import VideoToolbox

/// Hardware HEVC decoder. Decoding is synchronous: `decode` returns after the
/// picture has been handed to `onPicture`.
public final class Decoder {
    private var session: VTDecompressionSession?
    private var description: CMVideoFormatDescription?
    /// True until a keyframe has been decoded; other pictures are useless
    /// before that.
    private var needsKeyframe = true

    /// Picture, its header, seconds spent decoding.
    public var onPicture: ((CVPixelBuffer, VideoFrameHeader, Double) -> Void)?
    /// The stream is unreadable until the host sends a keyframe.
    public var onFailure: (() -> Void)?

    deinit {
        if let session { VTDecompressionSessionInvalidate(session) }
    }

    public init() {}

    /// A format that cannot be used is a failure too: a keyframe comes with
    /// its format, so asking for one brings both again.
    @discardableResult
    public func configure(_ format: VideoFormat) -> Bool {
        let sets = format.parameterSets
        // Core Media requires at least the VPS, SPS and PPS.
        guard format.codec == .hevc, sets.count >= 3, sets.allSatisfy({ !$0.isEmpty }) else {
            lostFormat()
            return false
        }
        let buffers = sets.map { set -> UnsafeMutablePointer<UInt8> in
            let pointer = UnsafeMutablePointer<UInt8>.allocate(capacity: max(set.count, 1))
            set.copyBytes(to: pointer, count: set.count)
            return pointer
        }
        defer { buffers.forEach { $0.deallocate() } }
        var created: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
            allocator: kCFAllocatorDefault, parameterSetCount: sets.count,
            parameterSetPointers: buffers.map { UnsafePointer($0) }, parameterSetSizes: sets.map(\.count),
            nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &created)
        guard status == noErr, let created else {
            // What comes next is in a format nobody here knows.
            description = nil
            fail("bad parameter sets (\(status))")
            return false
        }
        description = created
        if let session, VTDecompressionSessionCanAcceptFormatDescription(session, formatDescription: created) {
            // It says so even when it has died; `decode` finds that out.
            return true
        }
        guard makeSession() else {
            fail("no session for \(format.width)x\(format.height)")
            return false
        }
        Log.info("decoder: HEVC \(format.width)x\(format.height)")
        return true
    }

    /// What follows cannot be decoded with the last picture's format.
    func lostFormat() {
        description = nil
        fail("missing HEVC parameter sets")
    }

    func lostPicture() {
        fail("missing picture header")
    }

    /// A new session for the format at hand, in place of the one there is.
    private func makeSession() -> Bool {
        dropSession()
        guard let description else { return false }
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var newSession: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault, formatDescription: description, decoderSpecification: nil,
            imageBufferAttributes: attributes as CFDictionary, outputCallback: nil,
            decompressionSessionOut: &newSession)
        guard status == noErr, let newSession else {
            Log.error("decoder: could not create session (\(status))")
            return false
        }
        VTSessionSetProperty(newSession, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        session = newSession
        return true
    }

    private func dropSession() {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        needsKeyframe = true
    }

    public func decode(_ header: VideoFrameHeader, _ picture: Data) {
        // Pictures that follow one that is missing: said each time, for
        // whoever asks for the keyframe to know that it is still missing.
        if needsKeyframe, !header.keyframe {
            onFailure?()
            return
        }
        guard description != nil else { return fail("a picture without a format") }
        // The last session died, or could not be made when its format came.
        if session == nil, !makeSession() { return fail("no session") }

        var status = submit(header, picture)
        // The system takes sessions away: on iOS while the app is in the
        // background, on a Mac when its decoder restarts. A keyframe needs
        // nothing from before, so a new session can go on with this one.
        if Self.isDead(status) {
            Log.info("decoder: the session has died (\(status))")
            dropSession()
            if header.keyframe, makeSession() { status = submit(header, picture) }
        }
        guard status != noErr else { return }
        // A keyframe that fails for whatever reason: the next one gets a
        // session of its own, in case this one was at fault.
        if header.keyframe || Self.isDead(status) { dropSession() }
        fail("decode \(status)")
    }

    /// The session itself is gone, whatever it was given.
    private static func isDead(_ status: OSStatus) -> Bool {
        [kVTInvalidSessionErr, kVTSessionMalfunctionErr, kVTVideoDecoderMalfunctionErr,
         kVTVideoDecoderNotAvailableNowErr, kVTVideoDecoderRemovedErr].contains { OSStatus($0) == status }
    }

    /// Decodes one picture and hands it on. Anything but `noErr`: there was none.
    private func submit(_ header: VideoFrameHeader, _ picture: Data) -> OSStatus {
        guard let session, let description else { return OSStatus(kVTInvalidSessionErr) }
        guard !picture.isEmpty else { return OSStatus(kVTVideoDecoderBadDataErr) }
        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: picture.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: picture.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        guard status == noErr, let block else { return status == noErr ? OSStatus(kVTAllocationFailedErr) : status }
        status = picture.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block,
                                          offsetIntoDestination: 0, dataLength: picture.count)
        }
        guard status == noErr else { return status }

        var sample: CMSampleBuffer?
        var size = picture.count
        status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: description,
            sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        guard status == noErr, let sample else { return status == noErr ? OSStatus(kVTAllocationFailedErr) : status }

        let started = uptime()
        // What the decoder says of the picture itself, once it has.
        var outcome = OSStatus(kVTVideoDecoderBadDataErr)
        status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) {
            [weak self] status, _, imageBuffer, _, _ in
            if status != noErr { outcome = status }
            guard let self, status == noErr, let imageBuffer else { return }
            outcome = noErr
            self.needsKeyframe = false
            self.onPicture?(imageBuffer, header, uptime() - started)
        }
        return status == noErr ? outcome : status
    }

    private func fail(_ what: String) {
        Log.error("decoder: \(what)")
        needsKeyframe = true
        onFailure?()
    }
}
