import AppKit
import Combine
import CoreImage
import PaperboatClientKit
import PaperboatKit
import ScreenCaptureKit
import SwiftUI

/// Command line switches, mostly for driving the app from scripts.
struct Options {
    /// The Macs to connect to, each with its session port when given
    /// (`--host a --port p --host b --port q`); none: the ones kept from
    /// the last run.
    var hosts: [(address: String, port: UInt16?)] = []
    /// Pull the first window whose app name or title contains this text.
    var pull: String?
    /// Directory to write pictures and state into on request (SIGUSR1).
    var dumpDirectory: URL?
    /// File with scripted steps to run once connected.
    var script: URL?
    var quitAfter: Double?
    /// Ask for the remote sound whatever the setting, receive and measure it,
    /// but play none of it: tests must not make noise on this Mac.
    var mute = false
    /// Play the remote sound at this level, 0 to 1, instead of the full one.
    var volume: Float?
    /// Pair with the host at launch when there is no key for it, as a click
    /// on the host in the list would. Without it, launching never makes the
    /// host ask its user.
    var pair = false
    /// A file with a made-up state of Tailscale and of the hosts found, for
    /// looking at the window list in states this Mac is not in. See
    /// `HostDirectory.Fixture`.
    var networkFixture: String?
    /// A quiet sine of this pitch takes the place of the microphone, and the
    /// system is never asked for it. Everything else is as usual.
    var micTone: Double?
    /// The host's session port, when it is not the usual one (a mock host);
    /// pairing is on the next port. A `--port` after a `--host` is that
    /// host's; the first one given is also the port of every other host.
    var port: UInt16?
    /// Appear without taking the keyboard from whoever is working on this
    /// Mac. For tests run while someone is.
    var quiet = false
    /// Behave as if the system had refused the microphone, without asking
    /// it. For looking at what Paperboat then says.
    var micDenied = false
    /// After this many seconds, write the dump `picker` and a picture of the
    /// window list into the `--dump` directory, and quit. For looking at
    /// the list before any host is chosen.
    var pickerShot: Double?
    /// Steps run on the window list at launch, before any host is chosen,
    /// with buttons that only log what they would do. See `PickerTest`.
    var pickerScript: String?

    init(arguments: [String]) {
        var index = 1
        func value() -> String? {
            index += 1
            return index < arguments.count ? arguments[index] : nil
        }
        while index < arguments.count {
            switch arguments[index] {
            case "--host": if let host = value() { hosts.append((host, nil)) }
            case "--pull": pull = value()
            case "--dump": dumpDirectory = value().map { URL(fileURLWithPath: $0) }
            case "--script": script = value().map { URL(fileURLWithPath: $0) }
            case "--quit-after": quitAfter = value().flatMap(Double.init)
            case "--mute": mute = true
            case "--volume": volume = value().flatMap(Float.init)
            case "--pair": pair = true
            case "--network-fixture": networkFixture = value()
            case "--mic-tone": micTone = value().flatMap(Double.init)
            case "--port":
                if let given = value().flatMap(UInt16.init) {
                    if let last = hosts.indices.last, hosts[last].port == nil { hosts[last].port = given }
                    if port == nil { port = given }
                }
            case "--quiet": quiet = true
            case "--mic-denied": micDenied = true
            case "--picker-shot": pickerShot = value().flatMap(Double.init)
            case "--picker-script": pickerScript = value()
            default: break
            }
            index += 1
        }
    }
}

final class ClientApp: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation {
    let options = Options(arguments: CommandLine.arguments)
    let picker = PickerModel()
    private(set) var pickerWindow: NSWindow?
    /// The Macs connected to or being connected to, at most `Paperboat.maxDevices`,
    /// in the order they were added.
    private(set) var links: [MacLink] = []
    private var nextLinkID = 1
    /// Hosts on the network, and the keys for the paired ones.
    let directory = HostDirectory()
    /// One pairing at a time, with the Mac it is for; others wait their turn.
    private var pairing: PairingClient?
    private weak var pairingLink: MacLink?
    private var pairingStage: PickerModel.Pairing?
    private var waitingToPair: [MacLink] = []
    private var refreshTimer: Timer?
    private var signalSource: DispatchSourceSignal?
    private var automation: Automation?
    private var automationStarted = false
    private var didAutoPull = false
    /// One Dock icon per remote app that has a window here, of every Mac.
    let dockTiles = DockTiles()
    /// The Mac whose window was last in front: the microphone is that
    /// Mac's, the one Mac at a time.
    private(set) weak var activeLink: MacLink?
    private var keyObserver: NSObjectProtocol?
    /// The link the window's one-Mac screens were last about.
    private var statusLinkID: Int?
    private lazy var microphone: MicrophoneSender = {
        // `defaults write com.whyeung.ferry microphoneVoiceProcessing -bool false`
        // turns echo cancellation off, should it do more harm than good.
        let processing = UserDefaults.standard.object(forKey: "microphoneVoiceProcessing") as? Bool ?? true
        let sender = MicrophoneSender(tone: options.micTone, voiceProcessing: processing,
                                      deniedForTest: options.micDenied)
        sender.onStatus = { [weak self] _ in self?.showMicrophone() }
        return sender
    }()
    /// What the host of the Mac in front says about its virtual microphone.
    private var hostMicrophone: MicrophoneState? { activeLink?.hostMicrophone }
    /// The Settings window (⌘, and the gear in the window list).
    let settings = SettingsModel()
    private lazy var settingsWindow = SettingsWindowController(model: settings)
    /// Rereads whether Paperboat Host has its permissions while the list shows.
    private var sharingTimer: Timer?
    /// What went wrong the last time sharing was switched.
    private var sharingFailure: String?
    /// Automatic updates; only release builds have a feed.
    private let updates = Updates()
    private lazy var updateItem = updates.menuItem()
    private var statusWatch: AnyCancellable?
    private var titleWatch: AnyCancellable?
    private var toolbarWatch: NSKeyValueObservation?
    private var updateTest: ClientUpdateTest?
    private var pickerTest: PickerTest?

    /// The Macs connected to when this run ends, for the next launch;
    /// earlier versions kept one, under "host".
    private var savedHosts: [String] {
        if let hosts = UserDefaults.standard.stringArray(forKey: "hosts") { return hosts }
        return UserDefaults.standard.string(forKey: "host").map { $0.isEmpty ? [] : [$0] } ?? []
    }

    /// Kept for the next launch, unless this launch was given its hosts on
    /// the command line.
    private func saveHosts() {
        guard options.hosts.isEmpty else { return }
        let addresses = links.map(\.address)
        UserDefaults.standard.set(addresses, forKey: "hosts")
        // For an earlier version run on this Mac.
        UserDefaults.standard.set(addresses.first ?? "", forKey: "host")
    }

    /// Whether the remote apps' sound plays here. On until turned off.
    private var playSound: Bool {
        get { UserDefaults.standard.object(forKey: "playSound") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "playSound") }
    }

    /// Whether apps on the other Mac may hear this Mac's microphone. On until
    /// turned off.
    private var shareMicrophone: Bool {
        get { UserDefaults.standard.object(forKey: "shareMicrophone") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "shareMicrophone") }
    }

    /// The session port of a Mac chosen in the list.
    private var defaultPort: UInt16 { options.port ?? Paperboat.defaultPort }

    /// Whether the hosts send their sound: when it plays here, and always
    /// when a test measures it.
    var wantsSound: Bool { playSound || options.mute }

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMenu()
        // `--update-test <dir>`: the updater alone; see `ClientUpdateTest`.
        if let i = CommandLine.arguments.firstIndex(of: "--update-test"), CommandLine.arguments.count > i + 1 {
            updateTest = ClientUpdateTest(updates: updates, menuItem: updateItem,
                                          directory: URL(fileURLWithPath: CommandLine.arguments[i + 1]))
            return
        }
        // After an update, the Paperboat Host that runs is still the one from before.
        Sharing.restartIfOutdated()
        FormerName.afterRename()
        CopiedFilesPasteboard.shared.removeOldFolders()
        picker.onPull = { [weak self] mac, window in self?.link(id: mac)?.pull(window) }
        picker.onOpenApp = { [weak self] mac, app in self?.link(id: mac)?.open(app) }
        picker.onRelease = { [weak self] mac, window in self?.link(id: mac)?.release(windowID: window.id) }
        picker.onConnect = { [weak self] address in
            guard let self else { return }
            self.connect(address: address, mayReplace: !self.picker.addingMac, pairIfNeeded: true)
        }
        picker.onChoose = { [weak self] host in
            guard let self else { return }
            self.directory.remember(address: host.address, id: host.id)
            self.connect(address: host.address, mayReplace: !self.picker.addingMac, pairIfNeeded: true)
        }
        picker.onDisconnect = { [weak self] in self?.disconnect() }
        picker.onReconnect = { [weak self] mac in self?.link(id: mac)?.connect(pairIfNeeded: true) }
        picker.onPairMac = { [weak self] mac in
            guard let self, let link = self.link(id: mac) else { return }
            self.pair(link)
        }
        picker.onDisconnectMac = { [weak self] mac in
            guard let self, let link = self.link(id: mac) else { return }
            self.disconnect(link)
        }
        picker.onAddMac = { [weak self] in
            guard let self else { return }
            self.picker.address = ""
            self.picker.addingMac = true
            self.refreshHosts()
        }
        picker.onShowAway = { [weak self] in
            guard let self else { return }
            self.picker.showingTailscale = true
            self.picker.onAddMac?()
            self.picker.onCheckTailscale?()
        }
        picker.onPair = { [weak self] address in
            guard let self else { return }
            let address = address.trimmingCharacters(in: .whitespaces)
            guard !address.isEmpty else { return self.say(L("请先输入另一台 Mac 的主机名（例如 Mac-mini.local）或 IP 地址。", "Enter the other Mac's hostname (for example, Mac-mini.local) or IP address first.")) }
            guard let link = self.link(for: address, mayReplace: !self.picker.addingMac) else { return }
            self.pair(link)
        }
        picker.onCancelPairing = { [weak self] in self?.cancelPairing() }
        picker.onEnterPairing = { [weak self] in self?.pairing?.enter($0) }
        picker.onOpenTailscale = { [weak self] in
            guard let self else { return }
            let installed = self.directory.tailscale?.state != .notInstalled && self.directory.tailscaleHasApp
            NSWorkspace.shared.open(installed ? Tailscale.app : Tailscale.downloadPage)
        }
        picker.onCheckTailscale = { [weak self] in self?.directory.refreshTailscale(force: true) }
        picker.onOpenMicrophoneSettings = {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
        }
        picker.onOpenLocalNetworkSettings = { NSWorkspace.shared.open(HostSearch.localNetworkSettingsURL) }
        picker.onSearchAgain = { [weak self] in
            Log.info("app: looking for hosts again")
            self?.directory.startBrowsing()
        }
        picker.onOpenLink = { NSWorkspace.shared.open($0) }
        picker.onShare = { [weak self] on in self?.setSharing(on) }
        picker.onOpenHostSetup = { Sharing.showHostSetup() }
        if let file = options.pickerScript {
            // Before anything can reach the network.
            pickerTest = PickerTest(file: file, model: picker, app: self)
        }
        dockTiles.onActivate = { [weak self] key in self?.link(id: key.mac)?.manager?.activate(app: key.pid) }
        dockTiles.onWindow = { [weak self] key, id in self?.link(id: key.mac)?.manager?.activate(window: id) }
        dockTiles.onSendBack = { [weak self] key in
            guard let link = self?.link(id: key.mac) else { return }
            link.manager?.fetched(of: key.pid).forEach { link.release(windowID: $0) }
        }
        dockTiles.onNeedIcon = { [weak self] key in self?.link(id: key.mac)?.requestAppIcon(pid: key.pid) }
        // The host of each Mac that asks for them learns from the pointer's
        // crossings which side of it this Mac is on.
        crossings.onCrossing = { [weak self] crossing in
            for link in self?.links ?? [] where link.takesCrossings {
                link.session?.sendCrossing(crossing.kind, edge: crossing.edge, time: crossing.time)
            }
        }
        // The Mac of the window in front is the one the microphone goes to.
        keyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let self, let window = note.object as? MirrorWindow,
                  let link = self.links.first(where: { $0.manager?.owns(window) == true }) else { return }
            self.setActiveLink(link)
        }
        directory.onChange = { [weak self] in
            self?.refreshHosts()
            self?.links.forEach { $0.hostsChanged() }
        }
        if let file = options.networkFixture {
            directory.fixture = HostDirectory.Fixture(file: file)
            if directory.fixture == nil { Log.error("app: cannot read the network fixture \(file)") }
        }
        directory.startBrowsing()
        directory.refreshTailscale()
        refreshHosts()
        showPicker()
        let targets = options.hosts.isEmpty
            ? savedHosts.map { (address: $0, port: defaultPort) }
            : options.hosts.map { (address: $0.address, port: $0.port ?? defaultPort) }
        if targets.isEmpty || pickerTest != nil {
            picker.status = .choosing
        } else {
            for target in targets.prefix(Paperboat.maxDevices) {
                connect(address: target.address, port: target.port, mayReplace: false, pairIfNeeded: options.pair)
            }
        }
        installDumpSignal()
        pickerTest?.start()
        if let seconds = options.pickerShot, let directory = options.dumpDirectory {
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
                guard let self, let window = self.pickerWindow else { return }
                self.dump(name: "picker")
                WindowShot.write(window, to: directory.appendingPathComponent("picker-window.png")) { _ in
                    DispatchQueue.main.async { self.quit() }
                }
            }
        }
        if let seconds = options.quitAfter {
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in self?.quit() }
        }
        if !options.quiet { NSApp.activate() }
    }

    /// A click on the Dock icon always brings up the window list: it is where
    /// windows are fetched and sent back, and the one place that is easy to
    /// find while a remote app's menus fill the menu bar.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPicker()
        return true
    }

    /// For tests. A sheet left open would keep the app from quitting.
    func quit() {
        for window in NSApp.windows {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
        }
        NSApp.terminate(nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        // The host is asking its user for as long as this connection is open.
        pairing?.cancel()
        // Every Mac puts its windows back when its session ends.
        links.forEach { $0.session?.disconnect() }
        dockTiles.shutDown()
        Log.flush()
    }

    // MARK: Macs

    func link(id: Int) -> MacLink? { links.first { $0.id == id } }

    /// The link for the Mac at `address`: the one already made for it (under
    /// this address, or another of the same Mac's), else a new one when
    /// there is room. `mayReplace`: the window shows the one Mac that did not
    /// connect, and another one chosen takes its place, as before there
    /// could be several.
    private func link(for raw: String, port: UInt16? = nil, mayReplace: Bool) -> MacLink? {
        let address = raw.trimmingCharacters(in: .whitespaces)
        let port = port ?? defaultPort
        let normalized = Discovery.normalized(address)
        let id = directory.hostID(for: address)
        if let known = links.first(where: { link in
            link.port == port && (Discovery.normalized(link.address) == normalized
                                  || (id != nil && directory.hostID(for: link.address) == id))
        }) {
            return known
        }
        if mayReplace, links.count == 1, !links[0].isReady {
            Log.info("app: \(address) instead of \(links[0].address)")
            disconnect(links[0], showList: false)
        }
        guard links.count < Paperboat.maxDevices else {
            Log.info("app: not connecting to \(address): \(links.count) Macs are connected")
            say(MacsCopy.limit)
            return nil
        }
        let link = MacLink(id: nextLinkID, address: address, port: port, app: self,
                           audio: AudioPlayer(muted: options.mute, volume: options.volume, name: "audio-\(nextLinkID)"))
        nextLinkID += 1
        links.append(link)
        picker.macs.append(PickerModel.MacGroup(id: link.id, name: link.name, address: address))
        link.publish()
        saveHosts()
        if links.count == 1 {
            picker.address = address
            picker.hostName = ""
        }
        startRefreshing()
        return link
    }

    /// Connects to the Mac at `address`, in addition to those connected now;
    /// a Mac already in the list is tried again instead.
    @discardableResult
    func connect(address: String, port: UInt16? = nil, mayReplace: Bool, pairIfNeeded: Bool) -> MacLink? {
        guard !address.trimmingCharacters(in: .whitespaces).isEmpty else {
            say(L("请先输入另一台 Mac 的主机名（例如 Mac-mini.local）或 IP 地址。", "Enter the other Mac's hostname (for example, Mac-mini.local) or IP address first."))
            return nil
        }
        picker.addingMac = false
        guard let link = link(for: address, port: port, mayReplace: mayReplace) else { return nil }
        link.connect(pairIfNeeded: pairIfNeeded)
        refreshStatus()
        return link
    }

    /// The user leaves every Mac: their windows go back, and the list of
    /// Macs comes up. None is connected again by itself, now or at the next
    /// launch, until one is chosen.
    func disconnect() {
        Log.info("app: disconnecting from every Mac")
        for link in links { disconnect(link, showList: false) }
        showPicker()
    }

    /// The user leaves one Mac: its windows go back, the others stay.
    func disconnect(_ link: MacLink, showList: Bool = true) {
        Log.info("app: disconnecting from \(link.name)")
        if pairingLink === link { abandonPairing(of: link) }
        waitingToPair.removeAll { $0 === link }
        link.end()
        links.removeAll { $0 === link }
        picker.macs.removeAll { $0.id == link.id }
        if picker.pulling?.mac == link.id { picker.pulling = nil }
        if picker.opening?.mac == link.id { picker.opening = nil }
        // There is room again.
        if picker.notice == MacsCopy.limit { picker.notice = nil }
        saveHosts()
        if activeLink === link || activeLink == nil { setActiveLink(links.first { $0.isReady } ?? links.first) }
        refreshCrossings()
        mirrorsChanged()
        if links.isEmpty {
            refreshTimer?.invalidate()
            refreshTimer = nil
            picker.notice = nil
            picker.hostName = ""
            picker.address = ""
            picker.addingMac = false
        }
        refreshStatus()
        refreshHosts()
        if showList { showPicker() }
    }

    /// The window's one-Mac screens say how the one Mac stands; with several
    /// Macs the list shows each under its own heading.
    func refreshStatus() {
        let status: PickerModel.Status
        if let stage = pairingStage {
            status = .pairing(stage)
        } else if links.isEmpty {
            status = .choosing
        } else if links.count == 1 {
            let link = links[0]
            if statusLinkID != link.id {
                statusLinkID = link.id
                picker.address = link.address
            }
            if picker.hostName != link.hostName { picker.hostName = link.hostName }
            picker.failureCanPair = link.failureCanPair
            switch link.state {
            case .connecting: status = .connecting
            case .ready: status = .ready
            case .failed(let reason): status = .failed(reason)
            case .replaced: status = .replaced
            case .needsPairing:
                status = .failed(L("这台 Mac 尚未与 \(link.address) 配对。点击“配对”即可开始。", "This Mac is not paired with \(link.address) yet. Click Pair to start."))
            }
        } else {
            statusLinkID = nil
            status = .ready
        }
        if picker.status != status { picker.status = status }
    }

    /// A link's state changed.
    func linkChanged(_ link: MacLink) {
        refreshStatus()
        refreshCrossings()
    }

    func linkBecameReady(_ link: MacLink) {
        if activeLink == nil || activeLink?.isReady != true { setActiveLink(link) }
        refreshCrossings()
        // For the footer's note on reaching this host from elsewhere.
        directory.refreshTailscale()
        refreshHosts()
        startRefreshing()
        if let script = options.script, !automationStarted {
            automationStarted = true
            automation = Automation(script: script, app: self)
            automation?.start()
        }
    }

    /// A link's connection was lost. The list comes forward, unless windows
    /// are here: of other Macs, and the user is working in one of them, or of
    /// this one, waiting for the connection (`MacLink.holdWindows`).
    func connectionLost(_ link: MacLink) {
        if !hasMirrorWindows { showPicker() }
    }

    func addressChanged(of link: MacLink) {
        link.publish()
        saveHosts()
        if links.count == 1 { picker.address = link.address }
    }

    /// A new connection to `link`'s host; the microphone goes to it when
    /// that Mac is in front.
    func sessionStarted(for link: MacLink) {
        if activeLink === link { microphone.attach(link.session) }
    }

    /// The name the Mac at `address` is found under on the network.
    func directoryName(of address: String) -> String? {
        let normalized = Discovery.normalized(address)
        return (directory.found + directory.reachable).first { Discovery.normalized($0.address) == normalized }?.name
    }

    /// What the footer says: with several Macs, which one it is about.
    func noticeText(_ text: String, from link: MacLink?) -> String {
        guard links.count > 1, let link else { return text }
        return MacsCopy.from(link.name, text)
    }

    /// A short word in the footer, or for want of a Mac the screen's reason.
    private func say(_ text: String) {
        if links.isEmpty, !picker.addingMac { picker.status = .failed(text) } else { picker.notice = text }
    }

    /// `--pull`: the first window anywhere whose app name or title contains it.
    func autoPull(from link: MacLink, _ windows: [WindowInfo]) {
        guard let wanted = options.pull, !didAutoPull else { return }
        let needle = wanted.lowercased()
        if let match = windows.first(where: { $0.app.lowercased().contains(needle) || $0.title.lowercased().contains(needle) }) {
            didAutoPull = true
            link.pull(match)
        }
    }

    /// The host of every Mac that asks for them gets the pointer's crossings.
    private func refreshCrossings() {
        if links.contains(where: \.takesCrossings) { crossings.start() } else { crossings.stop() }
    }

    private func startRefreshing() {
        guard refreshTimer == nil else { return }
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self, self.pickerWindow?.isVisible == true else { return }
            for link in self.links {
                link.refreshList(apps: false)
                link.askForPreviews(force: false)
            }
        }
    }

    // MARK: Windows of every Mac

    /// Some Mac's windows are on this Mac's screen or in its Dock.
    private var hasMirrorWindows: Bool {
        links.contains { $0.manager.map { !$0.isEmpty } ?? false }
    }

    /// Some Mac's windows came or went: the Dock's tiles and Paperboat's icon.
    func mirrorsChanged() {
        let apps = links.flatMap { $0.manager?.apps ?? [] }
        dockTiles.show(apps, icons: tileIcons)
        showControlling(!apps.isEmpty)
    }

    /// The small icons of the window list, for the Dock's tiles.
    private var tileIcons: [TileKey: NSImage] {
        var icons: [TileKey: NSImage] = [:]
        for group in picker.macs {
            for (pid, image) in group.icons { icons[TileKey(mac: group.id, pid: pid)] = image }
        }
        return icons
    }

    /// One Mac's last window went: the list comes up when none is left of any.
    func mirrorsEmptied() {
        if !hasMirrorWindows { showPicker() }
    }

    /// The list comes forward without taking the keyboard from the window
    /// the user works in.
    func revealPicker() {
        if pickerWindow == nil { showPicker() } else { pickerWindow?.orderFront(nil) }
    }

    // MARK: Pairing

    func refreshHosts() {
        picker.hosts = directory.found
        picker.pairedIDs = directory.pairedIDs
        picker.searching = directory.searching
        picker.localNetworkDenied = directory.localNetworkDenied
        picker.tailscale = directory.tailscale
        picker.tailscaleHosts = directory.reachable
        picker.checkingTailscale = directory.checkingTailscale
        picker.tailscaleHasApp = directory.tailscaleHasApp
        picker.reachableFromAnywhere = links.count == 1 && directory.reachableFromAnywhere(links[0].address)
        // A Mac not yet connected is called what the network calls it.
        links.forEach { $0.publish() }
    }

    /// Pairs with `link`'s host, then connects with the new key. One pairing
    /// at a time: a Mac asked for meanwhile waits its turn.
    func pair(_ link: MacLink) {
        if let current = pairingLink, current !== link {
            if !waitingToPair.contains(where: { $0 === link }) { waitingToPair.append(link) }
            Log.info("pairing: \(link.address) waits for the pairing with \(current.address)")
            return
        }
        stopPairing()
        link.pairingStarts()
        let target = link.address
        Log.info("pairing: asking \(target)")
        let client = PairingClient(host: target, port: link.port + 1, identity: directory.identity, store: directory.store)
        pairing = client
        pairingLink = link
        picker.notice = nil
        pairingStage = .contacting(target)
        refreshStatus()
        var hostName = target
        client.onCode = { [weak self, weak client] code, name in
            guard let self, self.pairing === client else { return }
            hostName = name
            Log.info("pairing: showing \(code) for \(name)")
            self.pairingStage = .confirming(code: code, host: name)
            self.refreshStatus()
        }
        client.onAsk = { [weak self, weak client] asks, name, left in
            guard let self, self.pairing === client else { return }
            hostName = name
            Log.info("pairing: \(name) asks for its \(asks.rawValue)\(left.map { ", \($0) tries left" } ?? "")")
            self.pairingStage = .asking(asks, host: name, left: left)
            self.refreshStatus()
        }
        client.onFinished = { [weak self, weak client, weak link] result in
            guard let self, self.pairing === client else { return }
            self.pairing = nil
            self.pairingLink = nil
            self.pairingStage = nil
            switch result {
            case .success(let device):
                Log.info("pairing: paired with \(device.name) (\(device.id))")
                self.directory.remember(address: target, id: device.id)
                self.refreshHosts()
                link?.paired()
            case .failure(let error):
                Log.info("pairing: \(error)")
                link?.pairingFailed(PairingClient.explain(error, host: hostName))
            }
            self.refreshStatus()
            self.pairNext()
        }
        client.start()
    }

    /// The pairing on screen was canceled.
    private func cancelPairing() {
        let link = pairingLink
        stopPairing()
        pairingLink = nil
        pairingStage = nil
        link?.pairingFailed(L("已取消配对。", "Pairing was canceled."))
        refreshStatus()
        pairNext()
    }

    /// `link` connects or goes: a pairing for it stops, and one waiting starts.
    func abandonPairing(of link: MacLink) {
        waitingToPair.removeAll { $0 === link }
        guard pairingLink === link else { return }
        stopPairing()
        pairingLink = nil
        pairingStage = nil
        refreshStatus()
        pairNext()
    }

    private func pairNext() {
        guard pairing == nil, !waitingToPair.isEmpty else { return }
        let next = waitingToPair.removeFirst()
        if links.contains(where: { $0 === next }) { pair(next) } else { pairNext() }
    }

    private func stopPairing() {
        pairing?.cancel()
        pairing = nil
    }

    /// Where the pointer leaves and arrives, for the hosts.
    let crossings = CrossingWatcher()

    // MARK: Windows and menus

    /// The Dock icon: the paperboat from the side, like Paperboat Host's, and the
    /// paperboat coming bow first while windows of any other Mac are here.
    private lazy var controllingIcon: NSImage? = Bundle.main.url(forResource: "PaperboatControlling", withExtension: "png")
        .flatMap { NSImage(contentsOf: $0) }
    private var showsControlling = false

    private func showControlling(_ on: Bool) {
        guard on != showsControlling else { return }
        showsControlling = on
        NSApp.applicationIconImage = on ? controllingIcon : nil
    }

    @objc func showPicker() {
        if pickerWindow == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 600),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                  backing: .buffered, defer: false)
            window.title = "Paperboat"
            window.titlebarAppearsTransparent = true
            window.isReleasedWhenClosed = false
            let hosting = NSHostingView(rootView: PickerView(model: picker))
            // The list's title, its count and its buttons go into the row of
            // the window's three buttons.
            hosting.sceneBridgingOptions = [.toolbars]
            window.contentView = hosting
            window.toolbarStyle = .unified
            // Icons alone, whatever the system or an earlier right-click on
            // the bar chose: their words would hang under the title's row.
            toolbarWatch = window.observe(\.toolbar, options: [.initial]) { window, _ in
                MainActor.assumeIsolated {
                    guard let toolbar = window.toolbar else { return }
                    toolbar.displayMode = .iconOnly
                    toolbar.allowsUserCustomization = false
                    toolbar.allowsDisplayModeCustomization = false
                }
            }
            // The name is drawn by the list as a menu to switch Macs; the
            // window keeps it for Mission Control and the Window menu.
            window.titleVisibility = .hidden
            window.center()
            // A test's window always has the size it is made with.
            if !options.quiet { window.setFrameAutosaveName("PaperboatPicker") }
            pickerWindow = window
            // That row has buttons only while connected; the other screens
            // have nothing there, not even the title (PickerView).
            statusWatch = picker.$status.removeDuplicates().receive(on: DispatchQueue.main).sink { status in
                Log.info("list: \(status)")
            }
            titleWatch = picker.$hostName.combineLatest(picker.$status, picker.$macs)
                .receive(on: DispatchQueue.main)
                .sink { [weak window, weak picker] name, status, macs in
                    guard let window, let picker else { return }
                    let connected = status == .ready && (!name.isEmpty || macs.count > 1)
                    window.title = connected ? (macs.count > 1 ? picker.titleName : name) : "Paperboat"
                    window.subtitle = connected ? PickerView.windowCount(macs.reduce(0) { $0 + $1.windows.count }) : ""
                }
        }
        refreshSettings()
        for link in links {
            // An app installed or removed there since the list was last up.
            link.refreshList(apps: true)
            link.askForPreviews(force: true)
        }
        if options.quiet {
            pickerWindow?.orderFrontRegardless()
        } else {
            pickerWindow?.makeKeyAndOrderFront(nil)
        }
    }

    @objc private func sendBack() {
        guard let key = NSApp.keyWindow as? MirrorWindow,
              let link = links.first(where: { $0.manager?.owns(key) == true }),
              let window = link.manager?.fetchedWindow(for: key) else { return }
        link.release(windowID: window.remoteID)
    }

    @objc private func sendBackFromDock(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? WindowKey else { return }
        link(id: key.mac)?.release(windowID: key.id)
    }

    private func setPlaySound(_ on: Bool) {
        playSound = on
        // Every Mac's sound plays, or none.
        links.forEach { $0.setSound(wantsSound) }
        refreshSettings()
    }

    /// What the menu item does; also for tests.
    func setShareMicrophone(_ on: Bool) {
        shareMicrophone = on
        Log.info("app: microphone for the other Mac's apps \(on ? "on" : "off")")
        microphoneChanged()
    }

    // MARK: Microphone

    /// The microphone goes to one Mac at a time: the one whose window was
    /// last in front. Its echo cancellation takes that Mac's sound.
    private func setActiveLink(_ link: MacLink?) {
        guard link !== activeLink else { return }
        let before = activeLink
        activeLink = link
        if let link { Log.info("app: \(link.name) is the Mac in front") }
        if before != nil {
            // Closed for the Mac before, and done closing, before the next
            // Mac's sound is played through it: the microphone lets go of the
            // player it plays the remote sound through only as it closes.
            microphone.update(host: nil, enabled: shareMicrophone)
            _ = microphone.summary
        }
        microphone.remoteSound = link?.audio
        microphone.attach(link?.session)
        microphoneChanged()
    }

    /// What `link`'s host says about its microphone changed.
    func hostMicrophoneChanged(of link: MacLink) {
        if activeLink == nil, link.isReady { setActiveLink(link) }
        if link === activeLink { microphoneChanged() }
    }

    /// The host's state, the setting or the system's answer changed: the
    /// microphone opens or closes, and the menu and the list say so.
    private func microphoneChanged() {
        microphone.update(host: hostMicrophone, enabled: shareMicrophone)
        showMicrophone()
    }

    private func showMicrophone() {
        let apps = hostMicrophone?.recording ?? []
        let note: PickerModel.MicrophoneNote?
        switch microphone.status {
        case .sending: note = .inUse(apps)
        case .denied: note = .denied(apps)
        case .failed(let text): note = .failed(text)
        case .closed, .asking: note = nil
        }
        if case .denied = note, picker.microphone != note {
            // Someone over there is talking into a microphone that stays
            // silent: say why, without taking the keyboard from their window.
            if pickerWindow == nil { showPicker() } else { pickerWindow?.orderFront(nil) }
        }
        picker.microphone = note
        refreshMicrophoneSettings()
    }

    /// The microphone's switch in Settings and what it is doing now.
    private func refreshMicrophoneSettings() {
        let apps = (hostMicrophone?.recording ?? []).map { L("“\($0)”", "“\($0)”") }.joined(separator: L("、", ", "))
        let noDevice = hostMicrophone.map { $0.device == nil } ?? false
        var status: String?
        if noDevice {
            status = L("另一台 Mac 上未安装虚拟麦克风，该 Mac 上的 App 无法接收声音。", "The other Mac doesn’t have a virtual microphone, so its apps can’t receive audio.")
        } else if shareMicrophone {
            switch microphone.status {
            case .sending: status = L("\(apps) 正在使用麦克风", "Microphone in use by \(apps)")
            case .denied: status = L("Paperboat 没有使用此 Mac 麦克风的权限。", "Paperboat doesn’t have permission to use this Mac’s microphone.")
            case .asking: status = L("正在请求麦克风权限…", "Requesting microphone access…")
            case .failed(let text): status = text
            case .closed: status = nil
            }
        }
        settings.shareMicrophone = shareMicrophone
        settings.microphoneStatus = status
        settings.microphoneNeedsHelp = noDevice
        refreshSettings()
    }

    /// The switches in Settings as they are now.
    private func refreshSettings() {
        settings.closeSendsBack = MirrorManager.closeSendsBack
        settings.dockTiles = DockTiles.enabled
        settings.playSound = playSound
        settings.hasUpdates = updateItem.action != nil
    }

    /// What a switch in Settings does; also for tests.
    func setSetting(_ which: SettingsModel.Switch, _ on: Bool) {
        switch which {
        case .closeSendsBack: MirrorManager.closeSendsBack = on
        case .dockTiles:
            DockTiles.enabled = on
            mirrorsChanged()
        case .sound: setPlaySound(on)
        case .microphone: setShareMicrophone(on)
        case .sharing: setSharing(on)
        case .handOver:
            Sharing.handOverEnabled = on
            settings.handOver = Sharing.handOverEnabled
        }
        refreshSettings()
    }

    /// The password other devices pair with this Mac by; nil for none.
    /// Paperboat Host reads it at the next pairing.
    func setPairingPassword(_ text: String?) {
        do {
            try PairingPassword.set(text, hostID: directory.identity.id)
            Log.info("settings: pairing password \(text == nil ? "removed" : "set")")
        } catch {
            Log.error("settings: pairing password: \(error)")
        }
        refreshSharing()
    }

    /// Settings: one window, brought forward.
    @objc func showSettings() {
        refreshSharing()
        refreshMicrophoneSettings()
        settingsWindow.show()
    }

    /// For tests.
    var settingsWindowShown: NSWindow? { settingsWindow.shownWindow }

    /// For tests: a picture of the Settings window, to --dump as name.png.
    func shootSettings(named name: String) {
        guard let directory = options.dumpDirectory, let window = settingsWindowShown else {
            return Log.error("shot: no Settings window")
        }
        WindowShot.write(window, to: directory.appendingPathComponent("\(name).png"))
    }

    /// What the other Mac needs before its apps can hear this one.
    @objc func showMicrophoneHelp() {
        showPicker()
        guard let window = pickerWindow else { return }
        let alert = NSAlert()
        alert.messageText = L("让对方 Mac 上的 App 用这台 Mac 的麦克风", "Let apps on the other Mac use this Mac's microphone")
        alert.informativeText = L("对方 Mac 上要有一个虚拟麦克风：Paperboat 把这台 Mac 的麦克风送进去，那边的 App 从它录音。\n\n在对方 Mac 上安装免费的 BlackHole（2 声道版），再在那台 Mac 的「系统设置 → 声音 → 输入」里选它，或者在那台 Mac 菜单栏的 Paperboat Host 菜单里选「将 BlackHole 2ch 设为默认输入」。", "The other Mac needs a virtual microphone: Paperboat plays this Mac's microphone into it, and the apps there record from it.\n\nInstall the free BlackHole (2ch) on the other Mac, then choose it in System Settings → Sound → Input on that Mac, or make it the default input from Paperboat Host's menu.")
        alert.addButton(withTitle: L("打开 BlackHole 网站", "Open BlackHole Website"))
        alert.addButton(withTitle: L("好", "OK"))
        // A sheet, not a modal alert: pictures keep arriving on the main queue.
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn {
                NSWorkspace.shared.open(URL(string: "https://existential.audio/blackhole/")!)
            }
        }
    }

    private func setSharing(_ on: Bool) {
        sharingFailure = nil
        Sharing.set(on) { [weak self] failure in
            self?.sharingFailure = failure
            self?.refreshSharing()
        }
        refreshSharing()
    }

    /// The menu item, the gear and the row in the list of Macs, as macOS
    /// says now. Also when Paperboat comes to the front: Paperboat Host's own switch
    /// or System Settings may have changed it.
    private func refreshSharing() {
        let on = Sharing.isOn
        picker.canShare = Sharing.isAvailable
        picker.sharing = on
        var issue = sharingFailure
        if issue == nil && Sharing.needsApproval {
            issue = L("需要在“系统设置”的“登录项”中允许。", "Requires approval in Login Items in System Settings.")
        } else if issue == nil && on {
            issue = Sharing.hostIssue
        }
        let ready = on && issue == nil
        if picker.sharingReady != ready { picker.sharingReady = ready }
        if picker.sharingIssue != issue { picker.sharingIssue = issue }
        settings.canShare = Sharing.isAvailable
        settings.sharing = on
        settings.sharingStatus = issue ?? (on ? L("已就绪", "Ready") : nil)
        settings.sharingReady = ready
        settings.handOver = Sharing.handOverEnabled
        settings.hasPairingPassword = PairingPassword.kept() != nil
        refreshSettings()
        // The helper can lose a listener or exit while settings are open.
        if on {
            if sharingTimer == nil {
                sharingTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                    guard let self, self.pickerWindow?.isVisible == true || self.settingsWindowShown != nil else { return }
                    self.refreshSharing()
                }
            }
        } else {
            sharingTimer?.invalidate()
            sharingTimer = nil
        }
    }

    @objc private func openHostSetup() {
        Sharing.showHostSetup()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        refreshSharing()
    }

    @objc func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(sendBack) { return NSApp.keyWindow is MirrorWindow }
        return true
    }

    /// The Dock icon is reachable whatever has the keyboard: the window list,
    /// and one entry per window that is here, to send it back.
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        menu.addItem(withTitle: L("对方 Mac 的窗口…", "Window List…"), action: #selector(showPicker), keyEquivalent: "").target = self
        // With several Macs each entry says which one it goes back to.
        let several = links.count > 1
        let here = links.flatMap { link in
            link.pulled.compactMap { link.manager?.window(id: $0)?.info }
                .sorted { ($0.app, $0.title) < ($1.app, $1.title) }
                .map { (link, $0) }
        }
        if !here.isEmpty { menu.addItem(.separator()) }
        for (link, window) in here {
            let name = window.title.isEmpty ? window.app : "\(window.app) — \(window.title)"
            let item = menu.addItem(withTitle: MacsCopy.sendBack(name, mac: several ? link.name : nil),
                                    action: #selector(sendBackFromDock(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = WindowKey(mac: link.id, id: window.id)
        }
        return menu
    }

    private func buildMenu() {
        let main = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: L("关于 Paperboat", "About Paperboat"), action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(updateItem)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: L("设置…", "Settings…"), action: #selector(showSettings), keyEquivalent: ",").target = self
        appMenu.addItem(.separator())
        // These two live in the app menu because it is the one menu that stays
        // when a remote app's menus take over the menu bar.
        let list = appMenu.addItem(withTitle: L("对方 Mac 的窗口…", "Window List…"), action: #selector(showPicker), keyEquivalent: "")
        list.target = self
        let back = appMenu.addItem(withTitle: L("把当前窗口送回对方 Mac", "Send This Window Back"), action: #selector(sendBack), keyEquivalent: "")
        back.target = self
        settings.onSwitch = { [weak self] which, on in self?.setSetting(which, on) }
        settings.onMicrophoneHelp = { [weak self] in self?.showMicrophoneHelp() }
        settings.onHostSettings = { [weak self] in self?.openHostSetup() }
        settings.onPairingPassword = { [weak self] in self?.setPairingPassword($0) }
        settings.onCheckForUpdates = { [weak self] in self?.updates.checkNow() }
        picker.onOpenSettings = { [weak self] in self?.showSettings() }
        refreshSharing()
        refreshMicrophoneSettings()
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: L("隐藏 Paperboat", "Hide Paperboat"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: L("退出 Paperboat", "Quit Paperboat"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: L("编辑", "Edit"))
        editMenu.addItem(withTitle: L("剪切", "Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: L("拷贝", "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: L("粘贴", "Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: L("全选", "Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        main.addItem(editItem)

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: L("窗口", "Window"))
        windowMenu.addItem(withTitle: L("最小化", "Minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowItem.submenu = windowMenu
        main.addItem(windowItem)
        NSApp.windowsMenu = windowMenu

        NSApp.mainMenu = main
    }

    // MARK: Inspection (for tests and debugging)

    /// `kill -USR1 <pid>` writes the current stage picture and window state
    /// into the `--dump` directory.
    private func installDumpSignal() {
        guard options.dumpDirectory != nil else { return }
        signal(SIGUSR1, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        source.setEventHandler { [weak self] in self?.dump(name: "dump") }
        source.resume()
        signalSource = source
    }

    func dump(name: String) {
        guard let directory = options.dumpDirectory else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let managers = links.compactMap(\.manager)
        // The Mac in front, else the first: what one Mac's entries describe.
        let front = activeLink?.manager ?? managers.first
        var state: [String: Any] = [
            "status": "\(picker.status)",
            "macs": links.map(\.summary),
            "activeMac": activeLink?.name ?? "",
            "windows": managers.flatMap { $0.describe() },
            "shownSeq": front?.shownSeq ?? 0,
            "cursor": front?.cursorDescription ?? [:],
            "active": NSApp.isActive,
            "keyWindow": NSApp.keyWindow.map { $0 is MirrorWindow ? "mirror: \($0.title)" : "own: \($0.title)" } ?? "none",
            "menuBar": NSApp.mainMenu?.items.map { $0.submenu.flatMap { $0.title.isEmpty ? nil : $0.title } ?? $0.title } ?? [],
            "appMenu": NSApp.mainMenu?.items.first?.submenu?.items.map(\.title).filter { !$0.isEmpty } ?? [],
            "dockMenu": applicationDockMenu(NSApp)?.items.map(\.title) ?? [],
            "settings": settings.summary,
            "screens": NSScreen.screens.map { [$0.frame.minX, $0.frame.minY, $0.frame.width, $0.frame.height] },
            "settingsWindow": settingsWindowShown != nil,
            "pickerIconsOnly": pickerWindow?.toolbar.map { $0.displayMode == .iconOnly && !$0.allowsDisplayModeCustomization } ?? false,
            "pickerTitle": pickerWindow.map { [$0.title, $0.subtitle, $0.toolbar?.isVisible == true ? "toolbar" : "no toolbar"] } ?? [],
            "listStyle": picker.listStyle.rawValue,
            "apps": picker.macs.flatMap { $0.apps.map(\.name) },
            "appIcons": picker.macs.reduce(0) { $0 + $1.appIcons.count },
            "opening": picker.opening?.path ?? "",
            "notice": picker.notice ?? "",
            "dockTiles": dockTiles.summary,
            "handle": (managers.first { $0.handle.window != nil } ?? front)?.handle.state ?? [:],
            "minimized": managers.flatMap(\.minimizedDescription),
            "menus": (managers.first { $0.menus.showing } ?? front)?.menus.summary ?? [],
            "region": front.map { [$0.region.minX, $0.region.minY, $0.region.width, $0.region.height] } ?? [],
            "catalog": picker.macs.flatMap { group in
                group.windows.map { ["mac": group.name, "id": $0.id, "app": $0.app, "title": $0.title, "onStage": $0.onStage,
                                     "elsewhere": $0.elsewhere ?? ""] }
            },
            "listOrder": picker.shownWindows.map(\.id),
            "listGroups": picker.macs.map { group -> [String: Any] in
                ["mac": group.name, "state": "\(group.state)", "windows": picker.shownWindows(of: group).map(\.id)]
            },
            "addingMac": picker.addingMac,
            "audio": (activeLink ?? links.first)?.audio.summary ?? AudioPlayer(muted: true).summary,
            "microphone": microphoneDescription,
            "pickerWindow": pickerWindow?.windowNumber ?? 0,
            "nearby": "\(picker.nearby)",
            "guide": "\(picker.guide)",
            "previews": picker.macs.reduce(0) { $0 + $1.previews.count },
            "hostCards": picker.hostCards.map(\.host.name),
            "showing": ["address": picker.showingAddress, "tailscale": picker.showingTailscale],
        ]
        // One picture per Mac's stage: <name>.png for the first, then
        // <name>-<Mac's number>.png.
        var pictures: [String] = []
        for (index, manager) in managers.enumerated() {
            guard let buffer = manager.latestBuffer else { continue }
            let url = directory.appendingPathComponent(index == 0 ? "\(name).png" : "\(name)-\(manager.mac).png")
            let image = CIImage(cvPixelBuffer: buffer)
            if let space = CGColorSpace(name: CGColorSpace.sRGB) {
                do {
                    try CIContext().writePNGRepresentation(of: image, to: url, format: .RGBA8, colorSpace: space)
                    pictures.append(url.path)
                } catch {
                    Log.error("dump: could not write picture: \(error)")
                }
            }
        }
        if let first = pictures.first { state["picture"] = first }
        if pictures.count > 1 { state["pictures"] = pictures }
        for (id, image) in front?.cursorImages ?? [:] {
            if let tiff = image.tiffRepresentation,
               let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                try? png.write(to: directory.appendingPathComponent("cursor-\(id).png"))
            }
        }
        if let data = try? JSONSerialization.data(withJSONObject: state, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: directory.appendingPathComponent("\(name).json"))
        }
        Log.info("dump: wrote \(name) to \(directory.path)")
    }

    /// For tests: what was sent, what the host said, and what the menu shows.
    private var microphoneDescription: [String: Any] {
        var result = microphone.summary
        result["setting"] = shareMicrophone
        result["hostDevice"] = hostMicrophone?.device ?? ""
        result["hostRecording"] = hostMicrophone?.recording ?? []
        result["hostSaid"] = hostMicrophone != nil
        result["menu"] = ["subtitle": settings.microphoneStatus ?? "", "on": settings.shareMicrophone,
                          "helpShown": settings.microphoneNeedsHelp]
        result["note"] = picker.microphone.map { "\($0)" } ?? ""
        result["mac"] = activeLink?.name ?? ""
        return result
    }

    /// For tests: Paperboat's window list as it looks now, into the `--dump`
    /// directory. Drawn by the app itself, so no screen recording is needed.
    func snapshotPicker(named name: String) {
        guard let directory = options.dumpDirectory, let view = pickerWindow?.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? rep.representation(using: .png, properties: [:])?.write(to: directory.appendingPathComponent("\(name).png"))
    }

    /// For tests: a picture of the window list as the screen shows it, with
    /// a sheet open on it.
    func shootPicker(named name: String) {
        guard let directory = options.dumpDirectory, let window = pickerWindow else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        WindowShot.write(window, to: directory.appendingPathComponent("\(name).png"))
    }

    /// For tests: a picture of one of Paperboat's own windows as the screen
    /// shows it, together with the bar outside it when the bar is that
    /// window's. An app may take pictures of its own windows without the
    /// Screen Recording permission.
    func windowShot(named name: String, matching text: String, on link: MacLink? = nil) {
        guard let directory = options.dumpDirectory, let (link, window) = mirror(matching: text, on: link),
              let manager = link.manager else {
            return Log.error("shot: no window matches \(text)")
        }
        // A window never shown has a negative number.
        let number = CGWindowID(max(0, window.windowNumber))
        let scale = window.backingScaleFactor
        let bar = manager.handle.window === window ? manager.handle.shownFrame : nil
        let barNumber = CGWindowID(max(0, manager.handle.windowNumber))
        let screen = window.screen
        SCShareableContent.getCurrentProcessShareableContent { content, error in
            guard let target = content?.windows.first(where: { $0.windowID == number }) else {
                return Log.error("shot: the window is not on offer: \(String(describing: error))")
            }
            let config = SCStreamConfiguration()
            config.showsCursor = false
            var filter = SCContentFilter(desktopIndependentWindow: target)
            var size = window.frame.size
            // With the bar: the two windows as they lie on the screen, and
            // nothing else of it.
            if let bar, let screen, let barWindow = content?.windows.first(where: { $0.windowID == barNumber }),
               let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
               let display = content?.displays.first(where: { $0.displayID == id }) {
                let both = window.frame.union(bar)
                filter = SCContentFilter(display: display, including: [target, barWindow])
                config.sourceRect = CGRect(x: both.minX - screen.frame.minX, y: screen.frame.maxY - both.maxY,
                                           width: both.width, height: both.height)
                size = both.size
            } else {
                config.ignoreShadowsSingleWindow = true
            }
            config.width = Int(size.width * scale)
            config.height = Int(size.height * scale)
            SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) { image, error in
                guard let image else { return Log.error("shot: \(String(describing: error))") }
                let url = directory.appendingPathComponent("\(name).png")
                try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                if let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) {
                    try? png.write(to: url)
                    Log.info("shot: wrote \(url.path)")
                }
            }
        }
    }

    /// For tests and the README's animation (Scripts/readme-demo.sh): each of
    /// Paperboat's windows on the screen now, the window list, the fetched
    /// windows and the bar, as a picture of its own with its transparent
    /// corners and without its shadow, into the `--dump` directory as
    /// <name>-list.png, <name>-<remote window id>.png and <name>-bar.png;
    /// the icons of the remote apps' Dock tiles as <name>-tile-<pid>.png; and
    /// in <name>-shots.json where each window is, in points from the top left
    /// corner of the main screen, front window first. The windows and tiles
    /// of a second Mac and later have its number before theirs.
    func shootWindows(named name: String) {
        guard let directory = options.dumpDirectory else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        var windows: [[String: Any]] = []
        func shoot(_ window: NSWindow, as file: String, _ details: [String: Any]) {
            let url = directory.appendingPathComponent("\(name)-\(file).png")
            WindowShot.write(window, to: url, childWindows: false)
            let frame = window.frame
            windows.append(details.merging(["file": url.lastPathComponent,
                                            "frame": [frame.minX, top - frame.maxY, frame.width, frame.height]]) { $1 })
        }
        let first = links.first?.id
        for link in links {
            guard let manager = link.manager else { continue }
            let prefix = link.id == first ? "" : "\(link.id)-"
            if let bar = manager.handle.shownPanel {
                shoot(bar, as: "bar", ["role": "bar", "mac": link.name, "window": manager.handle.window.map { Int($0.remoteID) } ?? 0])
            }
            for window in manager.shownWindows {
                shoot(window, as: "\(prefix)\(window.remoteID)", ["role": "window", "mac": link.name, "id": Int(window.remoteID),
                                                                 "app": window.info.app, "title": window.info.title])
            }
        }
        if let picker = pickerWindow, picker.isVisible {
            // Its three buttons, from its top left corner.
            let buttons = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap {
                picker.standardWindowButton($0)
            }.map { button -> [Double] in
                let rect = button.convert(button.bounds, to: nil)
                return [rect.minX, picker.frame.height - rect.maxY, rect.width, rect.height]
            }
            shoot(picker, as: "list", ["role": "list", "buttons": buttons])
        }
        var tiles: [[String: Any]] = []
        for tile in dockTiles.summary {
            guard let pid = tile["pid"] as? Int32, let mac = tile["mac"] as? Int, let bundle = tile["bundle"] as? String else { continue }
            let file = mac == first ? "\(name)-tile-\(pid).png" : "\(name)-tile-\(mac)-\(pid).png"
            let target = directory.appendingPathComponent(file)
            try? FileManager.default.removeItem(at: target)
            try? FileManager.default.copyItem(at: URL(fileURLWithPath: bundle).appendingPathComponent("Contents/Resources/icon.png"),
                                              to: target)
            tiles.append(["pid": pid, "mac": tile["macName"] ?? "", "name": tile["name"] ?? "", "icon": file])
        }
        let state: [String: Any] = ["windows": windows, "tiles": tiles]
        if let data = try? JSONSerialization.data(withJSONObject: state, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: directory.appendingPathComponent("\(name)-shots.json"))
        }
    }

    // MARK: For tests

    /// The Mac a script names: by the name it gave, its address,
    /// address:port, or its port. Nil names the Mac in front, else the first.
    func link(matching text: String?) -> MacLink? {
        guard let text, !text.isEmpty else { return activeLink ?? links.first }
        let needle = text.lowercased()
        return links.first { "\($0.address):\($0.port)".lowercased() == needle || $0.address.lowercased() == needle
                             || String($0.port) == needle || $0.hostName.lowercased() == needle }
            ?? links.first { $0.name.lowercased().contains(needle) }
    }

    /// The Macs a step looks through: the one it names, else every one.
    private func searched(_ link: MacLink?) -> [MacLink] { link.map { [$0] } ?? links }

    /// The mirrored window `text` names (see `MirrorManager.window(matching:)`),
    /// on `link` or else on the first Mac that has one, with its Mac.
    func mirror(matching text: String, on link: MacLink? = nil) -> (MacLink, MirrorWindow)? {
        for link in searched(link) {
            if let window = link.manager?.window(matching: text) { return (link, window) }
        }
        return nil
    }

    /// Where on its stage the window `text` names is, and its Mac.
    func stageOrigin(ofWindowMatching text: String, on link: MacLink? = nil) -> (MacLink, CGPoint)? {
        let needle = text.lowercased()
        for link in searched(link) {
            if let found = link.manager?.layout.first(where: {
                $0.layer == 0 && ($0.app.lowercased().contains(needle) || $0.title.lowercased().contains(needle))
            }) {
                return (link, CGPoint(x: found.frame.x, y: found.frame.y))
            }
        }
        return nil
    }

    /// From the menus of `link`, else those in the menu bar, else the first Mac's.
    func chooseMenu(titles: [String], on link: MacLink? = nil) -> Bool {
        let managers = searched(link).compactMap(\.manager)
        return (managers.first { $0.menus.showing } ?? managers.first)?.menus.choose(titles: titles) ?? false
    }

    func takeOutOfDock(matching text: String, on link: MacLink? = nil) {
        searched(link).lazy.compactMap { $0.manager?.anyWindow(matching: text) }.first?.deminiaturize(nil)
    }

    func release(matching text: String, on link: MacLink? = nil) {
        if let (link, window) = fetchedWindow(matching: text, on: link) {
            link.release(windowID: window.remoteID)
        }
    }

    /// The fetched window that a name stands for, and its Mac.
    func fetchedWindow(matching text: String, on link: MacLink? = nil) -> (MacLink, MirrorWindow)? {
        for link in searched(link) {
            if let manager = link.manager, let window = manager.window(matching: text).flatMap(manager.fetchedWindow(for:)) {
                return (link, window)
            }
        }
        return nil
    }

    func frontWindow(at point: CGPoint, on link: MacLink? = nil) -> MirrorWindow? {
        searched(link).lazy.compactMap { $0.manager?.frontWindow(at: point) }.first
    }

    /// For tests: what a click on the list's remote access button does, and
    /// after it the way back to the windows.
    func toggleAway() {
        showPicker()
        if picker.addingMac { picker.addingMac = false } else { picker.onShowAway?() }
    }

    /// The bar's "send back" button, on whichever window the bar is.
    func pressHandleSendBack() {
        links.compactMap(\.manager).first { $0.handle.window != nil }?.handle.performSendBack()
    }

    func pinHandle(matching text: String, on link: MacLink? = nil) {
        guard let (link, window) = fetchedWindow(matching: text, on: link) else { return }
        link.manager?.handlePinned = window.remoteID
    }

    func mirrorWindow(matching text: String, on link: MacLink? = nil) -> MirrorWindow? {
        mirror(matching: text, on: link)?.1
    }

    /// What a click on the Dock icon of a remote app does.
    func clickTile(matching text: String, on link: MacLink? = nil) {
        let needle = text.lowercased()
        if let app = searched(link).lazy.compactMap({ $0.manager?.apps.first { $0.name.lowercased().contains(needle) } }).first {
            dockTiles.click(app.key)
        } else {
            Log.error("automation: no remote app here matches \(text)")
        }
    }

    /// The windows a Mac lists, or every Mac's, each with its Mac.
    func catalog(on link: MacLink? = nil) -> [(MacLink, WindowInfo)] {
        searched(link).flatMap { link in link.catalog.map { (link, $0) } }
    }

    /// The apps a Mac could open, or every Mac's, each with its Mac.
    func launchable(on link: MacLink? = nil) -> [(MacLink, LaunchableApp)] {
        searched(link).flatMap { link in (picker.macs.first { $0.id == link.id }?.apps ?? []).map { (link, $0) } }
    }

    /// Mirrored ordinary windows on the screen, of a Mac or of all.
    func shownMirrorCount(on link: MacLink? = nil) -> Int {
        searched(link).reduce(0) { $0 + ($1.manager?.shownWindows.count ?? 0) }
    }

    var readyCount: Int { links.filter(\.isReady).count }
}
