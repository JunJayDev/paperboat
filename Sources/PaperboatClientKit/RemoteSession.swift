import CoreVideo
import PaperboatKit
import Foundation
import Network

/// The connection to one host: sends input, receives pictures and layout.
/// Every callback is delivered on the main queue.
public final class RemoteSession {
    public enum State: Equatable {
        case connecting
        case ready(Welcome)
        case failed(String)

        public static func == (a: State, b: State) -> Bool {
            switch (a, b) {
            case (.connecting, .connecting): return true
            case (.ready, .ready): return true
            case (.failed(let x), .failed(let y)): return x == y
            default: return false
            }
        }
    }

    /// Why a connection ended, for a client that words it itself.
    public enum Problem: Equatable {
        /// Nothing listens there: the host app is not running.
        case refused
        /// The device at that address cannot be reached at all.
        case unreachable
        /// No such name.
        case unknownName
        /// The system does not let this app use the local network: the
        /// device's settings have it switched off for this app.
        case localNetworkDenied
        /// The host does not accept this device's key (any more).
        case keyRejected
        /// It was up and then was not.
        case dropped
        /// The host took this device's key and then hung up without a
        /// welcome: another version, a permission it lacks. `refusal` is
        /// what it said, if that got through.
        case turnedAway
        /// The host ended a session that was under way, in good order:
        /// another client took its place, or Paperboat Host quit. `farewell`
        /// says which, when the host is one that tells.
        case endedByHost
    }

    public let host: String
    public let port: UInt16
    /// Set when the state becomes `failed`.
    public private(set) var problem: Problem?
    /// What the host said before it hung up without a welcome.
    public private(set) var refusal: String?
    /// Why the host ended the session, if it said.
    public private(set) var farewell: Farewell?
    /// The connection's queue: whether the host has welcomed this client,
    /// and what it said if it has not.
    private var welcomed = false
    /// The host serves several devices, and never ends a session without a
    /// word why: one cut off in silence has crashed or was killed.
    private var saysGoodbye = false
    private var refused: String?
    private var greeted = false
    private var farewellHeard: Farewell?
    private let queue = DispatchQueue(label: "paperboat.client.net", qos: .userInteractive)
    private var connection: PaperboatConnection?
    private let decoder = Decoder()
    private var pingTimer: DispatchSourceTimer?
    private var pingID: UInt32 = 0
    /// Connection's queue: whether the host is still there.
    private var pulse = LinkPulse()
    /// Connection's queue: the requests for a keyframe, and the next one.
    private var keyframes = KeyframeRequests()
    private var keyframeRequest: DispatchWorkItem?
    private var finished = false

    public var onState: ((State) -> Void)?
    /// The host created its stage, or (nil) removed it.
    public var onStage: ((StageInfo?) -> Void)?
    public var onWindowList: (([WindowInfo], [AppIcon]) -> Void)?
    public var onAppIcon: ((AppIcon) -> Void)?
    public var onAppList: (([LaunchableApp]) -> Void)?
    public var onLaunchIcon: ((LaunchIcon) -> Void)?
    public var onAppOpened: ((AppOpened) -> Void)?
    public var onDesktop: ((HostDesktop) -> Void)?
    public var onPulled: ((UInt32, Bool, String?) -> Void)?
    /// A window pushed against the host's edge that faces this Mac.
    public var onHandOver: ((HandOver) -> Void)?
    public var onGeometry: ((Geometry) -> Void)?
    public var onPicture: ((CVPixelBuffer, VideoFrameHeader) -> Void)?
    public var onCursor: ((CursorShape) -> Void)?
    public var onCursorID: ((UInt32) -> Void)?
    public var onNotice: ((String) -> Void)?
    public var onClipboard: ((ClipboardContent) -> Void)?
    public var onMenus: ((MenuBar) -> Void)?
    public var onShape: ((WindowShape) -> Void)?
    /// The host's answer to `place`: the window, and the rectangle it took.
    public var onPlaced: ((UInt32, StageRect?) -> Void)?
    public var onPreview: ((WindowPreview) -> Void)?
    /// How a drop of files went on the host (`sendFiles`).
    public var onFilesDropped: ((FileDropResult) -> Void)?
    /// Another device fetched one of this client's windows from the host.
    /// Only from a host that serves several devices, to a client whose
    /// hello says `multiDevice`.
    public var onWindowTaken: ((WindowTaken) -> Void)?
    /// Main queue: the host takes dropped files.
    public private(set) var takesFiles = false
    /// Main queue: the host names the files copied there and sends them
    /// (`fetchCopiedFiles`), and takes files only to be saved
    /// (`sendFiles(saveOnly:)`). Only for a hello that says `hostFiles`.
    public private(set) var sendsFiles = false
    /// Files copied on the host by this client's user (none: what is copied
    /// there now is not files).
    public var onCopiedFiles: ((CopiedFiles) -> Void)?
    /// Files coming from the host, and where they go.
    private lazy var intake = makeIntake()
    private let fetchLock = NSLock()
    private var fetchFolders: [UInt32: URL] = [:]
    /// Main queue: who waits for the files of a `fetchCopiedFiles`.
    private var fetches: [UInt32: Fetch] = [:]
    private struct Fetch {
        var total = 1
        let progress: (Double) -> Void
        let done: ([URL]?) -> Void
    }
    /// The host's virtual microphone and who records from it. A host older
    /// than version 5 never says.
    public var onMicrophone: ((MicrophoneState) -> Void)?
    /// A picture every now and then: capture to screen delay in seconds, and
    /// bits per second, over the last few seconds.
    public var onStats: ((Double, Double) -> Void)?

    // The remote and files pages: what the host tells them (main queue).
    // MARK: Sound remote (sound)
    /// The Mac's sound output, the apps playing there, and what is sent
    /// without a window (`Hello.soundRemote`).
    public var onSoundState: ((SoundState) -> Void)?
    public var onSoundApps: (([SoundApp]) -> Void)?
    public var onSoundListening: ((SoundListening) -> Void)?

    // MARK: Screen remote (screen)
    /// How the Mac's screen is (`screenState`), the answer to each of the
    /// screen remote's messages.
    public var onScreenState: ((ScreenState) -> Void)?

    /// Main queue. Asks a host whose welcome says `screenRemote` for a
    /// picture of its displays. It arrives in `folder` (made if need be),
    /// a file for each display, as copied files do: `progress` (0 to 1) now
    /// and then, then `done` once, with the files, or nil when they could
    /// not all come.
    public func fetchScreenshot(into folder: URL, progress: @escaping (Double) -> Void,
                                done: @escaping ([URL]?) -> Void) {
        let id = UInt32.random(in: 1...UInt32.max)
        guard connection != nil, fetches[id] == nil else { return done(nil) }
        fetches[id] = Fetch(progress: progress, done: done)
        fetchLock.withLock { fetchFolders[id] = folder }
        send(.screenshot(id: id))
        Log.info("net: asked for a screenshot (\(id))")
    }

    /// The answers to `ClientMessage.nowPlaying`.
    public var onNowPlaying: ((NowPlaying) -> Void)?

    /// The answers to `ClientMessage.screenPicture`.
    public var onScreenPicture: ((ScreenPicture) -> Void)?

    // MARK: Mac tools (tools)
    /// The host's answers to `ClientMessage.tools`.
    public var onTools: ((MacToolsReply) -> Void)?

    // MARK: Entire Screen (entire-screen)
    /// How the entire screen is (`HostMessage.entireScreen`), after it was
    /// asked for.
    public var onEntireScreen: ((EntireScreenInfo) -> Void)?

    // MARK: Folders (folders)
    /// The host's answers about its folders, but for reads (FolderClient.swift).
    public var onFolders: ((FolderReply) -> Void)?
    /// Reads of the host's files under way (`readFile`).
    let folderReads = FolderReads()
    /// For sending files into a folder (`sendFiles(_:intoFolder:)`).
    var folderConnection: PaperboatConnection? { connection }

    /// Gets the sound, straight from the network queue. Set before `connect`.
    public var audio: AudioPlayer?

    // Newest decoded picture waiting for the main queue. If the main queue is
    // busy, older pictures are dropped rather than shown late.
    private let slotLock = NSLock()
    private var slot: (CVPixelBuffer, VideoFrameHeader)?
    private var slotScheduled = false

    /// host clock − client clock (connection's queue).
    private var clock = ClockMatch()
    private var roundTrip = 0.0

    /// Delay of the pictures shown since the last report to the host.
    private var delaySum = 0.0
    private var delayCount = 0

    // Connection's queue: bytes of pictures that arrived, for the host's
    // rate control, and when it was last told (`videoReceived`).
    private var takesReceipts = false
    private var videoBytesIn = 0
    private var lastReceipt = 0.0
    private var receiptDue = false
    /// One receipt per this many seconds at most.
    private static let receiptInterval = 0.03

    private var stats = Stats()
    private struct Stats {
        var received = 0, shown = 0, bytes = 0
        var decodeSeconds = 0.0
        var delaySum = 0.0, delayMax = 0.0, delayCount = 0
        /// From the host's encoder to here: the link.
        var linkSum = 0.0, linkMax = 0.0, linkCount = 0
        var since = uptime()
    }

    public init(host: String, port: UInt16 = Paperboat.defaultPort) {
        self.host = host
        self.port = port
        // Made here, before any connection: a lazy property is not safe to
        // make first from the connection's queue and the main queue at once.
        _ = intake
    }

    /// `key` is the pairing key for this host, or the Scripts/deploy.sh
    /// secret. The hello goes out with the proof of which key this is
    /// (`DeviceProof`), and with the device's id when the key names it.
    /// An attempt that has got nowhere after `limit` seconds fails: long
    /// enough for the first connection through Tailscale, which can take
    /// several.
    public func connect(hello: Hello, key: PaperboatSecurity.PreSharedKey, limit: TimeInterval = 10) {
        DispatchQueue.main.async { self.onState?(.connecting) }
        let nw = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!,
                              using: PaperboatSecurity.parameters(keys: [key]))
        let connection = PaperboatConnection(nw, queue: queue)
        self.connection = connection

        decoder.onPicture = { [weak self] buffer, header, seconds in
            guard let self else { return }
            self.stats.decodeSeconds += seconds
            if header.keyframe { self.keyframeCame() }
            self.slotLock.lock()
            self.slot = (buffer, header)
            let schedule = !self.slotScheduled
            self.slotScheduled = true
            self.slotLock.unlock()
            if schedule {
                DispatchQueue.main.async { self.deliverPicture() }
            }
        }
        decoder.onFailure = { [weak self] in self?.needKeyframe() }

        connection.onReady = { [weak self, weak connection] in
            guard let self, let connection else { return }
            Log.info("net: connected to \(self.host):\(self.port)")
            self.greeted = true
            var hello = hello
            if hello.device == nil, !key.isLegacy { hello.device = key.identity }
            hello.proof = DeviceProof.make(with: key, on: nw)
            let codecs = AudioFrameHeader.Codec.playable
            if !codecs.isEmpty { hello.soundCodecs = codecs.map(\.rawValue) }
            connection.send(ClientMessage.hello(hello))
            self.startPings()
        }
        connection.onFrame = { [weak self] kind, data in self?.receive(kind, data) }
        connection.onClosed = { [weak self] error in
            guard let self else { return }
            Log.info("net: closed\(error.map { " (\($0))" } ?? "")")
            self.pingTimer?.cancel()
            self.pingTimer = nil
            self.keyframeRequest?.cancel()
            self.keyframeRequest = nil
            self.intake.cancelAll()
            DispatchQueue.main.async { for id in Array(self.fetches.keys) { self.endFetch(id, with: nil) } }
            let said = self.welcomed ? nil : self.refused
            // An orderly close in answer to the hello is a refusal even when
            // the reason did not arrive: hosts before protocol 4 hang up
            // before their notice is out.
            let turnedAway = !self.welcomed && (said != nil || (self.greeted && error == nil))
            // Turned away with a reason (missing permissions, versions that
            // differ): that reason is what the list says.
            let text = (turnedAway ? said : nil) ?? error.map { Self.explain($0, legacy: key.isLegacy) } ?? L("已断开连接。", "Disconnected.")
            // A link that fails ends with an error; the host closing ends
            // without one.
            let farewell = self.farewellHeard
            let problem = turnedAway ? Problem.turnedAway
                : Self.problem(welcomed: self.welcomed, saysGoodbye: self.saysGoodbye, farewell: farewell, error: error)
            DispatchQueue.main.async {
                guard !self.finished else { return }
                self.refusal = said
                self.farewell = farewell
                self.problem = problem
                self.onState?(.failed(text))
            }
        }
        connection.start()
        queue.asyncAfter(deadline: .now() + limit) { [weak self, weak connection] in
            // A host can answer pings before it has accepted the hello.
            guard let self, let connection, !self.welcomed, !connection.isClosed else { return }
            Log.info("net: no connection to \(self.host):\(self.port) after \(Int(limit)) s")
            connection.end(NWError.posix(.ETIMEDOUT))
        }
    }

    public func disconnect() {
        finished = true
        connection?.cancel()
    }

    public func send(_ message: ClientMessage) {
        // Stopping Entire Screen ourselves gets no answer from the host.
        if case .entireScreen(nil) = message {
            queue.async { self.endPictures() }
        }
        connection?.send(message)
    }

    /// A piece of this device's microphone, for the host's apps. Any queue.
    /// Dropped while much waits to be sent: late sound is worth nothing, and
    /// it must not hold up the input that shares the connection.
    public func sendAudio(_ header: AudioFrameHeader, _ samples: Data) {
        guard let connection, connection.pendingBytes < 200_000 else { return }
        connection.send(.audio, header.encoded(with: samples))
    }

    /// Why a session that was not turned away is over. Only `.dropped` and
    /// its like are worth coming straight back for: after `.endedByHost`,
    /// another device may have the host's one place.
    static func problem(welcomed: Bool, saysGoodbye: Bool, farewell: Farewell?, error: Error?) -> Problem {
        if farewell != nil { return welcomed ? .endedByHost : error.map(problem) ?? .dropped }
        if let error { return problem(error) }
        return welcomed && !saysGoodbye ? .endedByHost : .dropped
    }

    private static func problem(_ error: Error) -> Problem {
        switch error {
        case NWError.posix(.ECONNREFUSED): return .refused
        case NWError.posix(let code) where [.ETIMEDOUT, .EHOSTUNREACH, .ENETUNREACH, .EHOSTDOWN, .ENETDOWN].contains(code):
            return .unreachable
        case NWError.tls: return .keyRejected
        case NWError.dns(let code) where code == DNSServiceErrorType(kDNSServiceErr_PolicyDenied): return .localNetworkDenied
        case NWError.dns: return .unknownName
        default: return .dropped
        }
    }

    private static func explain(_ error: Error, legacy: Bool) -> String {
        if case NWError.posix(let code) = error {
            switch code {
            case .ECONNREFUSED: return L("对方 Mac 上的 Paperboat Host 没有在运行。", "Paperboat Host isn't running on the other Mac.")
            case .ETIMEDOUT, .EHOSTUNREACH, .ENETUNREACH, .EHOSTDOWN: return L("连不上对方 Mac，请确认两台 Mac 在同一个网络。", "Can't reach the other Mac. Check that both Macs are on the same network.")
            case .ENETDOWN: return L("此 Mac 未连接到网络。", "This Mac isn't connected to a network.")
            case .ECONNRESET, .ECONNABORTED, .EPIPE, .ENOTCONN: return L("与另一台 Mac 的连接已中断。", "The connection to the other Mac was interrupted.")
            default: break
            }
        }
        if case NWError.tls = error {
            return legacy
                ? L("密钥和对方 Mac 不一致。点「配对」和它配对，或重新运行 Scripts/deploy.sh。", "This Mac's key doesn't match the other Mac's. Click Pair to pair with it, or run Scripts/deploy.sh again.")
                : L("对方 Mac 不再认这台 Mac 的配对，可能已在那边移除。点「配对」重新配对。", "The other Mac no longer accepts this Mac's pairing; it may have been removed there. Click Pair to pair again.")
        }
        if case NWError.dns = error { return L("找不到这台 Mac，请检查主机名。", "Can't find this Mac. Check the host name.") }
        // The system's own description is in English whatever the
        // interface's language; it is in the log (net: closed …).
        return L("已断开连接。", "Disconnected.")
    }

    // MARK: Receiving (network queue)

    private func receive(_ kind: FrameKind, _ data: Data) {
        switch kind {
        case .video:
            videoBytesIn += data.count
            sendReceipt()
            guard let (header, picture) = VideoFrameHeader.decode(data) else { return decoder.lostPicture() }
            stats.received += 1
            stats.bytes += data.count
            if let offset = clock.offset {
                let link = uptime() + offset - Double(header.encodeTime) / 1e9
                stats.linkSum += link
                stats.linkMax = max(stats.linkMax, link)
                stats.linkCount += 1
            }
            decoder.decode(header, picture)
            if uptime() - stats.since >= 5 { report() }
        case .videoFormat:
            guard let format = VideoFormat.decode(data) else { return decoder.lostFormat() }
            decoder.configure(format)
        case .audio:
            if let (header, samples) = AudioFrameHeader.decode(data) { audio?.receive(header, samples) }
        case .file:
            guard let (header, bytes) = FileChunkHeader.decode(data) else { return }
            // A piece of a file read from the host's folders, or of files it sends.
            if header.file == FileRead.frameMark { folderReads.receive(header, bytes) } else { intake.receive(header, bytes) }
        case .control:
            do {
                handle(try JSONDecoder().decode(HostMessage.self, from: data))
            } catch {
                Log.error("net: undecodable message: \(error)")
            }
        }
    }

    private func handle(_ message: HostMessage) {
        switch message {
        case .pong(let id, let clientTime, let hostTime):
            pulse.answered(id)
            let now = uptime()
            roundTrip = now - clientTime
            clock.slept(sleptSeconds(), now: now)
            clock.answered(sent: clientTime, hostTime: hostTime, now: now)
        case .welcome(let welcome):
            welcomed = true
            saysGoodbye = welcome.multiDevice == true
            takesReceipts = welcome.videoReceipts == true
            Log.info("net: welcome from \(welcome.hostName)")
            DispatchQueue.main.async {
                self.takesFiles = welcome.files == true
                self.sendsFiles = welcome.sendsFiles == true
                self.onState?(.ready(welcome))
            }
        case .stage(let stage):
            Log.info("net: stage \(stage.width)x\(stage.height), visible \(stage.visible)")
            DispatchQueue.main.async { self.onStage?(stage) }
        case .stageClosed:
            endPictures()
            Log.info("net: stage closed")
            DispatchQueue.main.async { self.onStage?(nil) }
        case .windowList(let windows, let icons):
            DispatchQueue.main.async { self.onWindowList?(windows, icons) }
        case .pulled(let id, let ok, let text):
            DispatchQueue.main.async { self.onPulled?(id, ok, text) }
        case .geometry(let geometry):
            DispatchQueue.main.async { self.onGeometry?(geometry) }
        case .cursor(let shape):
            DispatchQueue.main.async { self.onCursor?(shape) }
        case .cursorID(let id):
            DispatchQueue.main.async { self.onCursorID?(id) }
        case .goodbye(let farewell):
            Log.info("net: the host ends the session: \(farewell.rawValue)")
            farewellHeard = farewell
        case .notice(let text):
            if !welcomed { refused = text }
            Log.info("net: notice: \(text)")
            DispatchQueue.main.async { self.onNotice?(text) }
        case .clipboard(let content):
            DispatchQueue.main.async { self.onClipboard?(content) }
        case .menus(let bar):
            DispatchQueue.main.async { self.onMenus?(bar) }
        case .shape(let shape):
            DispatchQueue.main.async { self.onShape?(shape) }
        case .placed(let id, let frame):
            DispatchQueue.main.async { self.onPlaced?(id, frame) }
        case .preview(let preview):
            DispatchQueue.main.async { self.onPreview?(preview) }
        case .appIcon(let icon):
            DispatchQueue.main.async { self.onAppIcon?(icon) }
        case .appList(let apps):
            DispatchQueue.main.async { self.onAppList?(apps) }
        case .launchIcon(let icon):
            DispatchQueue.main.async { self.onLaunchIcon?(icon) }
        case .appOpened(let opened):
            Log.info("net: the host opened \(opened.path): window \(opened.windowID.map(String.init) ?? "none")\(opened.failure.map { ", " + $0 } ?? "")")
            DispatchQueue.main.async { self.onAppOpened?(opened) }
        case .desktop(let desktop):
            Log.info("net: the host's desktop is \(desktop.box.cgRect), its own displays \(desktop.own.cgRect)")
            DispatchQueue.main.async { self.onDesktop?(desktop) }
        case .microphone(let state):
            Log.info("net: microphone \(state.device ?? "none"), recording: \(state.recording)")
            DispatchQueue.main.async { self.onMicrophone?(state) }
        case .handOver(let over):
            Log.info("net: the host hands over \(over.windowID) at the \(over.edge.rawValue) edge")
            DispatchQueue.main.async { self.onHandOver?(over) }
        case .cursorVisible:
            break
        case .filesDropped(let result):
            Log.info("net: drop \(result.id): saved \(result.saved), taken \(result.taken)")
            DispatchQueue.main.async { self.onFilesDropped?(result) }
        case .windowTaken(let taken):
            Log.info("net: \(taken.by) took window \(taken.windowID)")
            DispatchQueue.main.async { self.onWindowTaken?(taken) }
        case .copiedFiles(let copied):
            Log.info("net: \(copied.files.count) files copied on the host (\(copied.id))")
            DispatchQueue.main.async { self.onCopiedFiles?(copied) }
        case .sendingFiles(let drop):
            let wanted = fetchLock.withLock { fetchFolders[drop.id] != nil }
            guard wanted else { return Log.error("net: files \(drop.id) sent unasked") }
            Log.info("net: files \(drop.id) coming: \(drop.files.count), \(drop.totalSize) bytes")
            DispatchQueue.main.async { self.fetches[drop.id]?.total = max(drop.totalSize, 1) }
            intake.begin(drop)
        case .sendingFailed(let id):
            Log.error("net: the host could not send files \(id)")
            intake.cancel(id)
            DispatchQueue.main.async { self.endFetch(id, with: nil) }

        // MARK: Sound remote (sound)
        case .soundState(let state):
            DispatchQueue.main.async { self.onSoundState?(state) }
        case .soundApps(let apps):
            DispatchQueue.main.async { self.onSoundApps?(apps) }
        case .soundListening(let listening):
            DispatchQueue.main.async { self.onSoundListening?(listening) }
        case .nowPlaying(let playing):
            DispatchQueue.main.async { self.onNowPlaying?(playing) }

        // MARK: Screen remote (screen)
        case .screenState(let state):
            DispatchQueue.main.async { self.onScreenState?(state) }
        case .screenPicture(let picture):
            DispatchQueue.main.async { self.onScreenPicture?(picture) }

        // MARK: Mac tools (tools)
        case .tools(let reply):
            DispatchQueue.main.async { self.onTools?(reply) }

        // MARK: Folders (folders)
        case .folders(let reply):
            receiveFolders(reply)

        // MARK: Entire Screen (entire-screen)
        case .entireScreen(let info):
            if info.state == .ended || info.state == .failed { endPictures() }
            Log.info("net: entire screen \(info.state.rawValue), \(info.display?.name ?? "no display") \(info.pixelWidth)x\(info.pixelHeight)")
            DispatchQueue.main.async { self.onEntireScreen?(info) }
        }
    }

    private func deliverPicture() {
        slotLock.lock()
        let pending = slot
        slot = nil
        slotScheduled = false
        slotLock.unlock()
        guard let (buffer, header) = pending else { return }
        onPicture?(buffer, header)
        let now = uptime()
        queue.async {
            self.stats.shown += 1
            if let offset = self.clock.offset {
                let delay = now + offset - Double(header.captureTime) / 1e9
                self.stats.delaySum += delay
                self.stats.delayMax = max(self.stats.delayMax, delay)
                self.stats.delayCount += 1
                self.delaySum += delay
                self.delayCount += 1
            }
        }
    }

    /// Connection's queue. Tells the host what has arrived, at once or when
    /// the last receipt is long enough ago.
    private func sendReceipt() {
        guard takesReceipts, !receiptDue, connection?.isClosed == false else { return }
        let wait = lastReceipt + Self.receiptInterval - uptime()
        guard wait > 0 else {
            lastReceipt = uptime()
            connection?.send(ClientMessage.videoReceived(bytes: videoBytesIn))
            return
        }
        receiptDue = true
        queue.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self else { return }
            self.receiptDue = false
            self.sendReceipt()
        }
    }

    /// Connection's queue. The pictures cannot be read before a keyframe:
    /// asks for one until one has been decoded.
    private func needKeyframe() {
        guard let wait = keyframes.needed(now: uptime()) else { return }
        requestKeyframe(after: wait)
    }

    private func keyframeCame() {
        keyframes.came(now: uptime())
        keyframeRequest?.cancel()
        keyframeRequest = nil
    }

    /// The next stage has its own encoder. It owes us no picture of this one.
    private func endPictures() {
        keyframeRequest?.cancel()
        keyframeRequest = nil
        keyframes = KeyframeRequests()
        delaySum = 0
        delayCount = 0
    }

    private func requestKeyframe(after wait: Double) {
        keyframeRequest?.cancel()
        let request = DispatchWorkItem { [weak self] in
            guard let self, let connection = self.connection, !connection.isClosed else { return }
            let next = self.keyframes.asked(now: uptime())
            connection.send(ClientMessage.requestKeyframe)
            self.requestKeyframe(after: next)
        }
        keyframeRequest = request
        if wait > 0 { queue.asyncAfter(deadline: .now() + wait, execute: request) } else { request.perform() }
    }

    /// Tells the host the pointer crossed one of this Mac's edges, the time
    /// (this Mac's uptime) turned into the host's clock. Nothing before the
    /// clocks are matched by the first answer to a ping.
    public func sendCrossing(_ kind: PointerCrossing.Kind, edge: ScreenEdge, time: Double) {
        queue.async {
            guard let offset = self.clock.offset else { return }
            self.connection?.send(ClientMessage.crossing(PointerCrossing(kind: kind, edge: edge, time: time + offset)))
        }
    }

    private func startPings() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 1.0)
        timer.setEventHandler { [weak self] in
            guard let self, let connection = self.connection, !connection.isClosed else { return }
            guard self.pulse.beat(arrivals: connection.arrivals, bulk: connection.bulkBytesSent) else {
                Log.info("net: nothing arrives from \(self.host) any more; giving the connection up")
                return connection.end(NWError.posix(.ETIMEDOUT))
            }
            self.ping()
            if self.delayCount > 0 {
                connection.send(ClientMessage.videoDelay(seconds: self.delaySum / Double(self.delayCount)))
                self.delaySum = 0
                self.delayCount = 0
            }
        }
        timer.resume()
        pingTimer = timer
    }

    /// The network changed, or this device woke (`NetworkWatch`): the
    /// connection may be gone without anyone having said so. A ping goes out
    /// now, and without a sign of life the connection ends in a few seconds.
    /// Nothing to an attempt still under way, which has a limit of its own.
    public func checkLink() {
        queue.async {
            guard self.greeted, let connection = self.connection, !connection.isClosed else { return }
            self.pulse.doubt(arrivals: connection.arrivals)
            self.ping()
            // The system may have kept the decoder from an app in the background.
            if let wait = self.keyframes.hurry(now: uptime()) { self.requestKeyframe(after: wait) }
        }
    }

    private func ping() {
        guard let connection else { return }
        clock.slept(sleptSeconds(), now: uptime())
        pingID &+= 1
        pulse.pinged(pingID, bulk: connection.bulkBytesSent)
        connection.send(ClientMessage.ping(id: pingID, clientTime: uptime()))
    }

    private func report() {
        let span = uptime() - stats.since
        let decode = stats.received > 0 ? stats.decodeSeconds / Double(stats.received) * 1000 : 0
        let delay = stats.delayCount > 0 ? stats.delaySum / Double(stats.delayCount) * 1000 : 0
        let rate = Double(stats.bytes) * 8 / span
        let link = stats.linkCount > 0 ? stats.linkSum / Double(stats.linkCount) * 1000 : 0
        Log.info(String(format: "video: %.0f fps received, %.0f shown, link %.0f ms avg / %.0f ms max, decode %.1f ms, capture→screen %.0f ms avg / %.0f ms max, round trip %.1f ms, %.1f Mbit/s",
                        Double(stats.received) / span, Double(stats.shown) / span, link, stats.linkMax * 1000, decode, delay,
                        stats.delayMax * 1000, roundTrip * 1000, rate / 1e6))
        if let onStats { DispatchQueue.main.async { onStats(delay / 1000, rate) } }
        stats = Stats()
    }
}

// MARK: - Dropped files

extension RemoteSession {
    /// A file to send: where it is on this device, and the name it gets on the host.
    public struct OutgoingFile {
        public var url: URL
        public var name: String

        public init(url: URL, name: String? = nil) {
            self.url = url
            self.name = name ?? url.lastPathComponent
        }
    }

    /// Sends `files` to be dropped at `point` (stage points), for a host that
    /// `takesFiles`. Their bytes go out in pieces, each only once what was
    /// sent before has left, so that touches and keys are never stuck behind a
    /// large file. `progress` (0 to 1) and `sent` are called on the
    /// main queue; `sent` is false when a file could not be read or the
    /// connection ended. The host's answer arrives at `onFilesDropped`.
    /// Returns the drop's id, or nil when there was nothing to send.
    @discardableResult
    public func sendFiles(_ files: [OutgoingFile], at point: CGPoint, saveOnly: Bool = false,
                          progress: @escaping (Double) -> Void = { _ in },
                          sent: @escaping (Bool) -> Void = { _ in }) -> UInt32? {
        guard let connection, !saveOnly || sendsFiles else { return nil }
        let sizes = files.map { (try? $0.url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? nil }
        guard !files.isEmpty, files.count <= FileDrop.maxFiles, sizes.allSatisfy({ $0 != nil }) else { return nil }
        let id = UInt32.random(in: 1...UInt32.max)
        let drop = FileDrop(id: id, x: point.x, y: point.y,
                            files: zip(files, sizes).map { FileDrop.File(name: FileDrop.safeName($0.name), size: $1 ?? 0) },
                            saveOnly: saveOnly ? true : nil)
        guard drop.totalSize <= FileDrop.limit else { return nil }
        send(.dropFiles(drop))
        Log.info("net: drop \(id): \(files.count) files, \(drop.totalSize) bytes \(saveOnly ? "to save" : "at \(point)")")
        FileSender.send(files.map(\.url), as: drop, over: connection, progress: progress, sent: sent)
        return id
    }
}

// MARK: - Files copied on the host

extension RemoteSession {
    /// Asks for the files of `copied`, for a host that `sendsFiles`. They
    /// arrive in `folder` (made if need be), under their own names. Main
    /// queue: `progress` (0 to 1) now and then, then `done` once, with the
    /// files, or nil when they could not all come.
    public func fetchCopiedFiles(_ copied: CopiedFiles, into folder: URL,
                                 progress: @escaping (Double) -> Void, done: @escaping ([URL]?) -> Void) {
        guard sendsFiles, connection != nil, !copied.files.isEmpty, fetches[copied.id] == nil else { return done(nil) }
        fetches[copied.id] = Fetch(total: max(copied.totalSize, 1), progress: progress, done: done)
        fetchLock.withLock { fetchFolders[copied.id] = folder }
        send(.fetchCopiedFiles(id: copied.id))
        Log.info("net: asked for copied files \(copied.id)")
    }

    private func makeIntake() -> FileIntake {
        let intake = FileIntake(label: "paperboat.client.files.in") { [weak self] drop in
            self?.fetchLock.withLock { self?.fetchFolders[drop.id] }
                ?? FileManager.default.temporaryDirectory.appendingPathComponent("Received", isDirectory: true)
        }
        intake.onProgress = { [weak self] drop, bytes in
            DispatchQueue.main.async {
                guard let fetch = self?.fetches[drop.id] else { return }
                fetch.progress(min(Double(bytes) / Double(fetch.total), 1))
            }
        }
        intake.onComplete = { [weak self] drop, urls in
            DispatchQueue.main.async { self?.endFetch(drop.id, with: urls) }
        }
        intake.onFailed = { [weak self] drop in
            DispatchQueue.main.async { self?.endFetch(drop.id, with: nil) }
        }
        return intake
    }

    /// Main queue.
    private func endFetch(_ id: UInt32, with urls: [URL]?) {
        fetchLock.withLock { _ = fetchFolders.removeValue(forKey: id) }
        guard let fetch = fetches.removeValue(forKey: id) else { return }
        Log.info("net: copied files \(id) \(urls == nil ? "did not come" : "are in")")
        fetch.done(urls)
    }
}

