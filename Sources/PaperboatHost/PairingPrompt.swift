import AppKit
import PaperboatKit

/// What the host shows when another device wants to pair: the number to type
/// there, or, for a device from before that could be, the question whether the
/// numbers are the same.
///
/// A window of its own, not a modal alert. A modal loop started from the main
/// queue keeps that queue from running anything else for as long as it is up,
/// and the host does all its networking there: the session in progress would
/// stall, and the question could not be taken down when the other Mac gives
/// up.
///
/// It floats in front of everything without taking the keyboard, so a key
/// meant for whatever the user was typing into cannot answer it.
final class PairingPrompt: NSObject, NSWindowDelegate {
    private let panel: NSPanel
    private var decide: ((Bool) -> Void)?

    /// `typed`: the number is typed on the other device, so there is nothing
    /// to allow here.
    init(clientName: String, code: String, typed: Bool, decide: @escaping (Bool) -> Void) {
        self.decide = decide
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 300),
                        styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()
        panel.title = "Paperboat Host"
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.delegate = self

        let title = NSTextField(wrappingLabelWithString: L("\(clientName) 想和这台 Mac 配对", "\(clientName) wants to pair with this Mac"))
        title.font = .boldSystemFont(ofSize: 14)
        title.alignment = .center
        let detail = NSTextField(wrappingLabelWithString: typed
            ? L("请在该设备上输入这个数字。", "Enter this number on that device.")
            : L("只有两台 Mac 上显示的数字相同时，才点允许。配对后，那台 Mac 可以看到并操作这台 Mac 上的窗口。", "Click Allow only if both Macs show the same number. Once paired, that Mac can see and control the windows on this Mac."))
        detail.font = .systemFont(ofSize: 12)
        detail.textColor = .secondaryLabelColor
        detail.alignment = .center
        let number = NSTextField(labelWithString: PairingCode.display(code))
        number.font = .monospacedDigitSystemFont(ofSize: 40, weight: .semibold)

        let refuse = NSButton(title: L("拒绝", "Don't Allow"), target: self, action: #selector(refuse))
        refuse.keyEquivalent = "\u{1b}"
        let allow = NSButton(title: L("允许", "Allow"), target: self, action: #selector(allow))
        for button in [refuse, allow] {
            button.controlSize = .large
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: 110).isActive = true
        }
        let buttons = NSStackView(views: typed ? [refuse] : [refuse, allow])
        buttons.spacing = 12

        let stack = NSStackView(views: [title, detail, number, buttons])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 10
        stack.setCustomSpacing(16, after: detail)
        stack.setCustomSpacing(20, after: number)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        let width: CGFloat = 320, margin: CGFloat = 28
        NSLayoutConstraint.activate([
            title.widthAnchor.constraint(equalToConstant: width),
            detail.widthAnchor.constraint(equalToConstant: width),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: margin),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -margin),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 24),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -22),
        ])
        panel.contentView = content
        let size = stack.fittingSize
        panel.setContentSize(NSSize(width: size.width + 2 * margin, height: size.height + 46))
    }

    func show() {
        panel.center()
        panel.orderFrontRegardless()
    }

    /// For tests: a picture of the question.
    func shot(to url: URL, completion: @escaping @Sendable (Bool) -> Void) {
        WindowShot.write(panel, to: url, completion: completion)
    }

    /// The user's answer. Only the first one counts.
    func choose(_ allow: Bool) {
        guard let decide else { return }
        self.decide = nil
        panel.close()
        decide(allow)
    }

    /// Takes the question down unanswered.
    func close() {
        decide = nil
        panel.close()
    }

    @objc private func allow() { choose(true) }
    @objc private func refuse() { choose(false) }

    /// The window's own close button is a no.
    func windowWillClose(_ notification: Notification) {
        choose(false)
    }
}
