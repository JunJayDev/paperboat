import AppKit
import PaperboatKit
import PaperboatPrivate
import Network
import ScreenCaptureKit

/// Everything the host does for one connected client. Several devices
/// have a session each, side by side, with a stage each; what this Mac has
/// only once (pointer, keyboard, front app, input source, microphone) they
/// share through `HostShared`.
final class Session {
    /// Posted on the main queue when a device was turned away because this
    /// Mac has not allowed Paperboat Host yet: the setup window comes forward.
    static let turnedAwayForPermissions = Notification.Name("PaperboatHostTurnedAwayForPermissions")

    private let connection: PaperboatConnection
    /// Serial queue for everything arriving from the client. Input events are
    /// posted from here, so nothing slow may run on it.
    private let queue = DispatchQueue(label: "paperboat.session", qos: .userInteractive)
    /// Accessibility calls can block on a busy app; they get their own queue.
    private let windowQueue = DispatchQueue(label: "paperboat.windows", qos: .userInitiated)
    /// Listing the apps this Mac could open, drawing their icons and waiting
    /// for one to show a window take long: not on the windows' queue.
    private let launchQueue = DispatchQueue(label: "paperboat.apps", qos: .userInitiated)
    private(set) var clientName: String?
    private var clientVersion = 0
    /// The client copes with other devices: it is told `windowTaken`, and
    /// which device has a window (`Hello.multiDevice`).
    private(set) var multiDevice = false
    /// Main queue. There is a stage (being built, or up).
    private(set) var hasStage = false
    /// The client's window that last had the keyboard, made the host's key
    /// window again when the keyboard comes back to this device. Session queue.
    private var lastFocused: UInt32?
    /// The input source the client last asked for, selected whenever this
    /// device has the keyboard. Main queue.
    private var wantedInputSource: String?
    /// Input left out while another device held a button or key, since it
    /// was last said in the log. Session queue.
    private var leftOut = 0
    /// The keyboard came here from another device, whose window may be in
    /// front: before keys or text, this device's window is brought forward.
    /// Session queue.
    private var needsFocus = false
    /// The device's name for the log, on the session queue.
    private var label = "the client"
    /// What the other sessions may ask of this one from any queue: its
    /// device's name and the windows on its stage.
    private let peerLock = NSLock()
    private var peerName = ""
    private var peerDirector: WindowDirector?
    /// The client pulls the windows handed over to it (`Hello.handOver`).
    private(set) var takesHandOver = false
    /// The client's displays' UUIDs (`Hello.displays`).
    private(set) var clientDisplays: [String] = []
    /// Windows handed over and not pulled yet: where each was before it was
    /// dragged to the edge. Main queue.
    private var handOverHomes: [UInt32: CGRect] = [:]
    /// The client's interface language; the notices below are worded in it.
    private var clientChinese = Language.chinese
    private var ended = false

    /// What exists while windows are being ferried. Set and cleared on `queue`.
    private struct Active {
        let stage: Stage
        let director: WindowDirector
        let video: VideoPipeline
        let injector: Injector
        let shapes: WindowShapes
        let audio: AudioCapture
        let dock: DockKeeper
        let pointer: PointerGuard
    }
    private var active: Active?
    /// Whether the client wants the sound, and the processes owning windows on
    /// the stage whose sound it is (`StageSound`). Session queue.
    private var soundWanted = false
    /// The client's caps on the pictures. Session queue.
    private var videoLimits = VideoLimits()
    private var stageApps: Set<pid_t> = []
    private let cursor = CursorTracker()
    private let previews = WindowPreviews()
    /// Small pictures of this Mac's display, for the Apple Watch.
    private let pictures = ScreenPictures()
    private let tunnel: Bool
    // Session queue. Bulk artwork must not sit ahead of the first picture
    // on the ordered socket. Keep only the newest request for each item.
    private var artwork = ArtworkQueue()
    private var artworkTimer: DispatchWorkItem?
    /// The apps whose small icons went with the window list: once for each,
    /// the client keeps them. `listQueue`.
    private var sentCatalogIcons = Set<Int32>()
    /// The window list and the pictures of its windows leave from here, in
    /// the order `sentPictures` is told of them. Over Tailscale it is the
    /// session queue, where the pictures wait for their turn (`artwork`).
    private let listQueue: DispatchQueue
    /// List queue. Which pictures this client has already.
    private var sentPictures = SentPictures()
    // The preview request normally follows listWindows on the same connection.
    // Reuse that scan on windowQueue instead of asking every app twice.
    private var recentCatalog: (time: Double, ids: [CGWindowID])?
    /// Files the client drops on a window or sends to be saved.
    private let files = FileReceiver.make()
    /// Plays the client's microphone to this Mac's apps.
    private let microphone: VirtualMicrophone
    /// The client understands `HostMessage.microphone`, and has been told
    /// the state last sent. Session queue.
    private var microphoneClient = false
    private var microphoneSent: MicrophoneState?
    /// The client asked to be told the shape of this Mac's desktop. Main queue.
    private var desktopObserver: NSObjectProtocol?
    private var desktopSent: HostDesktop?
    private var desktopTimer: Timer?

    // Main queue: bringing the stage up and taking it down.
    private var stageWaiters: [(Active?) -> Void] = []
    private var openingStage: OpeningTimer?
    private var creatingStage: Bool { openingStage != nil }
    private var pullsInFlight = 0
    /// The windows of those pulls until the stage is there. Main queue.
    private var pulling: Set<CGWindowID> = []
    /// Nil while the stage has windows; otherwise since when it has had none.
    private var emptySince: Double?
    private var idleTimer: Timer?
    /// How long an empty stage is kept, in case another window follows.
    private static let emptyStageGrace = 3.0

    /// When the client last sent mouse or key input. The host's clipboard is
    /// passed to the client only shortly after that: a copy the client's user
    /// just made, not whatever someone at the host happens to copy. A window
    /// that opens shortly after is the user's doing as well.
    private var lastInput = 0.0 {
        didSet { active?.director.acted(at: lastInput) }
    }
    private var clipboardTimer: Timer?
    private var clipboardSeen = Clipboard.changeCount
    /// Change count produced by writing the client's clipboard here.
    private var clipboardApplied = -1
    /// The content last received from or sent to the client.
    private var clipboardDigest: Data?
    /// The client takes files from here (`Hello.hostFiles`). Main queue.
    private var takesHostFiles = false
    /// The files last copied by the client's user, as the client was told
    /// of them (`copiedFiles`). Main queue.
    private var copied: (id: UInt32, urls: [URL])?

    // MARK: Entire Screen (entire-screen)
    /// Shows one of this Mac's own displays to the client (EntireScreen.swift).
    /// A connection carries one picture at a time: asking for the entire
    /// screen sends the stage's windows home first, and a pull ends it.
    private let entireScreen: EntireScreenHost
    /// Main queue. While a stage comes up or goes home the device can
    /// change its mind about which display to show, or stop looking.
    private var screenRequest = 0
    /// Main queue. The client looks at one of this Mac's displays.
    var showsEntireScreen: Bool { entireScreen.running }
    /// Session queue. Where input goes: the stage's windows, or the display
    /// the client looks at.
    private var injector: Injector? { active?.injector ?? entireScreen.injector }
    private var video: VideoPipeline? { active?.video ?? entireScreen.video }

    /// All called on the main queue.
    var onHello: ((Hello) -> Void)?
    var onEnded: (() -> Void)?
    var onChange: (() -> Void)?
    /// The pointer left or came onto the client at one of its edges.
    var onCrossing: ((PointerCrossing) -> Void)?

    /// The connection itself, for `DeviceProof`.
    var nw: NWConnection { connection.nw }

    init(connection: NWConnection, microphone: VirtualMicrophone) {
        self.connection = PaperboatConnection(connection, queue: queue)
        tunnel = TailscaleAddress.contains(connection.endpoint) || SlowLink.commandLineRate != nil
        listQueue = tunnel ? queue : DispatchQueue(label: "paperboat.list", qos: .userInitiated)
        self.microphone = microphone
        entireScreen = EntireScreenHost(connection: self.connection, queue: queue)
        entireScreen.label = { [weak self] in self?.peerLabel ?? "" }
        entireScreen.onRunning = { [weak self] running in self?.entireScreenRunning(running) }
    }

    private func drainArtwork() {
        guard artworkTimer == nil, !connection.isClosed, !artwork.isEmpty else { return }
        let message = artwork.next(pending: connection.pendingBytes, now: uptime())
        if let message {
            if case .preview(let picture) = message { sentPictures.went(picture.windowID) }
            connection.send(message)
        }
        guard !artwork.isEmpty else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.artworkTimer = nil
            self?.drainArtwork()
        }
        artworkTimer = work
        queue.asyncAfter(deadline: .now() + (message == nil ? 0.08 : 0.12), execute: work)
    }

    func start() {
        connection.onFrame = { [weak self] kind, data in
            guard let self else { return }
            switch kind {
            case .control:
                do {
                    self.handle(try JSONDecoder().decode(ClientMessage.self, from: data))
                } catch {
                    Log.error("session: undecodable message: \(error)")
                }
            case .audio:
                // The client's microphone, sent only once this session has
                // told it that an app records.
                guard self.microphoneClient, HostShared.host.microphoneHolder === self,
                      let (header, samples) = AudioFrameHeader.decode(data) else { return }
                self.microphone.receive(header, samples)
            case .file:
                guard let (header, bytes) = FileChunkHeader.decode(data) else { return }
                self.files.receive(header, bytes)
            case .video, .videoFormat:
                break
            }
        }
        files.onComplete = { [weak self] drop, urls in self?.dropFiles(drop, urls) }
        files.onFailed = { [weak self] drop in
            self?.connection.send(HostMessage.filesDropped(FileDropResult(id: drop.id, saved: false, taken: false)))
        }
        connection.onClosed = { [weak self] error in
            Log.info("session: connection closed\(error.map { " (\($0))" } ?? "")")
            DispatchQueue.main.async { self?.teardown() }
        }
        connection.start()
    }

    /// `completion` runs on the main queue once the stage is gone.
    /// `afterSending`: the client was just told why; let that reach it.
    func close(reason: String, afterSending: Bool = false, completion: (() -> Void)? = nil) {
        Log.info("session: closing: \(reason)")
        if afterSending { connection.cancelAfterSending() } else { connection.cancel() }
        teardown(completion: completion)
    }

    /// Main queue. Turns a device away with a word on why.
    func refuse(_ notice: String, reason: String) {
        connection.send(HostMessage.notice(notice))
        close(reason: reason, afterSending: true)
    }

    /// Ends a session that was under way, telling a client that knows the
    /// word why: one that is merely cut off comes back by itself.
    func end(reason: String, farewell: Farewell, completion: (() -> Void)? = nil) {
        let knows = clientVersion >= 4 && !ended
        if knows { connection.send(HostMessage.goodbye(farewell)) }
        close(reason: reason, afterSending: knows, completion: completion)
    }

    /// Main queue. Puts every window back and removes the stage.
    private func teardown(completion: (() -> Void)? = nil) {
        guard !ended else {
            completion?()
            return
        }
        ended = true
        // A pull waiting for its stage holds the session. The build, if it
        // has begun, will discard the stage when the check comes back.
        stageWaiters = []
        if let openingStage { StageCheck.cancel(openingStage) }
        HostShared.host.unregister(self)
        // The microphone may go to a device still here.
        HostShared.host.sessions.forEach { $0.refreshMicrophone() }
        files.cancelAll()
        desktopTimer?.invalidate()
        if let desktopObserver { NotificationCenter.default.removeObserver(desktopObserver) }
        desktopObserver = nil
        entireScreen.stop()
        closeStage(completion: completion)
        onEnded?()
    }

    // MARK: Stage

    /// Main queue. Hands over the stage, creating it first if need be.
    private func withStage(for screen: ScreenInfo, _ body: @escaping (Active?) -> Void) {
        if let existing = queue.sync(execute: { active }) {
            return body(existing)
        }
        stageWaiters.append(body)
        guard !creatingStage else { return }
        hasStage = true
        previews.giveWay()
        let opening = OpeningTimer()
        openingStage = opening
        // Windows that a host before this one left behind go home first.
        HomeKeeper.shared.whenReturned { [weak self] in self?.makeStage(for: screen, opening: opening) }
    }

    /// Main queue. The part of `withStage` that makes the stage.
    private func makeStage(for screen: ScreenInfo, opening: OpeningTimer) {
        guard !ended else { return }
        let visible = CGSize(width: screen.visibleWidth.rounded(), height: screen.visibleHeight.rounded())
        // The stage refreshes as often as the client's screen can show.
        let refresh = min(max(screen.refreshRate.rounded(), 60), 120)
        // Any of them may come back to the stage by itself (StageStrays).
        let windowsBefore = ServerWindow.all()
        Stage.create(visibleSize: visible, scale: screen.scale, refreshRate: refresh, opening: opening,
                     needed: { [weak self] in self?.ended == false }) { [weak self] stage in
            guard let self else { return stage?.destroy() ?? () }
            self.openingStage = nil
            let waiters = self.stageWaiters
            self.stageWaiters = []
            guard let stage, !self.ended else {
                opening.failed(stage == nil ? "no stage" : "the device left")
                stage?.destroy()
                self.hasStage = false
                if !self.ended {
                    self.connection.send(HostMessage.notice(self.text("对方 Mac 没能建立用来放窗口的虚拟显示器。",
                                                                          "The other Mac couldn't create the virtual display for the windows.")))
                }
                return waiters.forEach { $0(nil) }
            }

            let director = WindowDirector(stage: stage, windowsBefore: windowsBefore, wholeInSight: self.takesHandOver)
            director.acted(at: self.lastInput)
            director.expect(self.pulling)
            let video = VideoPipeline(stage: stage, director: director, connection: self.connection,
                                      fps: Int(stage.refreshRate), bitrate: 40_000_000)
            let shapes = WindowShapes(scale: stage.scale, displayID: stage.displayID)
            shapes.onShape = { [weak self] shape in self?.connection.send(HostMessage.shape(shape)) }
            let audio = AudioCapture(displayID: stage.displayID, connection: self.connection)
            video.onLayout = { [weak self, weak shapes, weak director] layout in
                // The system's cover over a window's buttons gets no window
                // of its own on the client, so needs no outline.
                shapes?.ensure(layout.windows.filter { $0.controlsOf == nil })
                // A fetched window counts whatever its level; any other only
                // as an ordinary window.
                let ordinary = layout.windows.filter { $0.layer == 0 }.map(\.pid)
                let apps = StageSound.apps(onStage: Set(layout.windows.map(\.pid)),
                                           shown: (director?.fetchedApps ?? []).union(ordinary),
                                           responsible: PaperboatResponsiblePID)
                self?.queue.async {
                    guard let self, let director, self.active?.director === director else { return }
                    self.stageApps = apps
                    self.updateSound()
                }
                let occupied = !layout.windows.isEmpty || !layout.minimized.isEmpty
                DispatchQueue.main.async {
                    guard let self, let director, self.peerLock.withLock({ self.peerDirector === director }) else { return }
                    if occupied {
                        self.emptySince = nil
                    } else if self.emptySince == nil {
                        self.emptySince = uptime()
                    }
                }
            }
            video.onCaptureStopped = { [weak self, weak video] error in
                DispatchQueue.main.async {
                    guard let self, let video else { return }
                    self.captureEnded(video, error)
                }
            }
            stage.pointerMargin = DockKeeper.margin
            let dock = DockKeeper(stage: stage, windowsBefore: windowsBefore)
            dock.start()
            let pointer = PointerGuard(stage: stage)
            pointer.start()
            let injector = Injector(stage: stage, pointer: pointer)
            injector.makeWay = { [weak director] point in director?.makeWay(at: point) ?? true }
            let created = Active(stage: stage, director: director, video: video,
                                 injector: injector, shapes: shapes, audio: audio, dock: dock,
                                 pointer: pointer)
            self.queue.sync {
                self.active = created
                video.limit(self.videoLimits)
            }
            self.peerLock.withLock { self.peerDirector = director }
            self.emptySince = uptime()

            // Before anything that refers to the stage.
            self.connection.send(HostMessage.stage(StageInfo(
                width: stage.size.width, height: stage.size.height,
                visible: StageRect(stage.visible), scale: stage.scale)))

            self.watchPointerAndClipboard()
            self.idleTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                self?.closeStageIfIdle()
            }
            // The windows below do not wait for it to run.
            video.start { [weak self, weak video] error in
                guard let error else { return }
                Log.error("session: video did not start: \(error)")
                opening.failed("the capture did not start")
                DispatchQueue.main.async {
                    guard let self, let video else { return }
                    let notice = self.text("对方 Mac 没能开始采集画面：\(error.localizedDescription)",
                                           "The other Mac couldn't start capturing the screen: \(error.localizedDescription)")
                    self.captureEnded(video, error, notice: notice)
                }
            }
            waiters.forEach { $0(created) }
        }
    }

    /// Main queue. The capture of the stage has ended for good: `Capture` has
    /// tried to open it again, or someone at this Mac stopped it by hand. The
    /// client would show the last picture for ever, over windows that still
    /// take its clicks, so the windows go home and it is told why.
    ///
    /// No new stage in its place: each of those tries has checked the stage
    /// and opened a new stream, so another stage would most likely fail as
    /// well, and after a stop by hand it is not for Paperboat to go on. The
    /// device may fetch the windows again.
    private func captureEnded(_ video: VideoPipeline, _ error: Error?, notice: String? = nil) {
        guard !ended, queue.sync(execute: { active?.video === video }) else { return }
        // In the menu macOS shows while the screen is being recorded.
        let byHand = (error as? SCStreamError)?.code == .userStopped
        Log.error("session: the stage's picture has ended\(byHand ? ", stopped by hand on this Mac" : ""); its windows go home")
        closeStage { [weak self] in
            guard let self, !self.ended else { return }
            // Unless a window fetched meanwhile has its stage already.
            if self.queue.sync(execute: { self.active == nil }) {
                // The iPhone app leaves a window only once a layout has come
                // without it; the stage's end alone would leave it with an
                // empty screen. Number 0: not to wait for a picture.
                self.connection.send(HostMessage.geometry(Geometry(frameSeq: 0, windows: [], minimized: [])))
                self.connection.send(HostMessage.stageClosed)
            }
            self.connection.send(HostMessage.notice(notice ?? (byHand
                ? self.text("对方 Mac 上的屏幕录制已被手动停止，窗口已送回原处。",
                            "Screen recording was stopped on the other Mac, so its windows were sent back.")
                : self.text("对方 Mac 的画面中断，未能恢复。窗口已送回原处，可以重新打开。",
                            "The picture from the other Mac was interrupted and couldn't be restored. Its windows were sent back; you can open them again."))))
        }
    }

    /// Main queue. While the client has a picture of this Mac (a stage, or
    /// one of its displays): the pointer's shape goes to it, and what its
    /// user copies here.
    private func watchPointerAndClipboard() {
        stopWatchingPointerAndClipboard()
        cursor.onNewShape = { [weak self] shape in self?.connection.send(HostMessage.cursor(shape)) }
        cursor.onKnownShape = { [weak self] id in self?.connection.send(HostMessage.cursorID(id)) }
        // The pointer's shape is where the pointer is: with the device
        // that moved it last.
        cursor.watches = { [weak self] in self.map { HostShared.host.atPointer($0) } ?? false }
        cursor.reset()
        cursor.start()
        clipboardSeen = Clipboard.changeCount
        clipboardTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            self?.checkClipboard()
        }
    }

    private func stopWatchingPointerAndClipboard() {
        cursor.stop()
        clipboardTimer?.invalidate()
        clipboardTimer = nil
    }

    private func closeStageIfIdle() {
        guard let emptySince, pullsInFlight == 0, !creatingStage,
              uptime() - emptySince > Self.emptyStageGrace else { return }
        // Geometry is sent alongside video. With a congested socket it can
        // lag behind the actual windows by longer than the idle grace.
        guard let director = peerLock.withLock({ peerDirector }) else { return }
        let layout = director.stageLayout()
        guard layout.windows.isEmpty, layout.minimized.isEmpty else {
            self.emptySince = nil
            return
        }
        Log.info("session: the stage is empty; removing it")
        closeStage {
            if !self.ended, self.queue.sync(execute: { self.active == nil }) {
                self.connection.send(HostMessage.stageClosed)
            }
        }
    }

    /// Main queue. Leaves the host as it was before the first pull: windows
    /// home, pointer, front app and input source restored, stage gone.
    private func closeStage(completion: (() -> Void)? = nil) {
        // The entire screen, if the client looks at it, keeps them going.
        if !entireScreen.running { stopWatchingPointerAndClipboard() }
        idleTimer?.invalidate()
        idleTimer = nil
        emptySince = nil
        hasStage = false
        let closing = queue.sync { () -> Active? in
            defer {
                self.active = nil
                self.stageApps = []
                // A separate listening tap may still be playing these apps.
                _ = SoundRemote.shared.stageSound([], of: self)
                self.needsFocus = false
            }
            return self.active
        }
        peerLock.withLock { peerDirector = nil }
        // Whatever it held down is let go below: it keeps no one out.
        HostShared.host.letGo(self)
        guard let closing else {
            HostShared.host.stageClosed()
            completion?()
            return
        }
        closing.dock.stop()
        closing.pointer.stop()
        closing.injector.releaseAll()
        closing.video.stop()
        // The stage goes, and the host may quit, only once the sound's
        // stream has stopped (see `AudioCapture.stop`).
        let done = DispatchGroup()
        done.enter()
        closing.audio.stop { done.leave() }
        done.enter()
        windowQueue.async {
            closing.director.releaseAll()
            done.leave()
        }
        done.notify(queue: .main) {
            closing.stage.destroy()
            // With the last stage gone, the front app and the input source
            // of before the first device go back.
            HostShared.host.stageClosed()
            completion?()
        }
    }

    // MARK: Messages (session queue)

    private func handle(_ message: ClientMessage) {
        switch message {
        case .hello(let hello):
            Log.info("session: hello from \(hello.clientName)")
            DispatchQueue.main.async { self.onHello?(hello) }
        case .mouse(let event):
            let input: InputArbiter<Session>.Input
            switch event.kind {
            case .move: input = .move
            case .down: input = .press(button: event.button)
            case .drag: input = .drag(button: event.button)
            case .up: input = .release(button: event.button)
            }
            guard admit(input, "mouse \(event.kind.rawValue)") else { return }
            // A click brings forward the window it lands on.
            if event.kind == .down { needsFocus = false }
            if event.kind != .move { lastInput = uptime() }
            injector?.mouse(event)
        case .raw(let event):
            // Scrolls and gestures, as the system serialized them.
            guard admit(.action, "gesture") else { return }
            injector?.raw(event)
        case .key(let event):
            guard admit(event.down ? .keyDown(event.keyCode) : .keyUp(event.keyCode), "key") else { return }
            if event.down { focusIfNeeded() }
            lastInput = uptime()
            // Screen remote (screen): with no stage, the presentation remote's slide keys.
            guard let injector else { return ScreenRemote.shared.slideKey(event, from: self) }
            injector.key(event)
        case .scroll(let event):
            guard admit(.action, "scroll") else { return }
            injector?.scroll(event)
        case .magnify(let event):
            guard admit(.action, "magnify") else { return }
            injector?.magnify(event)
        case .tap(let event):
            guard admit(.action, "tap") else { return }
            needsFocus = false
            lastInput = uptime()
            injector?.tap(event)
        case .text(let text):
            guard admit(.action, "text") else { return }
            focusIfNeeded()
            lastInput = uptime()
            injector?.text(text)
        case .clipboard(let content):
            // Here, not on the main queue: a paste keystroke may be the very
            // next message and must find the pasteboard already filled.
            clipboardDigest = content.digest
            clipboardApplied = Clipboard.write(content)
        case .inputSource(let id):
            DispatchQueue.main.async {
                guard !self.ended else { return }
                self.wantedInputSource = id
                // Another device typing keeps its own until this one types.
                guard HostShared.host.atKeyboard(self) else { return }
                self.selectInputSource()
            }
        case .listWindows:
            let stageBounds = active?.stage.bounds
            // A client that knows of other devices is told which windows
            // are on one; another only sees them off its stage.
            let peers = multiDevice ? HostShared.host.sessions.filter { $0 !== self } : []
            let director = active?.director
            windowQueue.async {
                var catalog = WindowDirector.catalog(stageBounds: stageBounds, iconSide: self.tunnel ? 32 : 64)
                self.recentCatalog = (uptime(), catalog.windows.map(\.id))
                var holders: [UInt32: String] = [:]
                for peer in peers {
                    let (name, held) = peer.onStage()
                    for id in held { holders[id] = name }
                }
                for index in catalog.windows.indices {
                    catalog.windows[index].elsewhere = holders[catalog.windows[index].id]
                }
                let leading = (director?.held ?? []).sorted() + catalog.windows.prefix(1).map(\.id)
                self.listQueue.async { [windows = catalog.windows, icons = catalog.icons] in
                    self.sentPictures.listed(windows.map(\.id), leading: leading)
                    // An app that is gone leaves its number to another.
                    self.sentCatalogIcons.formIntersection(icons.map(\.pid))
                    let fresh = icons.filter { self.sentCatalogIcons.insert($0.pid).inserted }
                    self.connection.send(HostMessage.windowList(windows: windows, icons: fresh))
                }
            }
        case .pull(let id, let focus, let screen, let frame):
            if tunnel {
                artwork.prioritizeWindow(now: uptime())
                sentPictures.dropWaiting()
                Log.info("session: pull \(id), \(connection.pendingBytes) bytes pending")
            }
            DispatchQueue.main.async { self.pull(id, focus: focus, screen: screen, frame: frame?.cgRect) }
        case .place(let id, let frame):
            guard let director = active?.director else {
                return connection.send(HostMessage.placed(windowID: id, frame: nil))
            }
            windowQueue.async {
                let taken = director.place(id, frame: frame.cgRect)
                self.connection.send(HostMessage.placed(windowID: id, frame: taken.map { StageRect($0) }))
            }
        case .release(let id):
            guard let director = active?.director else { return }
            windowQueue.async { director.release(id) }
        case .focus(let id):
            lastFocused = id
            // While another device types, its window stays in front; this
            // one comes forward when this device clicks or types.
            guard let director = active?.director else { return }
            guard HostShared.host.atKeyboard(self) else {
                needsFocus = true
                return
            }
            needsFocus = false
            windowQueue.async { director.focus(id) }
        case .requestMenus:
            guard let director = active?.director else {
                // Entire Screen (entire-screen): the menus of the app in front on this Mac.
                guard entireScreen.injector != nil else { return }
                return windowQueue.async {
                    guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
                          let bar = MenuReader.read(pid: pid) else { return }
                    self.connection.send(HostMessage.menus(bar))
                }
            }
            windowQueue.async {
                guard let pid = director.frontStagePID(), let bar = MenuReader.read(pid: pid) else { return }
                self.connection.send(HostMessage.menus(bar))
            }
        case .chooseMenu(let pid, let path, let titles):
            guard admit(.action, "menu") else { return }
            lastInput = uptime()
            windowQueue.async {
                if !MenuReader.choose(pid: pid, path: path, titles: titles) {
                    Log.info("session: menu item \(titles.joined(separator: " › ")) is no longer there")
                }
            }
        case .requestKeyframe:
            video?.requestKeyframe()
        case .videoDelay(let seconds):
            video?.clientDelay(seconds)
        case .videoReceived(let bytes):
            video?.clientReceived(bytes)
        case .videoLimits(let limits):
            videoLimits = limits
            active?.video.limit(limits)
            entireScreen.limit(limits)
        case .audio(let enabled):
            Log.info("session: sound \(enabled ? "on" : "off")")
            soundWanted = enabled
            updateSound()
        case .requestPreviews(let maxSide):
            let stageBounds = active?.stage.bounds
            let generation = artwork.generation
            windowQueue.async { [self] in
                let ids: [CGWindowID]
                if let recent = self.recentCatalog, uptime() - recent.time < 0.5 {
                    ids = recent.ids
                } else {
                    ids = WindowDirector.catalog(stageBounds: stageBounds).windows.map(\.id)
                }
                self.recentCatalog = nil
                self.previews.capture(ids, maxSide: self.tunnel ? min(360, maxSide) : maxSide) { [weak self] preview in
                    guard let self else { return }
                    let mark = SentPictures.mark(of: preview.jpeg)
                    self.listQueue.async {
                        // No answer to a picture that has not changed: a
                        // client waits for none, and keeps the one it has.
                        guard self.tunnel else {
                            guard self.sentPictures.offer(preview.windowID, mark: mark) else { return }
                            self.sentPictures.went(preview.windowID)
                            return self.connection.send(HostMessage.preview(preview))
                        }
                        guard generation == self.artwork.generation,
                              self.sentPictures.offer(preview.windowID, mark: mark) else { return }
                        self.artwork.enqueue(.preview(preview))
                        self.drainArtwork()
                    }
                }
            }
        case .watchDesktop:
            DispatchQueue.main.async { self.watchDesktop() }
        case .requestAppIcon(let pid, let side):
            windowQueue.async {
                let icon = NSRunningApplication(processIdentifier: pid)?.icon
                guard let png = WindowDirector.iconPNG(icon, side: min(max(side, 16), 1024)) else { return }
                self.connection.send(HostMessage.appIcon(AppIcon(pid: pid, png: png)))
            }
        case .listApps:
            launchQueue.async { self.connection.send(HostMessage.appList(AppLauncher.catalog())) }
        case .requestLaunchIcons(let paths, let side):
            launchQueue.async {
                // Only of the apps in the list, not of any file a client names.
                let listed = Set(AppLauncher.catalog().map(\.path))
                for path in paths where listed.contains(path) {
                    guard !self.connection.isClosed else { break }
                    let pixels = min(max(side, 16), self.tunnel ? 64 : 256)
                    guard let png = AppLauncher.icon(path: path, side: pixels) else { continue }
                    let message = HostMessage.launchIcon(LaunchIcon(path: path, png: png))
                    if self.tunnel {
                        self.queue.async {
                            self.artwork.enqueue(message)
                            self.drainArtwork()
                        }
                    } else {
                        self.connection.send(message)
                    }
                }
            }
        case .openApp(let path):
            lastInput = uptime()
            AppLauncher.open(path: path, queue: launchQueue) { opened in
                self.connection.send(HostMessage.appOpened(opened))
            }
        case .dropFiles(let drop):
            files.begin(drop)
        case .fetchCopiedFiles(let id):
            DispatchQueue.main.async { self.sendCopiedFiles(id) }
        case .ping(let id, let clientTime):
            connection.send(HostMessage.pong(id: id, clientTime: clientTime, hostTime: uptime()))
        case .crossing(let crossing):
            DispatchQueue.main.async {
                guard !self.ended else { return }
                self.onCrossing?(crossing)
            }

        // MARK: Sound remote (sound)
        case .soundWatch, .soundVolume, .soundMute, .soundOutput, .soundKey, .soundListen:
            SoundRemote.shared.handle(message, from: self)
        case .nowPlaying:
            NowPlayingReader.read { [weak self] in self?.connection.send(HostMessage.nowPlaying($0)) }

        // MARK: Screen remote (screen)
        case .screenStatus, .screenBrightness, .screenBrightnessStep, .screenAction, .screenKeepAwake, .screenshot:
            ScreenRemote.shared.handle(message, over: connection)
        case .screenPicture(let request):
            pictures.take(request) { [weak self] in self?.connection.send(HostMessage.screenPicture($0)) }

        // MARK: Mac tools (tools)
        case .tools(let request):
            MacToolsHost.handle(request) { [weak self] reply in self?.connection.send(HostMessage.tools(reply)) }

        // MARK: Folders (folders)
        case .folders(let request):
            // Only for a client that asked in its hello (FolderService.swift).
            guard let server = FolderService.server(for: self) else { return }
            guard case .upload(let drop) = request else { return server.handle(request) }
            // Into a folder of this Mac, through the same intake as files sent to Downloads.
            guard let checked = server.checkUpload(drop) else {
                return connection.send(HostMessage.filesDropped(FileDropResult(id: drop.id, saved: false, taken: false)))
            }
            files.begin(checked)

        // MARK: Entire Screen (entire-screen)
        case .entireScreen(let request):
            DispatchQueue.main.async { self.showEntireScreen(request) }
        }
    }

    /// The files of a drop are in Downloads: they are dropped where they
    /// were let go on the client, if that is on a window on the stage.
    /// Called on the receiver's queue.
    private func dropFiles(_ drop: FileDrop, _ urls: [URL]) {
        queue.async {
            guard drop.saveOnly != true else {
                Log.info("files: \(drop.id): saved in Downloads, as sent")
                return self.connection.send(HostMessage.filesDropped(FileDropResult(id: drop.id, saved: true, taken: false)))
            }
            // On a window of the stage, or of the display the client looks at.
            guard !self.ended, let stage: DisplayTarget = self.active?.stage ?? self.entireScreen.display else {
                return self.connection.send(HostMessage.filesDropped(FileDropResult(id: drop.id, saved: true, taken: false)))
            }
            let point = stage.global(CGPoint(x: drop.x, y: drop.y))
            // A window that opens for them is the client's doing.
            self.lastInput = uptime()
            DispatchQueue.main.async {
                // On the desktop Finder would move them to the Desktop folder.
                guard !ServerWindow.desktop(at: point) else {
                    Log.info("files: drop \(drop.id) is on the desktop; left in Downloads")
                    return self.connection.send(HostMessage.filesDropped(FileDropResult(id: drop.id, saved: true, taken: false)))
                }
                FileDropper.shared.drop(urls, at: point) { taken in
                    Log.info("files: drop \(drop.id) \(taken ? "taken" : "not taken") at \(Int(point.x)),\(Int(point.y))")
                    self.queue.async { self.lastInput = uptime() }
                    self.connection.send(HostMessage.filesDropped(FileDropResult(id: drop.id, saved: true, taken: taken)))
                }
            }
        }
    }

    /// Session queue. Sound comes while there is a stage and the client wants
    /// it, from the apps whose windows are on it.
    private func updateSound() {
        // While the device listens without a window, that capture carries
        // the stage's sound too (SoundListener).
        active?.audio.setApps(pids: SoundRemote.shared.stageSound(soundWanted ? stageApps : [], of: self))
    }

    /// Main queue.
    private func pull(_ id: UInt32, focus: Bool, screen: ScreenInfo, frame: CGRect?) {
        guard !ended else { return }
        pullsInFlight += 1
        // Entire Screen (entire-screen): one picture at a time; a window fetched ends it.
        screenRequest &+= 1
        entireScreen.stop()
        pulling.insert(id)
        queue.sync { active?.director.expect([id]) }
        let home = handOverHomes.removeValue(forKey: id)
        withStage(for: screen) { active in
            self.pulling.remove(id)
            guard let active else {
                self.pullsInFlight -= 1
                self.connection.send(HostMessage.pulled(windowID: id, ok: false, message: self.text("对方 Mac 没能准备好。", "The other Mac couldn't get ready.")))
                return
            }
            // A window on another device's stage comes over: the later
            // device takes it, the earlier one lets it go and is told.
            let peers = HostShared.host.sessions.filter { $0 !== self }
            let name = self.clientName ?? "?"
            self.windowQueue.async {
                var from: (peer: Session, home: WindowDirector.Home)?
                for peer in peers {
                    if let saved = peer.surrender(id) {
                        from = (peer, saved)
                        break
                    }
                }
                do {
                    try active.director.pull(id, focus: focus, frame: frame, home: from?.home.frame ?? home)
                    self.connection.send(HostMessage.pulled(windowID: id, ok: true, message: nil))
                    if focus { self.queue.async { self.lastFocused = id } }
                    if let from {
                        Log.info("session: \(name) takes \(id) from \(from.peer.peerLabel)")
                        let title = active.director.stageLayout().windows.first { $0.id == id }?.title ?? ""
                        from.peer.taken(id, title: title, by: name)
                    }
                } catch {
                    if let from {
                        // Still on the other stage: it stays the other device's.
                        _ = active.director.surrender(id)
                        from.peer.takeBack(id, from.home)
                    }
                    Log.error("session: pull \(id) failed: \(error)")
                    active.stage.opening?.failed("window \(id) did not come")
                    let message = (error as? WindowDirector.PullError) == .paperboats
                        ? self.text("这是 Paperboat 自己的窗口，不能拿到其他设备上。", "This window belongs to Paperboat and can't be moved to another device.")
                        : "\(error)"
                    self.connection.send(HostMessage.pulled(windowID: id, ok: false, message: message))
                }
                DispatchQueue.main.async {
                    self.pullsInFlight -= 1
                    // Give the window time to show up in the layout before
                    // the stage may be judged empty.
                    if self.emptySince != nil { self.emptySince = uptime() }
                }
            }
        }
    }

    /// Main queue, a few times a second.
    private func checkClipboard() {
        let count = Clipboard.changeCount
        guard count != clipboardSeen else { return }
        clipboardSeen = count
        // Copied by whoever has the keyboard: their device gets it.
        guard count != clipboardApplied, uptime() - lastInput < 3, HostShared.host.atKeyboard(self) else { return }
        if takesHostFiles { tellCopiedFiles() }
        guard let content = Clipboard.read() else { return }
        let digest = content.digest
        guard digest != clipboardDigest else { return }
        clipboardDigest = digest
        connection.send(HostMessage.clipboard(content))
        Log.info("clipboard: sent \(content.items.keys.sorted()) to the client")
    }

    /// Main queue. Files copied in Finder are named to the client, which may
    /// fetch them; their bytes go only when it asks.
    private func tellCopiedFiles() {
        let urls = Clipboard.copiedFiles()
        guard !urls.isEmpty || copied != nil else { return }
        guard let files = FileSender.list(urls), !files.isEmpty else {
            copied = nil
            return connection.send(HostMessage.copiedFiles(CopiedFiles(id: 0, files: [])))
        }
        let id = UInt32.random(in: 1...UInt32.max)
        copied = (id, urls)
        connection.send(HostMessage.copiedFiles(CopiedFiles(id: id, files: files)))
        Log.info("files: \(files.count) copied files named to the client (\(id))")
    }

    /// Main queue. The answer to `fetchCopiedFiles`: the files as they are
    /// now, then their bytes.
    private func sendCopiedFiles(_ id: UInt32) {
        guard let copied, copied.id == id, let files = FileSender.list(copied.urls), !files.isEmpty else {
            Log.error("files: copied files \(id) asked for, but they are gone")
            return connection.send(HostMessage.sendingFailed(id: id))
        }
        let drop = FileDrop(id: id, x: 0, y: 0, files: files)
        guard drop.totalSize <= FileDrop.limit, files.count <= FileDrop.maxFiles else {
            return connection.send(HostMessage.sendingFailed(id: id))
        }
        connection.send(HostMessage.sendingFiles(drop))
        Log.info("files: sending \(files.count) copied files, \(drop.totalSize) bytes (\(id))")
        FileSender.send(copied.urls, as: drop, over: connection) { [weak self] ok in
            Log.info("files: copied files \(id) \(ok ? "sent" : "not sent")")
            if !ok { self?.connection.send(HostMessage.sendingFailed(id: id)) }
        }
    }

    // MARK: Entire Screen (entire-screen)

    /// Main queue. The client asks to look at one of this Mac's own
    /// displays (or another one, or with the pointer drawn or not), or
    /// (nil) stops. Its fetched windows go home first, each to where it
    /// was, and the stage goes: they are on the display it looks at then.
    private func showEntireScreen(_ request: EntireScreenRequest?) {
        guard !ended else { return }
        screenRequest &+= 1
        let number = screenRequest
        guard let request else { return entireScreen.stop() }
        // A stage on its way up is let finish, then taken down.
        guard !creatingStage else {
            return stageWaiters.append { [weak self] _ in
                guard let self, self.screenRequest == number else { return }
                self.showEntireScreen(request)
            }
        }
        guard hasStage else { return entireScreen.show(request) }
        Log.info("session: \(clientName ?? "the client") asks for the entire screen; its windows go home first")
        closeStage { [weak self] in
            guard let self, !self.ended, self.queue.sync(execute: { self.active == nil }) else { return }
            self.connection.send(HostMessage.stageClosed)
            // A window fetched meanwhile has the connection's picture again.
            guard self.screenRequest == number, !self.hasStage, !self.creatingStage else { return }
            self.entireScreen.show(request)
        }
    }

    /// Main queue. The pictures of a display began or ended.
    private func entireScreenRunning(_ running: Bool) {
        guard !ended || !running else { return }
        if running {
            watchPointerAndClipboard()
        } else {
            if !hasStage { stopWatchingPointerAndClipboard() }
            // Whatever it held down was let go: it keeps no one out.
            HostShared.host.letGo(self)
            // With nothing of this Mac shown any more, the input source of
            // before the first device goes back; not when a window is on
            // its way to a stage instead.
            if pullsInFlight == 0 { HostShared.host.stageClosed() }
        }
    }

    /// A notice for the client, in its language.
    private func text(_ zh: String, _ en: String) -> String { clientChinese ? zh : en }

    /// Main queue. Called by the server once this connection is the session.
    func begin(_ hello: Hello) {
        guard !ended else { return }
        clientName = hello.clientName
        clientVersion = hello.version
        multiDevice = hello.multiDevice == true
        takesHostFiles = hello.hostFiles == true
        connection.device = hello.device
        // Over the internet uncompressed sound takes as much as the picture
        // may get; on a local network it costs nothing worth saving.
        if tunnel, let codec = (hello.soundCodecs ?? []).lazy.compactMap({ AudioFrameHeader.Codec(rawValue: $0) }).first {
            connection.soundCodec = codec
        }
        let name = hello.clientName
        queue.async { self.label = name }
        peerLock.withLock { peerName = name }
        takesHandOver = hello.handOver == true
        clientDisplays = hello.displays ?? []
        let limits = hello.video ?? VideoLimits()
        queue.async {
            self.videoLimits = limits
            self.entireScreen.limit(limits)
        }
        if let language = hello.language { clientChinese = language == "zh" }
        onChange?()
        // An older client is served as before: nothing it sends or expects
        // has changed. A newer one may count on things this host lacks.
        guard (Paperboat.oldestClientVersion...Paperboat.protocolVersion).contains(hello.version) else {
            connection.send(HostMessage.notice(text("两端版本不一致：对方 Mac 是 \(Paperboat.protocolVersion)，这台是 \(hello.version)。请把两边更新到同一个版本。",
                                                    "The two Macs run different versions of Paperboat (the other Mac: \(Paperboat.protocolVersion), this Mac: \(hello.version)). Update both to the same version.")))
            return close(reason: "protocol version mismatch", afterSending: true)
        }
        guard Permissions.screenRecording, Permissions.accessibility else {
            connection.send(HostMessage.notice(text("对方 Mac 上的 Paperboat Host 缺少权限。请在那台 Mac 的「系统设置 → 隐私与安全性」里，在「屏幕与系统音频录制」和「辅助功能」两处允许 Paperboat Host。",
                                                    "Paperboat Host on the other Mac is missing permissions. On that Mac, in System Settings → Privacy & Security, allow Paperboat Host under Screen & System Audio Recording and under Accessibility.")))
            DispatchQueue.main.async { NotificationCenter.default.post(name: Session.turnedAwayForPermissions, object: nil) }
            return close(reason: "missing permission", afterSending: true)
        }
        var welcome = Welcome(
            version: Paperboat.protocolVersion,
            hostName: Host.current().localizedName ?? "Mac",
            screenRecording: Permissions.screenRecording,
            accessibility: Permissions.accessibility,
            tailscaleAddress: RemoteAccess.tailscaleAddress, appIcons: true, desktop: true, handOver: true, apps: true,
            videoLimits: true, files: true, multiDevice: true, sendsFiles: true)
        // MARK: Sound remote (sound)
        welcome.soundRemote = true
        welcome.nowPlaying = true
        if hello.soundRemote == true {
            SoundRemote.shared.attach(self, connection: connection) { [weak self] in
                self?.queue.async { self?.updateSound() }
            }
        }

        // MARK: Screen remote (screen)
        welcome.screenRemote = true
        welcome.screenPictures = true
        if hello.screenRemote == true { ScreenRemote.shared.join(self) }

        // MARK: Mac tools (tools)
        if hello.tools == true { MacToolsHost.welcome(&welcome) }

        // MARK: Folders (folders)
        welcome.folders = true
        if hello.folders == true { FolderService.open(for: self, connection: connection) }

        // MARK: Entire Screen (entire-screen)
        welcome.entireScreen = true

        // MARK: Streaming
        welcome.videoReceipts = true

        connection.send(HostMessage.welcome(welcome))
        HostShared.host.register(self)
        // Before it lists the windows, let alone fetches one.
        HomeKeeper.shared.start()
        // Who has the microphone may have changed: the one that came last
        // has it while nobody types.
        HostShared.host.sessions.forEach { $0.refreshMicrophone() }
        // An older client would not understand it.
        guard hello.version >= Paperboat.microphoneVersion else { return }
        let state = microphone.facts.state
        queue.async {
            self.microphoneClient = true
            self.sendMicrophone(state)
        }
    }

    /// Main queue. Tells the client the shape of this Mac's desktop, and
    /// again whenever the displays change. A stage coming up changes them
    /// several times within a second; the client hears of it once they have
    /// come to rest.
    private func watchDesktop() {
        guard !ended else { return }
        sendDesktop()
        guard desktopObserver == nil else { return }
        desktopObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.desktopTimer?.invalidate()
            self.desktopTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: false) { [weak self] _ in
                self?.sendDesktop()
            }
        }
    }

    private func sendDesktop() {
        guard !ended else { return }
        let desktop = Stage.desktop()
        guard desktop != desktopSent else { return }
        desktopSent = desktop
        Log.info("session: desktop \(desktop.box.cgRect), own displays \(desktop.own.cgRect)")
        connection.send(HostMessage.desktop(desktop))
    }

    /// Main queue. The user pushed a window against the edge that faces the
    /// client; `home` is where it was before the drag.
    func handOver(_ over: HandOver, home: CGRect) {
        guard !ended, takesHandOver else { return }
        handOverHomes[over.windowID] = home
        connection.send(HostMessage.handOver(over))
    }

    /// Main queue. The virtual microphone changed.
    func microphoneChanged(_ state: MicrophoneState) {
        queue.async { self.sendMicrophone(state) }
    }

    /// Any queue. The microphone may have gone to another device.
    func refreshMicrophone() {
        microphoneChanged(microphone.facts.state)
    }

    /// Session queue. One device's microphone plays into this Mac at a
    /// time: the others are told no app is listening, and send nothing.
    private func sendMicrophone(_ state: MicrophoneState) {
        guard microphoneClient else { return }
        let state = HostShared.host.microphoneHolder === self ? state : MicrophoneState(device: state.device, recording: [])
        guard state != microphoneSent else { return }
        microphoneSent = state
        connection.send(HostMessage.microphone(state))
    }

    // MARK: Other devices

    /// Session queue. Whether this input goes through, the other devices
    /// considered, and what comes with the keyboard arriving here.
    private func admit(_ input: InputArbiter<Session>.Input, _ what: String) -> Bool {
        let (verdict, fromAnother) = HostShared.host.admit(input, from: self)
        guard case .accepted(let keyboard, _) = verdict else {
            leftOut += 1
            if leftOut == 1 { Log.info("session: \(what) from \(label) left out: another device holds a button or key") }
            return false
        }
        if leftOut > 1 { Log.info("session: \(leftOut) inputs from \(label) left out in all") }
        leftOut = 0
        if keyboard { keyboardArrived(fromAnother: fromAnother) }
        return true
    }

    /// Session queue. This device has the keyboard now.
    private func keyboardArrived(fromAnother: Bool) {
        if fromAnother { needsFocus = true }
        DispatchQueue.main.async {
            guard !self.ended else { return }
            // Typing goes on in this device's language.
            if fromAnother { self.selectInputSource() }
            // The microphone goes with the keyboard.
            HostShared.host.sessions.forEach { $0.refreshMicrophone() }
        }
    }

    /// Session queue. Before keys or text, when another device's window
    /// may be in front: this device's window is made key again.
    private func focusIfNeeded() {
        guard needsFocus else { return }
        needsFocus = false
        guard let director = active?.director else { return }
        guard let id = lastFocused ?? director.stageLayout().windows.first(where: { $0.layer == 0 })?.id else { return }
        windowQueue.sync { director.focus(id) }
    }

    /// Main queue. The input source this device asked for, now that it has
    /// the keyboard.
    private func selectInputSource() {
        guard let id = wantedInputSource else { return }
        HostShared.host.noteInputSource()
        let ok = InputSourceSwitch.shared.select(id)
        Log.info("session: input source \(id) \(ok ? "selected" : "is not available on this Mac") for \(clientName ?? "the client")")
    }

    /// Any queue. The device's name and the windows on its stage, for
    /// another device's window list.
    func onStage() -> (name: String, windows: Set<UInt32>) {
        peerLock.withLock { (peerName, peerDirector?.held ?? []) }
    }

    /// Any queue. The device's name, for the log.
    var peerLabel: String { peerLock.withLock { peerName } }

    /// Windows queue of the device taking it. Another device takes a
    /// window on this stage: it is no longer this stage's to send home.
    func surrender(_ id: UInt32) -> WindowDirector.Home? {
        peerLock.withLock { peerDirector }?.surrender(id)
    }

    /// Windows queue. The other device could not take it after all.
    func takeBack(_ id: UInt32, _ saved: WindowDirector.Home) {
        peerLock.withLock { peerDirector }?.takeBack(id, saved)
    }

    /// Any queue. Another device took one of this device's windows. A
    /// client that knows of other devices closes it and says so itself;
    /// an older one sees it leave the stage and is told why.
    func taken(_ id: UInt32, title: String, by device: String) {
        DispatchQueue.main.async {
            guard !self.ended else { return }
            let message = self.multiDevice
                ? HostMessage.windowTaken(WindowTaken(windowID: id, by: device, title: title))
                : HostMessage.notice(DeviceNotice.taken(title: title, by: device, chinese: self.clientChinese))
            self.queue.async {
                if self.lastFocused == id { self.lastFocused = nil }
                self.connection.send(message)
            }
        }
    }
}
