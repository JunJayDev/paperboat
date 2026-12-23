import AppKit
import PaperboatKit
import ScreenCaptureKit

/// Small still pictures of a window, or of this Mac's own main display, for
/// one device, one at a time and only when asked
/// (`ClientMessage.screenPicture`): what the Apple Watch shows. A picture is
/// the part asked for, as sharp as the Mac has it, in as few bytes as asked
/// for. A window is shown wherever it is: behind others, on another desktop,
/// on a stage.
final class ScreenPictures {
    private let queue = DispatchQueue(label: "paperboat.screen-pictures", qos: .userInitiated)
    // On the queue.
    private var busy = false
    /// Asked for while one was being taken: only the latest is.
    private var next: (request: ScreenPictureRequest, answer: (ScreenPicture) -> Void)?
    /// What can be captured, found anew every few seconds: that takes longer
    /// than the picture.
    private var content: (content: SCShareableContent, found: Double)?

    /// Any queue. `answer` is called once, on some queue, unless a later
    /// request takes this one's place first.
    func take(_ request: ScreenPictureRequest, answer: @escaping (ScreenPicture) -> Void) {
        queue.async {
            guard !self.busy else { return self.next = (request, answer) }
            self.start(request, answer)
        }
    }

    private func start(_ request: ScreenPictureRequest, _ answer: @escaping (ScreenPicture) -> Void) {
        busy = true
        let done: (ScreenPicture) -> Void = { picture in
            answer(picture)
            self.queue.async {
                self.busy = false
                guard let next = self.next else { return }
                self.next = nil
                self.start(next.request, next.answer)
            }
        }
        guard let area = request.area.kept else { return done(ScreenPicture(id: request.id, state: .failed)) }
        if let id = request.window { window(id, area, request, done) } else { display(area, request, done) }
    }

    private func display(_ area: PictureArea, _ request: ScreenPictureRequest, _ done: @escaping (ScreenPicture) -> Void) {
        guard let id = Self.ownDisplay() else { return done(ScreenPicture(id: request.id, state: .failed)) }
        guard CGDisplayIsAsleep(id) == 0 else { return done(ScreenPicture(id: request.id, state: .asleep)) }
        find({ $0.displays.first { $0.displayID == id } }) { display in
            guard let display else {
                Log.error("screen: no picture of display \(id)")
                return done(ScreenPicture(id: request.id, state: .failed))
            }
            let configuration = SCStreamConfiguration()
            configuration.showsCursor = true
            self.capture(SCContentFilter(display: display, excludingWindows: []), configuration, area, request) {
                Self.windows(on: CGDisplayBounds(id))
            } done: { done($0) }
        }
    }

    private func window(_ id: CGWindowID, _ area: PictureArea, _ request: ScreenPictureRequest,
                        _ done: @escaping (ScreenPicture) -> Void) {
        guard let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[CFString: Any]])?.first,
              info[kCGWindowLayer] as? Int == 0,
              let frame = (info[kCGWindowBounds] as? [String: Any]).flatMap({ CGRect(dictionaryRepresentation: $0 as CFDictionary) }) else {
            return done(ScreenPicture(id: request.id, state: .gone))
        }
        // One found before its window changed size would come out stretched.
        find({ $0.windows.first { $0.windowID == id && $0.frame.size == frame.size } }) { window in
            guard let window else { return done(ScreenPicture(id: request.id, state: .failed)) }
            let configuration = SCStreamConfiguration()
            configuration.showsCursor = false
            configuration.ignoreShadowsSingleWindow = true
            self.capture(SCContentFilter(desktopIndependentWindow: window), configuration, area, request) { [] } done: { picture in
                // Nothing to see of it, and the displays are off: that is why.
                let asleep = picture.state == .failed && CGDisplayIsAsleep(CGMainDisplayID()) != 0
                done(asleep ? ScreenPicture(id: request.id, state: .asleep) : picture)
            }
        }
    }

    /// What `pick` finds in what can be captured, looked up again when that
    /// is old or has it not. `then` is called on the queue.
    private func find<Found>(_ pick: @escaping (SCShareableContent) -> Found?, then: @escaping (Found?) -> Void) {
        if let content, uptime() - content.found < 5, let found = pick(content.content) { return then(found) }
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { content, error in
            self.queue.async {
                guard let content else {
                    Log.error("screen: nothing to take pictures of: \(String(describing: error))")
                    return then(nil)
                }
                self.content = (content, uptime())
                then(pick(content))
            }
        }
    }

    private func capture(_ filter: SCContentFilter, _ configuration: SCStreamConfiguration, _ area: PictureArea,
                         _ request: ScreenPictureRequest, windows: @escaping () -> [PictureArea], done: @escaping (ScreenPicture) -> Void) {
        let bounds = filter.contentRect.size
        let scale = CGFloat(filter.pointPixelScale)
        let part = CGRect(x: area.x * bounds.width, y: area.y * bounds.height,
                          width: area.width * bounds.width, height: area.height * bounds.height)
        let own = CGSize(width: part.width * scale, height: part.height * scale)
        let wanted = request.pixels(for: own)
        // Twice as large as wanted where the Mac has it, and made smaller
        // here: the capture's own reduction breaks thin text.
        let factor = min(2, own.width / CGFloat(wanted.width))
        configuration.sourceRect = part
        configuration.width = Int(CGFloat(wanted.width) * factor)
        configuration.height = Int(CGFloat(wanted.height) * factor)
        configuration.captureResolution = .best
        SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration) { image, error in
            guard let image else {
                Log.error("screen: no picture\(request.window.map { " of window \($0)" } ?? ""): \(String(describing: error))")
                self.queue.async { self.content = nil }
                return done(ScreenPicture(id: request.id, state: .failed))
            }
            done(ScreenPicture.answer(request, with: image, of: area, aspect: bounds.width / max(bounds.height, 1), windows: windows()))
        }
    }

    /// The main display, unless it is one of Paperboat's: then the first of
    /// the Mac's own. A Mac with none of its own shows the main one.
    private static func ownDisplay() -> CGDirectDisplayID? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        CGGetActiveDisplayList(16, &ids, &count)
        let active = ids.prefix(Int(count)).filter { CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay }
        let paperboat = Stage.paperboatDisplays()
        // The active list has the main display first.
        return active.first { !paperboat.contains($0) } ?? active.first
    }

    /// The ordinary windows on that display, front one first, for a tap to
    /// come closer to one. Only where they are: no names.
    private static func windows(on bounds: CGRect) -> [PictureArea] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[CFString: Any]] ?? []
        return list.lazy.compactMap { info -> PictureArea? in
            guard info[kCGWindowLayer] as? Int == 0, info[kCGWindowAlpha] as? Double ?? 1 > 0.05,
                  let frame = (info[kCGWindowBounds] as? [String: Any]).flatMap({ CGRect(dictionaryRepresentation: $0 as CFDictionary) }),
                  frame.width >= 100, frame.height >= 60 else { return nil }
            return PictureArea(frame, on: bounds)
        }.prefix(24).map { $0 }
    }
}
