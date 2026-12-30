import PaperboatKit
import Foundation
import Network

/// The hosts this device knows: those Bonjour finds on the network, those it
/// can reach over Tailscale from anywhere, and the ones it has paired with.
/// Main queue.
public final class HostDirectory {
    public let identity = DeviceIdentity.current()
    public let store = PairingStore()
    public private(set) var found: [DiscoveredHost] = []
    private var browser: NWBrowser?
    public var onChange: (() -> Void)?
    /// Still within the first seconds of looking (`HostSearch.patience`):
    /// an empty list means "not yet", not "none".
    public private(set) var searching = false
    /// The system does not let this app look on the local network.
    public private(set) var localNetworkDenied = false
    /// Bonjour is waiting for the network or its browser failed.
    public private(set) var browseUnavailable = false
    private var retryBrowse: DispatchWorkItem?
    private var searchEnd: DispatchWorkItem?

    /// The hosts on another network that answer as Paperboat Hosts: on a Mac,
    /// the Macs Tailscale lists; on an iPhone or iPad, the paired Macs at
    /// the addresses learnt for them.
    public private(set) var reachable: [DiscoveredHost] = []
    /// Questions to hosts on another network, and those to single
    /// addresses, while they are out. Kept apart: one ending must not drop
    /// the other.
    private var probes: [HostProbe] = []
    private var resolving: [HostProbe] = []
    /// Addresses asked who they are during this run.
    private var asked: Set<String> = []

    public init() {}

    #if os(macOS)
    /// What Tailscale on this Mac says. Nil until first asked.
    public private(set) var tailscale: TailscaleStatus?
    public private(set) var checkingTailscale = false
    private var lastTailscaleCheck = Date.distantPast
    private var lastSummary = ""
    /// For looking at the window list in states this Mac is not in.
    public var fixture: Fixture?

    /// A made-up state of the network, read from a file.
    public struct Fixture {
        var tailscale: TailscaleStatus
        var reachable: [DiscoveredHost]
        var onThisNetwork: [DiscoveredHost]
        var hasApp: Bool
        /// Addresses whose Mac is known, as if learnt in earlier runs.
        var known: [String: String]
        /// Looking for ever, or refused the local network.
        var searching: Bool?
        var localNetworkDenied: Bool

        /// `{"status": <tailscale status --json, or null for not installed>,
        ///   "hosts": [{"id", "name", "address"}], "lan": [the same],
        ///   "hasApp": true, "known": {"<address>": "<id>"},
        ///   "searching": true (never stops looking; false: stopped at once),
        ///   "localNetworkDenied": true}`
        public init?(file: String) {
            guard let data = FileManager.default.contents(atPath: file),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            func hosts(_ key: String) -> [DiscoveredHost] {
                (root[key] as? [[String: String]] ?? []).compactMap {
                    guard let id = $0["id"], let name = $0["name"], let address = $0["address"] else { return nil }
                    return DiscoveredHost(id: id, name: name, address: address)
                }
            }
            let status = (root["status"] as? [String: Any]).flatMap { try? JSONSerialization.data(withJSONObject: $0) }
            tailscale = status.flatMap(Tailscale.parse) ?? TailscaleStatus(state: .notInstalled)
            reachable = hosts("hosts")
            onThisNetwork = hosts("lan")
            hasApp = root["hasApp"] as? Bool ?? true
            known = root["known"] as? [String: String] ?? [:]
            searching = root["searching"] as? Bool
            localNetworkDenied = root["localNetworkDenied"] as? Bool ?? false
        }
    }

    /// Whether Tailscale here is the app, which a click can open, or only
    /// the command line tool.
    public var tailscaleHasApp: Bool { fixture?.hasApp ?? FileManager.default.fileExists(atPath: Tailscale.app.path) }

    /// Asks Tailscale again and asks every Mac it lists whether it runs
    /// Paperboat Host. Not more often than every 15 seconds unless `force`.
    public func refreshTailscale(force: Bool = false) {
        guard !checkingTailscale, force || Date().timeIntervalSince(lastTailscaleCheck) > 15 else { return }
        lastTailscaleCheck = Date()
        if let fixture {
            tailscale = fixture.tailscale
            reachable = fixture.reachable
            found = fixture.onThisNetwork
            onChange?()
            return
        }
        checkingTailscale = true
        onChange?()
        Tailscale.status { [weak self] status in
            guard let self else { return }
            self.tailscale = status
            let macs = status.state == .running ? status.peers.filter { $0.isMac && $0.online } : []
            var answers: [DiscoveredHost] = []
            var waiting = macs.count
            func done() {
                let hosts = answers.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
                let summary = "tailscale: \(status.state.rawValue), \(macs.count) other Mac(s) online, "
                    + (hosts.isEmpty ? "none answers as Paperboat Host" : hosts.map { "\($0.name) at \($0.address)" }.joined(separator: ", "))
                if summary != self.lastSummary { Log.info(summary) }
                self.lastSummary = summary
                self.reachable = hosts
                self.probes = []
                self.checkingTailscale = false
                self.onChange?()
            }
            guard waiting > 0 else { return done() }
            for mac in macs {
                let probe = HostProbe(host: mac.address)
                self.probes.append(probe)
                probe.start { [weak self] identity in
                    guard let self else { return }
                    // Not the host on this Mac.
                    if let identity, identity.id != self.identity.id {
                        answers.append(DiscoveredHost(id: identity.id, name: identity.name, address: mac.address))
                        self.remember(address: mac.address, id: identity.id)
                    }
                    waiting -= 1
                    if waiting == 0 { done() }
                }
            }
        }
    }

    /// Whether what goes to `address` passes through one of Tailscale's
    /// relays. Nil when it does not go over Tailscale, or Tailscale does not say.
    public func relayed(_ address: String, completion: @escaping (Bool?) -> Void) {
        Tailscale.status { status in
            completion(status.state == .running ? status.peer(at: address)?.direct.map { !$0 } : nil)
        }
    }

    /// Whether the Mac at `address` can also be reached from other networks.
    public func reachableFromAnywhere(_ address: String) -> Bool {
        guard let id = hostID(for: address) else { return false }
        return tailscale?.state == .running && reachable.contains { $0.id == id }
    }

    private var made: Bool { fixture != nil }
    #else
    private var made: Bool { false }
    #endif

    /// Finds out which Mac is at `address` when that is not known, so that a
    /// host paired under another name (at home by its Bonjour name, away by
    /// its Tailscale name) is recognised and not asked to pair again.
    /// `force` asks even if this address was asked before in this run.
    /// `dialing` is where the question goes when that is not `address`
    /// itself (a forward on the loopback that leads there).
    public func resolve(_ address: String, force: Bool, pairingPort: UInt16 = Paperboat.pairingPort,
                        dialing: String? = nil, completion: @escaping () -> Void) {
        let normalized = Discovery.normalized(address)
        guard !made, !normalized.isEmpty, hostID(for: address) == nil,
              force || !asked.contains(normalized) else { return completion() }
        asked.insert(normalized)
        let probe = HostProbe(host: dialing ?? address, port: pairingPort)
        resolving.append(probe)
        probe.start(timeout: 2) { [weak self, weak probe] identity in
            if let identity {
                Log.info("directory: \(address) is \(identity.name) (\(identity.id))")
                self?.remember(address: address, id: identity.id)
            } else {
                Log.info("directory: \(address) does not say who it is")
            }
            self?.resolving.removeAll { $0 === probe }
            completion()
        }
    }

    /// Every address learnt for the Mac with this id, the one used last first.
    public func addresses(for id: String) -> [String] {
        let order = UserDefaults.standard.stringArray(forKey: "hostAddressOrder") ?? []
        let known = remembered.filter { $0.value == id }.map(\.key)
        return known.sorted { (order.firstIndex(of: $0) ?? .max, $0) < (order.firstIndex(of: $1) ?? .max, $1) }
    }

    /// Asks each of `addresses` who is there, all at once, and answers with
    /// the first that is the Mac with this id; nil when none is within
    /// `timeout`. For a device that knows a Mac under several names (at
    /// home, on Tailscale) and cannot know which one works where it is now.
    /// When the way over Tailscale answers first, one on the local network
    /// has a moment more (`nearGrace`) to answer too, and is preferred.
    public func locate(id: String, among addresses: [String], timeout: TimeInterval = 3,
                       pairingEndpoint: (String) -> (host: String, port: UInt16) = { ($0, Paperboat.pairingPort) },
                       completion: @escaping (String?) -> Void) {
        var waiting = addresses.count
        var best: String?
        var answered = false
        // A made-up network has nobody to ask.
        guard waiting > 0, !made else { return completion(nil) }
        var asking: [HostProbe] = []
        func answer() {
            guard !answered else { return }
            answered = true
            probes.removeAll { probe in asking.contains { $0 === probe } }
            completion(best)
        }
        for address in addresses {
            let endpoint = pairingEndpoint(address)
            let probe = HostProbe(host: endpoint.host, port: endpoint.port)
            asking.append(probe)
            probes.append(probe)
            probe.start(timeout: timeout) { [weak self] identity in
                waiting -= 1
                guard !answered else { return }
                if identity?.id == id {
                    self?.remember(address: address, id: id)
                    if Self.isNear(address) {
                        best = address
                        return answer()
                    }
                    if best == nil {
                        best = address
                        DispatchQueue.main.asyncAfter(deadline: .now() + Self.nearGrace) { answer() }
                    }
                }
                if waiting == 0 { answer() }
            }
        }
    }

    /// How much later the local network may answer and still be preferred.
    static let nearGrace = 0.25

    /// Whether `address` is one on the local network or at the end of a
    /// cable, as far as it shows: not one of Tailscale's, nor a bare name,
    /// which only Tailscale's own name service answers to.
    static func isNear(_ address: String) -> Bool {
        let address = Discovery.normalized(address)
        return !TailscaleLink.owns(address) && (address.contains(".") || address.contains(":") || address == "localhost")
    }

    /// Every address the Mac at `address` may answer at now: that one, where
    /// it is seen on this network or over Tailscale, and those learnt
    /// earlier. Just `address` for a Mac that never said who it is.
    public func candidates(for address: String) -> [String] {
        guard let id = hostID(for: address) else { return [address] }
        var all = [address]
        all += (found + reachable).filter { $0.id == id }.map(\.address)
        all += addresses(for: id)
        var seen = Set<String>()
        // Old numbers pile up over the years; the ones seen now come first.
        return Array(all.filter { seen.insert(Discovery.normalized($0)).inserted }.prefix(8))
    }

    /// Another address of the Mac at `address`, when it is seen under one:
    /// on this network, else over Tailscale. A Mac used at home by its
    /// Bonjour name is reached by its Tailscale name when away, and back.
    public func alternative(to address: String) -> String? {
        guard let id = hostID(for: address) else { return nil }
        let here = Discovery.normalized(address)
        return (found + reachable).first { $0.id == id && Discovery.normalized($0.address) != here }?.address
    }

    /// Looks for hosts on this network until stopped; `searching` is true
    /// for the first `HostSearch.patience` seconds. Called again, it looks
    /// afresh.
    public func startBrowsing() {
        startBrowsing(retriesRemaining: 2)
    }

    private func startBrowsing(retriesRemaining: Int) {
        retryBrowse?.cancel()
        retryBrowse = nil
        browser?.cancel()
        browser = nil
        searchEnd?.cancel()
        found = []
        localNetworkDenied = false
        browseUnavailable = false
        searching = true
        let end = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.searching = false
            if self.found.isEmpty { Log.info("browser: no hosts after \(Int(HostSearch.patience)) s") }
            self.onChange?()
        }
        searchEnd = end
        #if os(macOS)
        if let fixture {
            found = fixture.onThisNetwork
            localNetworkDenied = fixture.localNetworkDenied
            switch fixture.searching {
            case true?: break
            case false?: end.perform()
            case nil: DispatchQueue.main.asyncAfter(deadline: .now() + HostSearch.patience, execute: end)
            }
            onChange?()
            return
        }
        #endif
        DispatchQueue.main.asyncAfter(deadline: .now() + HostSearch.patience, execute: end)
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: Discovery.serviceType, domain: nil), using: .tcp)
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            guard let self, let browser, self.browser === browser,
                  !self.localNetworkDenied, !self.browseUnavailable else { return }
            // One entry per Mac however many interfaces it is seen on, and
            // not the host on this Mac.
            var seen: Set<String> = [identity.id]
            let hosts = results.compactMap { result -> DiscoveredHost? in
                guard case .bonjour(let txt) = result.metadata else { return nil }
                return DiscoveredHost(txt: txt)
            }
            .filter { seen.insert($0.id).inserted }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            if hosts != found {
                Log.info("browser: \(hosts.isEmpty ? "no hosts" : hosts.map { "\($0.name) at \($0.address)" }.joined(separator: ", ")) on this network")
            }
            found = hosts
            onChange?()
        }
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            guard let self, let browser, self.browser === browser else { return }
            Log.info("browser: \(state)")
            switch state {
            case .waiting(let error), .failed(let error):
                self.searchEnd?.cancel()
                self.searching = false
                self.found = []
                self.localNetworkDenied = error == .dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied))
                self.browseUnavailable = !self.localNetworkDenied
                // A waiting browser can recover itself. A failed browser is terminal.
                if let delay = Self.retryDelay(for: state, remaining: retriesRemaining) {
                    let retry = DispatchWorkItem { [weak self, weak browser] in
                        guard let self, let browser, self.browser === browser else { return }
                        self.startBrowsing(retriesRemaining: retriesRemaining - 1)
                    }
                    self.retryBrowse = retry
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: retry)
                }
            case .ready:
                if self.localNetworkDenied || self.browseUnavailable {
                    self.searching = true
                    let end = DispatchWorkItem { [weak self, weak browser] in
                        guard let self, let browser, self.browser === browser else { return }
                        self.searching = false
                        self.onChange?()
                    }
                    self.searchEnd = end
                    DispatchQueue.main.asyncAfter(deadline: .now() + HostSearch.patience, execute: end)
                }
                self.localNetworkDenied = false
                self.browseUnavailable = false
            default:
                return
            }
            self.onChange?()
        }
        self.browser = browser
        browser.start(queue: .main)
        onChange?()
    }

    static func retryDelay(for state: NWBrowser.State, remaining: Int) -> TimeInterval? {
        guard remaining > 0, case .failed(let error) = state,
              error == .dns(DNSServiceErrorType(kDNSServiceErr_DefunctConnection)) else { return nil }
        return remaining == 2 ? 1 : 4
    }

    public var pairedIDs: Set<String> { Set(store.all().map(\.id)) }

    /// What this device proves itself with to the host at `address`: their
    /// pairing key, else, in a development build, the Scripts/deploy.sh
    /// secret. Nil means pair first.
    public func key(for address: String) -> PaperboatSecurity.PreSharedKey? {
        if let id = hostID(for: address), let device = store.device(id: id) {
            return PaperboatSecurity.PreSharedKey(identity: identity.id, secret: device.key)
        }
        return PaperboatSecurity.developmentKey()
    }

    /// Which Mac answers at `address`, so a typed address finds its pairing too.
    public func remember(address: String, id: String) {
        let address = Discovery.normalized(address)
        guard !address.isEmpty else { return }
        var map = stored
        map[address] = id
        UserDefaults.standard.set(map, forKey: "hostIDs")
    }

    /// `address` just worked: next time it is tried first.
    public func used(address: String) {
        let address = Discovery.normalized(address)
        var order = UserDefaults.standard.stringArray(forKey: "hostAddressOrder") ?? []
        order.removeAll { $0 == address }
        order.insert(address, at: 0)
        UserDefaults.standard.set(Array(order.prefix(64)), forKey: "hostAddressOrder")
    }

    /// Forget a Mac: its key and every address learnt for it.
    public func forget(id: String) {
        try? store.remove(id: id)
        UserDefaults.standard.set(stored.filter { $0.value != id }, forKey: "hostIDs")
    }

    /// What is kept between runs: which Mac answered at which address.
    private var stored: [String: String] {
        UserDefaults.standard.dictionary(forKey: "hostIDs") as? [String: String] ?? [:]
    }

    private var remembered: [String: String] {
        #if os(macOS)
        if let fixture {
            return stored.merging(fixture.known.map { (Discovery.normalized($0.key), $0.value) }) { $1 }
        }
        #endif
        return stored
    }

    /// As the host advertises itself now, else as learnt earlier.
    public func hostID(for address: String) -> String? {
        let address = Discovery.normalized(address)
        return (found + reachable).first { Discovery.normalized($0.address) == address }?.id ?? remembered[address]
    }
}

public extension PairingClient {
    /// What went wrong, in plain words for the window list.
    static func explain(_ error: Error, host: String) -> String {
        switch error {
        case PairingError.refused:
            return L("\(host) 上点了拒绝，没有配对。", "Pairing was declined on \(host).")
        case PairingError.timedOut:
            return L("等待时间过长，与 \(host) 的配对已取消。", "Pairing with \(host) took too long and was canceled.")
        case PairingError.wrongCode:
            return L("多次输入错误，与 \(host) 的配对已取消。", "Pairing with \(host) was canceled after several wrong tries.")
        case PairingError.tooManyTries(let seconds):
            let minutes = max(1, (seconds + 59) / 60)
            return L("输入错误的次数过多，请在 \(minutes) 分钟后重试。", "Too many wrong tries. Try again in \(minutes) min.")
        case PairingError.interrupted:
            return L("配对中途断开了，请再试一次。", "The connection dropped during pairing. Try again.")
        case PairingError.commitmentMismatch, PairingError.confirmationMismatch:
            return L("两台 Mac 算出的密钥不一致，没有配对。请再试一次。", "The two Macs worked out different keys, so they weren't paired. Try again.")
        case NWError.dns:
            return L("找不到 \(host)，请检查主机名。", "Can't find \(host). Check the host name.")
        case NWError.posix(let code) where code == .ECONNREFUSED:
            return L("\(host) 上没有在等配对：Paperboat Host 没有运行，或者版本太旧。", "\(host) isn't waiting to pair: Paperboat Host isn't running there, or it's too old.")
        case NWError.posix(let code) where [.ETIMEDOUT, .EHOSTUNREACH, .ENETUNREACH, .EHOSTDOWN].contains(code):
            return L("连不上 \(host)，请确认两台 Mac 在同一个网络。", "Can't reach \(host). Check that both Macs are on the same network.")
        case NWError.posix(.ENETDOWN):
            return L("此 Mac 未连接到网络。", "This Mac isn't connected to a network.")
        default:
            // The system's description is in English; it is in the log.
            Log.error("pairing: \(error)")
            return L("配对失败，请重试。", "Pairing failed. Try again.")
        }
    }
}
