import AppKit

/// The small icons of the apps in the window list, made once for each app and
/// size. A device that shows the list asks for it every two seconds, and
/// drawing and packing some twenty icons each time kept the queue busy that
/// also fetches windows. An app's icon does not change while it runs.
final class ListIcons {
    private struct Key: Hashable {
        var pid: pid_t
        var side: Int
    }

    private let lock = NSLock()
    private var made: [Key: Data] = [:]

    /// Any queue. Nil when the app has no icon to give (yet).
    func png(of app: NSRunningApplication, side: Int) -> Data? {
        let key = Key(pid: app.processIdentifier, side: side)
        lock.lock()
        let known = made[key]
        lock.unlock()
        if let known { return known }
        guard let png = WindowDirector.iconPNG(app.icon, side: side) else { return nil }
        lock.lock()
        made[key] = png
        lock.unlock()
        return png
    }

    /// Any queue. Forgets the apps that have quit: their numbers are used again.
    func keep(_ running: [NSRunningApplication]) {
        let pids = Set(running.map(\.processIdentifier))
        lock.lock()
        made = made.filter { pids.contains($0.key.pid) }
        lock.unlock()
    }
}
