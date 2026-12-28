import AppKit
import PaperboatClientKit
import PaperboatKit

/// A small bar on the outside of a fetched window, for the two things one
/// does with such a window that are not the remote app's business: send it
/// back, and fetch another.
///
/// There is one bar. It belongs to the fetched window that has the keyboard,
/// sits just outside its top left corner and moves with it. It is outside
/// because everything inside the window is the remote app's picture. While
/// the window waits for a lost connection the bar says so, and its first
/// button closes the window here instead.
final class HandleBar: NSObject {
    /// Where the bar is, tried in this order.
    enum Placement: String {
        /// Outside, above the top left corner.
        case above
        /// Outside, below the bottom left corner: no room above.
        case below
        /// The window fills the screen's height. The bar is then inside, at
        /// the middle of the top edge, and only while the pointer is pushed
        /// against that edge, so it never covers the remote app's own title
        /// bar unasked.
        case inside
    }

    private let panel: NSPanel
    private let content = NSVisualEffectView()
    private(set) weak var window: MirrorWindow?
    private(set) var placement = Placement.above
    private var hideTimer: Timer?
    private var stack = NSStackView()
    private let back: NSButton = HandleBar.button(title: "", symbol: HandleBar.backSymbol, help: "")
    private let status = NSTextField(labelWithString: L("正在重新连接…", "Reconnecting…"))
    private let statusDivider = NSBox()
    private(set) var isWaiting = false

    var onSendBack: ((UInt32) -> Void)?
    var onList: (() -> Void)?

    private static let height: CGFloat = 26
    private static let gap: CGFloat = 5
    /// Pushing the pointer this close to the top edge brings the bar up when
    /// it is inside the window.
    private static let revealBand: CGFloat = 3

    override init() {
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: true)
        super.init()
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.isExcludedFromWindowsMenu = true
        panel.collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]

        content.material = .popover
        content.blendingMode = .behindWindow
        content.state = .active
        content.wantsLayer = true
        content.layer?.cornerRadius = Self.height / 2
        content.layer?.cornerCurve = .continuous
        content.layer?.masksToBounds = true

        back.target = self
        back.action = #selector(sendBack)
        let list = Self.button(title: "", symbol: "macwindow.on.rectangle", help: L("对方 Mac 的窗口…", "Window List…"))
        list.target = self
        list.action = #selector(showList)
        let divider = NSBox()
        divider.boxType = .separator
        statusDivider.boxType = .separator
        status.font = .systemFont(ofSize: 12, weight: .medium)
        status.textColor = .secondaryLabelColor

        // A hidden view takes no room in the stack.
        stack = NSStackView(views: [status, statusDivider, back, divider, list])
        stack.orientation = .horizontal
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            divider.heightAnchor.constraint(equalToConstant: 14),
            statusDivider.heightAnchor.constraint(equalToConstant: 14),
        ])
        content.addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                               owner: self, userInfo: nil))
        panel.contentView = content
        word()
    }

    private static let backSymbol = "arrow.uturn.backward"

    /// What the bar says and offers now, and its width for that.
    private func word() {
        status.isHidden = !isWaiting
        statusDivider.isHidden = !isWaiting
        let help = isWaiting
            ? L("关闭这个正在等待的窗口；它在对方 Mac 上仍保持打开", "Close this waiting window. It stays open on the other Mac.")
            : L("把这个窗口放回对方 Mac，窗口不会关闭", "Put this window back on the other Mac. It stays open.")
        back.title = isWaiting ? L("关闭", "Close") : L("送回", "Send Back")
        back.image = NSImage(systemSymbolName: isWaiting ? "xmark" : Self.backSymbol, accessibilityDescription: help)
        back.imagePosition = .imageLeading
        back.toolTip = help
        back.setAccessibilityLabel(help)
        let size = stack.fittingSize
        panel.setContentSize(NSSize(width: ceil(size.width), height: Self.height))
    }

    private static func button(title: String, symbol: String, help: String) -> NSButton {
        let button = NSButton(title: title, target: nil, action: nil)
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: help)
        button.imagePosition = title.isEmpty ? .imageOnly : .imageLeading
        button.isBordered = false
        button.font = .systemFont(ofSize: 12, weight: .medium)
        button.contentTintColor = .labelColor
        button.toolTip = help
        button.setAccessibilityLabel(help)
        return button
    }

    /// Attaches the bar to `window`, or takes it away with nil.
    func follow(_ window: MirrorWindow?) {
        // Before it is placed: the two states differ in width.
        let waiting = window?.isWaiting ?? false
        if waiting != isWaiting {
            isWaiting = waiting
            word()
            if window === self.window { reposition() }
        }
        guard window !== self.window || (window != nil && !panel.isVisible) else { return }
        hideTimer?.invalidate()
        panel.parent?.removeChildWindow(panel)
        self.window = window
        guard let window else {
            panel.orderOut(nil)
            return
        }
        place()
        // A child window is kept just above its parent and moves with it.
        window.addChildWindow(panel, ordered: .above)
    }

    /// The window changed size or place.
    func reposition() {
        guard window != nil, panel.parent != nil else { return }
        place()
    }

    private func place() {
        guard let window else { return }
        let size = panel.frame.size
        let area = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? window.frame
        let frame = window.frame
        // A little in from the edge: the window's corner is round.
        let left = min(frame.minX + 10, frame.maxX - size.width)
        var origin: CGPoint
        if frame.maxY + Self.gap + size.height <= area.maxY {
            placement = .above
            origin = CGPoint(x: left, y: frame.maxY + Self.gap)
        } else if frame.minY - Self.gap - size.height >= area.minY {
            placement = .below
            origin = CGPoint(x: left, y: frame.minY - Self.gap - size.height)
        } else {
            placement = .inside
            origin = CGPoint(x: frame.midX - size.width / 2, y: frame.maxY - size.height - 4)
        }
        origin.x = min(max(origin.x, area.minX + 4), area.maxX - size.width - 4)
        panel.setFrameOrigin(origin)
        setShown(placement != .inside)
    }

    private func setShown(_ shown: Bool) {
        panel.alphaValue = shown ? 1 : 0
        // Hidden, it must not be in the way of the window under it.
        panel.ignoresMouseEvents = !shown
    }

    /// The pointer moved in the bar's window, `fromTop` points below its top
    /// edge. Only matters while the bar is inside the window.
    func pointerMoved(fromTop: CGFloat) {
        guard placement == .inside, window != nil else { return }
        if fromTop <= Self.revealBand {
            hideTimer?.invalidate()
            setShown(true)
        } else if panel.alphaValue > 0, fromTop > Self.height + 12 {
            hideSoon()
        }
    }

    private func hideSoon() {
        hideTimer?.invalidate()
        hideTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: false) { [weak self] _ in
            guard let self, self.placement == .inside else { return }
            self.setShown(false)
        }
    }

    @objc(mouseEntered:) func mouseEntered(with event: NSEvent) {
        hideTimer?.invalidate()
    }

    @objc(mouseExited:) func mouseExited(with event: NSEvent) {
        if placement == .inside { hideSoon() }
    }

    @objc private func sendBack() {
        if let window { onSendBack?(window.remoteID) }
    }

    @objc private func showList() {
        onList?()
    }

    // MARK: Inspection (for tests)

    var windowNumber: Int { panel.windowNumber }

    /// The bar's own window while it shows.
    var shownPanel: NSWindow? { shownFrame != nil ? panel : nil }

    /// Where the bar is on the screen while it shows, nil while it does not.
    var shownFrame: CGRect? {
        window != nil && panel.isVisible && panel.alphaValue > 0 ? panel.frame : nil
    }

    var state: [String: Any] {
        [
            "window": window.map { Int($0.remoteID) } ?? 0,
            "placement": placement.rawValue,
            "shown": window != nil && panel.isVisible && panel.alphaValue > 0,
            "waiting": isWaiting,
            "frame": [panel.frame.minX, panel.frame.minY, panel.frame.width, panel.frame.height],
        ]
    }

    /// For tests: what a click on the bar's first button does.
    func performSendBack() { sendBack() }
}
