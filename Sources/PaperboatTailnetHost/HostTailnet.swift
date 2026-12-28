import Foundation
import PaperboatKit
#if PAPERBOAT_TAILNET
import PaperboatTailnet
#endif

/// Built-in Tailscale in Paperboat Host and the mock: this Mac joins the
/// user's tailnet as a device of its own, without the Tailscale app, a VPN
/// profile or a network extension. Its session and pairing ports there lead to
/// the ones the host listens on; nothing else on this Mac is reachable, and a
/// device still has to be paired.
///
/// The node itself is Packages/PaperboatTailnet, which is compiled in only when
/// its framework has been built (PAPERBOAT_TAILNET in Package.swift); without
/// it `isAvailable` is false and the host never mentions it. Main queue.
public final class HostTailnet {
    public enum State: Equatable {
        case off
        /// Starting, or connecting again.
        case connecting
        /// Nobody is signed in: `signIn` opens the page for it.
        case needsSignIn
        /// The tailnet asks an admin to approve new devices.
        case needsApproval
        /// Reachable at `address`, for whoever is signed in as `account`.
        case running(address: String, account: String?)
        case failed
    }

    /// Whether this build has the node in it.
    public static var isAvailable: Bool {
        #if PAPERBOAT_TAILNET
        return true
        #else
        return false
        #endif
    }

    public private(set) var state = State.off {
        didSet { if oldValue != state { onChange?() } }
    }
    public var onChange: (() -> Void)?
    /// Opens the sign-in page in the user's browser.
    public var onSignInPage: ((URL) -> Void)?

    public struct Options {
        /// A folder of this node's own; it holds the device's key.
        public var directory: URL
        /// What the tailnet lists this Mac as.
        public var hostName: String
        public var sessionPort: UInt16
        public var pairingPort: UInt16
        /// For tests: another control server than Tailscale's, and a key that
        /// signs in without a browser.
        public var control: URL?
        public var authKey: String?

        public init(directory: URL, hostName: String, sessionPort: UInt16, pairingPort: UInt16,
                    control: URL? = nil, authKey: String? = nil) {
            self.directory = directory
            self.hostName = hostName
            self.sessionPort = sessionPort
            self.pairingPort = pairingPort
            self.control = control
            self.authKey = authKey
        }
    }

    private let options: Options

    public init(_ options: Options) {
        self.options = options
    }

    /// "Paperboat-Mac-mini", from the name this Mac has on its local network.
    public static func hostName(localHostName: String?) -> String {
        let name = (localHostName ?? "").split(separator: ".").first.map(String.init) ?? ""
        return "Paperboat-" + (name.isEmpty ? "Mac" : name)
    }

    #if PAPERBOAT_TAILNET
    private var node: Tailnet?
    private var following: Task<Void, Never>?
    /// The last node on its way out: the next one starts in the same folder,
    /// and waits for it.
    private var ending: Task<Void, Never>?
    private var inlets: [Tailnet.Inlet] = []
    private var signInPage: URL?
    /// The user asked to sign in: the page opens as soon as there is one.
    private var wantsSignIn = false

    /// Does nothing when it runs already. `signIn`: the user has just turned
    /// it on, and signs in if nobody is.
    public func start(signIn: Bool = false) {
        if signIn { wantsSignIn = true }
        guard node == nil else { return showSignInPage() }
        let node = Tailnet(stateDirectory: options.directory, hostName: options.hostName, controlURL: options.control)
        self.node = node
        state = .connecting
        let authKey = options.authKey, ending = ending
        following = Task { @MainActor [weak self] in
            await ending?.value
            guard !Task.isCancelled else { return }
            await node.start(authKey: authKey)
            for await state in node.states {
                guard let self, self.node === node else { return }
                await self.changed(to: state, of: node)
            }
        }
    }

    /// Whoever is signed in stays signed in.
    public func stop() {
        guard let node = letGo() else { return }
        end { await node.stop() }
    }

    /// Opens the page to sign in at, or tries again after a failure.
    public func signIn() {
        wantsSignIn = true
        if state == .failed { restart() } else { showSignInPage() }
    }

    /// Forgets who is signed in here, and stops.
    public func signOut() {
        Log.info("tailnet: signing out")
        // Also when it does not run now (the Tailscale app is connected).
        let node = letGo() ?? Tailnet(stateDirectory: options.directory, hostName: options.hostName, controlURL: options.control)
        end { await node.signOut() }
    }

    /// Nobody may be at this Mac to press Try Again.
    public func retryIfFailed() {
        if state == .failed { restart() }
    }

    private func restart() {
        stop()
        start()
    }

    private func end(_ work: @escaping () async -> Void) {
        let before = ending
        ending = Task { @MainActor in
            await before?.value
            await work()
        }
    }

    private func letGo() -> Tailnet? {
        following?.cancel()
        following = nil
        inlets.forEach { $0.close() }
        inlets = []
        signInPage = nil
        let node = node
        self.node = nil
        state = .off
        return node
    }

    /// One state after the other: opening the ports takes a moment.
    @MainActor private func changed(to new: Tailnet.State, of node: Tailnet) async {
        signInPage = nil
        switch new {
        case .stopped, .signingIn:
            state = .connecting
        case .needsSignIn(let page):
            if state != .needsSignIn { Log.info("tailnet: nobody is signed in") }
            signInPage = page
            state = .needsSignIn
            showSignInPage()
        case .needsApproval:
            Log.info("tailnet: waiting for approval")
            state = .needsApproval
        case .failed(let message):
            Log.error("tailnet: failed: \(message)")
            state = .failed
        case .running(let device):
            wantsSignIn = false
            let isOpen = await openPorts(on: node)
            guard self.node === node else { return }
            guard isOpen else { return state = .failed }
            let address = device.dnsName.isEmpty ? device.addresses.first ?? device.name : device.dnsName
            if case .running = state {} else { Log.info("tailnet: reachable as \(address)") }
            state = .running(address: address, account: device.account)
        }
    }

    /// Opens this Mac's two ports on the tailnet, unless they are open: a node
    /// that had to start over by itself closed them.
    @MainActor private func openPorts(on node: Tailnet) async -> Bool {
        if !inlets.isEmpty, !inlets.contains(where: \.isClosed) { return true }
        inlets.forEach { $0.close() }
        inlets = []
        for (port, local) in [(Paperboat.defaultPort, options.sessionPort), (Paperboat.pairingPort, options.pairingPort)] {
            do {
                // Told before the host gets the connection, which decides by
                // it how fast to begin.
                let inlet = try await node.listen(port: port, to: local) { arrival in
                    TailscaleAddress.opened(loopbackPort: arrival.sourcePort)
                    Log.info("tailnet: a connection to port \(port) from \(arrival.address ?? "?")")
                } closes: { arrival in
                    TailscaleAddress.closed(loopbackPort: arrival.sourcePort)
                }
                // Stopped meanwhile: the node closed it.
                guard self.node === node else { return false }
                inlets.append(inlet)
            } catch {
                Log.error("tailnet: cannot listen on port \(port): \(error.localizedDescription)")
                return false
            }
        }
        return true
    }

    private func showSignInPage() {
        guard wantsSignIn, let signInPage else { return }
        wantsSignIn = false
        onSignInPage?(signInPage)
    }
    #else
    public func start(signIn: Bool = false) {}
    public func stop() {}
    public func signIn() {}
    public func signOut() {}
    public func retryIfFailed() {}
    #endif
}
