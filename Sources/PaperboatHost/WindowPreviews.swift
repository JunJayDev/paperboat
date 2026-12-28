import AppKit
import PaperboatKit
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// Small pictures of windows, for a client whose list shows what each window
/// looks like. A phone's list has room for little text, and several windows
/// of one app are told apart at a glance by their pictures, not their titles.
final class WindowPreviews {
    private let lock = NSLock()
    /// A round is under way; another request in the meantime is dropped.
    private var busy = false
    /// The windows of the round that have no picture yet, the next one last,
    /// how many are being taken, and how one is.
    private var waiting: [SCWindow] = []
    private var underWay = 0
    private var take: ((SCWindow) -> Void)?
    /// No picture is begun before this time (`giveWay`).
    private var pausedUntil = -Double.infinity

    /// Pictures asked of the system at the same time. Twenty and more at once
    /// keep it busy for as long as they take, and the pictures of a stage come
    /// from the same service.
    private static let atOnce = 4
    /// About as long as opening the first window takes.
    private static let pause = 2.0

    /// Any queue. A stage is being made, for a window picked from the list:
    /// what is left of the round waits until that is through.
    func giveWay() {
        lock.lock()
        pausedUntil = uptime() + Self.pause
        lock.unlock()
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.pause + 0.05) { self.go() }
    }

    /// Takes a picture of each window in `ids` that has one to give, at most
    /// `maxSide` pixels on the longer side. `each` runs on an arbitrary queue.
    func capture(_ ids: [CGWindowID], maxSide: Int, each: @escaping (WindowPreview) -> Void) {
        lock.lock()
        let already = busy
        busy = true
        lock.unlock()
        guard !already else { return }
        let side = Double(min(max(maxSide, 64), 1600))

        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { content, _ in
            // In the order of the list, whose first windows are in sight.
            let place = Dictionary(zip(ids, 0...), uniquingKeysWith: { first, _ in first })
            let windows = (content?.windows ?? [])
                .filter { place[$0.windowID] != nil && $0.frame.width >= 8 && $0.frame.height >= 8 }
                .sorted { place[$0.windowID, default: 0] > place[$1.windowID, default: 0] }
            self.lock.lock()
            self.waiting = windows
            self.take = { window in
                let factor = min(side / window.frame.width, side / window.frame.height, 2)
                let config = SCStreamConfiguration()
                config.width = max(2, Int(window.frame.width * factor))
                config.height = max(2, Int(window.frame.height * factor))
                config.showsCursor = false
                config.ignoreShadowsSingleWindow = true
                SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: window),
                                                 configuration: config) { image, _ in
                    if let image, let jpeg = Self.jpeg(image) {
                        each(WindowPreview(windowID: window.windowID, jpeg: jpeg, width: image.width, height: image.height))
                    }
                    self.lock.lock()
                    self.underWay -= 1
                    self.lock.unlock()
                    self.go()
                }
            }
            self.lock.unlock()
            self.go()
        }
    }

    /// Any queue. Begins as many pictures as may be under way now, or ends
    /// the round when there is nothing left of it.
    private func go() {
        lock.lock()
        guard let take else { return lock.unlock() }
        var next: [SCWindow] = []
        if uptime() >= pausedUntil {
            while underWay < Self.atOnce, let window = waiting.popLast() {
                underWay += 1
                next.append(window)
            }
        }
        if waiting.isEmpty, underWay == 0 {
            self.take = nil
            busy = false
        }
        lock.unlock()
        next.forEach(take)
    }

    private static func jpeg(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.6] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}
