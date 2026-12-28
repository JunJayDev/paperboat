import CryptoKit
import Foundation
import Network

public enum Paperboat {
    /// 4 added what a touch screen needs: `place`, `scroll`, `magnify`,
    /// `tap`, `text`, `requestPreviews`, and a frame for `pull`. 5 added the
    /// microphone: `microphone` from the host, and sound from the client.
    public static let protocolVersion = 5
    /// The oldest client a host still serves. Nothing a version 3 client
    /// sends or expects has changed.
    public static let oldestClientVersion = 3
    /// The first version that understands `HostMessage.microphone`.
    public static let microphoneVersion = 5
    public static let defaultPort: UInt16 = 7420
    /// Session port for an unadvertised local mock. Its pairing port is the next port.
    public static let localMockPort: UInt16 = 17420
    /// How many devices a host serves at once, and how many Macs a device
    /// is connected to at once.
    public static let maxDevices = 4
}

/// What a frame on the wire carries. Every frame is
/// `[u32 big-endian payload length][u8 kind][payload]`.
public enum FrameKind: UInt8 {
    /// JSON: `ClientMessage` toward the host, `HostMessage` toward the client.
    case control = 1
    /// `VideoFrameHeader` followed by one encoded picture.
    case video = 2
    /// `VideoFormat`: codec parameter sets, sent before the first picture and
    /// whenever they change.
    case videoFormat = 3
    /// `AudioFrameHeader` followed by the samples of one piece of sound: the
    /// remote apps' sound toward the client, the client's microphone toward
    /// the host.
    case audio = 4
    /// `FileChunkHeader` followed by part of a file: one dropped on the
    /// client toward the host, one copied on the host toward the client.
    case file = 5
}

public enum WireError: Error {
    case badSecret
    case oversizedFrame(Int)
    case unknownKind(UInt8)
}

public enum PaperboatSecurity {
    /// The development secret: one key Scripts/deploy.sh puts on both of a
    /// developer's Macs, so builds made there connect without pairing. It
    /// tells no device from another (all hold the same key), so it exists
    /// only in development builds: compiled in with `PAPERBOAT_DEV_SECRET`,
    /// which Package.swift sets for macOS debug builds and Scripts/build.sh
    /// for every build but a release's (`PAPERBOAT_UPDATES=1`, Scripts/package.sh).
    /// Without it this is nil, and nothing (no argument, setting or file)
    /// brings the key back: the code that reads it is not there. Every iOS
    /// build is without it. Scripts/package.sh refuses binaries that carry
    /// the log line below.
    public static func developmentKey() -> PreSharedKey? {
        #if PAPERBOAT_DEV_SECRET
        guard let text = try? String(contentsOf: PaperboatPaths.secret, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
              text.count >= 32, let secret = text.data(using: .utf8) else { return nil }
        Log.info("security: the Scripts/deploy.sh secret is in use (PAPERBOAT_DEV_SECRET build)")
        return .legacy(secret)
        #else
        return nil
        #endif
    }

    /// A secret and the identity the client names it by.
    public struct PreSharedKey: Equatable {
        public var identity: String
        public var secret: Data

        public init(identity: String, secret: Data) {
            self.identity = identity
            self.secret = secret
        }

        /// The development secret Scripts/deploy.sh puts on both Macs (see
        /// `developmentKey`), under the one identity all its holders share.
        public static func legacy(_ secret: Data) -> PreSharedKey {
            PreSharedKey(identity: "ferry", secret: secret)
        }

        public var isLegacy: Bool { identity == "ferry" }
    }

    /// TCP + TLS 1.2 with a pre-shared key: only a peer holding the same
    /// secret completes the handshake, and everything after it is encrypted.
    public static func parameters(secret: Data) -> NWParameters {
        parameters(keys: [.legacy(secret)])
    }

    /// A listener given several keys accepts a client holding any one of
    /// them, picked by the identity the client names; a client gives one.
    public static func parameters(keys: [PreSharedKey]) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        for psk in keys {
            let derived = HMAC<SHA256>.authenticationCode(
                for: Data("ferry-psk-v1".utf8), using: SymmetricKey(data: psk.secret))
            let key = Data(derived).withUnsafeBytes { DispatchData(bytes: $0) }
            let identity = Data(psk.identity.utf8).withUnsafeBytes { DispatchData(bytes: $0) }
            sec_protocol_options_add_pre_shared_key(
                tls.securityProtocolOptions, key as __DispatchData, identity as __DispatchData)
        }
        sec_protocol_options_append_tls_ciphersuite(
            tls.securityProtocolOptions,
            tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!)

        let parameters = NWParameters(tls: tls, tcp: tcpOptions())
        parameters.serviceClass = .interactiveVideo
        parameters.allowLocalEndpointReuse = true
        return parameters
    }

    /// For every connection between two Macs. With keepalive, the other Mac
    /// going away without closing (asleep, off the network, its app gone) is
    /// noticed within seconds instead of never.
    static func tcpOptions() -> NWProtocolTCP.Options {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        tcp.keepaliveInterval = 2
        tcp.keepaliveCount = 3
        return tcp
    }
}

/// A framed, ordered message stream over one `NWConnection`.
public final class PaperboatConnection {
    public let nw: NWConnection
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var queuedBytes = 0
    private var queuedVideoBytes = 0
    private var videoBytes = 0
    private var codec = AudioFrameHeader.Codec.pcm16
    private var peer: String?
    private var closed = false
    private var received = 0
    private var bulkBytes = 0
    /// Connection's queue: the frame being received, as far as it is here.
    private var body = Data()

    /// Called on the connection queue.
    public var onReady: (() -> Void)?
    public var onFrame: ((FrameKind, Data) -> Void)?
    /// Called once, when the connection fails or is cancelled.
    public var onClosed: ((Error?) -> Void)?

    public static let maxFrame = 64 << 20
    /// Lower it on a connection that has not proven who it is.
    public var frameLimit = PaperboatConnection.maxFrame

    public init(_ nw: NWConnection, queue: DispatchQueue) {
        self.nw = nw
        self.queue = queue
    }

    /// Bytes handed to the network stack that it has not yet sent. The video
    /// path watches this to avoid queueing pictures faster than the link drains.
    public var pendingBytes: Int {
        lock.lock(); defer { lock.unlock() }
        return queuedBytes
    }

    /// Payload bytes of `.video` frames sent on this connection so far, the
    /// count `ClientMessage.videoReceived` answers.
    public var videoBytesSent: Int {
        lock.lock(); defer { lock.unlock() }
        return videoBytes
    }

    /// The part of `videoBytesSent` the network stack has not taken yet.
    /// A file going out must not look like pictures getting through.
    public var pendingVideoBytes: Int {
        lock.lock(); defer { lock.unlock() }
        return queuedVideoBytes
    }

    /// How sound for the other end is encoded, agreed on in the hello.
    public var soundCodec: AudioFrameHeader.Codec {
        get { lock.lock(); defer { lock.unlock() }; return codec }
        set { lock.lock(); codec = newValue; lock.unlock() }
    }

    /// The id of the device at the other end (`Hello.device`), once known.
    public var device: String? {
        get { lock.lock(); defer { lock.unlock() }; return peer }
        set { lock.lock(); peer = newValue; lock.unlock() }
    }

    /// Grows with everything that arrives, part of a frame too: a large one
    /// takes seconds over a slow link, and each piece shows the other end is
    /// there (`LinkPulse`).
    public var arrivals: Int {
        lock.lock(); defer { lock.unlock() }
        return received
    }

    /// Bytes of large frames other than pictures (files, above all) sent so
    /// far: what is sent after them has to wait for them.
    public var bulkBytesSent: Int {
        lock.lock(); defer { lock.unlock() }
        return bulkBytes
    }

    public func start() {
        nw.stateUpdateHandler = { [weak self] state in
            guard let self, !self.isClosed else { return }
            switch state {
            case .ready:
                self.onReady?()
                self.receiveHeader()
            case .failed(let error):
                self.finish(error)
            case .waiting(let error):
                // A refused or unreachable peer parks here forever; treat as fatal.
                self.finish(error)
            case .cancelled:
                self.finish(nil)
            default:
                break
            }
        }
        nw.start(queue: queue)
    }

    public func cancel() {
        nw.cancel()
    }

    /// Connection's queue. Ends it as if the network had failed with `error`:
    /// for whoever finds out first that it is gone.
    public func end(_ error: Error) {
        finish(error)
    }

    /// Closes once what was sent so far has gone out: for a last word before
    /// hanging up, which `cancel` right after `send` can cut off.
    public func cancelAfterSending() {
        // Holds the connection itself: whoever asked may let go of this
        // object at once, and the close must still happen.
        let nw = self.nw
        nw.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
            nw.cancel()
        })
    }

    private func finish(_ error: Error?) {
        lock.lock()
        let already = closed
        closed = true
        lock.unlock()
        guard !already else { return }
        nw.cancel()
        onClosed?(error)
    }

    /// Whether the connection has failed or been cancelled.
    public var isClosed: Bool {
        lock.lock(); defer { lock.unlock() }
        return closed
    }

    /// `sent`, if given, is called on the connection queue once the frame has
    /// gone to the network stack, or failed to.
    public func send(_ kind: FrameKind, _ payload: Data, sent: (() -> Void)? = nil) {
        var frame = Data(capacity: payload.count + 5)
        var length = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &length) { frame.append(contentsOf: $0) }
        frame.append(kind.rawValue)
        frame.append(payload)
        let count = frame.count
        let picture = kind == .video ? payload.count : 0
        lock.lock()
        queuedBytes += count
        queuedVideoBytes += picture
        videoBytes += picture
        if kind != .video, payload.count >= Self.bulk { bulkBytes += count }
        lock.unlock()
        nw.send(content: frame, completion: .contentProcessed { [weak self] _ in
            sent?()
            guard let self else { return }
            self.lock.lock()
            self.queuedBytes -= count
            self.queuedVideoBytes -= picture
            self.lock.unlock()
        })
    }

    public func send<M: Encodable>(_ message: M) {
        do {
            send(.control, try JSONEncoder().encode(message))
        } catch {
            Log.error("encode failed: \(error)")
        }
    }

    private func receiveHeader() {
        nw.receive(minimumIncompleteLength: 5, maximumLength: 5) { [weak self] data, _, _, error in
            guard let self, !self.isClosed else { return }
            guard let data, data.count == 5 else { return self.finish(error) }
            self.arrived()
            let length = data.withUnsafeBytes { Int(UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self))) }
            guard let kind = FrameKind(rawValue: data[data.startIndex + 4]) else {
                return self.finish(WireError.unknownKind(data[data.startIndex + 4]))
            }
            guard length <= self.frameLimit else { return self.finish(WireError.oversizedFrame(length)) }
            if length == 0 {
                self.onFrame?(kind, Data())
                self.receiveHeader()
            } else {
                self.receiveBody(kind, length)
            }
        }
    }

    /// In pieces as they come, so that `arrivals` grows while a large frame
    /// is on its way.
    private func receiveBody(_ kind: FrameKind, _ length: Int) {
        let left = length - body.count
        nw.receive(minimumIncompleteLength: min(left, Self.piece), maximumLength: left) { [weak self] data, _, _, error in
            guard let self, !self.isClosed else { return }
            guard let data, !data.isEmpty else { return self.finish(error) }
            self.arrived()
            // Most frames come whole, and are passed on without a copy.
            if self.body.isEmpty, data.count == length {
                self.onFrame?(kind, data)
                return self.receiveHeader()
            }
            self.body.append(data)
            guard self.body.count >= length else { return self.receiveBody(kind, length) }
            let whole = self.body
            self.body = Data()
            self.onFrame?(kind, whole)
            self.receiveHeader()
        }
    }

    private func arrived() {
        lock.lock(); received += 1; lock.unlock()
    }

    /// The least to wait for of a frame that is larger.
    private static let piece = 32 << 10
    /// A frame this large is bulk; input and the microphone's sound are far
    /// smaller.
    private static let bulk = 16 << 10
}

// MARK: - Binary helpers

struct ByteWriter {
    var data = Data()
    mutating func u8(_ v: UInt8) { data.append(v) }
    mutating func u16(_ v: UInt16) { var b = v.bigEndian; withUnsafeBytes(of: &b) { data.append(contentsOf: $0) } }
    mutating func u32(_ v: UInt32) { var b = v.bigEndian; withUnsafeBytes(of: &b) { data.append(contentsOf: $0) } }
    mutating func u64(_ v: UInt64) { var b = v.bigEndian; withUnsafeBytes(of: &b) { data.append(contentsOf: $0) } }
    mutating func bytes(_ d: Data) { data.append(d) }
}

struct ByteReader {
    let data: Data
    var offset: Int
    init(_ data: Data) { self.data = data; self.offset = data.startIndex }
    var remaining: Int { data.endIndex - offset }
    mutating func u8() -> UInt8? {
        guard remaining >= 1 else { return nil }
        defer { offset += 1 }
        return data[offset]
    }
    mutating func u16() -> UInt16? {
        guard remaining >= 2 else { return nil }
        defer { offset += 2 }
        return data.withUnsafeBytes { UInt16(bigEndian: $0.loadUnaligned(fromByteOffset: offset - data.startIndex, as: UInt16.self)) }
    }
    mutating func u32() -> UInt32? {
        guard remaining >= 4 else { return nil }
        defer { offset += 4 }
        return data.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: offset - data.startIndex, as: UInt32.self)) }
    }
    mutating func u64() -> UInt64? {
        guard remaining >= 8 else { return nil }
        defer { offset += 8 }
        return data.withUnsafeBytes { UInt64(bigEndian: $0.loadUnaligned(fromByteOffset: offset - data.startIndex, as: UInt64.self)) }
    }
    mutating func bytes(_ count: Int) -> Data? {
        guard count >= 0, remaining >= count else { return nil }
        defer { offset += count }
        return data.subdata(in: offset..<(offset + count))
    }
    mutating func rest() -> Data {
        defer { offset = data.endIndex }
        return data.subdata(in: offset..<data.endIndex)
    }
}

/// Precedes every encoded picture.
public struct VideoFrameHeader: Equatable {
    public var seq: UInt32
    public var keyframe: Bool
    /// Host `uptime()` when the picture was captured, in nanoseconds.
    public var captureTime: UInt64
    /// Host `uptime()` when the encoder finished, in nanoseconds.
    public var encodeTime: UInt64
    /// Where the picture's top-left corner sits on the stage, in stage pixels.
    /// The picture covers only the part of the stage around the windows.
    public var originX: UInt16
    public var originY: UInt16

    public static let size = 25

    public init(seq: UInt32, keyframe: Bool, captureTime: UInt64, encodeTime: UInt64,
                originX: UInt16, originY: UInt16) {
        self.seq = seq
        self.keyframe = keyframe
        self.captureTime = captureTime
        self.encodeTime = encodeTime
        self.originX = originX
        self.originY = originY
    }

    public func encoded(with picture: Data) -> Data {
        var w = ByteWriter()
        w.data.reserveCapacity(Self.size + picture.count)
        w.u32(seq)
        w.u8(keyframe ? 1 : 0)
        w.u64(captureTime)
        w.u64(encodeTime)
        w.u16(originX)
        w.u16(originY)
        w.bytes(picture)
        return w.data
    }

    public static func decode(_ data: Data) -> (VideoFrameHeader, Data)? {
        var r = ByteReader(data)
        guard let seq = r.u32(), let flags = r.u8(), let capture = r.u64(), let encode = r.u64(),
              let originX = r.u16(), let originY = r.u16() else { return nil }
        return (VideoFrameHeader(seq: seq, keyframe: flags & 1 != 0, captureTime: capture, encodeTime: encode,
                                 originX: originX, originY: originY), r.rest())
    }
}

/// Codec setup the decoder needs before it can read pictures.
public struct VideoFormat: Equatable {
    public enum Codec: UInt8 { case h264 = 0, hevc = 1 }
    public var codec: Codec
    public var width: UInt16
    public var height: UInt16
    /// HEVC: VPS, SPS, PPS. H.264: SPS, PPS.
    public var parameterSets: [Data]

    public init(codec: Codec, width: UInt16, height: UInt16, parameterSets: [Data]) {
        self.codec = codec
        self.width = width
        self.height = height
        self.parameterSets = parameterSets
    }

    public func encoded() -> Data {
        var w = ByteWriter()
        w.u8(codec.rawValue)
        w.u16(width)
        w.u16(height)
        w.u8(UInt8(parameterSets.count))
        for set in parameterSets {
            w.u16(UInt16(set.count))
            w.bytes(set)
        }
        return w.data
    }

    public static func decode(_ data: Data) -> VideoFormat? {
        var r = ByteReader(data)
        guard let rawCodec = r.u8(), let codec = Codec(rawValue: rawCodec),
              let width = r.u16(), let height = r.u16(), let count = r.u8() else { return nil }
        var sets: [Data] = []
        for _ in 0..<count {
            guard let length = r.u16(), let set = r.bytes(Int(length)) else { return nil }
            sets.append(set)
        }
        return VideoFormat(codec: codec, width: width, height: height, parameterSets: sets)
    }
}
