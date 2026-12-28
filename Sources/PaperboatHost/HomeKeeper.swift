import AppKit
import PaperboatKit

/// Keeps on disk where the fetched windows of all stages go back to
/// (`KeptHome`), and sends home those that a host which was killed left
/// behind. `WindowDirector` works from its own memory; this is for the next
/// host.
final class HomeKeeper {
    static let shared = HomeKeeper()

    private static let key = "windowHomes"
    /// Everything below up to `started`. Never waits for a director's lock:
    /// directors call in with theirs held.
    private let queue = DispatchQueue(label: "paperboat.homes", qos: .userInitiated)
    private var homes = WindowHomes()
    private let boot = HomeKeeper.bootSession()

    // Main queue.
    private var started = false
    private var returned = false
    private var waiting: [() -> Void] = []

    // MARK: At the start

    /// Main queue. Sends the windows home that an earlier host left behind.
    /// Once a run, and not before this program may move windows.
    func start() {
        guard !started, Permissions.accessibility else { return }
        started = true
        queue.async {
            self.sendHome()
            DispatchQueue.main.async {
                self.returned = true
                let waiting = self.waiting
                self.waiting = []
                waiting.forEach { $0() }
            }
        }
    }

    /// Main queue. Runs `body` once those windows are home. A stage waits for
    /// that: it changes the displays, and what is on the Mac before it is
    /// taken for being in its place.
    func whenReturned(_ body: @escaping () -> Void) {
        start()
        guard started, !returned else { return body() }
        waiting.append(body)
    }

    /// `queue`.
    private func sendHome() {
        let defaults = UserDefaults.standard
        guard let data = defaults.data(forKey: Self.key) else { return }
        let left = (try? JSONDecoder().decode([KeptHome].self, from: data)) ?? []
        let displays = Self.ownDisplays()
        for kept in left {
            let window = ServerWindow.lookup(kept.window)
            let now = window.map { window -> KeptHome.Now in
                let app = NSRunningApplication(processIdentifier: window.pid)
                return KeptHome.Now(pid: window.pid, bundleID: app?.bundleIdentifier,
                                    launched: app?.launchDate?.timeIntervalSince1970, boot: boot, frame: window.bounds)
            }
            switch kept.verdict(now, displays: displays, time: Date().timeIntervalSince1970) {
            case .gone, .home:
                break
            case .leave:
                Log.info("windows: \(kept.window) was fetched when the last host ended; it may have been moved since and stays where it is")
            case .sendHome:
                let place = StageStrays.place(for: kept.home, displays: displays)
                guard let found = Self.find(kept) else {
                    Log.info("windows: \(kept.window) was fetched when the last host ended; its app does not answer, so it stays where it is")
                    continue
                }
                found.limitWait(0.4)
                found.setFrame(place)
                Log.info("windows: \(kept.window) was fetched when the last host ended; back to \(place)")
            }
        }
        // Each has been seen to. What is kept from here on is this host's.
        defaults.removeObject(forKey: Self.key)
    }

    /// An app may be busy while the displays change, which they do when a
    /// host's stage vanishes with it: it is asked twice.
    private static func find(_ kept: KeptHome) -> AXWindow? {
        if let window = AXWindow.find(pid: kept.pid, windowID: kept.window) { return window }
        Thread.sleep(forTimeInterval: 0.3)
        return AXWindow.find(pid: kept.pid, windowID: kept.window)
    }

    /// The Mac's own displays, the main one first.
    private static func ownDisplays() -> [CGRect] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        CGGetActiveDisplayList(16, &ids, &count)
        return ids.prefix(Int(count)).filter { CGDisplayVendorNumber($0) != Stage.vendorID }.map { CGDisplayBounds($0) }
    }

    /// Another string after each start of the Mac. Unlike the time it was
    /// started, it does not shift when the clock is set. Empty if the system
    /// does not say; what is kept then counts for nothing.
    private static func bootSession() -> String {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 1 else { return "" }
        var name = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &name, &size, nil, 0) == 0 else { return "" }
        return String(cString: name)
    }

    // MARK: While windows are fetched

    /// Any queue. `owner` holds this window, which goes back to `home`. On
    /// disk before it returns, as the window is moved next. `size`: what it
    /// is given on the stage; nil for what it had on another.
    func hold(_ id: CGWindowID, pid: pid_t, home: CGRect, size: CGSize?, by owner: UUID) {
        let app = NSRunningApplication(processIdentifier: pid)
        queue.sync {
            homes.hold(KeptHome(window: id, pid: pid, bundleID: app?.bundleIdentifier,
                                launched: app?.launchDate?.timeIntervalSince1970, boot: boot, home: home,
                                staged: size ?? homes.staged(id) ?? home.size, seen: Date().timeIntervalSince1970),
                       by: owner)
            write()
        }
    }

    /// Any queue. These windows are still on `owner`'s stage, this large.
    func saw(_ sizes: [CGWindowID: CGSize], by owner: UUID) {
        queue.async {
            if self.homes.saw(sizes, by: owner, at: Date().timeIntervalSince1970) { self.write() }
        }
    }

    /// Any queue. The window is home, or gone.
    func letGo(_ id: CGWindowID, by owner: UUID) {
        queue.sync {
            if homes.letGo(id, by: owner) { write() }
        }
    }

    /// `queue`.
    private func write() {
        let all = homes.all
        guard !all.isEmpty, let data = try? JSONEncoder().encode(all) else {
            return UserDefaults.standard.removeObject(forKey: Self.key)
        }
        UserDefaults.standard.set(data, forKey: Self.key)
    }
}
