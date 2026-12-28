import Foundation

/// The parts of Tailscale's status (ipnstate.Status, as JSON) this package reads.
struct Status: Decodable, Sendable {
    /// "NoState", "NeedsLogin", "NeedsMachineAuth", "Stopped", "Starting" or "Running".
    var backendState: String
    /// Whether the node has a key of its own, that is, somebody signed in with it.
    var haveNodeKey: Bool?
    /// The address to sign in at, while the control server waits for that.
    var authURL: String?
    var own: Device?
    var peers: [String: Device]?
    var users: [String: User]?
    var tailnet: TailnetName?

    struct Device: Decodable, Sendable {
        var id: String?
        var hostName: String?
        /// "mac-mini.example.ts.net.", with the dot at the end.
        var dnsName: String?
        var os: String?
        var userID: Int64?
        var addresses: [String]?
        var online: Bool?

        enum CodingKeys: String, CodingKey {
            case id = "ID", hostName = "HostName", dnsName = "DNSName", os = "OS", userID = "UserID"
            case addresses = "TailscaleIPs", online = "Online"
        }
    }

    struct User: Decodable, Sendable {
        var loginName: String?
        enum CodingKeys: String, CodingKey { case loginName = "LoginName" }
    }

    struct TailnetName: Decodable, Sendable {
        var name: String?
        enum CodingKeys: String, CodingKey { case name = "Name" }
    }

    enum CodingKeys: String, CodingKey {
        case backendState = "BackendState", haveNodeKey = "HaveNodeKey", authURL = "AuthURL", own = "Self", peers = "Peer"
        case users = "User", tailnet = "CurrentTailnet"
    }
}

extension Status {
    /// Signed out and waiting, with or without an address to sign in at yet.
    var needsSignIn: Bool { backendState == "NeedsLogin" }

    var signInURL: URL? {
        guard needsSignIn, let authURL, !authURL.isEmpty else { return nil }
        return URL(string: authURL)
    }

    var state: Tailnet.State {
        switch backendState {
        case "Running":
            guard let own, let addresses = own.addresses, !addresses.isEmpty else { return .signingIn }
            let dnsName = own.dnsName.map(Self.withoutDot) ?? ""
            return .running(Tailnet.Node(
                name: Self.label(of: dnsName) ?? own.hostName ?? "",
                dnsName: dnsName,
                addresses: addresses,
                account: own.userID.flatMap { users?[String($0)]?.loginName }.flatMap { $0.isEmpty ? nil : $0 },
                tailnet: tailnet?.name.flatMap { $0.isEmpty ? nil : $0 }))
        case "NeedsLogin":
            return signInURL.map(Tailnet.State.needsSignIn) ?? .signingIn
        case "NeedsMachineAuth":
            return .needsApproval
        default:
            // "NoState" and "Starting" on the way up. "Stopped" is not a state
            // this package puts a node in; it would pass like the others.
            return .signingIn
        }
    }

    var peerList: [Tailnet.Peer] {
        (peers ?? [:]).map { key, device in
            let dnsName = device.dnsName.map(Self.withoutDot) ?? ""
            return Tailnet.Peer(
                id: device.id.flatMap { $0.isEmpty ? nil : $0 } ?? key,
                name: Self.label(of: dnsName) ?? device.hostName ?? "",
                hostName: device.hostName ?? "",
                dnsName: dnsName,
                addresses: device.addresses ?? [],
                isOnline: device.online ?? false,
                operatingSystem: device.os.flatMap { $0.isEmpty ? nil : $0 })
        }
        .sorted { ($0.name.lowercased(), $0.id) < ($1.name.lowercased(), $1.id) }
    }

    /// The first tailnet address of the device a forward names: by its
    /// MagicDNS name, the short form of it, or one of its addresses. nil when
    /// no device on the tailnet goes by that.
    func address(of host: String) -> String? {
        var wanted = host.trimmingCharacters(in: .whitespaces).lowercased()
        if wanted.hasSuffix(".") { wanted.removeLast() }
        if wanted.hasPrefix("["), wanted.hasSuffix("]") { wanted = String(wanted.dropFirst().dropLast()) }
        guard !wanted.isEmpty else { return nil }
        return peerList.first { peer in
            peer.dnsName.lowercased() == wanted || peer.name.lowercased() == wanted || peer.addresses.contains(wanted)
        }?.addresses.first
    }

    private static func withoutDot(_ name: String) -> String {
        name.hasSuffix(".") ? String(name.dropLast()) : name
    }

    /// "mac-mini" of "mac-mini.example.ts.net".
    private static func label(of dnsName: String) -> String? {
        dnsName.split(separator: ".").first.map(String.init)
    }
}
