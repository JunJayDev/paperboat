import AppKit
import PaperboatKit

/// The Remote tab's tools on this Mac (`ClientMessage.tools`): how it is
/// doing, its running apps and quitting one, opening a link in its browser.
/// What a client sends is checked here: only apps of the list as it is now,
/// only web links.
enum MacToolsHost {
    /// Off the session's queue, which must not wait.
    private static let queue = DispatchQueue(label: "paperboat.tools", qos: .userInitiated)
    /// How long a quitting app has to go before the client hears it is still there.
    private static let quitWait = 5.0
    private static let forceWait = 3.0

    /// What the host tells a client whose hello asked for the tools.
    static func welcome(_ welcome: inout Welcome) {
        welcome.tools = true
        welcome.wake = WakeOnLAN.targets(from: WakeOnLAN.localInterfaces())
    }

    /// `reply` may be called on any queue.
    static func handle(_ request: MacToolsRequest, reply: @escaping (MacToolsReply) -> Void) {
        queue.async {
            switch request {
            case .status:
                reply(.status(MacStatusReader.read()))
            case .runningApps:
                reply(.runningApps(runningApps()))
            case .appIcons(let pids, let side):
                // Only of the apps in the list, a few at a time.
                let listed = Set(runningApps().map(\.pid))
                let pixels = min(max(side, 16), 256)
                let icons = pids.prefix(64).filter(listed.contains).compactMap { pid in
                    WindowDirector.iconPNG(NSRunningApplication(processIdentifier: pid)?.icon, side: pixels).map { AppIcon(pid: pid, png: $0) }
                }
                reply(.appIcons(icons))
            case .quit(let pid, let force):
                quit(pid, force: force, reply: reply)
            case .openLink(let text):
                open(text, reply: reply)
            }
        }
    }

    /// The apps with a Dock icon, without Paperboat's own; each marked when
    /// the system takes it for not responding.
    static func runningApps() -> [RunningApp] {
        let candidates = NSWorkspace.shared.runningApplications.filter { !$0.isTerminated }.map {
            RunningApps.Candidate(pid: $0.processIdentifier, name: $0.localizedName, bundleID: $0.bundleIdentifier,
                                  regular: $0.activationPolicy == .regular)
        }
        return RunningApps.list(candidates, host: ProcessInfo.processInfo.processIdentifier,
                                families: WindowDirector.ownFamilies, notResponding: Responsiveness.notResponding)
    }

    private static func quit(_ pid: Int32, force: Bool, reply: @escaping (MacToolsReply) -> Void) {
        let list = runningApps()
        let name = list.first { $0.pid == pid }?.name ?? ""
        guard RunningApps.permits(quit: pid, force: force, in: list), let app = NSRunningApplication(processIdentifier: pid) else {
            Log.info("tools: quitting \(pid) refused: not an app this Mac offers to quit")
            return reply(.quit(AppQuitResult(pid: pid, name: name, force: force, ended: false)))
        }
        let finder = list.first { $0.pid == pid }?.relaunches == true
        Log.info("tools: \(finder ? "relaunching" : force ? "force quitting" : "quitting") \(name) (\(pid)) for a client")
        let asked = force ? app.forceTerminate() : app.terminate()
        let deadline = uptime() + (force ? forceWait : quitWait)
        func check() {
            let gone = app.isTerminated || (kill(pid, 0) != 0 && errno == ESRCH)
            guard gone || uptime() > deadline else {
                return queue.asyncAfter(deadline: .now() + 0.2, execute: check)
            }
            Log.info("tools: \(name) \(gone ? "ended" : asked ? "is still running" : "would not be asked to quit")")
            if gone, finder { relaunchFinder() }
            reply(.quit(AppQuitResult(pid: pid, name: name, force: force, ended: gone)))
        }
        check()
    }

    /// Finder comes back by itself once it is gone; in case it does not.
    private static func relaunchFinder() {
        queue.asyncAfter(deadline: .now() + 3) {
            guard !NSWorkspace.shared.runningApplications.contains(where: { $0.bundleIdentifier == RunningApps.finder && !$0.isTerminated }),
                  let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: RunningApps.finder) else { return }
            Log.info("tools: Finder did not come back by itself; opening it")
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        }
    }

    private static func open(_ text: String, reply: @escaping (MacToolsReply) -> Void) {
        guard let url = WebLink.accepted(text) else {
            Log.info("tools: a link that is not a web link refused")
            return reply(.linkOpened(LinkOpenResult(url: text, opened: false)))
        }
        DispatchQueue.main.async {
            let opened = NSWorkspace.shared.open(url)
            Log.info("tools: link to \(url.host ?? "?") \(opened ? "opened" : "not opened") in the default browser")
            reply(.linkOpened(LinkOpenResult(url: text, opened: opened)))
        }
    }
}

/// Whether the system takes an app for not responding, as its Force Quit
/// window and Dock do: the window server's own judgement, through two of its
/// private functions, looked up once. Without them, every app counts as
/// responding.
enum Responsiveness {
    private typealias Connection = @convention(c) () -> Int32
    private typealias Unresponsive = @convention(c) (Int32, UnsafePointer<ProcessSerialNumber>) -> Bool
    private typealias ProcessForPID = @convention(c) (pid_t, UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus

    private static let functions: (Connection, Unresponsive, ProcessForPID)? = {
        let everywhere = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
        guard let connection = dlsym(everywhere, "CGSMainConnectionID"),
              let unresponsive = dlsym(everywhere, "CGSEventIsAppUnresponsive"),
              let process = dlsym(everywhere, "GetProcessForPID") else {
            Log.info("tools: the window server's word on unresponsive apps is not there on this system")
            return nil
        }
        return (unsafeBitCast(connection, to: Connection.self), unsafeBitCast(unresponsive, to: Unresponsive.self),
                unsafeBitCast(process, to: ProcessForPID.self))
    }()

    static func notResponding(_ pid: Int32) -> Bool {
        guard let (connection, unresponsive, process) = functions else { return false }
        var serial = ProcessSerialNumber()
        guard process(pid, &serial) == noErr else { return false }
        return unresponsive(connection(), &serial)
    }
}
