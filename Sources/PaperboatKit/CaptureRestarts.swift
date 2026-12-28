/// How often, and after what pauses, the stream of a stage that ended by
/// itself is opened again. The pauses grow: what ended it (the system's
/// capture service starting anew, the displays being arranged) is usually
/// over at once, and if it is not, asking faster does not help.
public struct CaptureRestarts {
    public static let pauses = [0.2, 0.5, 1.0, 2.0, 4.0]
    /// After a stream has run this long, the next end is a new matter and
    /// has all its tries.
    public static let sound = 30.0

    private var tries = 0

    public init() {}

    /// The pause before the next try, or nil when there is none left.
    /// `ran`: how many seconds the stream ran that ended; 0 for one that
    /// could not be opened.
    public mutating func pause(ran: Double) -> Double? {
        if ran >= Self.sound { tries = 0 }
        guard tries < Self.pauses.count else { return nil }
        defer { tries += 1 }
        return Self.pauses[tries]
    }
}
