import CommonCrypto
import CryptoKit
import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Who this installation is to the Macs it pairs with.
public struct DeviceIdentity: Codable, Equatable {
    public var id: String
    public var name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }

    /// What this device calls itself: the computer's name on a Mac. iOS
    /// gives an app only the kind of device ("iPhone").
    public static var localName: String {
        #if os(macOS)
        Host.current().localizedName ?? "Mac"
        #elseif canImport(UIKit)
        UIDevice.current.name
        #else
        "Paperboat"
        #endif
    }

    /// Created on first use and kept in `identity.json`; the name follows
    /// the device's name.
    public static func current(in directory: URL = PaperboatPaths.support,
                               name: String = DeviceIdentity.localName) -> DeviceIdentity {
        let url = directory.appendingPathComponent("identity.json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        func stored() -> DeviceIdentity? {
            guard let data = try? Data(contentsOf: url),
                  let identity = try? JSONDecoder().decode(DeviceIdentity.self, from: data),
                  UUID(uuidString: identity.id) != nil else { return nil }
            return identity
        }
        if var identity = stored() {
            if identity.name != name {
                identity.name = name
                try? encoder.encode(identity).write(to: url, options: .atomic)
            }
            return identity
        }
        // Host and client share the file; whichever starts first sets the id.
        let fresh = DeviceIdentity(id: UUID().uuidString, name: name)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if (try? encoder.encode(fresh).write(to: url, options: .withoutOverwriting)) == nil, let other = stored() {
            return other
        }
        return fresh
    }
}

/// A Mac this one has paired with, and the key the two share.
public struct PairedDevice: Codable, Equatable, Identifiable {
    public var id: String
    public var name: String
    /// 32 bytes, known only to the two Macs.
    public var key: Data
    public var added: Date

    public init(id: String, name: String, key: Data, added: Date = Date()) {
        self.id = id
        self.name = name
        self.key = key
        self.added = added
    }
}

/// The Macs this device has paired with. On a Mac, one file per paired Mac,
/// readable only by this user; on an iPhone or iPad, the keychain.
public struct PairingStore {
    private enum Place {
        case files(URL)
        case keychain(service: String)
    }
    private let place: Place

    /// Where the files are. Unused when the keys are in the keychain.
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
        place = .files(directory)
    }

    /// The keys go into this device's keychain, under `service`. They stay
    /// on the device: not in backups to another one, not in iCloud Keychain.
    public init(keychainService service: String) {
        directory = PaperboatPaths.support.appendingPathComponent("paired")
        place = .keychain(service: service)
    }

    /// The usual place for the platform.
    public init() {
        #if os(macOS)
        self.init(directory: PaperboatPaths.support.appendingPathComponent("paired"))
        #else
        // The name of a keychain item, seen by no one, and kept as it was
        // when the bundle identifiers changed (Support/Release.conf): the
        // keychain already keeps each app's items apart, and another name
        // would lose the pairings a phone has already made.
        self.init(keychainService: "dev.ferry.paired")
        #endif
    }

    public func all() -> [PairedDevice] {
        let stored: [Data]
        switch place {
        case .files(let directory):
            let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            stored = files.filter { $0.pathExtension == "json" }.compactMap { try? Data(contentsOf: $0) }
        case .keychain(let service):
            stored = Keychain.all(service: service)
        }
        return stored.compactMap { try? Self.decoder.decode(PairedDevice.self, from: $0) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    public func device(id: String) -> PairedDevice? {
        guard UUID(uuidString: id) != nil else { return nil }
        let data: Data?
        switch place {
        case .files: data = file(for: id).flatMap { try? Data(contentsOf: $0) }
        case .keychain(let service): data = Keychain.get(service: service, account: id)
        }
        return data.flatMap { try? Self.decoder.decode(PairedDevice.self, from: $0) }
    }

    /// Replaces an earlier pairing with the same Mac.
    public func add(_ device: PairedDevice) throws {
        guard UUID(uuidString: device.id) != nil, device.key.count == 32 else { throw PairingError.invalidDevice }
        let data = try Self.encoder.encode(device)
        switch place {
        case .files(let directory):
            guard let url = file(for: device.id) else { throw PairingError.invalidDevice }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        case .keychain(let service):
            guard Keychain.set(data, service: service, account: device.id) else { throw PairingError.storeFailed }
        }
    }

    public func remove(id: String) throws {
        guard UUID(uuidString: id) != nil else { throw PairingError.invalidDevice }
        switch place {
        case .files:
            guard let url = file(for: id) else { throw PairingError.invalidDevice }
            try FileManager.default.removeItem(at: url)
        case .keychain(let service):
            guard Keychain.remove(service: service, account: id) else { throw PairingError.storeFailed }
        }
    }

    /// Ids come from the other Mac; only a UUID may become a file name.
    private func file(for id: String) -> URL? {
        guard UUID(uuidString: id) != nil else { return nil }
        return directory.appendingPathComponent("\(id).json")
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}

/// Generic passwords in the keychain, one per account under a service.
enum Keychain {
    private static func query(_ service: String, _ account: String?) -> [CFString: Any] {
        var query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service]
        if let account { query[kSecAttrAccount] = account }
        return query
    }

    static func get(service: String, account: String) -> Data? {
        var query = query(service, account)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    static func all(service: String) -> [Data] {
        var query = query(service, nil)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitAll
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return [] }
        return result as? [Data] ?? []
    }

    static func set(_ data: Data, service: String, account: String) -> Bool {
        SecItemDelete(query(service, account) as CFDictionary)
        var item = query(service, account)
        item[kSecValueData] = data
        item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    static func remove(service: String, account: String) -> Bool {
        let status = SecItemDelete(query(service, account) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

// MARK: - Protocol

/// The pairing exchange, in the order the messages are sent.
public enum PairingMessage: Codable, Equatable {
    /// Client → host. `commitment` is SHA-256(client public key ‖ nonce): the
    /// client's key is fixed before it sees the host's, so nobody in the
    /// middle can pick a key that makes the two codes match.
    ///
    /// `types`: the client can ask its user for the number the host shows,
    /// or for the host's password. Older clients do not say it.
    case begin(deviceID: String, name: String, commitment: Data, types: Bool? = nil)
    /// Host → client. `asks`: what the client's user has to type; none from
    /// an older host, or to a client that cannot ask. Then both show the
    /// number of the key agreement, and the host's user allows it.
    case hostKey(deviceID: String, name: String, publicKey: Data, asks: PairingAsk? = nil)
    /// Client → host: opens the commitment.
    case reveal(publicKey: Data, nonce: Data)
    /// Host → client once its user has decided. `confirm` proves the host
    /// derived the same key.
    case result(accepted: Bool, confirm: Data?)
    /// Client → host.
    case done(confirm: Data)
    /// Client → host, on its own: which Mac is at this address? Nothing is
    /// asked of the host's user. A client that reaches a host by a name it
    /// has not used before (its name on another network, a typed address)
    /// learns from the answer which pairing key is this host's.
    case identify
    /// Host → client: no more than Bonjour tells everyone on the network.
    case identity(deviceID: String, name: String)

    // Only after a `hostKey` that asks, in place of `reveal`.

    /// Client → host once something is typed, and the host's answer to it:
    /// the halves of the exchange that proves both know it (`CPace`).
    case share(Data)
    /// Client → host: the client got the key only the right number or
    /// password gives.
    case proof(Data)
    /// Host → client: it was not the right one. `left`: how many more tries.
    case wrong(left: Int)
    /// Host → client in place of `hostKey`: too many wrong ones lately.
    case wait(seconds: Int)
}

/// What the client's user types to pair.
public enum PairingAsk: String, Codable {
    /// Six digits the host shows, new for each pairing.
    case number
    /// The password set for this on the host (`PairingPassword`).
    case password
}

public enum PairingError: Error, Equatable {
    /// A message out of order, or one that does not belong here.
    case unexpected
    case invalidDevice
    /// The key could not be put away or taken out.
    case storeFailed
    case invalidKey
    case commitmentMismatch
    case confirmationMismatch
    /// The host's user said no.
    case refused
    case timedOut
    /// The connection ended before the exchange did.
    case interrupted
    /// The number or password was wrong as often as the host lets it be.
    case wrongCode
    /// Too many were wrong lately; the host takes no more for this long.
    case tooManyTries(seconds: Int)
}

public enum PairingCode {
    /// "123456" → "123 456", easier to compare at a glance.
    public static func display(_ code: String) -> String {
        guard code.count == 6 else { return code }
        return "\(code.prefix(3)) \(code.suffix(3))"
    }

    /// A number for the host to show, new for each pairing.
    static func random() -> String {
        String(format: "%06d", Int.random(in: 0..<1_000_000))
    }
}

/// The password a Mac can have for pairing, in place of a number on its
/// screen: a new device pairs with nobody at the Mac. Set in Paperboat's
/// settings and read by Paperboat Host; what is kept is not the password but
/// what the exchange needs, made from it slowly.
public enum PairingPassword {
    public static let shortest = 6

    /// Typed on one device and compared on another: the same characters,
    /// however a keyboard put them together, without what it adds at the ends.
    static func normalized(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCompatibilityMapping
    }

    public static func isLongEnough(_ text: String) -> Bool { normalized(text).count >= shortest }

    /// What the exchange takes. `hostID` makes the same password on another
    /// Mac something else.
    public static func secret(_ text: String, hostID: String) -> Data {
        let password = Array(normalized(text).utf8CString.dropLast()), salt = Array(hostID.utf8)
        var key = [UInt8](repeating: 0, count: 32)
        CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), password, password.count, salt, salt.count,
                             CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 200_000, &key, key.count)
        return Data(key)
    }

    private struct Kept: Codable { var secret: Data }

    private static func file(_ directory: URL) -> URL { directory.appendingPathComponent("pairing-password.json") }

    /// Readable only by this user, as the pairings are. Nil takes it away.
    public static func set(_ text: String?, hostID: String, in directory: URL = PaperboatPaths.support) throws {
        let url = file(directory)
        guard let text else {
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            return
        }
        guard isLongEnough(text) else { throw PairingError.wrongCode }
        try JSONEncoder().encode(Kept(secret: secret(text, hostID: hostID))).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    public static func kept(in directory: URL = PaperboatPaths.support) -> Data? {
        guard let data = try? Data(contentsOf: file(directory)) else { return nil }
        return try? JSONDecoder().decode(Kept.self, from: data).secret
    }
}

/// What both sides derive from the key agreement.
struct PairingSecrets {
    /// The number both show to be compared; none when it was typed.
    let code: String
    let key: SymmetricKey
    /// What the two show each other to prove they have the key.
    private let proof: SymmetricKey

    init(privateKey: Curve25519.KeyAgreement.PrivateKey, peerKey: Data,
         clientID: String, hostID: String, clientKey: Data, hostKey: Data) throws {
        guard let peer = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerKey),
              let shared = try? privateKey.sharedSecretFromKeyAgreement(with: peer) else {
            throw PairingError.invalidKey
        }
        // Both ids and both keys: a code or key made for one pair of Macs
        // means nothing for another.
        var transcript = ByteWriter()
        transcript.bytes(Data("ferry-pairing-v1".utf8))
        for field in [Data(clientID.utf8), Data(hostID.utf8), clientKey, hostKey] {
            transcript.u16(UInt16(field.count))
            transcript.bytes(field)
        }
        func derive(_ label: String, _ count: Int) -> SymmetricKey {
            shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(),
                                           sharedInfo: Data(label.utf8) + transcript.data, outputByteCount: count)
        }
        let number = derive("code", 8).withUnsafeBytes { UInt64(bigEndian: $0.loadUnaligned(as: UInt64.self)) }
        code = String(format: "%06llu", number % 1_000_000)
        key = derive("key", 32)
        proof = key
    }

    /// From a number or password typed on the client. The same on both
    /// sides only if what was typed is right.
    init(typed exchanged: Data) {
        func derive(_ label: String) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: exchanged), salt: Data("paperboat-pairing-v2".utf8),
                                   info: Data(label.utf8), outputByteCount: 32)
        }
        code = ""
        key = derive("key")
        proof = derive("proof")
    }

    func confirm(_ role: String) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(role.utf8), using: proof))
    }

    func verify(_ confirm: Data, _ role: String) -> Bool {
        HMAC<SHA256>.isValidAuthenticationCode(confirm, authenticating: Data(role.utf8), using: proof)
    }

    var keyData: Data { key.withUnsafeBytes { Data($0) } }
}

/// Who pairs and by what, and the tries so far: what both sides put into
/// the exchange besides the secret. Someone in the middle who changes any of
/// it, a name on the screen included, makes the two keys differ.
struct TypedPairing {
    static let tries = 3

    let asks: PairingAsk
    let client: DeviceIdentity
    let host: DeviceIdentity
    let commitment: Data
    let hostKey: Data
    /// Every try is an exchange of its own.
    var attempt = 1

    var left: Int { Self.tries - attempt }

    private static let roles = (client: Data("client".utf8), host: Data("host".utf8))

    func share(_ secret: Data) throws -> CPace.Share {
        // The client's commitment covers 32 random bytes and the host's key
        // is new each time, so this pairing is told apart from any other.
        let session = SHA256.hash(data: CPace.list(commitment, hostKey, Data([UInt8(attempt)])))
        return try CPace.Share(secret: secret, channel: CPace.list(
            Data("paperboat-pairing-v2".utf8), Data(asks.rawValue.utf8),
            Data(client.id.utf8), Data(client.name.utf8), Data(host.id.utf8), Data(host.name.utf8)), session: Data(session))
    }

    func secrets(_ mine: CPace.Share, peer: Data, client: Data, host: Data) throws -> PairingSecrets {
        PairingSecrets(typed: try mine.key(with: peer, initiator: (client, Self.roles.client), responder: (host, Self.roles.host)))
    }
}

/// How often a wrong number or password may be tried on a host, over all
/// pairings: a few by mistake, then ever longer waits, so that trying them
/// one after the other takes years.
struct PairingLimit {
    static let free = 6
    private(set) var wrong = 0
    private var until: Date?

    mutating func right() { self = PairingLimit() }

    mutating func wrong(at now: Date = Date()) {
        wrong += 1
        guard wrong >= Self.free else { return }
        until = now.addingTimeInterval(min(60 * pow(2, Double(wrong - Self.free)), 3600))
    }

    /// Seconds until another try is taken; nil when one is now.
    func wait(at now: Date = Date()) -> Int? {
        guard let until, until > now else { return nil }
        return Int(until.timeIntervalSince(now).rounded(.up))
    }
}

private func validDevice(_ id: String, _ name: String) -> Bool {
    UUID(uuidString: id) != nil && !name.isEmpty && name.count <= 255
}

/// The client's side. Send `begin()`, then pass every message from the host
/// to `receive` and send back what it returns. Once `code` is set, show it;
/// once `asks` is set, ask the user for that and send what `enter` returns;
/// once `paired` is set, the host is stored and the exchange is over.
public final class PairingInitiator {
    public let identity: DeviceIdentity
    private let store: PairingStore
    private let privateKey = Curve25519.KeyAgreement.PrivateKey()
    private let nonce = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    private enum Stage {
        case idle, begun
        case revealed(hostID: String, PairingSecrets)
        /// The user types, or is asked to once more.
        case typing(TypedPairing)
        case shared(TypedPairing, CPace.Share)
        case proven(TypedPairing, PairingSecrets)
        case over
    }
    private var stage = Stage.idle
    /// Whether the user can be asked for a number or a password.
    private let types: Bool

    public private(set) var hostName: String?
    public private(set) var code: String?
    public private(set) var asks: PairingAsk?
    /// How many more tries there are, after a wrong one.
    public private(set) var triesLeft: Int?
    public private(set) var paired: PairedDevice?

    public init(identity: DeviceIdentity, store: PairingStore, types: Bool = false) {
        self.identity = identity
        self.store = store
        self.types = types
    }

    private var publicKey: Data { privateKey.publicKey.rawRepresentation }
    private var commitment: Data { Data(SHA256.hash(data: publicKey + nonce)) }

    public func begin() -> PairingMessage {
        stage = .begun
        return .begin(deviceID: identity.id, name: identity.name, commitment: commitment, types: types ? true : nil)
    }

    /// What the user typed. Nil when nothing is asked for now.
    public func enter(_ text: String) throws -> PairingMessage? {
        guard case .typing(let pairing) = stage else { return nil }
        let share = try pairing.share(pairing.asks == .number ? Data(text.filter(\.isNumber).utf8)
                                      : PairingPassword.secret(text, hostID: pairing.host.id))
        stage = .shared(pairing, share)
        return .share(share.point)
    }

    private func finish(_ hostID: String, _ secrets: PairingSecrets, _ confirm: Data?) throws -> PairingMessage {
        guard let confirm, secrets.verify(confirm, "host") else { throw PairingError.confirmationMismatch }
        let device = PairedDevice(id: hostID, name: hostName ?? "Mac", key: secrets.keyData)
        try store.add(device)
        paired = device
        return .done(confirm: secrets.confirm("client"))
    }

    public func receive(_ message: PairingMessage) throws -> PairingMessage? {
        switch (stage, message) {
        case (.begun, .hostKey(let id, let name, let hostKey, let asks)):
            stage = .over
            guard validDevice(id, name) else { throw PairingError.invalidDevice }
            if types, let asks {
                hostName = name
                self.asks = asks
                stage = .typing(TypedPairing(asks: asks, client: identity, host: DeviceIdentity(id: id, name: name),
                                             commitment: commitment, hostKey: hostKey))
                return nil
            }
            let secrets = try PairingSecrets(privateKey: privateKey, peerKey: hostKey, clientID: identity.id,
                                             hostID: id, clientKey: publicKey, hostKey: hostKey)
            hostName = name
            code = secrets.code
            stage = .revealed(hostID: id, secrets)
            return .reveal(publicKey: publicKey, nonce: nonce)
        case (.revealed(let hostID, let secrets), .result(let accepted, let confirm)):
            stage = .over
            guard accepted else { throw PairingError.refused }
            return try finish(hostID, secrets, confirm)
        case (.begun, .wait(let seconds)):
            stage = .over
            throw PairingError.tooManyTries(seconds: seconds)
        case (.shared(let pairing, let mine), .share(let theirs)):
            stage = .over
            let secrets = try pairing.secrets(mine, peer: theirs, client: mine.point, host: theirs)
            stage = .proven(pairing, secrets)
            return .proof(secrets.confirm("client"))
        case (.proven(var pairing, _), .wrong(let left)):
            stage = .over
            guard left > 0 else { throw PairingError.wrongCode }
            pairing.attempt += 1
            triesLeft = left
            stage = .typing(pairing)
            return nil
        case (.proven(let pairing, let secrets), .result(true, let confirm)):
            stage = .over
            return try finish(pairing.host.id, secrets, confirm)
        case (.typing, .result(false, _)), (.shared, .result(false, _)), (.proven, .result(false, _)):
            stage = .over
            throw PairingError.refused
        default:
            stage = .over
            throw PairingError.unexpected
        }
    }
}

/// The host's side. Pass every message from the client to `receive` and send
/// back what it returns. Once `code` is set, show it to the user and send
/// what `answer` returns: with `asks` set the number is typed on the client
/// and only a no comes from here; once `paired` is set, the client is stored.
public final class PairingResponder {
    public let identity: DeviceIdentity
    private let store: PairingStore
    private let privateKey = Curve25519.KeyAgreement.PrivateKey()
    private enum Stage {
        case idle
        case keySent(clientID: String, commitment: Data)
        case asking(clientID: String, PairingSecrets)
        /// The client's user types.
        case awaiting(TypedPairing, secret: Data)
        case shared(TypedPairing, secret: Data, PairingSecrets)
        case accepted(clientID: String, PairingSecrets)
        case over
    }
    private var stage = Stage.idle

    /// What a client that can ask its user is told to ask for.
    public enum Typed {
        case number(String)
        /// What is kept of the host's password (`PairingPassword`).
        case password(Data)
    }
    private let typed: Typed?

    public private(set) var clientName: String?
    public private(set) var code: String?
    public private(set) var asks: PairingAsk?
    public private(set) var paired: PairedDevice?
    /// What was typed on the client: right or wrong.
    public var onTry: ((Bool) -> Void)?

    public init(identity: DeviceIdentity, store: PairingStore, typed: Typed? = nil) {
        self.identity = identity
        self.store = store
        self.typed = typed
    }

    private var publicKey: Data { privateKey.publicKey.rawRepresentation }

    public func receive(_ message: PairingMessage) throws -> PairingMessage? {
        switch (stage, message) {
        case (.idle, .begin(let id, let name, let commitment, let types)):
            stage = .over
            guard validDevice(id, name) else { throw PairingError.invalidDevice }
            guard commitment.count == SHA256.byteCount else { throw PairingError.invalidKey }
            clientName = name
            if types == true, let typed {
                let secret: Data
                switch typed {
                case .number(let number):
                    asks = .number
                    code = number
                    secret = Data(number.utf8)
                case .password(let kept):
                    asks = .password
                    secret = kept
                }
                stage = .awaiting(TypedPairing(asks: asks!, client: DeviceIdentity(id: id, name: name), host: identity,
                                               commitment: commitment, hostKey: publicKey), secret: secret)
            } else {
                stage = .keySent(clientID: id, commitment: commitment)
            }
            return .hostKey(deviceID: identity.id, name: identity.name, publicKey: publicKey, asks: asks)
        case (.awaiting(let pairing, let secret), .share(let theirs)):
            stage = .over
            let mine = try pairing.share(secret)
            stage = .shared(pairing, secret: secret,
                            try pairing.secrets(mine, peer: theirs, client: theirs, host: mine.point))
            return .share(mine.point)
        case (.shared(var pairing, let secret, let secrets), .proof(let proof)):
            stage = .over
            let right = secrets.verify(proof, "client")
            onTry?(right)
            if right {
                stage = .accepted(clientID: pairing.client.id, secrets)
                return .result(accepted: true, confirm: secrets.confirm("host"))
            }
            let left = pairing.left
            if left > 0 {
                pairing.attempt += 1
                stage = .awaiting(pairing, secret: secret)
            }
            return .wrong(left: left)
        case (.keySent(let clientID, let commitment), .reveal(let clientKey, let nonce)):
            stage = .over
            guard nonce.count == 32, Data(SHA256.hash(data: clientKey + nonce)) == commitment else {
                throw PairingError.commitmentMismatch
            }
            let secrets = try PairingSecrets(privateKey: privateKey, peerKey: clientKey, clientID: clientID,
                                             hostID: identity.id, clientKey: clientKey, hostKey: publicKey)
            code = secrets.code
            stage = .asking(clientID: clientID, secrets)
            return nil
        case (.accepted(let clientID, let secrets), .done(let confirm)):
            stage = .over
            guard secrets.verify(confirm, "client") else { throw PairingError.confirmationMismatch }
            let device = PairedDevice(id: clientID, name: clientName ?? "Mac", key: secrets.keyData)
            try store.add(device)
            paired = device
            return nil
        default:
            stage = .over
            throw PairingError.unexpected
        }
    }

    /// The user's decision, once `code` has been shown. Nil when nothing is
    /// waiting for one.
    public func answer(accept: Bool) -> PairingMessage? {
        switch stage {
        case .asking(let clientID, let secrets):
            stage = accept ? .accepted(clientID: clientID, secrets) : .over
            return .result(accepted: accept, confirm: accept ? secrets.confirm("host") : nil)
        case .awaiting where !accept, .shared where !accept:
            stage = .over
            return .result(accepted: false, confirm: nil)
        default:
            return nil
        }
    }

    /// Too many wrong ones: nothing more is taken from this client.
    var isOver: Bool {
        if case .over = stage { return true }
        return false
    }
}
