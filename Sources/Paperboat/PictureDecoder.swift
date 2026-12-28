import AppKit
import ImageIO

/// Decodes the pictures of the window list (the windows' previews, the apps'
/// icons) away from the main thread. `NSImage(data:)` only reads the header:
/// the pixels are decoded by the first frame that draws them, on the main
/// thread, and a list of thirty windows gets thirty previews at once.
///
/// One at a time, in the order they came, so that a picture never takes the
/// place of a newer one.
final class PictureDecoder {
    private let queue = DispatchQueue(label: "paperboat.pictures", qos: .userInitiated)

    /// `done` runs on the main queue with a picture for each of `files`, nil
    /// for one that cannot be read. Whoever asked checks there whether the
    /// answer is still wanted.
    func decode(_ files: [Data], done: @escaping ([NSImage?]) -> Void) {
        queue.async {
            let images = files.map { data in autoreleasepool { Self.image(data) } }
            DispatchQueue.main.async { done(images) }
        }
    }

    private static func image(_ data: Data) -> NSImage? {
        let options = [kCGImageSourceShouldCache: true, kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, options) else { return nil }
        // One point per pixel, as `NSImage(data:)` makes of what the host sends.
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }
}
