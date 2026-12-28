import AppKit
import PaperboatClientKit
import PaperboatKit

/// One Mac whose windows this Mac uses, or is trying to: its connection,
/// the stage the host made for this Mac and the windows on it, and how the
/// connection stands. Each Mac connects, reconnects and goes on its own;
/// one failing never touches another's windows. What exists once on this
/// Mac (the window list, the Dock, the microphone, pairing) is `ClientApp`'s.
final class MacLink {
    typealias State = PickerModel.MacGroup.State

    /// For this run: tells this Mac's windows, Dock tiles and part of the
    /// list from another's, whose window and process numbers may be the same.
    let id: Int
    private(set) var address: String
    let port: UInt16
    private(set) var state: State = .connecting
    /// As the host names itself in its welcome.
    private(set) var hostName = ""
    private(set) var session: RemoteSession?
    private(set) var manager: MirrorManager?
    private(set) var welcome: Welcome?
    /// The windows the host lists.
    private(set) var catalog: [WindowInfo] = []
    private var hasWindowList = false
    /// What the host says about its virtual microphone; nil while not
    /// connected, or connected to a host that does not say.
    private(set) var hostMicrophone: MicrophoneState?
    /// This Mac's sound. Each Mac has a player of its own: the pieces of two
    /// Macs' sound fed to one player would come out as noise.
    let audio: AudioPlayer
    /// The failure is one pairing again could mend: not when the host
    /// turned this Mac away with a reason (missing permissions there).
    private(set) var failureCanPair = true
    /// The windows this client fetched, by their number on that Mac.
    private(set) var pulled: Set<UInt32> = []
    /// Whether the host lists the apps it could open, and opens them.
    private(set) var hostListsApps = false

    private unowned let app: ClientApp
    /// The screen the host's stage was made for.
    private var stageScreen: NSScreen?
    private var reconnectTimer: Timer?
    /// Counts calls of `connect`, so that an answer for an earlier one is dropped.
    private var connectAttempt = 0
    /// Failed attempts in a row since the last connection or the user's own
    /// try; the wait before the next try grows with them.
    private var failuresInARow = 0
    /// Waiting to try again after a failure that another network, or being
    /// awake again, may mend.
    private var waitsForNetwork = false
    /// The network changed while an attempt was under way, which may have
    /// set out over the old one: if it fails, the next follows at once.
    private var networkChangedMeanwhile = false
    /// When the host last welcomed this Mac (`uptime()`).
    private var readySince = 0.0
    /// Whether the other Mac was on this network at the last look
    /// (`hostsChanged`).
    private var seenNearby = false
    /// This attempt is one made by itself after a failure: the list keeps
    /// saying why the last one failed instead of flipping to "Connecting…"
    /// and back every few seconds.
    private var retrying = false
    /// The user left this Mac.
    private var ended = false
    /// Handed over, not yet on screen here: they come in front of every app.
    private var handedOver: Set<UInt32> = []
    /// Whether the host sends app icons in the Dock's size.
    private var hostSendsAppIcons = false
    /// The apps whose icons have been asked of the host.
    private var launchIconsAsked: Set<String> = []
    /// The window of the app being opened, once the host has named it.
    private var openingWindow: UInt32?
    /// Since when this Mac's windows here wait for a lost connection, and
    /// until when they do at most. Nil while it is up, or none of them is here.
    private var waiting: (since: Double, until: Double)?
    private var waitingTimer: Timer?
    /// Windows closed here while the host was moving them: they go back as
    /// soon as it says they are on the stage.
    private var closedMeanwhile: Set<UInt32> = []
    /// The list's pictures and icons, decoded off the main thread.
    private let pictures = PictureDecoder()
    /// When the window list last asked the host for pictures of its windows.
    private var previewsAsked = Date.distantPast

    init(id: Int, address: String, port: UInt16, app: ClientApp, audio: AudioPlayer) {
        self.id = id
        self.address = address
        self.port = port
        self.app = app
        self.audio = audio
        NetworkWatch.shared.watch(self) { [weak self] usable in self?.networkChanged(usable: usable) }
    }

    var isReady: Bool { state == .ready }

    /// What the list calls it: the name it gave, or the name it is found
    /// under on the network, or its address.
    var name: String {
        if !hostName.isEmpty { return hostName }
        return app.directoryName(of: address) ?? address
    }

    /// Takes the pointer's crossings of this Mac's edges, to learn which
    /// side this Mac is on.
    var takesCrossings: Bool { isReady && welcome?.handOver == true }

    // MARK: Connection

    /// `pairIfNeeded`: the user asked for this host, so pairing may start
    /// when there is no key for it. Automatic attempts never ask the host's user.
    func connect(pairIfNeeded: Bool = false, retry: Bool = false) {
        guard !ended else { return }
        stopWaiting()
        networkChangedMeanwhile = false
        app.abandonPairing(of: self)
        session?.disconnect()
        session = nil
        holdWindows(for: KeptWindows.longest)
        retrying = retry
        if !retry {
            failuresInARow = 0
            app.picker.notice = nil
            setState(.connecting)
        }
        setHostMicrophone(nil)
        connectAttempt += 1
        let attempt = connectAttempt, target = address
        // A host reached under a name not used before is first asked who it
        // is, so that its pairing key is found and it is not paired again.
        app.directory.resolve(target, force: pairIfNeeded, pairingPort: port + 1) { [weak self] in
            guard let self, !self.ended, self.connectAttempt == attempt, self.address == target else { return }
            self.open(pairIfNeeded: pairIfNeeded)
        }
    }

    /// The user leaves this Mac: its windows go back, and it is not
    /// connected again by itself.
    func end() {
        ended = true
        stopWaiting()
        connectAttempt += 1
        let ending = session
        session = nil
        ending?.disconnect()
        closeWindows()
        hostMicrophone = nil
    }

    /// Pairing with this host is about to start: no connection meanwhile.
    func pairingStarts() {
        stopWaiting()
        connectAttempt += 1
        session?.disconnect()
        session = nil
        closeWindows()
    }

    /// Paired: connect with the new key once the host has taken it.
    func paired() {
        setState(.connecting)
        // The host restarts its listener to take the new key.
        reconnectTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: false) { [weak self] _ in
            self?.connect()
        }
    }

    func pairingFailed(_ reason: String) {
        failureCanPair = true
        setState(.failed(reason))
    }

    private func open(pairIfNeeded: Bool) {
        guard let key = app.directory.key(for: address) else {
            session = nil
            // Without a key it does not come back by itself.
            closeWindows()
            if pairIfNeeded { return app.pair(self) }
            setState(.needsPairing)
            return
        }

        // `multiDevice`: this client knows `windowTaken` and `elsewhere`.
        let hello = Hello(version: Paperboat.protocolVersion, clientName: DeviceIdentity.localName, handOver: true,
                          displays: UniversalControl.displayUUIDs(), multiDevice: true, hostFiles: true)
        let session = RemoteSession(host: address, port: port)
        self.session = session
        app.sessionStarted(for: self)

        session.onState = { [weak self, weak session] state in
            guard let self, let session, self.session === session else { return }
            switch state {
            case .connecting:
                if !self.retrying { self.setState(.connecting) }
            case .ready(let welcome):
                self.ready(welcome, session)
            case .failed(let reason):
                self.failed(reason, session)
            }
        }
        session.onStage = { [weak self, weak session] stage in
            guard let self, let session, self.session === session else { return }
            self.stageChanged(stage, session)
        }
        session.onWindowList = { [weak self, weak session] windows, icons in
            guard let self, let session, self.session === session else { return }
            self.catalog = windows
            self.hasWindowList = true
            self.app.picker.update(mac: self.id) { $0.windows = windows }
            // Hosts up to 0.7.0 send them all with every list. Taking the same
            // ones again would redraw the whole list every two seconds.
            let known = self.app.picker.macs.first { $0.id == self.id }?.icons ?? [:]
            let new = icons.filter { known[$0.pid] == nil }
            if !new.isEmpty {
                self.pictures.decode(new.map(\.png)) { [weak self, weak session] images in
                    // Lost meanwhile: the list has been emptied.
                    guard let self, let session, self.session === session, self.isReady else { return }
                    self.app.picker.update(mac: self.id) { group in
                        for (icon, image) in zip(new, images) {
                            if let image { group.icons[icon.pid] = image }
                        }
                    }
                }
            }
            self.fetchAgain(windows, session)
            self.app.autoPull(from: self, windows)
        }
        session.onPreview = { [weak self, weak session] preview in
            guard let self, let session, self.session === session else { return }
            var slot: PickerModel.MacGroup.Picture?
            self.app.picker.update(mac: self.id) { slot = $0.picture(for: preview.windowID, beforeList: !self.hasWindowList) }
            guard let slot else { return }
            // A window that leaves the list and comes back gets a new card.
            self.pictures.decode([preview.jpeg]) { [weak self, weak session, weak slot] images in
                guard let self, let session, self.session === session, self.isReady, let image = images[0] else { return }
                slot?.image = image
            }
        }
        session.onAppIcon = { [weak self, weak session] icon in
            guard let self, let session, self.session === session else { return }
            self.app.dockTiles.setIcon(icon.png, for: TileKey(mac: self.id, pid: icon.pid))
        }
        session.onAppList = { [weak self, weak session] apps in
            guard let self, let session, self.session === session else { return }
            let paths = Set(apps.map(\.path))
            self.launchIconsAsked.formIntersection(paths)
            self.app.picker.update(mac: self.id) { group in
                group.apps = apps
                group.appIcons = group.appIcons.filter { paths.contains($0.key) }
            }
            // Icons once per app: they are as large as all the rest together.
            let missing = apps.map(\.path).filter { self.launchIconsAsked.insert($0).inserted }
            if !missing.isEmpty { session.send(.requestLaunchIcons(paths: missing, side: 96)) }
        }
        session.onLaunchIcon = { [weak self, weak session] icon in
            guard let self, let session, self.session === session else { return }
            self.pictures.decode([icon.png]) { [weak self, weak session] images in
                guard let self, let session, self.session === session, self.isReady,
                      self.launchIconsAsked.contains(icon.path), let image = images[0] else { return }
                self.app.picker.update(mac: self.id) { $0.appIcons[icon.path] = image }
            }
        }
        session.onAppOpened = { [weak self, weak session] opened in
            guard let self, let session, self.session === session,
                  self.app.picker.opening == AppPath(mac: self.id, path: opened.path) else { return }
            let name = self.app.picker.macs.first { $0.id == self.id }?.apps.first { $0.path == opened.path }?.name ?? ""
            if let window = opened.windowID {
                // The app's row stays busy until the window is here.
                self.openingWindow = window
                self.pull(id: window, label: name)
            } else {
                self.app.picker.opening = nil
                self.notify(opened.failure.map { LaunchCopy.failed(name, reason: $0) } ?? LaunchCopy.noWindow(name))
            }
        }
        session.onPulled = { [weak self, weak session] window, ok, message in
            guard let self, let session, self.session === session else { return }
            if self.answered(window, ok: ok, message, session) { return }
            if self.app.picker.pulling == WindowKey(mac: self.id, id: window) { self.app.picker.pulling = nil }
            if window == self.openingWindow {
                self.openingWindow = nil
                if self.app.picker.opening?.mac == self.id { self.app.picker.opening = nil }
            }
            if ok {
                self.pulled.insert(window)
                self.app.picker.notice = nil
                self.app.pickerWindow?.orderOut(nil)
            } else {
                self.notify(message ?? L("无法将该窗口移到这台 Mac。", "Could not bring the window to this Mac."))
            }
            session.send(.listWindows)
        }
        session.onHandOver = { [weak self, weak session] over in
            guard let self, let session, self.session === session else { return }
            self.receive(over)
        }
        session.onWindowTaken = { [weak self, weak session] taken in
            guard let self, let session, self.session === session else { return }
            self.taken(taken)
        }
        // The windows outlive a session: what an earlier one still had to say
        // is not about the stage they are on now.
        session.onGeometry = { [weak self, weak session] geometry in
            guard let self, let session, self.session === session else { return }
            self.manager?.receive(geometry)
        }
        session.onPicture = { [weak self, weak session] buffer, header in
            guard let self, let session, self.session === session else { return }
            self.manager?.present(buffer, header)
        }
        session.onCursor = { [weak self, weak session] shape in
            guard let self, let session, self.session === session else { return }
            self.manager?.cursors.add(shape)
            self.manager?.cursorChanged()
        }
        session.onCursorID = { [weak self, weak session] id in
            guard let self, let session, self.session === session else { return }
            self.manager?.cursors.select(id)
            self.manager?.cursorChanged()
        }
        session.onNotice = { [weak self] text in self?.notify(text) }
        session.onFilesDropped = { [weak self] result in
            // A window that took them shows it; otherwise say where they are.
            guard !result.taken else { return }
            self?.notify(result.saved ? DropCopy.saved : DropCopy.failed)
        }
        session.onClipboard = { [weak self, weak session] content in
            guard let self, let session, self.session === session else { return }
            self.manager?.receiveClipboard(content)
        }
        session.onCopiedFiles = { [weak self, weak session] copied in
            guard let self, let session, self.session === session else { return }
            CopiedFilesPasteboard.shared.announced(copied, by: session, at: self.address) { [weak self, weak session] text in
                guard let self, let session, self.session === session, self.isReady else { return }
                self.notify(text)
            }
        }
        session.onMenus = { [weak self, weak session] bar in
            guard let self, let session, self.session === session else { return }
            self.manager?.menus.receive(bar)
        }
        session.onShape = { [weak self, weak session] shape in
            guard let self, let session, self.session === session else { return }
            self.manager?.receive(shape)
        }
        session.onMicrophone = { [weak self, weak session] state in
            guard let self, let session, self.session === session else { return }
            self.setHostMicrophone(state)
        }
        session.audio = audio
        session.connect(hello: hello, key: key)
    }

    private func ready(_ welcome: Welcome, _ session: RemoteSession) {
        failuresInARow = 0
        retrying = false
        networkChangedMeanwhile = false
        closedMeanwhile = []
        readySince = uptime()
        // The windows that waited are fetched once the host has listed its
        // windows (`fetchAgain`).
        if manager?.keepsWindows == true { limitReturn() }
        self.welcome = welcome
        hostSendsAppIcons = welcome.appIcons == true
        // Another Mac has other apps, at other places.
        if hostName != welcome.hostName || welcome.apps != true {
            app.picker.update(mac: id) { group in
                group.apps = []
                group.appIcons = [:]
            }
            launchIconsAsked = []
        } else if let group = app.picker.macs.first(where: { $0.id == id }) {
            // Ask again for icons still on the way when the connection went.
            launchIconsAsked = Set(group.appIcons.keys)
        }
        hostListsApps = welcome.apps == true
        if app.picker.opening?.mac == id { app.picker.opening = nil }
        openingWindow = nil
        hostName = welcome.hostName
        Log.info("app: connected to \(hostName) at \(address):\(port)\(welcome.multiDevice == true ? ", which serves several devices" : "")")
        setState(.ready)
        warnIfRelayed(session)
        session.send(.audio(enabled: app.wantsSound))
        session.send(.listWindows)
        if hostListsApps { session.send(.listApps) }
        askForPreviews(force: true)
        app.linkBecameReady(self)
    }

    private func failed(_ reason: String, _ session: RemoteSession) {
        let wasFailing = retrying
        // A connection that had been up for a while: likely a passing fault.
        let wasUp = state == .ready && uptime() - readySince > 10
        welcome = nil
        failureCanPair = !(session.problem == .turnedAway && session.refusal != nil)
        // Said once, as the reason, not again in the footer.
        if app.picker.notice == app.noticeText(reason, from: self) { app.picker.notice = nil }
        setHostMicrophone(nil)
        // The windows wait where they are, unless nothing brings the
        // connection back by itself.
        let hadWindows = manager != nil
        if let patience = KeptWindows.patience(after: session.problem, farewell: session.farewell) {
            holdWindows(for: patience)
        } else {
            closeWindows()
        }
        let windowsLeft = hadWindows && manager == nil
        failuresInARow += 1
        // The way there may be over Tailscale; see what it says now.
        app.directory.refreshTailscale()
        // Another device took this Mac's place at an older host, which
        // serves one at a time. Coming back by itself would take the host
        // from it again, and the two would trade places every few seconds.
        // Only this Mac waits: the others are not touched.
        if session.problem == .endedByHost, session.farewell == .replaced {
            Log.info("app: another device has \(name); waiting to be asked back")
            setState(.replaced)
            if !wasFailing || windowsLeft { app.connectionLost(self) }
            return
        }
        setState(.failed(reason))
        // The list comes forward once, when the connection is lost, not
        // again at every failed retry. While windows wait it does not: it
        // comes when they give up.
        if !wasFailing || windowsLeft { app.connectionLost(self) }
        // Keep trying: the host may simply not be up yet.
        // 3 seconds after the first failure, then longer, up to 15: a Mac
        // being switched on should not have to wait long to be found.
        var wait = min(15, 3 * pow(2, Double(min(failuresInARow, 5) - 1)))
        switch session.problem {
        case .refused, .unreachable, .unknownName, .localNetworkDenied, .dropped:
            waitsForNetwork = true
            if networkChangedMeanwhile || wasUp { wait = 0.5 }
            // One try at once, for free; the waiting starts after it.
            if wasUp { failuresInARow = 0 }
        // The host answered and said no, or ended it: no network mends that.
        case .keyRejected, .turnedAway, .endedByHost, nil:
            break
        }
        // Windows on the screen wait for it, and for minutes at most.
        if manager != nil { wait = min(wait, 3) }
        networkChangedMeanwhile = false
        reconnectTimer = Timer.scheduledTimer(withTimeInterval: wait, repeats: false) { [weak self] _ in
            self?.reconnect()
        }
    }

    /// Tries again. This Mac may have moved to another network, or back, and
    /// the other one answer under another of its names now: a paired Mac is
    /// looked for under all of them side by side, and connected to where it
    /// answers. Only that one connection is made; its key proves the Mac.
    private func reconnect() {
        guard !ended else { return }
        stopWaiting()
        let candidates = app.directory.candidates(for: address)
        guard candidates.count > 1, let id = app.directory.hostID(for: address) else { return connect(retry: true) }
        connectAttempt += 1
        let attempt = connectAttempt, pairingPort = port + 1
        app.directory.locate(id: id, among: candidates, pairingEndpoint: { ($0, pairingPort) }) { [weak self] answering in
            guard let self, !self.ended, self.connectAttempt == attempt else { return }
            // Nobody answered: the attempt itself will say why, at the
            // address the Mac is seen under now, if any.
            if let other = answering ?? self.app.directory.alternative(to: self.address),
               Discovery.normalized(other) != Discovery.normalized(self.address) {
                Log.info("app: the Mac at \(self.address) is at \(other) now")
                self.address = other
                self.app.addressChanged(of: self)
            }
            self.connect(retry: true)
        }
    }

    private func stopWaiting() {
        reconnectTimer?.invalidate()
        waitsForNetwork = false
    }

    /// This Mac's network came back, changed or was lost, or this Mac woke.
    private func networkChanged(usable: Bool) {
        guard !ended else { return }
        if waitsForNetwork {
            guard usable else { return }
            Log.info("app: the network changed; trying \(name) again now")
            failuresInARow = 0
            reconnect()
        } else if isReady {
            session?.checkLink()
        } else if usable, retrying || state == .connecting {
            networkChangedMeanwhile = true
        }
    }

    /// The Macs seen on this network may be others now. The one waited for
    /// has just come up (switched on, or Paperboat started there): it is
    /// tried at once. Only when it was not there before, for one that is
    /// listed all along and refuses gains nothing from being asked more often.
    func hostsChanged() {
        let id = app.directory.hostID(for: address), here = Discovery.normalized(address)
        let nearby = app.directory.found.contains { $0.id == id || Discovery.normalized($0.address) == here }
        let appeared = nearby && !seenNearby
        seenNearby = nearby
        guard appeared, waitsForNetwork, !ended else { return }
        Log.info("app: \(name) is on this network again; trying it now")
        failuresInARow = 0
        reconnect()
    }

    private func stageChanged(_ stage: StageInfo?, _ session: RemoteSession) {
        guard let stage else {
            if let manager, manager.stageClosed() {
                // What is in the Dock here stays there.
                pulled = pulled.filter { manager.window(id: $0) != nil }
            } else {
                closeWindows()
            }
            return
        }
        let screen = stageScreen ?? NSScreen.main ?? NSScreen.screens[0]
        if let manager, manager.keepsWindows {
            Log.info("app: a stage again on \(name); the windows here carry on")
            manager.comeForward.formUnion(handedOver)
            handedOver = []
            manager.resume(session: session, stage: stage, screen: screen)
            return
        }
        closeWindows()
        let manager = MirrorManager(session: session, stage: stage, screen: screen, mac: id, macName: name)
        for id in closedMeanwhile { manager.dismiss(id) }
        manager.pointerIsScripted = app.options.script != nil
        manager.comeForward = handedOver
        handedOver = []
        // The last window has gone back or was closed: offer the list again.
        manager.onEmpty = { [weak self] in self?.app.mirrorsEmptied() }
        manager.onSendBack = { [weak self] id in self?.release(windowID: id) }
        manager.onList = { [weak self] in self?.app.showPicker() }
        manager.onDropNotice = { [weak self] text in self?.notify(text) }
        manager.onApps = { [weak self] _ in self?.app.mirrorsChanged() }
        manager.onFetch = { [weak self] window, focus in
            self?.limitReturn()
            self?.fetch(window, focus: focus)
        }
        self.manager = manager
    }

    // MARK: Windows that outlive a connection

    /// The connection is lost, or made anew: the windows of this Mac stay on
    /// the screen as they are, and wait for it. `patience`: for how long,
    /// from the loss on; what an earlier failure allowed is not extended.
    private func holdWindows(for patience: Double) {
        guard let manager else { return }
        manager.hold()
        guard manager.keepsWindows else { return closeWindows() }
        let now = uptime()
        if waiting == nil { Log.info("app: the windows of \(name) stay and wait for the connection") }
        let since = waiting?.since ?? now
        let until = min(waiting?.until ?? .infinity, since + patience)
        waiting = (since, until)
        waitingTimer?.invalidate()
        waitingTimer = Timer.scheduledTimer(withTimeInterval: max(0, until - now), repeats: false) { [weak self] _ in
            guard let self else { return }
            Log.info("app: \(self.name) has not come back; its windows leave")
            self.closeWindows()
            self.app.connectionLost(self)
        }
    }

    /// The connection is back. The host gets a while to list its windows and
    /// to move the ones that waited; what is not here then leaves.
    private func limitReturn() {
        waiting = nil
        waitingTimer?.invalidate()
        waitingTimer = Timer.scheduledTimer(withTimeInterval: KeptWindows.toReturn, repeats: false) { [weak self] _ in
            guard let self, let manager = self.manager else { return }
            let left = manager.giveUpReturning { id, asked in
                self.cancelReturn(id, asked: asked)
            }
            guard !left.isEmpty else { return }
            Log.info("app: \(left) did not come back from \(self.name) in time")
            self.pulled.subtract(left)
            self.closeIfEmpty()
        }
    }

    /// The host lists its windows for the first time since the connection was
    /// lost: the ones that waited here are fetched again.
    private func fetchAgain(_ windows: [WindowInfo], _ session: RemoteSession) {
        guard let manager, manager.keepsWindows else { return }
        let titles = Dictionary(windows.map { ($0.id, $0.title.isEmpty ? $0.app : $0.title) }, uniquingKeysWith: { first, _ in first })
        let (decision, keyboard) = manager.listed(windows)
        pulled.subtract(decision.gone)
        if !decision.gone.isEmpty { Log.info("app: \(decision.gone) are gone from \(name)") }
        for (id, device) in decision.taken {
            Log.info("app: \(id) from \(name) is on \(device) now")
            pulled.remove(id)
            notify(MacsCopy.taken(titles[id] ?? "", by: device))
        }
        for window in decision.fetch { fetch(window, focus: window.id == keyboard) }
        closeIfEmpty()
    }

    /// Asks the host for a window that waits here, to where it is here.
    private func fetch(_ window: KeptWindows.Window, focus: Bool) {
        // The screen of before may be gone, or have changed.
        if manager?.hasStage != true { stageScreen = stageScreen.flatMap { Self.current($0) } ?? NSScreen.main }
        guard let session, let screen = stageScreen else { return }
        Log.info("app: fetching \(window.id) again from \(name), to \(window.frame)")
        session.send(.pull(windowID: window.id, focus: focus, screen: Self.screenInfo(screen), frame: StageRect(window.frame)))
    }

    /// The host's answer about a window that waited here, or was closed here
    /// before the answer. False when it is about neither: then it is one the
    /// user has just asked for.
    private func answered(_ window: UInt32, ok: Bool, _ message: String?, _ session: RemoteSession) -> Bool {
        if closedMeanwhile.remove(window) != nil {
            if ok { session.send(.release(windowID: window)) }
        } else if let manager, manager.answered(window, ok: ok) {
            // The host moves them one after another; each answer gives the
            // rest as long again.
            limitReturn()
            if ok {
                pulled.insert(window)
            } else {
                pulled.remove(window)
                notify(message ?? L("无法将该窗口移到这台 Mac。", "Could not bring the window to this Mac."))
                closeIfEmpty()
            }
        } else {
            return false
        }
        session.send(.listWindows)
        return true
    }

    /// Nothing is left of the windows that waited, and the host has made no
    /// stage: the next window fetched starts afresh.
    private func closeIfEmpty() {
        if let manager, manager.isEmpty, !manager.hasStage { closeWindows() }
    }

    /// The windows of this Mac leave the screen, and its Dock tiles go.
    private func closeWindows() {
        waiting = nil
        waitingTimer?.invalidate()
        pulled.removeAll()
        guard let manager else { return }
        self.manager = nil
        manager.closeAll()
        app.mirrorsChanged()
    }

    private func setState(_ new: State) {
        guard new != state else { return }
        state = new
        if new != .ready { forgetList() }
        publish()
        app.linkChanged(self)
    }

    /// Not connected: what the host listed may be gone, and none of it
    /// could be fetched now. The list shows this Mac's heading alone.
    private func forgetList() {
        catalog = []
        hasWindowList = false
        app.picker.update(mac: id) { group in
            group.windows = []
            group.icons = [:]
            group.apps = []
        }
        if app.picker.pulling?.mac == id { app.picker.pulling = nil }
        // There is only one app opening across all Macs. No answer is
        // coming from this one, so the others must be free to open one.
        if app.picker.opening?.mac == id { app.picker.opening = nil }
        openingWindow = nil
    }

    /// What the list shows of this Mac, apart from its windows and pictures.
    func publish() {
        let name = name, address = address, state = state, canPair = failureCanPair
        let hostID = app.directory.hostID(for: address)
        app.picker.update(mac: id) { group in
            group.name = name
            group.address = address
            group.hostID = hostID
            group.state = state
            group.canPair = canPair
        }
    }

    private func setHostMicrophone(_ state: MicrophoneState?) {
        guard state != hostMicrophone else { return }
        hostMicrophone = state
        app.hostMicrophoneChanged(of: self)
    }

    /// Something the list's footer says about this Mac.
    private func notify(_ text: String) {
        app.picker.notice = app.noticeText(text, from: self)
    }

    /// Over Tailscale the picture may travel through one of its relays,
    /// which is slow. Said once the connection has had time to find the
    /// direct way.
    private func warnIfRelayed(_ session: RemoteSession) {
        let target = address
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self, weak session] in
            guard let self, let session, self.session === session else { return }
            self.app.directory.relayed(target) { [weak self, weak session] relayed in
                guard let self, let session, self.session === session, let relayed else { return }
                Log.info("net: \(target) is reached over Tailscale, \(relayed ? "through a relay" : "directly")")
                guard relayed else { return }
                self.notify(L("当前通过 Tailscale 中继连接，画面较模糊且存在延迟。当两侧网络条件允许时，Tailscale 会自动切换为直连。", "Connected through a Tailscale relay, so the image is softer and lags. Tailscale switches to a direct connection automatically when both networks allow it."))
            }
        }
    }

    // MARK: Windows

    /// The window list shows pictures of the windows; they are asked for
    /// when the list comes up and every few seconds while it is on screen.
    func askForPreviews(force: Bool) {
        guard isReady, force || Date().timeIntervalSince(previewsAsked) > 6 else { return }
        previewsAsked = Date()
        session?.send(.requestPreviews(maxSide: 560))
    }

    /// The list came up: what is there now, and what could be opened.
    func refreshList(apps: Bool) {
        guard isReady else { return }
        session?.send(.listWindows)
        if apps && hostListsApps { session?.send(.listApps) }
    }

    func requestAppIcon(pid: Int32) {
        guard hostSendsAppIcons else { return }
        session?.send(.requestAppIcon(pid: pid, side: DockTiles.iconSide))
    }

    func setSound(_ enabled: Bool) {
        session?.send(.audio(enabled: enabled))
    }

    func pull(_ window: WindowInfo, focus: Bool = true) {
        pull(id: window.id, label: "\(window.app) — \(window.title)", focus: focus)
    }

    private func pull(id window: UInt32, label: String, focus: Bool = true) {
        // Already here: just bring it forward.
        if focus, let mirrored = manager?.window(id: window) {
            if mirrored.isMiniaturized { mirrored.deminiaturize(nil) }
            mirrored.makeKeyAndOrderFront(nil)
            app.pickerWindow?.orderOut(nil)
            if window == openingWindow {
                openingWindow = nil
                app.picker.opening = nil
            }
            return
        }
        closedMeanwhile.remove(window)
        manager?.fetching(window)
        Log.info("app: pulling \(window) \(label) from \(name)")
        app.picker.pulling = WindowKey(mac: id, id: window)
        // Remote windows appear on the screen the list is on. Once a stage
        // exists it stays on the screen it was made for.
        if choosesScreen {
            stageScreen = app.pickerWindow?.screen ?? NSScreen.main ?? NSScreen.screens[0]
        }
        guard let screen = stageScreen else { return }
        session?.send(.pull(windowID: window, focus: focus, screen: Self.screenInfo(screen)))
    }

    /// No stage is there or being made: the next window says for which screen.
    private var choosesScreen: Bool {
        guard let manager else { return true }
        return !manager.hasStage && !manager.isReturning
    }

    /// Opens an app on this Mac. Its answer names the window to fetch
    /// (`onAppOpened`).
    func open(_ launchable: LaunchableApp) {
        // One at a time: the row that was clicked shows it is busy.
        guard isReady, app.picker.opening == nil, let session else { return }
        let opening = AppPath(mac: id, path: launchable.path)
        Log.info("app: opening \(launchable.path) on \(name)")
        app.picker.opening = opening
        app.picker.notice = nil
        session.send(.openApp(path: launchable.path))
        // An answer that never comes must not leave the list waiting.
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self, weak session] in
            guard let self, self.session === session, self.app.picker.opening == opening, self.openingWindow == nil else { return }
            self.app.picker.opening = nil
            self.notify(LaunchCopy.noWindow(launchable.name))
        }
    }

    /// Puts a window back on this Mac, where it stays open.
    func release(windowID: UInt32) {
        Log.info("app: sending \(windowID) back to \(name)")
        pulled.remove(windowID)
        if let manager, manager.waits(windowID) {
            // It is not on the host's stage: there it is where it belongs, or
            // on its way here.
            if isReady { cancelReturn(windowID, asked: manager.isAsked(windowID)) }
            manager.letGo(of: windowID)
            closeIfEmpty()
            return
        }
        manager?.sendsBack(windowID)
        session?.send(.release(windowID: windowID))
        session?.send(.listWindows)
    }

    /// Before the stage exists the host ignores a release. Remember the
    /// request even if closing the last window takes its manager away.
    private func cancelReturn(_ id: UInt32, asked: Bool) {
        manager?.dismiss(id)
        if asked {
            closedMeanwhile.insert(id)
        } else if manager?.hasStage == true {
            session?.send(.release(windowID: id))
            session?.send(.listWindows)
        }
    }

    /// Another device fetched one of this client's windows from the host:
    /// it goes from here, and the list says where it went.
    private func taken(_ taken: WindowTaken) {
        let title = taken.title.isEmpty
            ? manager?.window(id: taken.windowID)?.info.app ?? catalog.first { $0.id == taken.windowID }?.app ?? ""
            : taken.title
        Log.info("app: \(taken.by) took \(taken.windowID) from \(name)")
        pulled.remove(taken.windowID)
        // A layout from before the handover can still be waiting for video.
        manager?.dismiss(taken.windowID)
        manager?.letGo(of: taken.windowID)
        notify(MacsCopy.taken(title, by: taken.by))
        app.revealPicker()
        session?.send(.listWindows)
    }

    /// The user pushed a window against this Mac's edge that faces the one
    /// here: it comes in at this Mac's matching edge, where the pointer held
    /// it, on the screen at that side.
    private func receive(_ over: HandOver) {
        if let mirrored = manager?.window(id: over.windowID) {
            if mirrored.isMiniaturized { mirrored.deminiaturize(nil) }
            mirrored.orderFrontRegardless()
            return
        }
        if choosesScreen {
            stageScreen = over.display.flatMap(Self.screen(uuid:)) ?? Self.screen(at: over.edge)
        }
        guard let screen = stageScreen else { return }
        closedMeanwhile.remove(over.windowID)
        manager?.fetching(over.windowID)
        // Frames in `pull` count from the stage's top-left corner, above its
        // menu bar. Before there is a stage its menu bar's height is not
        // known: this screen's own is the best guess, and a window for the
        // bottom edge is asked for past it, which the host brings back to
        // the very bottom.
        var below = manager?.mapping.stageVisible.origin
            ?? CGPoint(x: 0, y: screen.frame.maxY - screen.visibleFrame.maxY)
        if manager == nil, over.edge == .bottom { below.y += 10_000 }
        let frame = over.frame(in: screen.visibleFrame.size).offsetBy(dx: below.x, dy: below.y)
        Log.info("app: \(over.windowID) handed over by \(name) at the \(over.edge.rawValue) edge, to \(frame)")
        if let manager { manager.comeForward.insert(over.windowID) } else { handedOver.insert(over.windowID) }
        app.picker.pulling = WindowKey(mac: id, id: over.windowID)
        session?.send(.pull(windowID: over.windowID, focus: true, screen: Self.screenInfo(screen), frame: StageRect(frame)))
    }

    static func screenInfo(_ screen: NSScreen) -> ScreenInfo {
        let visible = screen.visibleFrame
        return ScreenInfo(visibleWidth: visible.width, visibleHeight: visible.height, scale: screen.backingScaleFactor,
                          refreshRate: Double(screen.maximumFramesPerSecond))
    }

    /// The screen as it is now, if it is still there: AppKit makes new ones
    /// when displays come, go or change.
    private static func current(_ screen: NSScreen) -> NSScreen? {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        guard let number = screen.deviceDescription[key] as? NSNumber else { return nil }
        return NSScreen.screens.first { ($0.deviceDescription[key] as? NSNumber) == number }
    }

    /// The screen whose display has this UUID (Universal Control's names).
    private static func screen(uuid: String) -> NSScreen? {
        NSScreen.screens.first { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return false }
            return UniversalControl.uuid(of: number.uint32Value) == uuid.uppercased()
        }
    }

    /// The screen farthest out on one side.
    private static func screen(at edge: ScreenEdge) -> NSScreen? {
        let screens = NSScreen.screens
        switch edge {
        case .left: return screens.min { $0.frame.minX < $1.frame.minX }
        case .right: return screens.max { $0.frame.maxX < $1.frame.maxX }
        case .top: return screens.max { $0.frame.maxY < $1.frame.maxY }
        case .bottom: return screens.min { $0.frame.minY < $1.frame.minY }
        }
    }

    // MARK: Inspection (for tests and debugging)

    var summary: [String: Any] {
        [
            "id": id, "name": name, "address": address, "port": Int(port), "state": "\(state)",
            "multiDevice": welcome?.multiDevice ?? false,
            "stage": manager?.hasStage ?? false,
            "waitingForConnection": waiting != nil,
            "pulled": pulled.sorted().map(Int.init),
            "windows": manager?.describe() ?? [],
            "catalog": catalog.map { ["id": $0.id, "app": $0.app, "title": $0.title, "onStage": $0.onStage,
                                      "elsewhere": $0.elsewhere ?? ""] },
            "hostMicrophone": hostMicrophone.map { ["device": $0.device ?? "", "recording": $0.recording] } ?? [:],
            "audio": audio.summary,
        ]
    }
}
