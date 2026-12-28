import Foundation
import Network
import Synchronization

/// The accepted peer's address is available even with older clients. This
/// is only a rate hint, never a check of a device's identity or permissions.
public enum TailscaleAddress {
    /// What comes through built-in Tailscale (PaperboatTailnetHost) comes from
    /// this Mac's own loopback: the ports it comes from right now.
    private static let builtIn = Mutex<Set<UInt16>>([])

    public static func opened(loopbackPort: UInt16) { builtIn.withLock { _ = $0.insert(loopbackPort) } }
    public static func closed(loopbackPort: UInt16) { builtIn.withLock { _ = $0.remove(loopbackPort) } }

    public static func contains(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, let port) = endpoint else { return false }
        switch host {
        case .ipv4(let address) where address.isLoopback:
            return builtIn.withLock { $0.contains(port.rawValue) }
        case .ipv4(let address): return matches(ipv4: Array(address.rawValue))
        case .ipv6(let address):
            let bytes = Array(address.rawValue)
            if bytes.prefix(12) == Array(repeating: UInt8(0), count: 10) + [255, 255] {
                return matches(ipv4: Array(bytes.suffix(4)))
            }
            return matches(ipv6: bytes)
        default: return false
        }
    }

    public static func matches(ipv4 bytes: [UInt8]) -> Bool {
        bytes.count == 4 && bytes[0] == 100 && bytes[1] & 0xC0 == 64
    }

    public static func matches(ipv6 bytes: [UInt8]) -> Bool {
        bytes.count == 16 && bytes.starts(with: [0xFD, 0x7A, 0x11, 0x5C, 0xA1, 0xE0])
    }
}

/// Paperboat carries nothing across networks by itself. With Tailscale on both
/// Macs, the other Mac has a name that reaches it from anywhere, and Paperboat
/// connects to that name like to any other. This reads what Tailscale on this
/// Mac knows, to tell the user what is missing and which Macs can be reached.
public struct TailscaleStatus: Equatable {
    public enum State: String, Equatable {
        case notInstalled
        /// Installed, but its service is not running or is switched off.
        case stopped
        case needsLogin
        case running
    }

    /// A machine on the user's Tailscale network.
    public struct Machine: Equatable, Identifiable {
        /// As its owner named it.
        public var name: String
        /// What to connect to: its name on the Tailscale network, or its
        /// address there when the network gives no names.
        public var address: String
        public var isMac: Bool
        public var online: Bool
        /// Whether traffic to it goes straight there (true) or through one
        /// of Tailscale's relays (false), which is slower. Only says
        /// something about a machine traffic is flowing to; nil when
        /// Tailscale names neither a path nor a relay.
        public var direct: Bool?
        /// Everything else it answers to: its addresses, its short name.
        public var aliases: [String]
        public var id: String { address }

        public init(name: String, address: String, isMac: Bool, online: Bool, direct: Bool? = nil,
                    aliases: [String] = []) {
            self.name = name
            self.address = address
            self.isMac = isMac
            self.online = online
            self.direct = direct
            self.aliases = aliases
        }
    }

    public var state: State
    /// This Mac, when Tailscale is running.
    public var own: Machine?
    public var peers: [Machine]

    public init(state: State, own: Machine? = nil, peers: [Machine] = []) {
        self.state = state
        self.own = own
        self.peers = peers
    }

    /// The machine reached at `address`, if it is on this Tailscale network.
    public func peer(at address: String) -> Machine? {
        let address = Discovery.normalized(address)
        return peers.first { ([$0.address] + $0.aliases).contains { Discovery.normalized($0) == address } }
    }
}

/// Built-in Tailscale in Paperboat Host, for a Mac without the Tailscale app
/// (the owner, 2026-12-28): the app, where there is one, stays what reaches
/// this Mac.
public enum BuiltInTailscaleRule {
    /// Whether its switch is shown: to a Mac without Tailscale, and to one
    /// where it is on, which must be able to turn it off again.
    /// `status`: what Tailscale on this Mac says; nil while not asked yet.
    public static func isOffered(_ status: TailscaleStatus?, enabled: Bool) -> Bool {
        enabled || status?.state == .notInstalled
    }

    /// Whether it runs: not beside a Tailscale app that is connected, which
    /// would put this Mac on the network twice, and not before that is known.
    public static func runs(_ status: TailscaleStatus?, enabled: Bool) -> Bool {
        guard enabled, let status else { return false }
        return status.state != .running
    }
}

public enum Tailscale {
    public static let downloadPage = URL(string: "https://tailscale.com/download/mac")!

    /// Reads the output of `tailscale status --json`.
    public static func parse(_ json: Data) -> TailscaleStatus? {
        guard let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let backend = root["BackendState"] as? String else { return nil }
        let state: TailscaleStatus.State
        switch backend {
        case "Running": state = .running
        case "NeedsLogin", "NeedsMachineAuth": state = .needsLogin
        default: state = .stopped
        }
        guard state == .running else { return TailscaleStatus(state: state) }

        func machine(_ node: [String: Any]) -> TailscaleStatus.Machine? {
            var address = node["DNSName"] as? String ?? ""
            if address.hasSuffix(".") { address.removeLast() }
            var aliases = node["TailscaleIPs"] as? [String] ?? []
            if let short = address.split(separator: ".").first, address.contains(".") { aliases.append(String(short)) }
            if address.isEmpty {
                // No names on this network: its IPv4 address there.
                address = aliases.first { !$0.contains(":") } ?? ""
            }
            guard !address.isEmpty else { return nil }
            let name = (node["HostName"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? address
            let path = node["CurAddr"] as? String ?? ""
            let relay = node["Relay"] as? String ?? ""
            return TailscaleStatus.Machine(
                name: name, address: address, isMac: node["OS"] as? String == "macOS",
                online: node["Online"] as? Bool ?? false,
                direct: !path.isEmpty ? true : (relay.isEmpty ? nil : false),
                aliases: aliases.filter { $0 != address })
        }
        let peers = (root["Peer"] as? [String: Any] ?? [:]).values
            .compactMap { ($0 as? [String: Any]).flatMap(machine) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        return TailscaleStatus(state: state, own: (root["Self"] as? [String: Any]).flatMap(machine), peers: peers)
    }
}

#if os(macOS)
extension Tailscale {
    public static let app = URL(fileURLWithPath: "/Applications/Tailscale.app")

    /// Where its command line tool is: inside the app, or where the app or
    /// Homebrew puts it.
    static let commands = [
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
        "/usr/local/bin/tailscale",
        "/opt/homebrew/bin/tailscale",
    ]

    /// Asks Tailscale on this Mac, off the main queue, and answers on it.
    public static func status(completion: @escaping (TailscaleStatus) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            let status = read()
            DispatchQueue.main.async { completion(status) }
        }
    }

    /// Blocks for as long as the tool takes, a few seconds at most.
    public static func read() -> TailscaleStatus {
        let found = commands.filter { FileManager.default.isExecutableFile(atPath: $0) }
        guard !found.isEmpty else { return TailscaleStatus(state: .notInstalled) }
        // Two copies can be installed; the one that is running counts.
        var best = TailscaleStatus(state: .stopped)
        for command in found {
            guard let output = run(command, ["status", "--json"]), let status = parse(output) else { continue }
            if status.state == .running { return status }
            if status.state == .needsLogin { best = status }
        }
        return best
    }

    private static func run(_ command: String, _ arguments: [String], timeout: TimeInterval = 4) -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command)
        process.arguments = arguments
        // The tool inside Tailscale.app is the app itself. It answers as a
        // tool only when it finds itself in a terminal, which it tells by
        // TERM; started without (as from an app that was opened from the
        // Dock) it comes up as the app, in the Dock, and says nothing.
        var environment = ProcessInfo.processInfo.environment
        environment["TERM"] = environment["TERM"] ?? "dumb"
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        // It answers at once or, with its service gone, fails at once; a
        // tool that hangs must not hold the caller.
        let stuck = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: stuck)
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        stuck.cancel()
        return data.isEmpty ? nil : data
    }
}
#endif
