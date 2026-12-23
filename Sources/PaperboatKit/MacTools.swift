import Foundation

// A few tools for the Mac on the Remote tab, things remote apps usually
// forget: how the Mac is doing, its running apps (to quit one that hangs
// while nobody is at the Mac), a link to open in its browser, and waking it
// (`WakeOnLAN`). A client whose `Hello.tools` is true may send
// `ClientMessage.tools` to a host whose `Welcome.tools` is true; the host
// answers each with `HostMessage.tools`.

/// What the client asks of the host's tools.
public enum MacToolsRequest: Codable, Equatable {
    /// How the Mac is doing now. Answered with `MacToolsReply.status`; a
    /// client asks every few seconds while it shows it, and not otherwise.
    case status
    /// The Mac's running regular apps. Answered with `runningApps`.
    case runningApps
    /// The icons of some of those apps, `side` pixels square. Answered with
    /// `appIcons`, for those still running.
    case appIcons(pids: [Int32], side: Int)
    /// Quit an app of that list; `force`: force quit it. Finder is only ever
    /// forced, which relaunches it. Answered with `quit`.
    case quit(pid: Int32, force: Bool)
    /// Open a web link (http or https) in the Mac's default browser.
    /// Answered with `linkOpened`.
    case openLink(String)
}

/// The host's answers to `MacToolsRequest`.
public enum MacToolsReply: Codable {
    case status(MacStatus)
    case runningApps([RunningApp])
    case appIcons([AppIcon])
    case quit(AppQuitResult)
    case linkOpened(LinkOpenResult)
}

// MARK: - Status

/// How the Mac is doing: a glance, as its menu bar and Activity Monitor give it.
public struct MacStatus: Codable, Equatable {
    public struct Battery: Codable, Equatable {
        /// Percent, 0 to 100.
        public var level: Int
        public var charging: Bool
        /// On a power adapter, charging or not.
        public var onPower: Bool

        public init(level: Int, charging: Bool, onPower: Bool) {
            self.level = level
            self.charging = charging
            self.onPower = onPower
        }
    }

    /// The startup disk.
    public struct Disk: Codable, Equatable {
        /// Bytes available for what someone would save there, as the Finder counts them.
        public var free: Int64
        public var total: Int64

        public init(free: Int64, total: Int64) {
            self.free = free
            self.total = total
        }
    }

    public enum Level: Int, Codable, Equatable {
        case normal, elevated, high, critical
    }

    /// Nil on a Mac without a battery.
    public var battery: Battery?
    /// The share of the processors' time in use lately, 0 to 1.
    public var cpu: Double
    /// Memory pressure as Activity Monitor shows it: normal, elevated (its
    /// yellow) or critical (its red).
    public var memory: Level
    public var disk: Disk?
    /// Seconds since the Mac started up, its sleep included.
    public var uptime: Double
    /// How hot it runs: normal, elevated, high or critical
    /// (`ProcessInfo.ThermalState`).
    public var thermal: Level

    public init(battery: Battery?, cpu: Double, memory: Level, disk: Disk?, uptime: Double, thermal: Level) {
        self.battery = battery
        self.cpu = cpu
        self.memory = memory
        self.disk = disk
        self.uptime = uptime
        self.thermal = thermal
    }
}

extension MacStatus.Battery {
    /// The internal battery among the system's power sources, from one
    /// source's description (IOKit's `IOPSGetPowerSourceDescription`, whose
    /// keys these are); nil for anything else, such as a UPS.
    public init?(powerSource description: [String: Any]) {
        guard description["Type"] as? String == "InternalBattery",
              description["Is Present"] as? Bool ?? true,
              let current = description["Current Capacity"] as? Int,
              let maximum = description["Max Capacity"] as? Int, maximum > 0 else { return nil }
        let level = (Double(current) * 100 / Double(maximum)).rounded()
        self.init(level: Int(min(max(level, 0), 100)),
                  charging: description["Is Charging"] as? Bool ?? false,
                  onPower: description["Power Source State"] as? String == "AC Power")
    }
}

extension MacStatus.Level {
    /// The kernel's memory pressure (`kern.memorystatus_vm_pressure_level`:
    /// 1 normal, 2 warning, 4 critical).
    public init(memoryPressure kernel: Int) {
        switch kernel {
        case 4: self = .critical
        case 2: self = .elevated
        default: self = .normal
        }
    }

    /// `ProcessInfo.ThermalState`'s raw value: nominal, fair, serious, critical.
    public init(thermalState raw: Int) {
        self = MacStatus.Level(rawValue: min(max(raw, 0), 3)) ?? .normal
    }
}

/// The processors' time, as the kernel counts it since startup, in ticks.
public struct CPUTicks: Equatable {
    public var user: UInt32
    public var system: UInt32
    public var idle: UInt32
    public var nice: UInt32

    public init(user: UInt32, system: UInt32, idle: UInt32, nice: UInt32) {
        self.user = user
        self.system = system
        self.idle = idle
        self.nice = nice
    }

    /// The share of the time in use between two readings, 0 to 1. The
    /// counters are 32 bits and wrap around on a Mac that runs for long.
    public static func load(from earlier: CPUTicks, to later: CPUTicks) -> Double {
        let busy = Double(later.user &- earlier.user) + Double(later.system &- earlier.system) + Double(later.nice &- earlier.nice)
        let all = busy + Double(later.idle &- earlier.idle)
        guard all > 0 else { return 0 }
        return min(max(busy / all, 0), 1)
    }
}

// MARK: - Running apps

/// One of the Mac's running regular apps: those with a Dock icon.
public struct RunningApp: Codable, Equatable, Identifiable {
    public var pid: Int32
    public var name: String
    public var bundleID: String?
    /// The system takes it for not responding, as the Mac's Force Quit
    /// window marks it.
    public var notResponding: Bool
    /// Finder: it does not quit; forcing it to relaunches it.
    public var relaunches: Bool

    public var id: Int32 { pid }

    public init(pid: Int32, name: String, bundleID: String?, notResponding: Bool = false, relaunches: Bool = false) {
        self.pid = pid
        self.name = name
        self.bundleID = bundleID
        self.notResponding = notResponding
        self.relaunches = relaunches
    }
}

/// Which running apps a client is offered, and what it may do to them.
public enum RunningApps {
    public static let finder = "com.apple.finder"

    /// A running process, as the host's workspace lists it.
    public struct Candidate {
        public var pid: Int32
        public var name: String?
        public var bundleID: String?
        /// It has a Dock icon (`NSApplication.ActivationPolicy.regular`).
        public var regular: Bool

        public init(pid: Int32, name: String?, bundleID: String?, regular: Bool) {
            self.pid = pid
            self.name = name
            self.bundleID = bundleID
            self.regular = regular
        }
    }

    /// The apps to offer, by name: those with a Dock icon, without Paperboat
    /// Host (`host`) and Paperboat's other apps (`families`, see `OwnApps`).
    /// Finder can only be relaunched.
    public static func list(_ candidates: [Candidate], host: Int32, families: [String] = [OwnApps.family],
                            notResponding: (Int32) -> Bool = { _ in false }) -> [RunningApp] {
        var seen = Set<Int32>()
        return candidates.compactMap { candidate -> RunningApp? in
            guard candidate.regular, candidate.pid > 0, candidate.pid != host, seen.insert(candidate.pid).inserted,
                  !OwnApps.contains(candidate.bundleID, families: families) else { return nil }
            let name = candidate.name.flatMap { $0.isEmpty ? nil : $0 } ?? candidate.bundleID ?? "\(candidate.pid)"
            return RunningApp(pid: candidate.pid, name: name, bundleID: candidate.bundleID,
                              notResponding: notResponding(candidate.pid), relaunches: candidate.bundleID == finder)
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Whether a client may quit `pid`: an app of the list as it is now,
    /// and Finder only forced (relaunched).
    public static func permits(quit pid: Int32, force: Bool, in list: [RunningApp]) -> Bool {
        guard let app = list.first(where: { $0.pid == pid }) else { return false }
        return force || !app.relaunches
    }
}

/// What came of `MacToolsRequest.quit`.
public struct AppQuitResult: Codable, Equatable {
    public var pid: Int32
    public var name: String
    public var force: Bool
    /// The app is gone (Finder: gone and started again). False when it
    /// stayed, for instance while it asks about unsaved changes, or when
    /// the host would not quit it.
    public var ended: Bool

    public init(pid: Int32, name: String, force: Bool, ended: Bool) {
        self.pid = pid
        self.name = name
        self.force = force
        self.ended = ended
    }
}

// MARK: - Links

/// What came of `MacToolsRequest.openLink`.
public struct LinkOpenResult: Codable, Equatable {
    public var url: String
    public var opened: Bool

    public init(url: String, opened: Bool) {
        self.url = url
        self.opened = opened
    }
}

/// Web links to open on the Mac: http and https only.
public enum WebLink {
    /// Longer than this, and it is not a link someone pastes.
    public static let maxLength = 8192

    /// The link that text typed or pasted stands for: as it is when it
    /// starts with http:// or https://, else with https:// before it
    /// ("apple.com"). Nil for anything else (another scheme, spaces, no host).
    public static func normalized(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") { return accepted(trimmed) }
        // Another scheme ("file:", "javascript:", "ftp://"), not a host and port ("mac.local:8080").
        if let colon = trimmed.firstIndex(of: ":") {
            let scheme = trimmed[..<colon]
            let after = trimmed[trimmed.index(after: colon)...]
            let port = after.prefix { $0 != "/" && $0 != "?" && $0 != "#" }
            let isPort = !port.isEmpty && port.allSatisfy(\.isASCII) && port.allSatisfy(\.isNumber)
            if !isPort, scheme.allSatisfy({ $0.isLetter || $0.isNumber || "+.-".contains($0) }) { return nil }
        }
        return accepted("https://" + trimmed)
    }

    /// The host's check of what a client sent: an absolute http or https
    /// link with a host, without spaces or control characters, not too long.
    public static func accepted(_ string: String) -> URL? {
        guard !string.isEmpty, string.utf8.count <= maxLength,
              string.unicodeScalars.allSatisfy({ !CharacterSet.whitespacesAndNewlines.contains($0) && !CharacterSet.controlCharacters.contains($0) }),
              let components = URLComponents(string: string),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty,
              let url = components.url else { return nil }
        return url
    }
}
