import AppKit
import PaperboatKit

final class HostApp: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var setupShownForRefusal = false
    private var statusTimer: Timer?
    /// The menu's first line: sharing, with whom, or what is missing.
    private var statusLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private var server: Server?
    private let edgeSender = EdgeSender()
    private var debugStages: [Stage] = []
    /// The client's microphone reaches this Mac's apps through a loopback
    /// device; the menu says whether there is one and whether apps that
    /// record from the default input get it.
    private let microphone = VirtualMicrophone()
    private var microphoneFacts = VirtualMicrophone.Facts()
    private var microphoneButton = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    /// What Tailscale on this Mac says: the way here from another network.
    private var tailscale: TailscaleStatus?
    private var remoteAccess = RemoteAccess(nil, hasApp: true)
    private var tailscaleTimer: Timer?
    /// The pairing question, while it is on screen.
    fileprivate var pairingPrompt: PairingPrompt?
    fileprivate var pairingSignal: DispatchSourceSignal?
    private var terminationSignal: DispatchSourceSignal?
    /// The first-use checklist: permissions, starting at login, the other Mac.
    private var setup: SetupWindow?
    private var setupCommands: Timer?
    /// Paperboat looks for updates for this Mac too, where nobody may open it.
    private var backgroundUpdates: BackgroundUpdates?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // `--pairing-prompt-test [picture.png]` shows the pairing question
        // with made-up values and does nothing else. For looking at it; with
        // a path, it writes a picture of the question there and quits.
        if let i = CommandLine.arguments.firstIndex(of: "--pairing-prompt-test") {
            // With `--compare`, the question an older device gets.
            let typed = !CommandLine.arguments.contains("--compare")
            let prompt = PairingPrompt(clientName: "MacBook Pro", code: "123456", typed: typed) { allow in
                Log.info("pairing-prompt-test: \(allow ? "allowed" : "refused")")
                NSApp.terminate(nil)
            }
            pairingPrompt = prompt
            prompt.show()
            if CommandLine.arguments.count > i + 1, CommandLine.arguments[i + 1].hasSuffix(".png") {
                let url = URL(fileURLWithPath: CommandLine.arguments[i + 1])
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    prompt.shot(to: url) { _ in DispatchQueue.main.async { NSApp.terminate(nil) } }
                }
            }
            return
        }
        // `--setup-test <dir>` shows the setup window with made-up facts
        // (see `MadeUpSetup`) and does nothing else: no menu bar item, no
        // listener, nothing asked of the system.
        if let i = CommandLine.arguments.firstIndex(of: "--setup-test"), CommandLine.arguments.count > i + 1 {
            let system = MadeUpSetup(directory: URL(fileURLWithPath: CommandLine.arguments[i + 1]))
            let setup = SetupWindow(system: system, quiet: true)
            self.setup = setup
            setupCommands = system.watchCommands(window: setup) { [weak self] in self?.showSetup() }
            setup.launch()
            return
        }
        if CommandLine.arguments.contains("--stage-test") {
            return runStageTest(CommandLine.arguments)
        }
        // `--picture-test <folder>` takes the Apple Watch's pictures of
        // Paperboat Probe's window, and of no other, and does nothing else.
        if let i = CommandLine.arguments.firstIndex(of: "--picture-test"), CommandLine.arguments.count > i + 1 {
            return runPictureTest(into: URL(fileURLWithPath: CommandLine.arguments[i + 1]))
        }
        // `--display-test <folder>` runs Entire Screen's capture and input
        // against a virtual display it makes for that, with Paperboat
        // Probe's window on it, and against no other (DisplayTest.swift).
        if let i = CommandLine.arguments.firstIndex(of: "--display-test"), CommandLine.arguments.count > i + 1 {
            return DisplayTest.run(into: URL(fileURLWithPath: CommandLine.arguments[i + 1]))
        }
        // `--tailscale-test` prints what the menu would say about reaching
        // this Mac from another network, and does nothing else.
        if CommandLine.arguments.contains("--tailscale-test") {
            let status = Tailscale.read()
            let access = RemoteAccess(status, hasApp: FileManager.default.fileExists(atPath: Tailscale.app.path))
            print("state: \(status.state.rawValue)")
            print("menu: \(access.title)")
            print("button: \(access.action?.title ?? "none")")
            exit(0)
        }
        // One Paperboat Host from one place: macOS starts the login item when
        // Paperboat registers it, also while one opened otherwise runs already.
        let me = ProcessInfo.processInfo.processIdentifier
        let here = Bundle.main.bundleURL.resolvingSymlinksInPath().standardizedFileURL
        if let id = Bundle.main.bundleIdentifier,
           let other = NSRunningApplication.runningApplications(withBundleIdentifier: id).first(where: {
               $0.processIdentifier != me && $0.bundleURL?.resolvingSymlinksInPath().standardizedFileURL == here
           }) {
            Log.info("another Paperboat Host from here runs already (pid \(other.processIdentifier)); quitting")
            Log.flush()
            exit(0)
        }
        Log.info("displays: \(Stage.describeDisplays())")
        Log.info("permissions: screen recording \(Permissions.screenRecording), accessibility \(Permissions.accessibility)")
        let args = CommandLine.arguments
        // Before this run writes its status file, which tells an earlier
        // host's Mac from a new one.
        let setup = SetupWindow(system: RealSetup())
        self.setup = setup
        setup.showListenerStatus(L("正在启动共享服务…", "Starting the sharing service…"))
        installStatusItem()
        installPairingSignal()
        installTerminationSignal()
        // Asks for nothing by itself: its buttons ask the system, so the
        // system's questions come while the user reads what they are for.
        setup.launch()

        microphone.onChange = { [weak self] facts in
            guard let self else { return }
            self.microphoneFacts = facts
            self.showMicrophone()
            self.server?.microphoneChanged(facts.state)
            self.refreshStatus()
        }
        microphone.start()

        // Windows an earlier host left behind go home now: later, their size
        // alone no longer says that nobody has moved them since.
        HomeKeeper.shared.start()

        do {
            let server = try Server(microphone: microphone)
            server.onSessionChange = { [weak self] in self?.refreshStatus() }
            // Paperboat asks for the setup window (its gear, its list on a Mac
            // that shares): Sharing.showHostSetup.
            if let id = Bundle.main.bundleIdentifier {
                DistributedNotificationCenter.default().addObserver(forName: Notification.Name(id + ".showSetup"), object: nil, queue: .main) { [weak self] _ in
                    Log.info("setup: asked for by Paperboat")
                    self?.setup?.show()
                }
            }
            // Someone tries to connect while the permissions are missing:
            // say so here too, once a run. The other Mac keeps trying every
            // half minute; bringing the window forward each time pulled it
            // in front of whatever the user was doing (the owner, 2026-11-26).
            NotificationCenter.default.addObserver(forName: Session.turnedAwayForPermissions, object: nil, queue: .main) { [weak self] _ in
                guard let self, !self.setupShownForRefusal else { return }
                self.setupShownForRefusal = true
                Log.info("setup: shown because a device was turned away for missing permissions")
                self.setup?.show()
            }
            server.onPairingRequest = { [weak self] request in self?.ask(request) }
            self.server = server
            server.start()
            edgeSender.client = { [weak server] in server?.handOverClient }
            server.onCrossing = { [weak self] crossing in self?.edgeSender.clientCrossed(crossing) }
            edgeSender.onHandOver = { [weak server] over, home in server?.handOver(over, home: home) }
        } catch {
            Log.error("server: could not start: \(error)")
        }

        if let updates = BackgroundUpdates() {
            updates.isBusy = { [weak self] in self?.server?.hasSession ?? false }
            updates.start()
            backgroundUpdates = updates
        }

        refreshStatus()
        statusTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            self?.refreshStatus()
        }
        BuiltInTailscale.shared.onChange = { [weak self] in
            self?.showAddress()
            self?.refreshStatus()
        }
        refreshTailscale()
        tailscaleTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            self?.refreshTailscale()
        }

        // `--login-item on|off` sets whether the host starts at login; the
        // deploy script uses it so a restarted Mac is ready without a visit.
        if let i = args.firstIndex(of: "--login-item"), args.count > i + 1 {
            let wanted = args[i + 1] == "on"
            if LoginItem.isOn != wanted { LoginItem.set(wanted) }
        }
    }

    /// `--stage-test W H` brings a stage up for a few seconds, logs what
    /// the system made of it, and quits; nothing else of the host runs (no
    /// listener, no menu bar item). For checking virtual display behaviour.
    /// `--count N` asks for N stages at once, as N devices would (each 40
    /// points narrower than the one before, to tell them apart), and checks
    /// them all together once all are up. Without Screen Recording the
    /// capture is not checked at all: checking would make the system ask
    /// the user.
    private func runPictureTest(into folder: URL) {
        let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[CFString: Any]] ?? []
        guard let probe = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier?.hasSuffix(".probe") == true })?.processIdentifier,
              let id = list.first(where: { $0[kCGWindowOwnerPID] as? pid_t == probe && $0[kCGWindowLayer] as? Int == 0 })?[kCGWindowNumber] as? CGWindowID else {
            Log.error("picture-test: Paperboat Probe has no window open")
            Log.flush()
            exit(2)
        }
        let pictures = ScreenPictures()
        var steps: [(name: String, window: UInt32, area: PictureArea)] = [
            ("whole", id, .whole), ("again", id, .whole),
            ("corner", id, PictureArea(x: 0, y: 0, width: 0.4, height: 0.4)), ("closed", .max, .whole),
        ]
        var mark: String?
        func next() {
            guard !steps.isEmpty else {
                Log.flush()
                exit(0)
            }
            let step = steps.removeFirst(), started = uptime()
            pictures.take(ScreenPictureRequest(id: 1, window: step.window, area: step.area, width: 400, height: 400, bytes: 44_000, have: mark)) { picture in
                Log.info(String(format: "picture-test: %@: %@, %d bytes, %.3f s", step.name, picture.state.rawValue, picture.data?.count ?? 0, uptime() - started))
                try? picture.data?.write(to: folder.appendingPathComponent("\(step.name).heic"))
                DispatchQueue.main.async {
                    mark = picture.mark
                    next()
                }
            }
        }
        next()
    }

    private func runStageTest(_ args: [String]) {
        guard let i = args.firstIndex(of: "--stage-test"), args.count > i + 2,
              let w = Double(args[i + 1]), let h = Double(args[i + 2]) else {
            Log.error("stage-test: give the width and height")
            exit(2)
        }
        func number(_ name: String) -> Double? {
            args.firstIndex(of: name).flatMap { args.count > $0 + 1 ? Double(args[$0 + 1]) : nil }
        }
        Log.info("displays: \(Stage.describeDisplays())")
        let hz = number("--hz") ?? 60
        let count = max(1, Int(number("--count") ?? 1))
        let verify = CGPreflightScreenCaptureAccess()
        if !verify { Log.info("stage-test: no Screen Recording permission; the capture is not checked") }
        var made: [Stage?] = Array(repeating: nil, count: count)
        var answered = 0
        func finish(_ stages: [Stage], failures: Int) {
            // A device in the middle leaving first: the ones past it must
            // close up again, corner to corner.
            let middle = stages.count >= 3 ? stages[stages.count / 2] : nil
            middle?.destroy()
            DispatchQueue.main.asyncAfter(deadline: .now() + (middle == nil ? 0 : 1.5)) {
                if let middle {
                    Log.info("stage-test: display \(middle.displayID) taken away first, the others now: \(Stage.describeDisplays())")
                }
                stages.forEach { $0.destroy() }
                self.debugStages = []
                // Let the system take the displays away before saying what is left.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    Log.info("stage-test: done, \(failures) failed; displays: \(Stage.describeDisplays())")
                    Log.flush()
                    exit(failures == 0 ? 0 : 1)
                }
            }
        }
        for index in 0..<count {
            let size = CGSize(width: w - 40 * Double(index), height: h)
            Stage.create(visibleSize: size, scale: 2, refreshRate: hz, verify: verify) { stage in
                made[index] = stage
                answered += 1
                Log.info("stage-test: stage \(index + 1) of \(count), \(size.width)x\(size.height) at \(hz) Hz: \(stage.map { "display \($0.displayID) at \($0.bounds), visible \($0.visible)" } ?? "failed"); displays: \(Stage.describeDisplays())")
                guard answered == count else { return }
                let stages = made.compactMap { $0 }
                self.debugStages = stages
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                    Log.info("stage-test: \(stages.count) of \(count) up, 3 s later: \(Stage.describeDisplays())")
                    let missing = count - stages.count
                    guard verify, !stages.isEmpty else { return finish(stages, failures: missing) }
                    // Still each its own picture, all at once, once
                    // everything has settled?
                    var left = stages.count, failed = missing
                    for (number, stage) in stages.enumerated() {
                        StageCheck.run(stage: stage) { captured, _ in
                            Log.info("stage-test: stage \(number + 1) (display \(stage.displayID)) checked again with the others up: \(captured ? "its own picture" : "FAILED")")
                            left -= 1
                            if !captured { failed += 1 }
                            if left == 0 { finish(stages, failures: failed) }
                        }
                    }
                }
            }
        }
    }

    /// `kill` and `pkill` (the deploy script's way of replacing the host)
    /// end it like Quit in its menu does: the client is told, and every
    /// window goes back to where it came from before the stage disappears
    /// from under it.
    private func installTerminationSignal() {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        // Not from a block of the main queue: `terminate` waits, inside,
        // for an answer that arrives on the main queue, and that queue runs
        // no second block while the first has not returned.
        source.setEventHandler {
            RunLoop.main.perform(inModes: [.common]) { NSApp.terminate(nil) }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
        source.resume()
        terminationSignal = source
    }

    /// Quitting waits until the windows that are over have been put back:
    /// that takes a moment, and a stage that vanishes first leaves them
    /// wherever the system then drops them.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let server, server.hasSession else { return .terminateNow }
        var answered = false
        let finish = {
            guard !answered else { return }
            answered = true
            sender.reply(toApplicationShouldTerminate: true)
        }
        server.stop(completion: finish)
        // A window whose app does not answer must not keep the host alive.
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: finish)
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        server?.stop()
        Log.info("host quitting")
        Log.flush()
    }

    /// The menu bar's paperboat: how sharing stands, Paperboat itself, the
    /// permissions, the paired Macs, and Stop Sharing (the owner, 2026-11-26:
    /// no ports, addresses or long sentences).
    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = PaperboatGlyph.menuBar()
        let menu = NSMenu()
        statusLine.target = self
        menu.addItem(statusLine)
        menu.addItem(.separator())
        if LoginItem.parent != nil {
            let open = NSMenuItem(title: L("打开 Paperboat", "Open Paperboat"), action: #selector(openPaperboat), keyEquivalent: "")
            open.target = self
            menu.addItem(open)
        }
        let settings = NSMenuItem(title: L("Paperboat Host 设置…", "Paperboat Host Settings…"), action: #selector(showSetup), keyEquivalent: "")
        settings.target = self
        menu.addItem(settings)
        let paired = NSMenuItem(title: L("已配对的 Mac", "Paired Macs"), action: nil, keyEquivalent: "")
        paired.submenu = NSMenu()
        paired.submenu?.delegate = self
        menu.addItem(paired)
        microphoneButton.target = self
        microphoneButton.action = #selector(makeMicrophoneDefault)
        menu.addItem(microphoneButton)
        menu.addItem(.separator())
        let stop = NSMenuItem(title: L("停止共享", "Stop Sharing"), action: #selector(stopSharing), keyEquivalent: "")
        stop.target = self
        menu.addItem(stop)
        menu.delegate = self
        item.menu = menu
        statusItem = item
        showMicrophone()
    }

    /// Paperboat, the app this one is inside.
    @objc private func openPaperboat() {
        guard let paperboat = LoginItem.parent else { return }
        NSWorkspace.shared.openApplication(at: paperboat, configuration: NSWorkspace.OpenConfiguration())
    }

    /// Sharing off: Paperboat unregisters this login item, which ends this
    /// process; a stand-alone copy just quits.
    @objc private func stopSharing() {
        Log.info("menu: stop sharing")
        if LoginItem.parent != nil {
            LoginItem.set(false)
        } else {
            NSApp.terminate(nil)
        }
    }

    private func showMicrophone() {
        let menu = VirtualMicrophone.MenuText(microphoneFacts)
        microphoneButton.toolTip = menu.help
        microphoneButton.title = menu.button ?? ""
        microphoneButton.isHidden = menu.button == nil
    }

    @objc private func makeMicrophoneDefault() {
        microphone.makeDefaultInput()
    }

    /// The setup window, from the menu: the permissions' state and the way
    /// to System Settings, starting at login, and what to do on the other Mac.
    @objc private func showSetup() {
        Log.info("setup: opened from the menu")
        setup?.show()
    }

    /// Reaching this Mac from another network goes over Tailscale; the menu
    /// says whether that is set up here and gives the address to use.
    private func refreshTailscale() {
        Tailscale.status { [weak self] status in
            guard let self else { return }
            self.tailscale = status
            BuiltInTailscale.shared.follow(status)
            self.showAddress()
            let access = RemoteAccess(status, hasApp: FileManager.default.fileExists(atPath: Tailscale.app.path))
            if access != self.remoteAccess { Log.info("tailscale: \(status.state.rawValue)\(status.own.map { ", this Mac is \($0.address)" } ?? "")") }
            self.remoteAccess = access
        }
    }

    /// What a device that connects is told to come back to from elsewhere.
    private func showAddress() {
        RemoteAccess.tailscaleAddress = tailscale?.state == .running ? tailscale?.own?.address : BuiltInTailscale.shared.address
    }

    private var listenerIssue: String? {
        guard let server else { return L("共享服务尚未启动。", "The sharing service hasn’t started.") }
        return server.listening.statusMessage
    }

    private func refreshStatus() {
        setup?.showListenerStatus(listenerIssue)
        Permissions.refreshScreenRecording { [weak self] screen in
            guard let self else { return }
            let accessibility = Permissions.accessibility
            var missing: [String] = []
            if !screen { missing.append(L("屏幕录制", "Screen Recording")) }
            if !accessibility { missing.append(L("辅助功能", "Accessibility")) }
            if let message = self.listenerIssue {
                self.statusLine.title = message
                self.statusLine.action = nil
            } else if !missing.isEmpty {
                // A click opens the setup window, where they are allowed.
                self.statusLine.title = L("需要权限才能共享…", "Permissions Required to Share…")
                self.statusLine.action = #selector(self.showSetup)
            } else {
                let names = self.server?.clientNames ?? []
                self.statusLine.title = names.isEmpty
                    ? L("正在共享，等待连接", "Sharing: Waiting for Connection")
                    : L("正在与 \(names.joined(separator: "、")) 共享", "Sharing with \(names.joined(separator: ", "))")
                self.statusLine.action = nil
            }
            self.writeStatus(screen: screen, accessibility: accessibility)
        }
    }

    private var lastStatus = ""

    /// A small file other tools (the deploy script, tests) read to learn
    /// whether the host is up and permitted.
    private func writeStatus(screen: Bool, accessibility: Bool) {
        let status: [String: Any] = [
            "pid": ProcessInfo.processInfo.processIdentifier,
            // Paperboat starts an older one again after an update (Sharing in Paperboat).
            "version": AppBundle.version,
            "screenRecording": screen,
            "accessibility": accessibility,
            "port": server?.listening.session == .ready ? server?.port ?? 0 : 0,
            "sessionListener": (server?.listening.session ?? .starting).rawValue,
            "pairingListener": (server?.listening.pairing ?? .starting).rawValue,
            // The first device, as before there could be several; all of them.
            "client": server?.clientNames.first ?? "",
            "clients": server?.clientNames ?? [],
            "tailscale": tailscale?.state.rawValue ?? "",
            "tailscaleAddress": RemoteAccess.tailscaleAddress ?? "",
            "builtInTailscale": BuiltInTailscale.shared.isEnabled,
            "microphone": [
                "device": microphoneFacts.device?.name ?? "",
                "defaultInput": microphoneFacts.isDefaultInput,
                "recording": microphoneFacts.recording,
            ] as [String: Any],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: status, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return }
        if text != lastStatus {
            lastStatus = text
            Log.info("status: \(text)")
        }
        try? data.write(to: PaperboatPaths.support.appendingPathComponent("host-status.json"), options: .atomic)
    }
}

// MARK: - Pairing

extension HostApp {
    /// For tests, which have nobody at this Mac to press the button: started
    /// with `--pairing-signal`, the host takes SIGUSR2 as "allow" for the
    /// pairing question on screen, and asks it of every device rather than
    /// have the number typed there. Never on otherwise.
    func installPairingSignal() {
        guard CommandLine.arguments.contains("--pairing-signal") else { return }
        signal(SIGUSR2, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGUSR2, queue: .main)
        source.setEventHandler { [weak self] in
            guard let prompt = self?.pairingPrompt else { return }
            Log.info("pairing: allowed by signal")
            prompt.choose(true)
        }
        source.resume()
        pairingSignal = source
    }
}

extension HostApp: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) {
        guard menu === statusItem?.menu else { return }
        refreshTailscale()
        refreshStatus()
    }

    /// The paired Macs, read afresh each time the submenu opens.
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu !== statusItem?.menu else { return }
        menu.removeAllItems()
        let devices = server?.pairedDevices ?? []
        if devices.isEmpty {
            menu.addItem(NSMenuItem(title: L("没有已配对的 Mac", "No Paired Macs"), action: nil, keyEquivalent: ""))
        }
        for device in devices {
            let actions = NSMenu()
            let added = device.added.formatted(date: .abbreviated, time: .shortened)
            actions.addItem(NSMenuItem(title: L("配对时间：\(added)", "Paired: \(added)"), action: nil, keyEquivalent: ""))
            let remove = actions.addItem(withTitle: L("取消配对", "Unpair"), action: #selector(unpair(_:)), keyEquivalent: "")
            remove.target = self
            remove.representedObject = device.id
            let item = menu.addItem(withTitle: device.name, action: nil, keyEquivalent: "")
            item.submenu = actions
        }
    }

    @objc private func unpair(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let device = server?.pairedDevices.first(where: { $0.id == id }) else { return }
        server?.unpair(device)
    }

    /// Asked in front of everything: the host has no window of its own, and
    /// only someone at this Mac can compare the numbers.
    private func ask(_ request: PairingRequest) {
        pairingPrompt?.close()
        Log.info("pairing: showing the user a number for \(request.clientName), \(request.isTyped ? "typed there" : "\(request.code) on both")")
        let prompt = PairingPrompt(clientName: request.clientName, code: request.code, typed: request.isTyped) { [weak self] allow in
            self?.pairingPrompt = nil
            request.answer(allow)
        }
        // The number was typed, or the client gave up.
        request.onOver = { [weak self, weak prompt] in
            guard let self, let prompt, self.pairingPrompt === prompt else { return }
            Log.info("pairing: \(request.clientName) is done with the number; it is taken down")
            self.pairingPrompt = nil
            prompt.close()
        }
        pairingPrompt = prompt
        prompt.show()
    }
}
