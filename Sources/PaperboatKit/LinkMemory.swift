import Foundation

/// What a link carried, for the next connection over it to start near.
public struct LinkRecord: Codable, Equatable {
    /// Bits per second the link was seen to deliver.
    public var rate: Int
    /// The link was full at that rate. Otherwise nobody asked for more.
    public var full: Bool
    /// Seconds since 1970.
    public var time: Double

    public init(rate: Int, full: Bool, time: Double) {
        self.rate = rate
        self.full = full
        self.time = time
    }

    /// Networks change: a record older than this says nothing about today's.
    public static let lifetime: Double = 24 * 3600

    public func isFresh(at time: Double) -> Bool {
        time - self.time >= 0 && time - self.time < Self.lifetime
    }

    /// The rate to start at, a little below what was carried; nil for the
    /// usual one. A local link starts at the ceiling as ever, unless it was
    /// full last time. A link that nobody filled is not known to be slow, so
    /// such a record never makes a start slower than usual.
    public func start(overTunnel: Bool, usual: Int, at time: Double) -> Int? {
        guard isFresh(at: time) else { return nil }
        let start = Int(Double(rate) * 0.85)
        if full { return start }
        return overTunnel && start > usual ? start : nil
    }

    /// Whether this record says more than `old`. A connection on which little
    /// was sent shows little, and must not wipe out what is known. `reached`:
    /// the rate the pictures were encoded at in the end, without trouble.
    public func replaces(_ old: LinkRecord?, reached: Int) -> Bool {
        if let old, old.time > time { return false }
        guard let old, old.isFresh(at: time) else { return true }
        if full || rate >= old.rate { return true }
        return old.full && Double(reached) > Double(old.rate) * 1.5
    }
}

/// The records of all devices, kept in the settings. Any queue.
public final class LinkMemory {
    public static let shared = LinkMemory(defaults: .standard)

    private let defaults: UserDefaults
    private let lock = NSLock()
    private static let key = "linkRates"

    public init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    /// One device comes both over the local network and through Tailscale,
    /// which are different links.
    private static func name(_ device: String, _ overTunnel: Bool) -> String {
        device + (overTunnel ? " tunnel" : " local")
    }

    private func read() -> [String: LinkRecord] {
        guard let data = defaults.data(forKey: Self.key) else { return [:] }
        return (try? JSONDecoder().decode([String: LinkRecord].self, from: data)) ?? [:]
    }

    public func record(device: String, overTunnel: Bool) -> LinkRecord? {
        lock.lock(); defer { lock.unlock() }
        return read()[Self.name(device, overTunnel)]
    }

    public func note(_ record: LinkRecord, reached: Int, device: String, overTunnel: Bool) {
        lock.lock(); defer { lock.unlock() }
        // An idle stage may be the last to close but the first to have
        // measured its link. Other devices' newer readings still count.
        var records = read().filter { record.time - $0.value.time < LinkRecord.lifetime }
        let name = Self.name(device, overTunnel)
        guard record.replaces(records[name], reached: reached) else { return }
        records[name] = record
        guard let data = try? JSONEncoder().encode(records) else { return }
        defaults.set(data, forKey: Self.key)
    }
}
