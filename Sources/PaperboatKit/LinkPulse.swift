/// Tells a link that is gone from one that is only slow. Once a second a
/// ping goes out (a beat); whatever arrives, answer or not, whole or in
/// part, shows the other end is there. Counted in beats, not in seconds on a
/// clock: a device that slept, or an app that was held in the background,
/// has not been listening meanwhile.
public struct LinkPulse {
    /// So many beats with nothing arriving end the connection.
    static let patience = 10
    /// The same when there is a reason to doubt it: the network changed, the
    /// device woke.
    static let quick = 4
    /// An answer has to wait behind files on their way out, which a slow
    /// link takes long to carry: one beat more for each of these bytes, up
    /// to `longest` beats in all.
    static let bulkPerBeat = 100_000
    static let longest = 40

    private var arrivals: Int?
    private var silent = 0
    private var doubted = false
    /// Pings not yet answered, with the bytes of files sent before each.
    private var pings: [(id: UInt32, bulk: Int)] = []
    /// The bytes of files known to have arrived.
    private var carried = 0

    public init() {}

    /// A second has passed. `arrivals` grows with everything that arrives,
    /// `bulk` is the bytes of files sent so far. False: the link is gone.
    public mutating func beat(arrivals: Int, bulk: Int) -> Bool {
        if arrivals != self.arrivals {
            self.arrivals = arrivals
            silent = 0
            doubted = false
            return true
        }
        silent += 1
        let limit = (doubted ? Self.quick : Self.patience) + max(0, bulk - carried) / Self.bulkPerBeat
        return silent < min(limit, Self.longest)
    }

    public mutating func pinged(_ id: UInt32, bulk: Int) {
        pings.append((id, bulk))
        if pings.count > 2 * Self.longest { pings.removeFirst() }
    }

    /// The answer to ping `id`: what was sent before it has arrived too.
    public mutating func answered(_ id: UInt32) {
        guard let index = pings.firstIndex(where: { $0.id == id }) else { return }
        carried = pings[index].bulk
        pings.removeSubrange(...index)
    }

    /// The link may be gone: a few beats from now that is settled, unless
    /// something arrives.
    public mutating func doubt(arrivals: Int) {
        // Changes of network can come more often than the beats we allow.
        // Only something arriving buys the link another try.
        guard !doubted || arrivals != self.arrivals else { return }
        self.arrivals = arrivals
        silent = 0
        doubted = true
    }
}
