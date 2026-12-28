import Foundation
import Network
import PaperboatKit
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Tells the connections when it is worth looking at them again: this
/// device's network came back or is another one, was lost, or the device
/// woke (on an iPhone or iPad: the app came back to the front). One for the
/// whole app. Main queue.
public final class NetworkWatch {
    public static let shared = NetworkWatch()

    private struct Watcher {
        weak var owner: AnyObject?
        let told: (Bool) -> Void
    }
    private var watchers: [Watcher] = []
    private let monitor = NWPathMonitor()
    private var way: NetworkWay?
    private var pace = NewsPace()

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let way = NetworkWay(path)
            let news = way.isNews(after: self.way)
            self.way = way
            if news {
                Log.info("network: \(way)")
                self.came()
            }
        }
        monitor.start(queue: .main)
        #if os(macOS)
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Log.info("network: this Mac woke")
            self?.came()
        }
        #elseif canImport(UIKit)
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.came()
        }
        #endif
    }

    /// `told` is called at every such event for as long as `owner` lives,
    /// with whether there is a network now.
    public func watch(_ owner: AnyObject, told: @escaping (_ usable: Bool) -> Void) {
        watchers.removeAll { $0.owner == nil }
        watchers.append(Watcher(owner: owner, told: told))
    }

    /// Several come at once: a Mac that wakes finds its network a moment
    /// later, and that in steps. They are told as one.
    private func came() {
        guard let wait = pace.came(now: uptime()) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self else { return }
            self.pace.told(now: uptime())
            let usable = self.way?.usable ?? true
            for watcher in self.watchers where watcher.owner != nil { watcher.told(usable) }
        }
    }
}

/// What of a network path makes one network another.
struct NetworkWay: Equatable, CustomStringConvertible {
    var usable: Bool
    /// The interfaces, the preferred one first.
    var interfaces: [String]
    /// The same interface on another network has another router.
    var routers: Set<String>

    init(usable: Bool, interfaces: [String], routers: Set<String>) {
        self.usable = usable
        self.interfaces = interfaces
        self.routers = routers
    }

    init(_ path: NWPath) {
        self.init(usable: path.status == .satisfied, interfaces: path.availableInterfaces.map(\.name),
                  routers: Set(path.gateways.map { "\($0)" }))
    }

    /// Worth telling after `old`. The first is how things are, not news.
    func isNews(after old: NetworkWay?) -> Bool {
        guard let old else { return false }
        return usable ? self != old : old.usable
    }

    var description: String {
        usable ? "usable, over \(interfaces.joined(separator: ", "))" : "none"
    }
}

/// When to pass news on: after a moment for what comes with it, and not
/// sooner than a while after the last. Times are `uptime()`.
struct NewsPace {
    static let settle = 0.5
    static let apart = 3.0

    private var due = false
    private var last = -Double.infinity

    /// Something happened. Returns how long from now to tell; nil when it
    /// goes with what is to be told already.
    mutating func came(now: Double) -> Double? {
        guard !due else { return nil }
        due = true
        return max(Self.settle, last + Self.apart - now)
    }

    mutating func told(now: Double) {
        due = false
        last = now
    }
}
