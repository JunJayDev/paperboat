import Foundation

/// Extra passes over a picture that stands still. The encoder spends its
/// budget on motion first; once the stage is still, further passes over the
/// same picture bring it up to full sharpness. At a high bit rate a few are
/// enough, at a low one text is still soft after those, so they go on until
/// they bring nothing worth having: the encoder returns next to nothing for
/// a picture it has nothing to add to.
public struct Refinement {
    /// Passes over one picture at most: a picture the encoder never finishes
    /// (noise, say) must come to rest too.
    public static let most = 24
    /// Passes in any case. The encoder may return little for the first ones,
    /// before it settles on a finer quantizer.
    public static let least = 4

    private var passes = Refinement.most
    /// Passes in a row that brought next to nothing.
    private var idle = 0

    public init() {}

    /// Whether the picture is worth another pass.
    public var wanted: Bool {
        passes < Self.least || (passes < Self.most && idle < 2)
    }

    /// A picture that has not been sent yet goes to the encoder.
    public mutating func newPicture() {
        passes = 0
        idle = 0
    }

    /// Another pass goes to the encoder.
    public mutating func pass() { passes += 1 }

    /// What that pass came to. One the encoder left out to keep to its rate
    /// has no size and says nothing.
    public mutating func passed(bytes: Int, pixels: Int) {
        idle = bytes < max(1000, pixels / 2000) ? idle + 1 : 0
    }
}
