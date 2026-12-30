import AppKit
import CoreVideo
import PaperboatKit
import PaperboatTailnetHost
import PaperboatWired
import Network

// A stand-in for Paperboat Host: made-up windows that draw what they are sent.
//
//   swift run PaperboatMock [--port <session-port>] [--name "Paperboat Mock"] [--advertise]
//
// Several devices: served at once, as Paperboat Host serves them (up to
// Paperboat.maxDevices; a window fetched by a second device leaves the first,
// which is told with windowTaken or, if older, a notice; the window list
// says which device has a window; input from one device while another holds
// a button or key is left out). --single serves one at a time instead, the
// newest replacing the one before, as a host before several devices did.
//
// Pairing: --pair-delay <seconds> is how long its user takes to allow it
// (1), as an older host's does; --pair-number <digits> has the client's user
// type this number instead, --pair-password <text> this password;
// --pairing-only takes no shared secret, so every new device pairs;
// --state <dir> keeps its identity and pairings there instead of in the
// temporary folder, so a new folder is a Mac no device has paired with.
//
// Sound, for testing a client's:
//
//   --sound <Hz>              sends a quiet tone as the remote apps' sound
//                             while the client wants sound
//   --microphone <name>       says it has a virtual microphone of this name
//                             (without it: none)
//   --recording 3-8,12-15     an app records from it during these seconds
//                             after the client said hello; SIGUSR1 also
//                             starts one recording, SIGUSR2 stops it
//   --recording-app <name>    the app's name (语音备忘录)
//   --mic-report <file>       what arrived from the client's microphone,
//                             as JSON, rewritten twice a second
//
// Ordinary-looking windows instead of the test windows, for pictures:
//
//   --demo                    Notes, Terminal, Calculator and TextEdit, in
//                             English, with this Mac's icons for
//                             them and their menus (DemoWindows.swift); the
//                             host is called "Mac mini" unless --name says
//   --appearance light|dark   how those windows look (light)
//   --demo-language zh        those windows, their apps and menus in Chinese
//   --demo-set code           instead, the windows of a Mac someone writes an
//                             app on: in Terminal a coding agent at work,
//                             another asking to be allowed an edit, and a
//                             build; and Xcode (the iPhone and iPad app's
//                             App Store pictures)
//   --demo-font 20            that set's Terminal font, in points (15);
//                             Xcode's is nine tenths of it
//   --demo-pictures <dir>     writes those windows' pictures, their icons
//                             and windows.json into <dir> and exits, without
//                             serving anything (Scripts/readme-demo.sh);
//   --demo-size 350x258       with it, every window that size, in points
//   --demo-windows <dir>      instead, the pictures in <dir> as windows, at
//                             their own size (its windows.json names them)
//   --first-frame-delay <s>   send the initial layout immediately, but hold
//                             back its picture to exercise slow first decode
//   --move-reply early|late|refused
//                             simulate a move refusal before or after a
//                             successful move, or a genuinely refused move
//   --wired-direct <port>     as Paperboat Host does for an iPhone or iPad
//                             connected by cable, but to the app in the iOS
//                             simulator, which listens on this Mac's own
//                             loopback at <port> (Paperboat.wiredPort, 7422)
//   --wired                   the same through usbmuxd, to every iPhone and
//                             iPad connected by cable
//   --tailnet <env.json>      as Paperboat Host does with built-in Tailscale:
//                             joins the test tailnet that file describes
//                             (Tests/servers/tailnet/run.sh) by itself, with
//                             its ports there; its node is kept in
//                             --tailnet-state <dir>. `--tailnet tailscale`
//                             joins a real one: it prints the page to sign in
//                             at. Needs a build with PAPERBOAT_TAILNET=1
//   --copied-files            Copy (⌘C or Edit › Copy) copies three made-up
//                             files instead of text, for a client that takes
//                             files: a note, a picture and 3 MB of counting
//                             bytes (byte i is i % 251), made in the
//                             temporary folder
//
//   --windows <n>             that many windows: none (0), the first few, or
//                             copies of them after the last (25); SIGHUP
//                             closes the front one
//   --old                     a host from before the remote: no sound, no
//                             screen, no small pictures, no status
//
// As a Mac on macOS 27 does while its display is captured:
//
//   --share-cover             the front window's three buttons are under a
//                             small window of their own, which shows a grey
//                             capsule in their place
//
// As Paperboat Host does when a window is dragged against the edge that faces
// the client (EdgeSender):
//
//   --hand-over 3:101:left:0.5,7:102:bottom:0.5:last
//                             at 3 seconds after hello, hands window 101
//                             over at the client's left edge, half way
//                             down; at 7, window 102 at the bottom edge of
//                             the client's last display (as its hello lists
//                             them; "first" too), in the middle, as Paperboat
//                             Host does when Universal Control's arrangement
//                             names the display. Only to a client that takes
//                             hand-overs.
//
// It speaks the real protocol over the real connection (pairing included:
// it allows every request after a second and prints the number), but owns
// no display and touches nothing on this Mac: no permissions, no pointer,
// no other app's windows. Each window draws its own size, where it was
// tapped, what was typed into it and how far it was scrolled, so a client's
// input can be checked by looking at the client. Everything received is
// also printed, one line each.
//
// The windows stand for the kinds a client must cope with: one that takes
// any size, one that will not get narrow, one that never changes size.

setvbuf(stdout, nil, _IOLBF, 0)
Log.echo = false

struct MockWindow {
    var id: UInt32
    var pid: Int32
    var app: String
    var title: String
    var minSize: CGSize
    var maxSize: CGSize
    var color: NSColor
    var bundleID: String?
    /// On the stage of the client `holder`, in stage points; nil while not fetched.
    var frame: CGRect?
    /// The `MockClient.number` of the device it is on, nil while at home.
    var holder: Int?
    var home = CGRect(x: 80, y: 80, width: 900, height: 640)
    var scroll = CGPoint.zero
    var typed = ""
    var marks: [(point: CGPoint, label: String)] = []
    var magnification = 1.0

    func fitted(_ wanted: CGSize) -> CGSize {
        CGSize(width: min(max(wanted.width, minSize.width), maxSize.width),
               height: min(max(wanted.height, minSize.height), maxSize.height))
    }
}

/// One device the mock serves: its connection and what is its own, as a
/// host's session has: a stage, its picture, a menu or dialog open there.
final class MockClient {
    private static var made = 0
    let number: Int
    let connection: PaperboatConnection
    let name: String
    let chinese: Bool
    /// Its hello asked for `windowTaken` and `elsewhere`.
    let multiDevice: Bool
    /// The usable part of its stage, below a made-up menu bar.
    var stage: CGRect?
    var encoder: Encoder?
    var encoderSize = (0, 0)
    var seq: UInt32 = 0
    var wantKeyframe = true
    var firstPictureDue: Double?
    var dirty = false
    /// A menu opened by a right click: a floating window of its own.
    var menu: (frame: CGRect, owner: UInt32)?
    var dialog: CGRect?
    /// Drops whose bytes are coming in, and how many of each file are in.
    var drops: [UInt32: (drop: FileDrop, received: [Int])] = [:]
    /// It takes files from the host (`Hello.hostFiles`).
    var hostFiles = false
    /// The files it was last told were copied.
    var copied: (id: UInt32, urls: [URL])?
    var desktopWatched = false

    init(_ connection: PaperboatConnection, hello: Hello, multiDevice: Bool) {
        Self.made += 1
        number = Self.made
        self.connection = connection
        name = hello.clientName
        chinese = hello.language == "zh"
        hostFiles = hello.hostFiles == true
        self.multiDevice = multiDevice
    }

    func send(_ message: HostMessage) { connection.send(message) }
}

final class MockHost {
    private let queue = DispatchQueue.main
    let identity: DeviceIdentity
    private let store: PairingStore
    private let listener: SessionListener
    private let pairing: PairingServer
    /// The devices served, as the host's table of them (`DeviceTable`).
    private var clients = DeviceTable<MockClient>()
    /// Who has the pointer and the keyboard, as on the host.
    private var arbiter = InputArbiter<MockClient>()
    /// --single: as a host from before several devices: one device at a
    /// time, the newest replacing the one before, no `windowTaken`.
    var single = false
    /// Copy copies made-up files (`--copied-files`).
    var copiesFiles = false
    var firstFrameDelay = 0.0
    enum MoveReply: String { case early, late, refused }
    var moveReply: MoveReply?
    /// The device the made-up sound and microphone are with: the newest.
    private var soundClient: MockClient?
    /// Set: every client is turned away, with this notice when not empty.
    var refusal: String?
    /// The front window's buttons are covered, as macOS 27 covers them.
    var shareCover = false
    var pairDelay = 1.0
    /// --hand-over: when (seconds after hello), which window, where.
    var handOvers: [(after: Double, id: UInt32, edge: ScreenEdge, along: Double, display: String?)] = []
    /// Connected and not yet heard from; one of them becomes the session.
    private var candidates: [PaperboatConnection] = []
    private var windows: [MockWindow]
    private let scale = 2.0
    private var started = Date()

    // MARK: How many windows, and an old host (watch)

    /// Set by --old.
    var old = false
    /// What a copy's number is more than that of its original, once or more.
    static let copies: UInt32 = 10_000
    private var closing: DispatchSourceSignal?

    /// --windows: so many, copies of the others where there are not enough.
    func show(_ count: Int) {
        let own = windows
        windows = (0..<max(0, count)).map { index in
            var window = own[index % own.count]
            let copy = index / own.count
            window.id += UInt32(copy) * Self.copies
            if copy > 0 { window.title += " \(copy + 1)" }
            return window
        }
    }

    /// SIGHUP: someone at the Mac closes the front window.
    func closeOnSignal() {
        signal(SIGHUP, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGHUP, queue: queue)
        source.setEventHandler { [weak self] in
            guard let self, !self.windows.isEmpty else { return }
            print("mock: closed at the Mac: \(self.windows.removeFirst().title)")
        }
        source.resume()
        closing = source
    }
    private let name: String
    private let sound: MockSound
    /// Set by --demo: what the windows look like.
    private let demo: DemoWindows?

    init(port: UInt16, name: String, advertise: Bool, sound: MockSound, demo: DemoWindows? = nil, state directory: URL) throws {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.name = name
        self.sound = sound
        self.demo = demo
        identity = DeviceIdentity.current(in: directory, name: name)
        store = PairingStore(directory: directory.appendingPathComponent("paired"))
        listener = SessionListener(port: port, service: advertise ? Discovery.service(for: identity) : nil)
        pairing = try PairingServer(identity: identity, store: store, port: port + 1)
        let huge = CGSize(width: 4000, height: 4000)
        if let demo {
            // Each starts at the size it is drawn at, its title bar included,
            // and is drawn again at the size a client asks for.
            windows = demo.apps.map {
                let size = demo.windowSize($0.id)
                return MockWindow(id: $0.id, pid: $0.pid, app: $0.name, title: $0.title, minSize: demo.minimumSize($0.id),
                                  maxSize: demo.resizable($0.id) ? huge : size,
                                  color: .windowBackgroundColor, bundleID: $0.bundleID, home: CGRect(origin: $0.origin, size: size))
            }
            return
        }
        windows = [
            MockWindow(id: 101, pid: 11, app: "Notes", title: "购物清单", minSize: CGSize(width: 300, height: 200),
                       maxSize: huge, color: NSColor(srgbRed: 0.99, green: 0.96, blue: 0.84, alpha: 1)),
            MockWindow(id: 102, pid: 12, app: "Terminal", title: "zsh — 80×24", minSize: CGSize(width: 200, height: 120),
                       maxSize: huge, color: NSColor(srgbRed: 0.10, green: 0.11, blue: 0.13, alpha: 1)),
            MockWindow(id: 103, pid: 13, app: "Xcode", title: "Paperboat — Session.swift", minSize: CGSize(width: 800, height: 500),
                       maxSize: huge, color: NSColor(srgbRed: 0.93, green: 0.94, blue: 0.96, alpha: 1)),
            MockWindow(id: 104, pid: 14, app: "Calculator", title: "Calculator", minSize: CGSize(width: 230, height: 408),
                       maxSize: CGSize(width: 230, height: 408), color: NSColor(srgbRed: 0.16, green: 0.16, blue: 0.17, alpha: 1)),
            MockWindow(id: 105, pid: 12, app: "Terminal", title: "ssh mini — top", minSize: CGSize(width: 200, height: 120),
                       maxSize: huge, color: NSColor(srgbRed: 0.05, green: 0.16, blue: 0.20, alpha: 1)),
        ]
    }

    func start() {
        listener.onConnection = { [weak self] nw in self?.accept(nw) }
        listener.onReady = { port in print("mock: listening on port \(port)") }
        listener.start(keys: keys())
        if let typed {
            pairing.typed = { typed }
        }
        pairing.onRequest = { [weak self] request in
            if request.isTyped { return print("mock: pairing asked by \(request.clientName), number \(request.code); to be typed there") }
            print("mock: pairing asked by \(request.clientName), number \(request.code); allowing")
            self?.queue.asyncAfter(deadline: .now() + (self?.pairDelay ?? 1)) { request.answer(true) }
        }
        pairing.onPaired = { [weak self] device in
            guard let self else { return }
            print("mock: paired with \(device.name)")
            self.listener.start(keys: self.keys())
        }
        pairing.start()
        // Entire Screen (entire-screen): the desktop it shows is made of these windows.
        MockEntireScreen.shared.windowsNow = { [weak self] in self?.windows ?? [] }
        MockEntireScreen.shared.demo = demo
        MockEntireScreen.shared.listenForSignals()
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.render(force: true) }
        Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.render(force: false) }
    }

    /// Those it has paired with, and the Scripts/deploy.sh secret when this
    /// Mac has one and this is a development build: a Mac client built here
    /// then connects without pairing,
    /// which would leave a mock host among the user's paired Macs.
    private func keys() -> [PaperboatSecurity.PreSharedKey] {
        let paired = store.all().map { PaperboatSecurity.PreSharedKey(identity: $0.id, secret: $0.key) }
        guard !pairingOnly else { return paired }
        return paired + (PaperboatSecurity.developmentKey().map { [$0] } ?? [])
    }
    /// --pairing-only: the secret is not taken, so every new device pairs,
    /// as with a Mac that was never set up from here.
    var pairingOnly = false
    /// --pair-number, --pair-password.
    var typed: PairingResponder.Typed?

    private func accept(_ nw: NWConnection) {
        let connection = PaperboatConnection(nw, queue: queue)
        candidates.append(connection)
        // Set once its hello is taken.
        var client: MockClient?
        connection.onFrame = { [weak self, weak connection] kind, data in
            guard let self, let connection else { return }
            if kind == .audio, let client, self.clients.contains(client), let (header, samples) = AudioFrameHeader.decode(data) {
                // One microphone: only the device with the keyboard is heard.
                guard self.arbiter.keyboardHolder.map({ $0 === client }) ?? (self.soundClient === client) else { return }
                return self.sound.received(header, samples)
            }
            if kind == .file, let client, self.clients.contains(client), let (header, bytes) = FileChunkHeader.decode(data) {
                return self.receiveFile(header, bytes, from: client)
            }
            guard kind == .control else { return }
            do {
                let message = try JSONDecoder().decode(ClientMessage.self, from: data)
                if case .hello(let hello) = message {
                    guard client == nil else { return print("mock: a second hello on one connection, ignored") }
                    client = self.admit(connection, hello)
                    return
                }
                guard let client, self.clients.contains(client) else { return }
                self.handle(message, from: client)
            } catch {
                print("mock: undecodable message: \(error)")
            }
        }
        connection.onClosed = { [weak self, weak connection] _ in
            self?.candidates.removeAll { $0 === connection }
            defer { client = nil }
            guard let self, let gone = client, self.clients.contains(gone) else { return }
            print("mock: client gone (\(gone.name))")
            self.leave(gone)
        }
        connection.start()
    }

    /// A hello: whether, and as which device, the connection is served.
    private func admit(_ connection: PaperboatConnection, _ hello: Hello) -> MockClient? {
        candidates.removeAll { $0 === connection }
        print("mock: hello from \(hello.clientName), version \(hello.version)\(hello.multiDevice == true ? ", knows several devices" : "")")
        if let refusal {
            // As the host does when it will not have a client.
            print("mock: refusing\(refusal.isEmpty ? " without a word" : ": \(refusal)")")
            if refusal.isEmpty {
                connection.cancel()
            } else {
                connection.send(HostMessage.notice(refusal))
                connection.cancelAfterSending()
            }
            return nil
        }
        // The proof only tells which device it is; the handshake already let it in.
        let proved = DeviceProof.key(proving: hello.proof, on: connection.nw, among: keys())
        guard let key = DeviceKey.of(hello, proved: proved) else {
            print("mock: \(hello.clientName) proved itself with a key this Mac does not have; hanging up")
            connection.cancel()
            return nil
        }
        let client = MockClient(connection, hello: hello, multiDevice: !single && hello.multiDevice == true)
        if single {
            for old in clients.members {
                print("mock: \(old.name) replaced by \(hello.clientName) (one device at a time)")
                old.send(.goodbye(.replaced))
                old.connection.cancelAfterSending()
                leave(old)
            }
        } else {
            switch clients.admission(for: key) {
            case .join:
                break
            case .replace(let old):
                print("mock: \(hello.clientName) again (\(key)): its older connection goes")
                old.send(.goodbye(.replaced))
                old.connection.cancelAfterSending()
                leave(old)
            case .full:
                print("mock: \(hello.clientName) turned away: \(Paperboat.maxDevices) devices already")
                connection.send(HostMessage.notice(DeviceNotice.full(chinese: hello.language == "zh")))
                connection.cancelAfterSending()
                return nil
            }
        }
        clients.add(client, as: key)
        print("mock: serving \(clients.members.map(\.name).joined(separator: ", "))")
        welcome(client, hello)
        return client
    }

    /// A device gone: what it had goes home, as the host sends windows back.
    private func leave(_ client: MockClient) {
        clients.remove(client)
        arbiter.forget(client)
        for index in windows.indices where windows[index].holder == client.number {
            windows[index].frame = nil
            windows[index].holder = nil
        }
        client.encoder = nil
        MockEntireScreen.shared.stop(client)
        if soundClient === client {
            soundClient = nil
            sound.clientGone()
        }
    }

    private func client(_ number: Int?) -> MockClient? {
        number.flatMap { number in clients.members.first { $0.number == number } }
    }

    /// The front window on a device's stage.
    private func front(of client: MockClient) -> Int? {
        windows.firstIndex { $0.holder == client.number && $0.frame != nil }
    }

    /// Another device takes a window from `other`: gone from its stage, and
    /// it is told, in the way it understands.
    private func take(_ index: Int, from other: MockClient, by client: MockClient) {
        let window = windows[index]
        print("mock: \(client.name) takes \(window.id) from \(other.name)")
        if other.multiDevice {
            other.send(.windowTaken(WindowTaken(windowID: window.id, by: client.name, title: window.title)))
        } else {
            other.send(.notice(DeviceNotice.taken(title: window.title, by: client.name, chinese: other.chinese)))
        }
        if other.menu?.owner == window.id { other.menu = nil }
        windows[index].frame = nil
        windows[index].holder = nil
        other.wantKeyframe = true
        other.dirty = true
    }

    /// Input from a device, as the host takes it: nil when left out.
    private func admitted(_ input: InputArbiter<MockClient>.Input, from client: MockClient, _ what: @autoclosure () -> String) -> Bool {
        guard case .accepted = arbiter.admit(input, from: client, now: uptime()) else {
            print("mock: \(what()) from \(client.name) left out: another device holds a button or key")
            return false
        }
        return true
    }

    private func index(of id: UInt32) -> Int? { windows.firstIndex { $0.id == id } }

    /// The window a point of a device's stage is in, front one first.
    private func window(at point: CGPoint, of client: MockClient) -> Int? {
        windows.firstIndex { $0.holder == client.number && $0.frame?.contains(point) == true }
    }

    /// A device taken on: what the host says first.
    private func welcome(_ client: MockClient, _ hello: Hello) {
        var welcome = Welcome(version: Paperboat.protocolVersion, hostName: name, screenRecording: true,
                              accessibility: true, tailscaleAddress: nil, appIcons: true, desktop: true, handOver: true, apps: true,
                              videoLimits: true, files: true, multiDevice: single ? nil : true, sendsFiles: true)
        // MARK: Sound remote (sound)
        welcome.soundRemote = old ? nil : true
        welcome.nowPlaying = old ? nil : true

        // MARK: Screen remote (screen)
        welcome.screenRemote = old ? nil : true
        welcome.screenPictures = old ? nil : true

        // MARK: Mac tools (tools)
        if hello.tools == true, !old {
            welcome.tools = true
            welcome.wake = MockTools.wake
        }

        // MARK: Folders (folders)
        MockFolders.shared?.welcome(client, hello, &welcome)

        // MARK: Entire Screen (entire-screen)
        if MockEntireScreen.shared.offered { welcome.entireScreen = true }

        client.send(.welcome(welcome))
        if let video = hello.video { print("mock: video limits \(video)") }
        soundClient = client
        sound.hello(client.connection, version: hello.version)
        if hello.handOver == true {
            for planned in handOvers {
                queue.asyncAfter(deadline: .now() + planned.after) {
                    guard self.clients.contains(client), let window = self.windows.first(where: { $0.id == planned.id }) else { return }
                    let size = (window.frame ?? window.home).size
                    let displays = hello.displays ?? []
                    let display = planned.display == "first" ? displays.first : planned.display == "last" ? displays.last : nil
                    print("mock: handing over \(planned.id) at the \(planned.edge.rawValue) edge, \(planned.along) along, display \(display ?? "none") of \(displays)")
                    client.send(.handOver(HandOver(windowID: planned.id, edge: planned.edge, along: planned.along,
                                                   grabX: display == nil ? 150 : size.width / 2,
                                                   grabY: display == nil ? 12 : size.height / 2,
                                                   width: size.width, height: size.height, display: display)))
                }
            }
        } else if !handOvers.isEmpty {
            print("mock: this client does not take hand-overs")
        }
    }

    // MARK: Messages

    private func handle(_ message: ClientMessage, from client: MockClient) {
        // Entire Screen (entire-screen): while a device looks at a display, its input lands there.
        if MockEntireScreen.shared.take(message, from: client, windows: &windows, admitted: { input, what in
            self.admitted(input, from: client, what)
        }) { return }
        switch message {
        case .hello:
            break // Taken by `admit`.
        case .listWindows:
            let list = windows.enumerated().map { depth, window in
                let elsewhere = window.holder == client.number ? nil : self.client(window.holder)?.name
                return WindowInfo(id: window.id, pid: window.pid, app: window.app, bundleID: window.bundleID ?? "mock.\(window.app.lowercased())",
                                  title: window.title, width: (window.frame ?? window.home).width, height: (window.frame ?? window.home).height,
                                  onStage: window.holder == client.number && window.frame != nil, minimized: false,
                                  elsewhere: client.multiDevice ? elsewhere : nil, depth: depth)
            }
            var seen = Set<Int32>()
            let icons = windows.filter { seen.insert($0.pid).inserted }.compactMap { window in
                icon(of: window, side: 64).map { AppIcon(pid: window.pid, png: $0) }
            }
            client.send(.windowList(windows: list, icons: icons))
        case .watchDesktop:
            print("mock: watch desktop")
            client.desktopWatched = true
            sendDesktop(client)
        case .requestAppIcon(let pid, let side):
            if let window = windows.first(where: { $0.pid == pid }), let png = icon(of: window, side: Double(side)) {
                client.send(.appIcon(AppIcon(pid: pid, png: png)))
            }
        case .listApps:
            client.send(.appList(Self.launchable.map { LaunchableApp(path: Self.path(of: $0), name: shownName($0), bundleID: "mock.\($0.lowercased())") }))
        case .requestLaunchIcons(let paths, let side):
            for path in paths {
                guard let name = Self.launchable.first(where: { Self.path(of: $0) == path }),
                      let png = launchIcon(name, path: path, side: Double(side)) else { continue }
                client.send(.launchIcon(LaunchIcon(path: path, png: png)))
            }
        case .openApp(let path):
            print("mock: open \(path)")
            guard let name = Self.launchable.first(where: { Self.path(of: $0) == path }) else {
                return client.send(.appOpened(AppOpened(path: path, windowID: nil, failure: "The file doesn’t exist.")))
            }
            // A real app takes a moment to start and show its window.
            queue.asyncAfter(deadline: .now() + 0.8) {
                switch name {
                case "Music":
                    // Starts, and shows no window.
                    client.send(.appOpened(AppOpened(path: path, windowID: nil)))
                case "Weather":
                    client.send(.appOpened(AppOpened(path: path, windowID: nil,
                                                   failure: "The application “Weather” could not be launched because it is damaged.")))
                default:
                    // Running: its front window. Not running: a new one.
                    if let window = self.windows.first(where: { $0.app == self.shownName(name) }) {
                        return client.send(.appOpened(AppOpened(path: path, windowID: window.id)))
                    }
                    let id = (self.windows.map(\.id).max() ?? 100) + 1
                    self.windows.append(MockWindow(
                        id: id, pid: Int32(id), app: self.shownName(name), title: self.shownName(name), minSize: CGSize(width: 300, height: 200),
                        maxSize: CGSize(width: 4000, height: 4000), color: Self.colour(of: name),
                        home: CGRect(x: 120, y: 120, width: 640, height: 440)))
                    client.send(.appOpened(AppOpened(path: path, windowID: id)))
                }
            }
        case .requestPreviews(let maxSide):
            for window in windows {
                let size = window.frame?.size ?? window.home.size
                let factor = min(Double(maxSide) / size.width, Double(maxSide) / size.height, 2)
                let pixels = CGSize(width: size.width * factor, height: size.height * factor)
                guard let jpeg = Self.bitmap(size: pixels, draw: { rect in
                    NSGraphicsContext.current?.cgContext.scaleBy(x: factor, y: factor)
                    self.draw(window, in: CGRect(origin: .zero, size: size))
                })?.representation(using: .jpeg, properties: [.compressionFactor: 0.6]) else { continue }
                client.send(.preview(WindowPreview(windowID: window.id, jpeg: jpeg, width: Int(pixels.width), height: Int(pixels.height))))
            }
        case .pull(let id, _, let screen, let frame):
            // Entire Screen (entire-screen): a window fetched ends it.
            MockEntireScreen.shared.stop(client)
            print("mock: pull \(id) screen \(Int(screen.visibleWidth))x\(Int(screen.visibleHeight)) @\(screen.scale)x frame \(frame.map { "\(Int($0.x)),\(Int($0.y)) \(Int($0.width))x\(Int($0.height))" } ?? "none")")
            guard index(of: id) != nil else {
                return client.send(.pulled(windowID: id, ok: false, message: "That window no longer exists."))
            }
            // A real host takes about two seconds over its first stage.
            // A demo window takes a little longer, to be seen arriving.
            let delay = client.stage == nil ? 1.2 : demo == nil ? 0.15 : 0.6
            queue.asyncAfter(deadline: .now() + delay) {
                guard self.clients.contains(client) else { return }
                if client.stage == nil {
                    let visible = CGRect(x: 0, y: 37, width: screen.visibleWidth, height: screen.visibleHeight)
                    client.stage = visible
                    client.send(.stage(StageInfo(width: visible.width, height: visible.maxY, visible: StageRect(visible), scale: self.scale)))
                    self.sendDesktop(client)
                }
                // Looked up again: a window fetched meanwhile went to the front.
                guard let index = self.index(of: id) else { return }
                let refusal = HostMessage.pulled(windowID: id, ok: false, message: "The window refused to move to the stage.")
                if self.moveReply == .refused {
                    client.send(refusal)
                    return
                }
                // On another device: the later one has it (as the host does).
                if let other = self.client(self.windows[index].holder), other !== client {
                    self.take(index, from: other, by: client)
                }
                self.windows[index].holder = client.number
                self.windows[index].frame = self.placed(index, on: client, frame?.cgRect ?? CGRect(origin: self.demo == nil ? CGPoint(x: 100, y: 100) : self.windows[index].home.origin,
                                                                       size: self.windows[index].home.size))
                // Fetched last is in front.
                let window = self.windows.remove(at: index)
                self.windows.insert(window, at: 0)
                switch self.moveReply {
                case .early: client.send(refusal)
                case .late: self.queue.asyncAfter(deadline: .now() + 0.45) { client.send(refusal) }
                default: client.send(.pulled(windowID: id, ok: true, message: nil))
                }
                // Demo windows keep the client's rounded corners.
                if self.demo == nil {
                    client.send(.shape(WindowShape(windowID: id, side: 0, scale: self.scale, alpha: Data())))
                }
                client.wantKeyframe = true
                client.dirty = true
            }
        case .place(let id, let frame):
            guard let index = index(of: id), windows[index].holder == client.number, windows[index].frame != nil else {
                return client.send(.placed(windowID: id, frame: nil))
            }
            // An app takes a moment to lay itself out again.
            queue.asyncAfter(deadline: .now() + 0.08) {
                guard let index = self.index(of: id), self.windows[index].holder == client.number else { return }
                let taken = self.placed(index, on: client, frame.cgRect)
                self.windows[index].frame = taken
                print("mock: place \(id) asked \(Int(frame.width))x\(Int(frame.height)) at \(Int(frame.x)),\(Int(frame.y)) → \(Int(taken.width))x\(Int(taken.height)) at \(Int(taken.minX)),\(Int(taken.minY))")
                client.send(.placed(windowID: id, frame: StageRect(taken)))
                client.dirty = true
            }
        case .release(let id):
            print("mock: release \(id)")
            if let index = index(of: id), windows[index].holder == client.number {
                windows[index].frame = nil
                windows[index].holder = nil
                if client.menu?.owner == id { client.menu = nil }
            }
            client.dirty = true
        case .focus(let id):
            print("mock: focus \(id)")
            // In front of the others, as on a real host.
            if let index = index(of: id), windows[index].holder == client.number, windows[index].frame != nil {
                let window = windows.remove(at: index)
                windows.insert(window, at: 0)
                client.dirty = true
            }
        case .tap(let tap):
            guard admitted(.action, from: client, "tap") else { return }
            print(String(format: "mock: tap button %d count %d at %.1f,%.1f reach %.1f flags %llx", tap.button, tap.clickCount, tap.x, tap.y, tap.reach, tap.flags))
            click(CGPoint(x: tap.x, y: tap.y), on: client, button: tap.button, count: tap.clickCount)
        case .mouse(let event):
            let input: InputArbiter<MockClient>.Input
            switch event.kind {
            case .move: input = .move
            case .down: input = .press(button: event.button)
            case .drag: input = .drag(button: event.button)
            case .up: input = .release(button: event.button)
            }
            guard admitted(input, from: client, "mouse \(event.kind.rawValue)") else { return }
            if event.kind != .move || true {
                print(String(format: "mock: mouse %@ button %d at %.1f,%.1f flags %llx", event.kind.rawValue, event.button, event.x, event.y, event.flags))
            }
            let point = CGPoint(x: event.x, y: event.y)
            if event.kind == .down { click(point, on: client, button: event.button, count: event.clickCount, label: "↓") }
            if event.kind == .drag, let index = window(at: point, of: client), let frame = windows[index].frame {
                windows[index].marks.append((CGPoint(x: point.x - frame.minX, y: point.y - frame.minY), "·"))
                client.dirty = true
            }
            if event.kind == .up, let index = window(at: point, of: client), let frame = windows[index].frame {
                windows[index].marks.append((CGPoint(x: point.x - frame.minX, y: point.y - frame.minY), "↑"))
                client.dirty = true
            }
        case .scroll(let scroll):
            guard admitted(.action, from: client, "scroll") else { return }
            print(String(format: "mock: scroll %@ %.1f,%.1f at %.1f,%.1f", scroll.phase.rawValue, scroll.dx, scroll.dy, scroll.x, scroll.y))
            if let index = window(at: CGPoint(x: scroll.x, y: scroll.y), of: client) {
                windows[index].scroll.x += scroll.dx
                windows[index].scroll.y += scroll.dy
                client.dirty = true
            }
        case .magnify(let pinch):
            guard admitted(.action, from: client, "magnify") else { return }
            print(String(format: "mock: magnify %@ %.3f at %.1f,%.1f", pinch.phase.rawValue, pinch.magnification, pinch.x, pinch.y))
            if let index = window(at: CGPoint(x: pinch.x, y: pinch.y), of: client) {
                windows[index].magnification *= 1 + pinch.magnification
                client.dirty = true
            }
        case .text(let text):
            guard admitted(.action, from: client, "text") else { return }
            print("mock: text \(text.debugDescription)")
            if let front = front(of: client) {
                windows[front].typed += text
                client.dirty = true
            }
        case .key(let key):
            guard admitted(key.down ? .keyDown(key.keyCode) : .keyUp(key.keyCode), from: client, "key \(key.keyCode)") else { return }
            print(String(format: "mock: key %d %@ flags %llx%@", key.keyCode, key.down ? "down" : "up", key.flags, key.isRepeat ? " repeat" : ""))
            guard key.down, let front = front(of: client) else { return }
            if key.keyCode == MacKey.delete, !windows[front].typed.isEmpty { windows[front].typed.removeLast() }
            if key.keyCode == MacKey.returnKey { windows[front].typed += "\n" }
            if key.keyCode == 8, key.flags & KeyFlags.command.rawValue != 0, copiesFiles { copyFiles(for: client) }
            client.dirty = true
        case .requestMenus:
            guard let front = front(of: client).map({ windows[$0] }) else { return }
            func item(_ title: String, key: String? = nil, enabled: Bool = true, mark: String? = nil) -> MenuEntry {
                MenuEntry(title: title, enabled: enabled, mark: mark, key: key, modifiers: key == nil ? 0 : 1 << 20,
                          separator: false, children: nil)
            }
            let separator = MenuEntry(title: "", enabled: true, mark: nil, key: nil, modifiers: 0, separator: true, children: nil)
            func menu(_ title: String, _ items: [MenuEntry]) -> MenuEntry {
                MenuEntry(title: title, enabled: true, mark: nil, key: nil, modifiers: 0, separator: false, children: items)
            }
            if let app = demo?.apps.first(where: { $0.pid == front.pid }) {
                return client.send(.menus(MenuBar(pid: front.pid, app: front.app, menus: app.menus.enumerated().map { index, entry in
                    menu(entry.title, entry.items.map { item($0, key: index == 0 && $0 == entry.items.last ? "q" : nil) })
                })))
            }
            client.send(.menus(MenuBar(pid: front.pid, app: front.app, menus: [
                menu(front.app, [item("About \(front.app)"), separator, item("Settings…", key: ","), separator, item("Quit \(front.app)", key: "q")]),
                menu("Edit", [item("Undo", key: "z"), separator, item("Cut", key: "x"), item("Copy", key: "c"), item("Paste", key: "v"),
                              item("Select All", key: "a"), separator, menu("Find", [item("Find…", key: "f"), item("Find Next", key: "g")])]),
                menu("View", [item("Show Sidebar", mark: "✓"), item("Enter Full Screen", enabled: false)]),
                menu("Test", [item("Open Dialog"), item("Clear")]),
            ])))
        case .chooseMenu(_, let path, let titles):
            guard admitted(.action, from: client, "menu") else { return }
            print("mock: menu \(titles.joined(separator: " › ")) \(path)")
            guard let front = front(of: client), let frame = windows[front].frame else { return }
            switch titles.last {
            case "Copy" where copiesFiles:
                copyFiles(for: client)
            case "Copy":
                client.send(.clipboard(ClipboardContent(items: ["public.utf8-plain-text": Data(windows[front].typed.utf8)])))
            case "Clear":
                windows[front].typed = ""
                windows[front].marks = []
                windows[front].scroll = .zero
            case "Open Dialog":
                // Where a system would put it: the middle of the display,
                // and then, as the real host does, over the fetched window.
                let size = CGSize(width: min(420, frame.width - 20), height: 180)
                client.dialog = CGRect(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2, width: size.width, height: size.height)
            default:
                windows[front].marks.append((CGPoint(x: 20, y: 60), "menu: \(titles.last ?? "")"))
            }
            client.dirty = true
        case .requestKeyframe:
            client.wantKeyframe = true
            client.dirty = true
        case .ping(let id, let clientTime):
            client.send(.pong(id: id, clientTime: clientTime, hostTime: uptime()))
        case .crossing(let crossing):
            // How far the host clock is from when it arrived tells whether
            // the client converted its time.
            print("mock: crossing \(crossing.kind.rawValue) at the \(crossing.edge.rawValue) edge, \(String(format: "%.2f", uptime() - crossing.time)) s ago")
        case .clipboard(let content):
            print("mock: clipboard \(content.items.keys.sorted())")
        case .inputSource(let id):
            print("mock: input source \(id)")
        case .videoLimits(let limits):
            print("mock: video limits \(limits)")
        case .audio(let enabled):
            print("mock: sound \(enabled ? "on" : "off") for \(client.name)")
            if soundClient === client { sound.remoteSoundWanted = enabled }
        case .fetchCopiedFiles(let id):
            guard let copied = client.copied, copied.id == id, let files = FileSender.list(copied.urls) else {
                print("mock: copied files \(id) asked for, but there are none")
                return client.send(.sendingFailed(id: id))
            }
            let drop = FileDrop(id: id, x: 0, y: 0, files: files)
            print("mock: sending copied files \(id): \(drop.totalSize) bytes")
            client.send(.sendingFiles(drop))
            FileSender.send(copied.urls, as: drop, over: client.connection, callbacks: queue, sent: { ok in
                print("mock: copied files \(id) \(ok ? "sent" : "not sent")")
                if !ok { client.send(.sendingFailed(id: id)) }
            })
        case .dropFiles(let drop):
            let names = drop.files.map { "\($0.name) (\($0.size))" }.joined(separator: ", ")
            print("mock: drop \(drop.id) at \(Int(drop.x)),\(Int(drop.y))\(drop.saveOnly == true ? " to save only" : ""): \(names)")
            client.drops[drop.id] = (drop, Array(repeating: 0, count: drop.files.count))
            finishDropIfComplete(drop.id, of: client)
        case .videoDelay, .videoReceived, .raw:
            break

        // MARK: Sound remote (sound)
        case .soundWatch, .soundVolume, .soundMute, .soundOutput, .soundKey, .soundListen, .nowPlaying:
            MockSoundRemote.shared.handle(message, from: client.connection, name: client.name)

        // MARK: Screen remote (screen)
        case .screenStatus, .screenBrightness, .screenBrightnessStep, .screenAction, .screenKeepAwake, .screenshot, .screenPicture:
            MockScreen.shared.handle(message, for: client, windows: windows, demo: demo)

        // MARK: Mac tools (tools)
        case .tools(let request):
            MockTools.shared.handle(request, chinese: demo?.inChinese == true) { client.send(.tools($0)) }

        // MARK: Folders (folders)
        case .folders(let request):
            guard let folders = MockFolders.shared else { return print("mock: folders asked for without --folders") }
            folders.handle(request, from: client) { drop in
                // Files sent into a folder: counted as any drop's (MockFolders.swift).
                client.drops[drop.id] = (drop, Array(repeating: 0, count: drop.files.count))
                self.finishDropIfComplete(drop.id, of: client)
            }

        // MARK: Entire Screen (entire-screen)
        case .entireScreen(let request):
            guard MockEntireScreen.shared.offered else { return print("mock: entire screen asked for, which this host does not offer") }
            if request != nil, client.stage != nil || windows.contains(where: { $0.holder == client.number }) {
                // One picture at a time: its fetched windows go home first, as on the host.
                print("mock: entire screen: \(client.name)'s windows go home first")
                for index in windows.indices where windows[index].holder == client.number {
                    windows[index].frame = nil
                    windows[index].holder = nil
                }
                client.menu = nil
                client.dialog = nil
                client.stage = nil
                client.encoder = nil
                client.send(.stageClosed)
            }
            MockEntireScreen.shared.show(request, to: client)
        }
    }

    // MARK: Files

    /// What Copy copies with `--copied-files`: three made-up files, named to
    /// a client that takes files.
    private func copyFiles(for client: MockClient) {
        guard client.hostFiles else { return print("mock: this client takes no files") }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PaperboatMock-copied", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let note = folder.appendingPathComponent("Made-up Note.txt")
        let picture = folder.appendingPathComponent("Made-up Picture.png")
        let counting = folder.appendingPathComponent("Counting Bytes.bin")
        try? Data("A made-up note from Paperboat Mock.\n".utf8).write(to: note)
        let image = NSImage(size: NSSize(width: 64, height: 64), flipped: false) { rect in
            NSColor.systemTeal.setFill()
            rect.fill()
            return true
        }
        if let tiff = image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
            try? png.write(to: picture)
        }
        try? Data((0..<3_000_000).map { UInt8($0 % 251) }).write(to: counting)
        let urls = [note, picture, counting]
        guard let files = FileSender.list(urls) else { return print("mock: could not make the copied files") }
        let id = UInt32.random(in: 1...UInt32.max)
        client.copied = (id, urls)
        print("mock: copied files \(id): \(files.map { "\($0.name) (\($0.size))" }.joined(separator: ", "))")
        client.send(.copiedFiles(CopiedFiles(id: id, files: files)))
    }

    /// Counts the bytes in: the mock keeps no files, but says what a host
    /// would, taken when the spot is on a window.
    private func receiveFile(_ header: FileChunkHeader, _ bytes: Data, from client: MockClient) {
        guard var entry = client.drops[header.drop], Int(header.file) < entry.received.count else {
            return print("mock: bytes for an unknown drop \(header.drop)")
        }
        let index = Int(header.file)
        guard Int(header.offset) == entry.received[index],
              entry.received[index] + bytes.count <= entry.drop.files[index].size else {
            print("mock: drop \(header.drop) file \(index): bytes at \(header.offset), expected \(entry.received[index])")
            client.drops[header.drop] = nil
            return client.send(.filesDropped(FileDropResult(id: header.drop, saved: false, taken: false)))
        }
        entry.received[index] += bytes.count
        client.drops[header.drop] = entry
        finishDropIfComplete(header.drop, of: client)
    }

    private func finishDropIfComplete(_ id: UInt32, of client: MockClient) {
        guard let entry = client.drops[id], entry.received == entry.drop.files.map(\.size) else { return }
        client.drops[id] = nil
        let taken = entry.drop.saveOnly != true && window(at: CGPoint(x: entry.drop.x, y: entry.drop.y), of: client) != nil
        print("mock: drop \(id): all \(entry.drop.totalSize) bytes in, \(taken ? "taken" : "not on a window")")
        client.send(.filesDropped(FileDropResult(id: id, saved: true, taken: taken)))
    }

    /// Where a window ends up when asked into `frame`, as on the host: its
    /// app's limits decide the size, the corner asked for stays where it was
    /// asked, and a window that came out larger is moved back onto the stage.
    private func placed(_ index: Int, on client: MockClient, _ frame: CGRect) -> CGRect {
        guard let stage = client.stage else { return frame }
        let size = windows[index].fitted(CGSize(width: min(frame.width, stage.width), height: min(frame.height, stage.height)))
        var x = min(max(frame.minX, stage.minX), stage.maxX - min(frame.width, stage.width))
        var y = min(max(frame.minY, stage.minY), stage.maxY - min(frame.height, stage.height))
        x = max(min(x, stage.maxX - size.width), stage.minX)
        y = max(min(y, stage.maxY - size.height), stage.minY)
        return CGRect(x: x.rounded(), y: y.rounded(), width: size.width, height: size.height)
    }

    private func click(_ point: CGPoint, on client: MockClient, button: Int, count: Int, label: String? = nil) {
        if let dialog = client.dialog, dialog.contains(point) {
            client.dialog = nil
            client.dirty = true
            return
        }
        if let open = client.menu {
            // A click anywhere closes a menu; inside it, it chooses.
            client.menu = nil
            if open.frame.contains(point), let index = index(of: open.owner) {
                let row = Int((point.y - open.frame.minY - 6) / 24)
                windows[index].marks.append((CGPoint(x: 20, y: 80), "context item \(row + 1)"))
            }
            client.dirty = true
            return
        }
        guard let index = window(at: point, of: client), let frame = windows[index].frame, let stage = client.stage else { return }
        let local = CGPoint(x: point.x - frame.minX, y: point.y - frame.minY)
        if button == 1 {
            // A context menu opens down and to the right of the pointer, and
            // the other way where the display ends, as a system's does.
            let size = CGSize(width: 220, height: 6 + 24 * 9 + 6)
            let x = point.x + size.width <= stage.maxX ? point.x : point.x - size.width
            let y = point.y + size.height <= stage.maxY ? point.y : max(stage.minY, point.y - size.height)
            client.menu = (CGRect(x: x, y: y, width: size.width, height: size.height), windows[index].id)
            // Its outline, as the host sends one: until then a client leaves
            // the view where it is.
            client.send(.shape(WindowShape(windowID: 900, side: 0, scale: scale, alpha: Data())))
        } else {
            windows[index].marks.append((local, label ?? (count > 1 ? "×\(count)" : "●")))
            if windows[index].marks.count > 60 { windows[index].marks.removeFirst() }
        }
        client.dirty = true
    }

    // MARK: Drawing

    private static func draw(_ text: String, at point: CGPoint, size: CGFloat, color: NSColor, mono: Bool = false) {
        let font = mono ? NSFont.monospacedSystemFont(ofSize: size, weight: .regular) : NSFont.systemFont(ofSize: size)
        (text as NSString).draw(at: point, withAttributes: [.font: font, .foregroundColor: color])
    }

    /// One window, in a context whose origin is the window's top-left corner.
    private func draw(_ window: MockWindow, in rect: CGRect) {
        if let demo {
            // The front window as the key one, the others as behind it.
            let front = windows.first { $0.frame != nil }?.id == window.id
            if let picture = demo.picture(window.id, active: front, size: rect.size) {
                NSImage(cgImage: picture, size: rect.size).draw(in: rect, from: .zero, operation: .copy, fraction: 1,
                                                                respectFlipped: true, hints: nil)
            }
            return
        }
        let dark = window.color.brightnessComponent < 0.5
        let ink: NSColor = dark ? .white : .black
        window.color.setFill()
        rect.fill()
        // Title bar with the three buttons.
        (dark ? NSColor(white: 0.2, alpha: 1) : NSColor(white: 0.9, alpha: 1)).setFill()
        CGRect(x: 0, y: 0, width: rect.width, height: 30).fill()
        if shareCover, window.id == windows.first(where: { $0.frame != nil })?.id {
            // What macOS 27 shows instead of the buttons.
            NSColor(white: dark ? 0.32 : 0.78, alpha: 1).setFill()
            NSBezierPath(roundedRect: CGRect(x: 12, y: 4, width: 52, height: 20), xRadius: 10, yRadius: 10).fill()
            Self.draw("▣", at: CGPoint(x: 31, y: 5), size: 13, color: ink.withAlphaComponent(0.6))
        } else {
            for (offset, color) in [NSColor.systemRed, .systemYellow, .systemGreen].enumerated() {
                color.setFill()
                NSBezierPath(ovalIn: CGRect(x: 12 + Double(offset) * 20, y: 9, width: 12, height: 12)).fill()
            }
        }
        Self.draw("\(window.title)", at: CGPoint(x: 80, y: 7), size: 13, color: ink)
        Self.draw("\(Int(rect.width))×\(Int(rect.height))", at: CGPoint(x: rect.width - 86, y: 8), size: 12, color: ink.withAlphaComponent(0.6), mono: true)
        // Rows that scroll, numbered, with a ruler across to judge sharpness.
        let context = NSGraphicsContext.current?.cgContext
        context?.saveGState()
        context?.clip(to: CGRect(x: 0, y: 30, width: rect.width, height: rect.height - 30))
        let rowHeight = 22.0 * window.magnification
        let first = Int((-window.scroll.y / rowHeight).rounded(.down))
        var row = max(first, 0)
        while true {
            let y = 36 + Double(row) * rowHeight + window.scroll.y
            if y > rect.height { break }
            if y > 8 {
                Self.draw(String(format: "%03d  The quick brown fox · 敏捷的棕色狐狸 · ilI1| O0o", row + 1),
                          at: CGPoint(x: 14 + window.scroll.x, y: y), size: 13 * window.magnification,
                          color: ink.withAlphaComponent(0.85), mono: window.app == "Terminal")
            }
            row += 1
        }
        context?.restoreGState()
        // What was typed, at the bottom, where a prompt would be.
        if !window.typed.isEmpty || window.app == "Terminal" {
            let lines = window.typed.split(separator: "\n", omittingEmptySubsequences: false)
            let last = lines.suffix(3).joined(separator: "\n")
            (dark ? NSColor(white: 0.0, alpha: 0.85) : NSColor(white: 1, alpha: 0.9)).setFill()
            CGRect(x: 0, y: rect.height - 64, width: rect.width, height: 64).fill()
            Self.draw("> " + last + "▏", at: CGPoint(x: 12, y: rect.height - 58), size: 13, color: ink, mono: true)
        }
        // Where it was touched.
        for mark in window.marks {
            NSColor.systemPink.setFill()
            NSBezierPath(ovalIn: CGRect(x: mark.point.x - 5, y: mark.point.y - 5, width: 10, height: 10)).fill()
            Self.draw(mark.label, at: CGPoint(x: mark.point.x + 8, y: mark.point.y - 8), size: 11, color: .systemPink)
        }
        // One-pixel frame, to see that no edge is cut off.
        NSColor.systemBlue.setStroke()
        let border = NSBezierPath(rect: rect.insetBy(dx: 0.25, dy: 0.25))
        border.lineWidth = 0.5
        border.stroke()
    }

    private static func bitmap(size: CGSize, draw: (CGRect) -> Void) -> NSBitmapImageRep? {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: max(Int(size.width), 1), pixelsHigh: max(Int(size.height), 1),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context.cgContext, flipped: true)
        // Top-left origin, y down, like the stage.
        context.cgContext.translateBy(x: 0, y: CGFloat(rep.pixelsHigh))
        context.cgContext.scaleBy(x: 1, y: -1)
        draw(CGRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        return rep
    }

    /// A made-up desktop: a screen of 1194 by 834 points, and the stage,
    /// once there is one, past its bottom right corner as a real host puts it.
    private func sendDesktop(_ client: MockClient) {
        guard client.desktopWatched else { return }
        let own = CGRect(x: 0, y: 0, width: 1194, height: 834)
        let box = client.stage.map { own.union(CGRect(x: own.maxX, y: own.maxY, width: $0.width, height: $0.maxY)) } ?? own
        client.send(.desktop(HostDesktop(box: StageRect(box), own: StageRect(own))))
    }

    /// A made-up icon for a window's app: its colour, its first letter; with
    /// --demo, the app's icon on this Mac.
    private func icon(of window: MockWindow, side: Double) -> Data? {
        if let demo { return demo.icon(pid: window.pid, side: Int(side)) }
        return Self.png(size: CGSize(width: side, height: side)) { rect in
            let unit = side / 64
            window.color.setFill()
            NSBezierPath(roundedRect: rect.insetBy(dx: 4 * unit, dy: 4 * unit), xRadius: 14 * unit, yRadius: 14 * unit).fill()
            Self.draw(String(window.app.prefix(1)), at: CGPoint(x: 22 * unit, y: 14 * unit), size: 30 * unit,
                 color: window.color.brightnessComponent > 0.5 ? .black : .white)
        }
    }

    /// The apps this made-up Mac could open: those its windows belong to
    /// and some that are not running. Music starts without a window and
    /// Weather does not start; the others open one.
    private static let launchable = ["Calculator", "Calendar", "Finder", "Mail", "Maps", "Music", "Notes", "Photos", "Preview",
                                     "Safari", "System Settings", "Terminal", "TextEdit", "Weather", "Xcode"]

    /// An app's name as this Mac shows it: in Chinese with `--demo-language zh`.
    private func shownName(_ name: String) -> String {
        guard demo?.inChinese == true else { return name }
        let chinese = ["Calculator": "计算器", "Calendar": "日历", "Finder": "访达", "Mail": "邮件", "Maps": "地图", "Music": "音乐",
                       "Notes": "备忘录", "Photos": "照片", "Preview": "预览", "Safari": "Safari浏览器", "System Settings": "系统设置",
                       "Terminal": "终端", "TextEdit": "文本编辑", "Weather": "天气"]
        return chinese[name] ?? name
    }

    private static func path(of name: String) -> String {
        switch name {
        case "Finder": "/System/Library/CoreServices/Finder.app"
        case "Xcode", "Safari": "/Applications/\(name).app"
        case "Terminal": "/System/Applications/Utilities/Terminal.app"
        default: "/System/Applications/\(name).app"
        }
    }

    private static func colour(of name: String) -> NSColor {
        let hue = Double(name.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) % 360 }) / 360
        return NSColor(hue: hue, saturation: 0.45, brightness: 0.85, alpha: 1)
    }

    /// The icon of an app in that list: of its window when it has one, else
    /// made up the same way; with --demo, the icon that app has on this Mac.
    private func launchIcon(_ name: String, path: String, side: Double) -> Data? {
        if demo != nil, FileManager.default.fileExists(atPath: path) {
            // Safari is a link into the system's own volume; a link's icon wears an arrow.
            let real = (path as NSString).resolvingSymlinksInPath
            return Self.png(size: CGSize(width: side, height: side)) { NSWorkspace.shared.icon(forFile: real).draw(in: $0) }
        }
        if let window = windows.first(where: { $0.app == shownName(name) }) { return icon(of: window, side: side) }
        let window = MockWindow(id: 0, pid: 0, app: name, title: name, minSize: .zero, maxSize: .zero, color: Self.colour(of: name))
        return icon(of: window, side: side)
    }

    private static func png(size: CGSize, draw: (CGRect) -> Void) -> Data? {
        bitmap(size: size, draw: draw)?.representation(using: .png, properties: [:])
    }

    /// Sends each device the layout and a picture of its stage around the windows.
    private func render(force: Bool) {
        for client in clients.members { render(client, force: force) }
    }

    private func render(_ client: MockClient, force: Bool) {
        let connection = client.connection
        guard client.stage != nil, force || client.dirty, connection.pendingBytes < 400_000 else { return }
        if let due = client.firstPictureDue, uptime() < due { return }
        client.dirty = false
        var layout: [StageWindow] = []
        if let menu = client.menu {
            layout.append(StageWindow(id: 900, pid: 0, layer: 101, frame: StageRect(menu.frame), title: "", app: ""))
        }
        if let dialog = client.dialog {
            layout.append(StageWindow(id: 901, pid: front(of: client).map { windows[$0].pid } ?? 0, layer: 0, frame: StageRect(dialog), title: "Dialog", app: ""))
        }
        var covered = false
        for window in windows where window.holder == client.number {
            guard let frame = window.frame else { continue }
            // Where the close button is drawn: a demo window's is where
            // AppKit put it, lower under a toolbar than in a plain title bar.
            let closeButton = demo?.closeButton(window.id).map { StageRect($0) } ?? StageRect(x: 12, y: 9, width: 12, height: 12)
            if shareCover, !covered {
                covered = true
                layout.append(StageWindow(id: 950, pid: window.pid, layer: 0,
                                          frame: StageRect(x: frame.minX + 12, y: frame.minY + 4, width: 66, height: 20),
                                          title: "Window", app: window.app))
            }
            layout.append(StageWindow(id: window.id, pid: window.pid, layer: 0, frame: StageRect(frame), title: window.title,
                                      app: window.app, pulled: true, closeButton: closeButton))
        }
        TitleBarControls.mark(&layout)
        if firstFrameDelay > 0, client.firstPictureDue == nil, !layout.isEmpty {
            client.firstPictureDue = uptime() + firstFrameDelay
            client.send(.geometry(Geometry(frameSeq: client.seq &+ 1, windows: layout, minimized: [])))
            print("mock: holding first picture for \(firstFrameDelay) s")
            client.dirty = true
            return
        }
        client.seq &+= 1
        if client.firstPictureDue == nil || client.encoder != nil {
            client.send(.geometry(Geometry(frameSeq: client.seq, windows: layout, minimized: [])))
        }
        guard let box = layout.map(\.frame.cgRect).reduce(nil as CGRect?, { $0?.union($1) ?? $1 }) else { return }
        // Even pixels, as a real encoder's colour planes need.
        let x = Int((box.minX * scale).rounded(.down)) & ~1, y = Int((box.minY * scale).rounded(.down)) & ~1
        let width = (Int((box.maxX * scale).rounded(.up)) - x + 1) & ~1, height = (Int((box.maxY * scale).rounded(.up)) - y + 1) & ~1
        guard width >= 16, height >= 16, let buffer = picture(x: x, y: y, width: width, height: height, layout: layout) else { return }
        if client.encoder == nil || client.encoderSize != (width, height) {
            client.encoder?.finish()
            client.encoder = Encoder(width: width, height: height, fps: 60, bitrate: 20_000_000)
            client.encoderSize = (width, height)
            client.wantKeyframe = true
        }
        let number = client.seq
        let keyframe = client.wantKeyframe
        client.wantKeyframe = false
        let captured = UInt64(uptime() * 1e9)
        client.encoder?.encode(buffer, forceKeyframe: keyframe) { [weak self, weak client] outcome in
            self?.queue.async {
                guard let self, let client, self.clients.contains(client), case .picture(let output) = outcome else { return }
                let connection = client.connection
                if let format = output.format { connection.send(.videoFormat, format.encoded()) }
                let header = VideoFrameHeader(seq: number, keyframe: output.keyframe, captureTime: captured,
                                              encodeTime: UInt64(uptime() * 1e9), originX: UInt16(x), originY: UInt16(y))
                connection.send(.video, header.encoded(with: output.picture))
            }
        }
    }

    /// The part of the stage at these pixels, drawn afresh.
    private func picture(x: Int, y: Int, width: Int, height: Int, layout: [StageWindow]) -> CVPixelBuffer? {
        var created: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                                           kCVPixelBufferCGBitmapContextCompatibilityKey: true]
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &created)
        guard let buffer = created else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        // A desktop behind the windows, loud enough to notice if it shows.
        NSColor(srgbRed: 0.45, green: 0.1, blue: 0.5, alpha: 1).setFill()
        CGRect(x: 0, y: 0, width: width, height: height).fill()
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: -Double(x) / scale, y: -Double(y) / scale)
        // Back to front.
        for info in layout.reversed() {
            let frame = info.frame.cgRect
            context.saveGState()
            context.translateBy(x: frame.minX, y: frame.minY)
            let local = CGRect(origin: .zero, size: frame.size)
            if info.id == 900 {
                NSColor(white: 0.97, alpha: 1).setFill()
                NSBezierPath(roundedRect: local, xRadius: 8, yRadius: 8).fill()
                for row in 0..<9 {
                    Self.draw("Context item \(row + 1)", at: CGPoint(x: 14, y: 6 + Double(row) * 24 + 4), size: 13, color: .black)
                }
            } else if info.id == 901 {
                NSColor(white: 0.95, alpha: 1).setFill()
                NSBezierPath(roundedRect: local, xRadius: 12, yRadius: 12).fill()
                Self.draw("A dialog the app opened by itself", at: CGPoint(x: 20, y: 24), size: 14, color: .black)
                Self.draw("Tap it to close it.", at: CGPoint(x: 20, y: 52), size: 13, color: .darkGray)
            } else if let window = windows.first(where: { $0.id == info.id }) {
                if demo != nil {
                    // Rounded, as the client cuts it, so what is behind a
                    // corner shows there as on a real Mac.
                    NSBezierPath(roundedRect: local, xRadius: 16, yRadius: 16).addClip()
                }
                draw(window, in: local)
                if demo == nil {
                    Self.draw(String(format: "%.1f s", Date().timeIntervalSince(started)), at: CGPoint(x: frame.width - 150, y: 8),
                              size: 12, color: (window.color.brightnessComponent < 0.5 ? NSColor.white : .black).withAlphaComponent(0.6), mono: true)
                }
            }
            context.restoreGState()
        }
        NSGraphicsContext.restoreGraphicsState()
        return buffer
    }
}

let arguments = CommandLine.arguments
func option(_ name: String) -> String? {
    arguments.firstIndex(of: name).flatMap { arguments.count > $0 + 1 ? arguments[$0 + 1] : nil }
}
let advertised = arguments.contains("--advertise")
let explicitPort = option("--port").flatMap(UInt16.init)
let port = explicitPort ?? (advertised ? Paperboat.defaultPort : Paperboat.localMockPort)
// The default mock keeps its original identity when its listening port changes.
let folder = explicitPort == nil || port == Paperboat.defaultPort ? "paperboat-mock" : "paperboat-mock-\(port)"
let stateDirectory = option("--state").map { URL(fileURLWithPath: $0) }
    ?? FileManager.default.temporaryDirectory.appendingPathComponent(folder)
let sound = MockSound(tone: option("--sound").flatMap(Double.init), device: option("--microphone"),
                      schedule: option("--recording").map(MockSound.spans) ?? [],
                      app: option("--recording-app") ?? "语音备忘录",
                      report: option("--mic-report").map { URL(fileURLWithPath: $0) })
let windowSet = DemoSet(rawValue: option("--demo-set") ?? "everyday") ?? .everyday
if let directory = option("--demo-pictures") {
    do {
        try DemoWindows(dark: option("--appearance") == "dark", language: option("--demo-language"), set: windowSet,
                        font: option("--demo-font").flatMap(Double.init))
            .export(to: URL(fileURLWithPath: directory), size: option("--demo-size").flatMap { text in
                let sides = text.split(separator: "x").compactMap { Double($0) }
                return sides.count == 2 ? CGSize(width: sides[0], height: sides[1]) : nil
            })
        exit(0)
    } catch {
        print("mock: could not write the demo pictures: \(error)")
        exit(1)
    }
}
let pictureWindows: DemoWindows? = option("--demo-windows").map {
    do { return try DemoWindows(folder: URL(fileURLWithPath: $0, isDirectory: true)) } catch {
        print("mock: could not read the windows in \($0): \(error)")
        exit(1)
    }
}
let demo = pictureWindows ?? (arguments.contains("--demo")
    ? DemoWindows(dark: option("--appearance") == "dark", language: option("--demo-language"), set: windowSet,
                  font: option("--demo-font").flatMap(Double.init)) : nil)
do {
    let host = try MockHost(port: port, name: option("--name") ?? (demo == nil ? "Paperboat Mock" : "Mac mini"),
                            advertise: advertised, sound: sound, demo: demo, state: stateDirectory)
    // --refuse <text>: answer every hello with this notice and hang up; --hang-up: hang up without one.
    host.refusal = option("--refuse") ?? (arguments.contains("--hang-up") ? "" : nil)
    host.shareCover = arguments.contains("--share-cover")
    // --pair-delay <seconds>: how long the mock's user takes to allow pairing.
    host.pairDelay = option("--pair-delay").flatMap(Double.init) ?? 1
    host.pairingOnly = arguments.contains("--pairing-only")
    host.typed = option("--pair-password").map { .password(PairingPassword.secret($0, hostID: host.identity.id)) }
        ?? option("--pair-number").map { .number($0) }
    host.single = arguments.contains("--single")
    host.copiesFiles = arguments.contains("--copied-files")
    host.firstFrameDelay = option("--first-frame-delay").flatMap(Double.init) ?? 0
    host.moveReply = option("--move-reply").flatMap(MockHost.MoveReply.init(rawValue:))
    host.handOvers = (option("--hand-over") ?? "").split(separator: ",").compactMap { item in
        let parts = item.split(separator: ":").map(String.init)
        guard parts.count >= 4, let after = Double(parts[0]), let id = UInt32(parts[1]),
              let edge = ScreenEdge(rawValue: parts[2]), let along = Double(parts[3]) else { return nil }
        return (after, id, edge, along, parts.count > 4 ? parts[4] : nil)
    }
    host.old = arguments.contains("--old")
    if let count = option("--windows").flatMap(Int.init) { host.show(count) }
    host.closeOnSignal()
    host.start()
    sound.start()
    let wiredRoute: WiredBridge.Route? = arguments.contains("--wired") ? .usb
        : option("--wired-direct").flatMap(UInt16.init).map { .direct(address: "127.0.0.1", port: $0) }
    let wired = wiredRoute.map {
        WiredBridge(greeting: Wired.Greeting(id: host.identity.id, name: host.identity.name),
                    sessionPort: port, pairingPort: port + 1, route: $0)
    }
    wired?.start()
    var tailnet: HostTailnet?
    if let file = option("--tailnet") {
        let test = file == "tailscale" ? [:] : (try? Data(contentsOf: URL(fileURLWithPath: file)))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        guard HostTailnet.isAvailable, let test, let folder = option("--tailnet-state") else {
            print("mock: --tailnet needs a build with PAPERBOAT_TAILNET=1, the test tailnet's env.json or `tailscale`, and --tailnet-state")
            exit(1)
        }
        let joined = HostTailnet(.init(directory: URL(fileURLWithPath: folder), hostName: option("--tailnet-name") ?? "Paperboat-Mock",
                                       sessionPort: port, pairingPort: port + 1,
                                       control: (test["controlURL"] as? String).flatMap(URL.init(string:)), authKey: test["authKey"] as? String))
        joined.onSignInPage = { print("mock: sign in at \($0.absoluteString)") }
        joined.onChange = { print("mock: tailnet \(joined.state)") }
        joined.start(signIn: true)
        tailnet = joined
    }
    print("mock: pairing on port \(port + 1); connect a client to this Mac's address")
    withExtendedLifetime(tailnet) { RunLoop.main.run() }
} catch {
    print("mock: could not start: \(error)")
    exit(1)
}
