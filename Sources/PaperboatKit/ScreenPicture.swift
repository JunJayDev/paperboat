import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Small still pictures of a window on the Mac, or of its own display, asked
// for one at a time: for a screen too small, or a link too narrow, for a
// stage's video. The Apple Watch app shows them (through the iPhone app).
// Each request names the part it wants and how many pixels and bytes it can
// take, so a closer look is as sharp as the window itself. A client sends
// `ClientMessage.screenPicture` only to a host whose
// `Welcome.screenPictures` is true; looking changes nothing on the Mac.

/// A part of a window or a display, in shares of its width and height from
/// the top left.
public struct PictureArea: Codable, Equatable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public static let whole = PictureArea(x: 0, y: 0, width: 1, height: 1)

    /// The area as a host takes it: on the display, and no smaller than a
    /// hundredth of it; nil when it is no area at all.
    public var kept: PictureArea? {
        guard [x, y, width, height].allSatisfy(\.isFinite), width > 0, height > 0 else { return nil }
        let w = min(max(width, 0.01), 1), h = min(max(height, 0.01), 1)
        return PictureArea(x: min(max(x, 0), 1 - w), y: min(max(y, 0), 1 - h), width: w, height: h)
    }

    /// The part of `frame` (a window, in the display's coordinates) on the
    /// display `bounds`; nil when none of it is.
    public init?(_ frame: CGRect, on bounds: CGRect) {
        let part = frame.intersection(bounds)
        guard bounds.width > 0, bounds.height > 0, !part.isNull, part.width >= 1, part.height >= 1 else { return nil }
        self.init(x: (part.minX - bounds.minX) / bounds.width, y: (part.minY - bounds.minY) / bounds.height,
                  width: part.width / bounds.width, height: part.height / bounds.height)
    }
}

public struct ScreenPictureRequest: Codable, Equatable {
    /// Chosen by the client; the answer carries it.
    public var id: UInt32
    /// The window to show, by `WindowInfo.id`, wherever it is and whatever
    /// covers it; nil: the display.
    public var window: UInt32?
    public var area: PictureArea
    /// At most this many pixels; the picture keeps the area's shape.
    public var width: Int
    public var height: Int
    /// At most this many bytes.
    public var bytes: Int
    /// `ScreenPicture.mark` of the picture of this area the client has: if
    /// nothing changed since, the answer has no picture.
    public var have: String?

    public init(id: UInt32, window: UInt32? = nil, area: PictureArea, width: Int, height: Int, bytes: Int, have: String? = nil) {
        self.id = id
        self.window = window
        self.area = area
        self.width = width
        self.height = height
        self.bytes = bytes
        self.have = have
    }

    /// The largest picture a host makes for one request: this is for small
    /// screens, not another way to stream a display.
    public static let mostPixels = 1024
    public static let mostBytes = 256 * 1024

    /// The size of the picture for an area `size` pixels large on the
    /// display: within what was asked for, never enlarged.
    public func pixels(for size: CGSize) -> (width: Int, height: Int) {
        let w = Double(min(max(width, 16), Self.mostPixels)), h = Double(min(max(height, 16), Self.mostPixels))
        guard size.width >= 1, size.height >= 1 else { return (Int(w), Int(h)) }
        let factor = min(w / size.width, h / size.height, 1)
        return (max(2, Int((size.width * factor).rounded())), max(2, Int((size.height * factor).rounded())))
    }
}

public struct ScreenPicture: Codable, Equatable {
    public enum State: String, Codable {
        /// `data` is the picture.
        case picture
        /// Nothing changed since the one the client has.
        case same
        /// The display is off: there is nothing to see until it wakes.
        case asleep
        /// The window asked for is closed.
        case gone
        /// The host could not take one.
        case failed
    }

    public var id: UInt32
    public var state: State
    /// HEIC.
    public var data: Data?
    /// Names what the picture shows, for `ScreenPictureRequest.have`.
    public var mark: String?
    /// The part of the window or display it shows.
    public var area: PictureArea?
    /// The whole window's or display's width over its height.
    public var aspect: Double?
    /// Where the windows on the display are, front one first; none in a
    /// window's picture.
    public var windows: [PictureArea]?

    public init(id: UInt32, state: State, data: Data? = nil, mark: String? = nil, area: PictureArea? = nil,
                aspect: Double? = nil, windows: [PictureArea]? = nil) {
        self.id = id
        self.state = state
        self.data = data
        self.mark = mark
        self.area = area
        self.aspect = aspect
        self.windows = windows
    }

    /// The answer to `request` with `image`, a picture of `area` at least as
    /// large as asked for: made small enough, or `same` when the client has it.
    public static func answer(_ request: ScreenPictureRequest, with image: CGImage, of area: PictureArea,
                              aspect: Double, windows: [PictureArea]) -> ScreenPicture {
        let size = request.pixels(for: CGSize(width: image.width, height: image.height))
        guard let small = scaled(image, to: size), let pixels = small.dataProvider?.data as Data? else {
            return ScreenPicture(id: request.id, state: .failed)
        }
        let mark = SHA256.hash(data: pixels).prefix(8).map { String(format: "%02x", $0) }.joined()
        var answer = ScreenPicture(id: request.id, state: .same, mark: mark, area: area, aspect: aspect, windows: windows)
        guard mark != request.have else { return answer }
        guard let data = heic(small, within: min(max(request.bytes, 1024), ScreenPictureRequest.mostBytes)) else {
            return ScreenPicture(id: request.id, state: .failed)
        }
        answer.state = .picture
        answer.data = data
        return answer
    }

    /// Made smaller with every pixel counted: text a display draws thin
    /// would come out broken otherwise.
    private static func scaled(_ image: CGImage, to size: (width: Int, height: Int)) -> CGImage? {
        guard let context = CGContext(data: nil, width: size.width, height: size.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: size.width, height: size.height))
        return context.makeImage()
    }

    /// The best quality that fits in `bytes`.
    private static func heic(_ image: CGImage, within bytes: Int) -> Data? {
        for quality in [0.62, 0.45, 0.3, 0.18, 0.08] {
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, UTType.heic.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { return nil }
            if data.length <= bytes { return data as Data }
        }
        return nil
    }
}
