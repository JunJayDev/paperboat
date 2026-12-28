import AppKit
import PaperboatKit
import PaperboatTailnetHost

/// Built-in Tailscale as Paperboat Host has it: its switch, which is off until
/// the user turns it on in the setup window, and when it runs beside or
/// instead of the Tailscale app (`BuiltInTailscaleRule`). Main queue.
final class BuiltInTailscale {
    static let shared = BuiltInTailscale()

    /// What the setup window shows of it; nil: nothing.
    struct Card: Equatable {
        enum Status: Equatable {
            case off, connecting, needsSignIn, needsApproval, failed
            case running(address: String, account: String?)
            /// The Tailscale app is connected and does it.
            case app
        }
        var status: Status
        var isOn: Bool { status != .off }
    }

    /// `--tailnet-control <url> --tailnet-authkey <key>`, as the iPhone app has
    /// them: joins a test tailnet (Tests/servers/tailnet) at once, whatever the
    /// Tailscale app on this Mac does. The user's switch is left as it is.
    private static let test: (control: URL, authKey: String)? = {
        let arguments = CommandLine.arguments
        func value(_ name: String) -> String? {
            arguments.firstIndex(of: name).flatMap { arguments.count > $0 + 1 ? arguments[$0 + 1] : nil }
        }
        guard let control = value("--tailnet-control").flatMap(URL.init), let key = value("--tailnet-authkey") else { return nil }
        return (control, key)
    }()

    /// It started, stopped, or got on the network.
    var onChange: (() -> Void)?
    private(set) var isEnabled = test != nil || UserDefaults.standard.bool(forKey: "builtInTailscale")
    /// What Tailscale on this Mac says; nil: not asked yet.
    private var system: TailscaleStatus?
    private lazy var node: HostTailnet = {
        let node = HostTailnet(.init(directory: PaperboatPaths.support.appendingPathComponent("tailnet-host"),
                                     hostName: HostTailnet.hostName(localHostName: Discovery.localHostName),
                                     sessionPort: Paperboat.defaultPort, pairingPort: Paperboat.pairingPort,
                                     control: Self.test?.control, authKey: Self.test?.authKey))
        node.onChange = { [weak self] in self?.onChange?() }
        node.onSignInPage = { NSWorkspace.shared.open($0) }
        return node
    }()

    /// This Mac's name on the network while it is reached this way.
    var address: String? {
        if isEnabled, HostTailnet.isAvailable, case .running(let address, _) = node.state { return address }
        return nil
    }

    var card: Card? {
        guard HostTailnet.isAvailable, BuiltInTailscaleRule.isOffered(system, enabled: isEnabled) else { return nil }
        guard isEnabled else { return Card(status: .off) }
        if system?.state == .running { return Card(status: .app) }
        switch node.state {
        case .off, .connecting: return Card(status: .connecting)
        case .needsSignIn: return Card(status: .needsSignIn)
        case .needsApproval: return Card(status: .needsApproval)
        case .failed: return Card(status: .failed)
        case .running(let address, let account): return Card(status: .running(address: address, account: account))
        }
    }

    /// Told every minute what Tailscale on this Mac says.
    func follow(_ status: TailscaleStatus) {
        system = Self.test == nil ? status : TailscaleStatus(state: .notInstalled)
        run()
        if isEnabled, HostTailnet.isAvailable { node.retryIfFailed() }
    }

    func setEnabled(_ on: Bool) {
        guard HostTailnet.isAvailable, on != isEnabled else { return }
        Log.info("tailnet: built-in Tailscale \(on ? "on" : "off")")
        keep(on)
        run(signIn: on)
        onChange?()
    }

    func signIn() { node.signIn() }

    /// Forgets who is signed in, and switches it off.
    func signOut() {
        keep(false)
        node.signOut()
        onChange?()
    }

    private func keep(_ on: Bool) {
        isEnabled = on
        UserDefaults.standard.set(on, forKey: "builtInTailscale")
    }

    private func run(signIn: Bool = false) {
        guard HostTailnet.isAvailable else { return }
        if BuiltInTailscaleRule.runs(system, enabled: isEnabled) {
            node.start(signIn: signIn)
        } else if node.state != .off {
            node.stop()
        }
    }
}
