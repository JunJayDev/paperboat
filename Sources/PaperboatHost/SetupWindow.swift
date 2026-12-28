import AppKit
import PaperboatKit
import SwiftUI

/// What the setup window needs from the system and keeps between launches.
/// The real one asks macOS; `MadeUpSetup` reads made-up facts from a file and
/// only logs what it would do, so every state can be looked at without
/// changing a real permission.
protocol SetupSystem: AnyObject {
    /// The permissions and the login item as they are now. Main queue.
    func check(_ completion: @escaping (HostSetup.Facts) -> Void)
    func ask(_ permission: HostSetup.Permission)
    func openSettings(_ permission: HostSetup.Permission)
    func setLoginItem(_ on: Bool)
    /// Built-in Tailscale; nil where it is not offered.
    var tailscale: BuiltInTailscale.Card? { get }
    func perform(_ action: TailscaleCard.Action)
    /// Opens a link: Paperboat's download, for the other Mac, or its FAQ.
    func openLink(_ url: URL)
    /// Quits, and opens the app again once it is gone.
    func relaunch()
    /// What this Mac is called in the other Mac's list, and its address.
    var computerName: String { get }
    var localHostName: String? { get }
    var record: HostSetup.Record { get set }
    /// Set before quitting to open again; read and cleared at launch.
    var reopening: Bool { get set }
    /// A host from before the setup window has run here.
    var earlierHost: Bool { get }
    /// What the window shows now, for tests. Nothing for the real system.
    func report(_ state: [String: Any])
}

/// Paperboat Host's first-use checklist: the two permissions, starting at
/// login, and what to do on the other Mac.
///
/// An ordinary window, not a modal one: the host's networking runs on the
/// main queue (see `PairingPrompt`). While it is open it checks the facts
/// again every second, so a switch flipped in System Settings shows at once.
final class SetupWindow: NSObject, NSWindowDelegate {
    private let system: SetupSystem
    private let model: SetupModel
    private var window: NSWindow?
    private var timer: Timer?
    private var checking = false
    /// Tests look at the window without it taking the keyboard.
    private let quiet: Bool
    /// The window's top edge stays put when its content grows or shrinks.
    private var top: CGFloat?

    init(system: SetupSystem, quiet: Bool = false) {
        self.system = system
        self.quiet = quiet
        model = SetupModel(computerName: system.computerName, localHostName: system.localHostName)
        super.init()
        model.onAction = { [weak self] action in self?.perform(action) }
        model.onLoginItem = { [weak self] on in
            guard let self else { return }
            self.system.setLoginItem(on)
            self.recheck()
        }
        model.onTailscale = { [weak self] action in self?.perform(action) }
        model.onDone = { [weak self] in
            Log.info("setup: done")
            self?.window?.close()
        }
        model.onOpenLink = { [weak self] url in
            Log.info("setup: open \(url.absoluteString)")
            self?.system.openLink(url)
        }
    }

    func showListenerStatus(_ issue: String?) {
        if model.listenerIssue != issue { model.listenerIssue = issue }
    }

    var isVisible: Bool { window?.isVisible == true }

    /// At launch: comes up when something is missing, the first time, and
    /// after quitting to open again; otherwise stays away.
    func launch() {
        let reopening = system.reopening
        system.reopening = false
        system.check { [weak self] facts in
            guard let self else { return }
            let decision = HostSetup.atLaunch(ready: facts.ready, record: self.system.record,
                                              earlierHost: self.system.earlierHost, reopening: reopening)
            self.system.record = decision.record
            Log.info("setup: \(decision.show ? "shown" : "not shown") at launch (ready \(facts.ready), record \(decision.record.rawValue), reopening \(reopening))")
            if decision.show {
                self.present(facts)
            } else {
                self.report()
            }
        }
    }

    /// From the menu.
    func show() {
        if let window, window.isVisible {
            bringForward(window)
            return
        }
        system.check { [weak self] facts in self?.present(facts) }
    }

    private func present(_ facts: HostSetup.Facts) {
        update(facts)
        let window = self.window ?? makeWindow()
        self.window = window
        if top == nil {
            window.center()
        }
        bringForward(window)
        top = window.frame.maxY
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.recheck() }
        report()
    }

    private func bringForward(_ window: NSWindow) {
        // In front even when macOS does not let a helper started in the
        // background take the keyboard (it then stays behind other windows,
        // and the Mac seems to say nothing).
        window.orderFrontRegardless()
        if !quiet {
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
        }
    }

    private func makeWindow() -> NSWindow {
        let controller = NSHostingController(rootView: SetupView(model: model))
        controller.sizingOptions = [.preferredContentSize]
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .fullSizeContentView]
        window.title = L("设置 Paperboat Host", "Set Up Paperboat Host")
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.delegate = self
        return window
    }

    private func recheck() {
        guard !checking else { return }
        checking = true
        system.check { [weak self] facts in
            guard let self else { return }
            self.checking = false
            guard self.isVisible else { return }
            self.update(facts)
            self.report()
        }
    }

    private func update(_ facts: HostSetup.Facts) {
        if facts != model.facts {
            Log.info("setup: screen recording \(facts.screenRecording.rawValue), accessibility \(facts.accessibility.rawValue), login item \(facts.startsAtLogin ? "on" : "off")")
        }
        model.facts = facts
        let tailscale = system.tailscale
        if tailscale != model.tailscale { model.tailscale = tailscale }
        // Granted, or waiting to be reopened: nothing left to wait for.
        model.waiting = model.waiting.filter { facts.grant($0) == .missing }
        let record = HostSetup.recordWhileShown(ready: facts.ready, record: system.record)
        if record != system.record {
            Log.info("setup: record \(record.rawValue)")
            system.record = record
        }
    }

    /// What a button does; also what a test's command does.
    func perform(_ action: HostSetup.Action) {
        Log.info("setup: \(action)")
        switch action {
        case .ask(let permission):
            system.ask(permission)
            // The system's question may never come (see `askPatience`):
            // wait a little for the permission, then offer System Settings.
            model.waiting.insert(permission)
            DispatchQueue.main.asyncAfter(deadline: .now() + HostSetup.askPatience) { [weak self] in
                guard let self else { return }
                self.model.waiting.remove(permission)
                self.report()
            }
        case .openSettings(let permission):
            system.openSettings(permission)
        case .relaunch:
            system.reopening = true
            system.relaunch()
            return
        }
        recheck()
    }

    func setLoginItem(_ on: Bool) { model.onLoginItem?(on) }

    func perform(_ action: TailscaleCard.Action) {
        Log.info("setup: tailscale \(action)")
        system.perform(action)
        recheck()
    }

    func close() { window?.close() }

    /// For tests: what the Done button, the download link and the "?" do.
    func pressDone() { model.onDone?() }
    func pressLink() { model.onOpenLink?(PaperboatLinks.download) }
    func toggleHelp() {
        model.showingHelp.toggle()
        report()
    }

    /// For tests: a picture of the window, when it is on screen, and of a
    /// popover open on it as `<name>-popover.png`.
    func shot(to url: URL) {
        guard let window, window.isVisible else { return Log.error("setup-test: no window to capture") }
        WindowShot.write(window, to: url)
        if let popover = NSApp.windows.first(where: { $0.isVisible && String(describing: type(of: $0)).contains("Popover") }) {
            let name = url.deletingPathExtension().lastPathComponent + "-popover.png"
            WindowShot.write(popover, to: url.deletingLastPathComponent().appendingPathComponent(name))
        }
    }

    private func report() {
        let facts = model.facts
        system.report([
            "shown": isVisible,
            "window": isVisible ? window?.windowNumber ?? 0 : 0,
            "ready": facts.ready,
            "loginItem": facts.startsAtLogin,
            "record": system.record.rawValue,
            "help": model.showingHelp,
            "tailscale": model.tailscale.map { "\($0.status)" } ?? "",
            "rows": HostSetup.rows(facts).map { row -> [String: Any] in
                ["permission": row.permission.rawValue, "grant": row.grant.rawValue, "asked": row.asked,
                 "action": row.action.map { "\($0)" } ?? "", "offersRelaunch": row.offersRelaunch, "next": row.isNext,
                 "shows": self.model.shows(row).rawValue]
            },
        ])
    }

    // MARK: NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        timer?.invalidate()
        timer = nil
        Log.info("setup: closed")
        DispatchQueue.main.async { self.report() }
    }

    func windowDidMove(_ notification: Notification) {
        top = window?.frame.maxY
    }

    func windowDidResize(_ notification: Notification) {
        guard let window, let top, abs(window.frame.maxY - top) > 0.5 else { return }
        window.setFrameOrigin(NSPoint(x: window.frame.minX, y: top - window.frame.height))
    }
}

final class SetupModel: ObservableObject {
    @Published var listenerIssue: String?
    var readyToShare: Bool { facts.ready && listenerIssue == nil }
    @Published var facts = HostSetup.Facts(screenRecording: .missing, accessibility: .missing)
    /// Permissions asked for in the last `HostSetup.askPatience` seconds:
    /// their row waits for the system before it offers System Settings.
    @Published var waiting: Set<HostSetup.Permission> = []
    @Published var showingHelp = false
    @Published var tailscale: BuiltInTailscale.Card?
    let computerName: String
    let localHostName: String?
    var onAction: ((HostSetup.Action) -> Void)?
    var onLoginItem: ((Bool) -> Void)?
    var onTailscale: ((TailscaleCard.Action) -> Void)?
    var onDone: (() -> Void)?
    var onOpenLink: ((URL) -> Void)?

    init(computerName: String, localHostName: String?) {
        self.computerName = computerName
        self.localHostName = localHostName
    }

    /// What a row's button area shows: for tests, and for the view.
    enum Shows: String {
        case allow, waiting, openSettings, reopen, allowed
    }

    func shows(_ row: HostSetup.Row) -> Shows {
        switch row.action {
        case nil: .allowed
        case .ask: .allow
        case .relaunch: .reopen
        case .openSettings: waiting.contains(row.permission) ? .waiting : .openSettings
        }
    }
}

/// Two steps, visible as such: the permissions, then the other Mac. One
/// card per permission with one button that becomes a green check; once
/// both are in place, this Mac's name, big, as the thing to choose there.
struct SetupView: View {
    @ObservedObject var model: SetupModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            header
            StepTrack(ready: model.facts.ready)
                .padding(.top, 22)
            Group {
                if model.facts.ready {
                    otherMac
                } else {
                    VStack(spacing: 12) {
                        ForEach(HostSetup.rows(model.facts), id: \.permission) { row in
                            PermissionCard(row: row, shows: model.shows(row)) { model.onAction?($0) }
                        }
                    }
                }
            }
            .padding(.top, 22)
            footer
                .padding(.top, 26)
        }
        .padding(.horizontal, 32)
        .padding(.top, 34)
        .padding(.bottom, 24)
        .frame(width: 620)
        .overlay(alignment: .topTrailing) {
            HelpButton(isPresented: $model.showingHelp) { help }
                .padding(.top, 12)
                .padding(.trailing, 14)
        }
        .windowGround()
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: model.facts)
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: model.waiting)
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: model.tailscale)
    }

    private var header: some View {
        VStack(spacing: 10) {
            AppIconView(side: 84)
                .overlay(alignment: .bottomTrailing) {
                    if model.readyToShare {
                        AppearingCheck(side: 26)
                            .background(Circle().fill(MacLook.ground).padding(-2))
                            .offset(x: 4, y: 2)
                    }
                }
            Text(model.readyToShare ? L("这台 Mac 已准备就绪", "This Mac Is Ready") : L("设置 Paperboat Host", "Set Up Paperboat Host"))
                .font(.system(size: 24, weight: .bold))
                .multilineTextAlignment(.center)
            Text(model.listenerIssue ?? (model.facts.ready
                 ? L("在另一台 Mac 上打开 Paperboat，然后选择下方显示的这台 Mac。", "Open Paperboat on the other Mac and choose this Mac below.")
                 : L("完成设置后，另一台 Mac 即可使用这台 Mac 上的窗口。", "After setup, another Mac can use the windows on this Mac.")))
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// The thing to choose on the other Mac, and a way to get Paperboat there.
    private var otherMac: some View {
        VStack(spacing: 14) {
            HStack(spacing: 16) {
                SymbolTile("desktopcomputer", side: 56)
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.computerName)
                        .font(.system(size: 22, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    if let address = model.localHostName {
                        Text(address)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(18)
            .cardSurface(highlighted: true)
            if let card = model.tailscale {
                TailscaleCard(card: card) { model.onTailscale?($0) }
            }
            Button {
                model.onOpenLink?(PaperboatLinks.download)
            } label: {
                Label(L("获取另一台 Mac 所需的 Paperboat", "Get Paperboat for your other Mac"), systemImage: "arrow.up.right")
                    .labelStyle(TrailingIconLabelStyle())
            }
            .buttonStyle(.plain)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(MacLook.accent)
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Toggle(isOn: Binding(get: { model.facts.startsAtLogin }, set: { model.onLoginItem?($0) })) {
                Text(L("登录时打开", "Open at Login"))
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .help(L("这台 Mac 重新启动后，自动打开 Paperboat Host。", "Automatically open Paperboat Host after this Mac restarts."))
            Spacer()
            if model.facts.ready {
                Button { model.onDone?() } label: {
                    Text(L("完成", "Done")).frame(minWidth: 72)
                }
                .buttonStyle(.prominent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .frame(minHeight: 32)
    }

    @ViewBuilder private var help: some View {
        if model.facts.ready {
            if let address = model.localHostName {
                HelpLine("magnifyingglass", L("如果这台 Mac 未出现在另一台 Mac 的列表中，请在另一台 Mac 上输入 \(address)。", "If this Mac does not appear in the list on the other Mac, enter \(address) there."))
            }
            HelpLine("number", L("当两台 Mac 显示相同的六位数字时，在这台 Mac 上点击“允许”即可配对。", "When both Macs show the same six-digit number, click Allow on this Mac to pair them."))
        } else {
            HelpLine("lock.shield", L("Paperboat Host 需要这两项权限：一项用于在另一台 Mac 上显示这台 Mac 的窗口，另一项用于让你操作这些窗口。", "Paperboat Host needs both permissions: one to display this Mac's windows on the other Mac, and one to let you work in them."))
            HelpLine("arrow.clockwise", L("“录屏与系统录音”权限仅在退出并重新打开 Paperboat Host 后才会生效。", "Screen & System Audio Recording takes effect only after you quit and reopen Paperboat Host."))
            HelpLine("gearshape", L("如果点击“允许”后 macOS 未弹出提示，请前往“系统设置”→“隐私与安全性”打开 Paperboat Host。", "If macOS does not show a prompt after clicking Allow, turn on Paperboat Host in System Settings → Privacy & Security."))
            HelpLine("minus.circle", L("如果“系统设置”中已打开 Paperboat Host，但此处仍提示缺少权限，可能是更新或移动 Paperboat 后列表中仍是旧条目。请在列表中选中 Paperboat Host，点按“−”移除，再返回此处点按“允许”。", "If Paperboat Host is already turned on in System Settings but still shows as missing, the entry may be outdated after updating or moving Paperboat. Select Paperboat Host in the list, click “−” to remove it, then return here and click “Allow”."))
        }
        HelpLine("network", L("macOS 还会询问是否允许 Paperboat Host 查找本地网络上的设备。请点击允许，否则这台 Mac 不会出现在另一台 Mac 的列表中。", "macOS will also ask whether Paperboat Host can find devices on the local network. Allow it so this Mac appears in the list on the other Mac."))
        Link(L("访问 Paperboat 支持页面", "Paperboat Support"), destination: PaperboatLinks.support)
            .foregroundStyle(MacLook.accent)
    }
}

/// The two steps, as two marks joined by a line: done (a check), now (the
/// number in teal), still to come (the number in grey).
private struct StepTrack: View {
    let ready: Bool

    var body: some View {
        HStack(spacing: 10) {
            mark(1, L("授予权限", "Grant Permissions"), done: ready, current: !ready)
            Capsule()
                .fill(ready ? AnyShapeStyle(MacLook.accent) : AnyShapeStyle(MacLook.hairline))
                .frame(width: 44, height: 2)
            mark(2, L("另一台 Mac", "Other Mac"), done: false, current: ready)
        }
        .fixedSize()
    }

    private func mark(_ number: Int, _ title: String, done: Bool, current: Bool) -> some View {
        HStack(spacing: 7) {
            ZStack {
                Circle()
                    .fill(done || current ? AnyShapeStyle(MacLook.accent) : AnyShapeStyle(Color.clear))
                Circle()
                    .strokeBorder(done || current ? Color.clear : Color.secondary.opacity(0.5), lineWidth: 1.5)
                if done {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(MacLook.ground)
                } else {
                    Text("\(number)")
                        .font(.system(size: 11, weight: .bold).monospacedDigit())
                        .foregroundStyle(current ? AnyShapeStyle(MacLook.ground) : AnyShapeStyle(.secondary))
                }
            }
            .frame(width: 20, height: 20)
            Text(title)
                .font(.system(size: 13, weight: current ? .semibold : .regular))
                .foregroundStyle(current ? .primary : .secondary)
        }
    }
}

/// One permission: its symbol, its name, a few words, and one button on the
/// right that becomes a green check.
private struct PermissionCard: View {
    let row: HostSetup.Row
    let shows: SetupModel.Shows
    let action: (HostSetup.Action) -> Void

    var body: some View {
        HStack(spacing: 14) {
            SymbolTile(symbol, tint: shows == .reopen ? MacLook.warning : MacLook.accent, side: 44)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if row.offersRelaunch, shows == .openSettings {
                    Button(L("已经打开？退出并重新打开 Paperboat Host", "Already on? Quit & Reopen Paperboat Host")) { action(.relaunch) }
                        .buttonStyle(.plain)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(MacLook.accent)
                        .padding(.top, 1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            trailing
                .fixedSize()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .cardSurface(highlighted: row.isNext)
    }

    @ViewBuilder private var trailing: some View {
        switch shows {
        case .allowed:
            HStack(spacing: 6) {
                AppearingCheck(side: 18)
                Text(L("已授予", "Granted"))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .transition(.scale(scale: 0.8).combined(with: .opacity))
        case .waiting:
            ProgressView()
                .controlSize(.small)
                .frame(width: 60)
        case .allow, .openSettings, .reopen:
            if let wanted = row.action {
                let title = switch shows {
                case .allow: L("允许", "Allow")
                case .reopen: L("退出并重新打开", "Quit & Reopen")
                default: L("打开系统设置", "Open System Settings")
                }
                if row.isNext {
                    Button(title) { action(wanted) }
                        .buttonStyle(.prominent)
                } else {
                    Button(title) { action(wanted) }
                        .buttonStyle(.secondary)
                }
            }
        }
    }

    private var symbol: String {
        switch row.permission {
        case .screenRecording: "rectangle.dashed.badge.record"
        case .accessibility: "accessibility"
        }
    }

    private var title: String {
        switch row.permission {
        case .screenRecording: L("录屏与系统录音", "Screen & System Audio Recording")
        case .accessibility: L("辅助功能", "Accessibility")
        }
    }

    private var detail: String {
        switch (shows, row.permission) {
        case (.reopen, _): L("需要退出并重新打开 Paperboat Host，此权限才会生效。", "Quit and reopen Paperboat Host for this permission to take effect.")
        case (.waiting, _): L("正在等待 macOS 响应…", "Waiting for macOS…")
        case (.openSettings, _): L("请在“系统设置”的列表中打开 Paperboat Host。", "Turn on Paperboat Host in System Settings.")
        case (_, .screenRecording): L("用于将窗口的画面与声音传输到另一台 Mac。", "Sends your windows' video and audio to the other Mac.")
        case (_, .accessibility): L("用于让另一台 Mac 的指针和键盘操作这台 Mac 上的窗口。", "Lets the other Mac's pointer and keyboard control these windows.")
        }
    }
}

/// Built-in Tailscale, for a Mac without the Tailscale app: its switch, one
/// sentence, and the button for what is left to do.
struct TailscaleCard: View {
    enum Action: Equatable { case turn(on: Bool), signIn, signOut }

    let card: BuiltInTailscale.Card
    let action: (Action) -> Void

    var body: some View {
        HStack(spacing: 14) {
            SymbolTile("network", tint: card.status == .failed ? MacLook.warning : MacLook.accent, side: 44)
            VStack(alignment: .leading, spacing: 3) {
                Text(L("内置 Tailscale", "Built-in Tailscale"))
                    .font(.system(size: 14, weight: .semibold))
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if case .running(let address, _) = card.status {
                    Text(address)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            button
                .fixedSize()
            Toggle(L("内置 Tailscale", "Built-in Tailscale"), isOn: Binding(get: { card.isOn }, set: { action(.turn(on: $0)) }))
                .labelsHidden()
                .toggleStyle(.switch)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .cardSurface(highlighted: false)
    }

    @ViewBuilder private var button: some View {
        switch card.status {
        case .off, .needsApproval, .app: EmptyView()
        case .connecting: ProgressView().controlSize(.small)
        case .needsSignIn: Button(L("登录", "Sign In")) { action(.signIn) }.buttonStyle(.prominent)
        case .failed: Button(L("重试", "Try Again")) { action(.signIn) }.buttonStyle(.secondary)
        case .running: Button(L("退出登录", "Sign Out")) { action(.signOut) }.buttonStyle(.secondary)
        }
    }

    private var detail: String {
        switch card.status {
        case .off: L("开启后，这台 Mac 无需安装 Tailscale App，也能从其他网络连接。", "Reach this Mac from other networks without installing the Tailscale app.")
        case .connecting: L("正在连接…", "Connecting…")
        case .needsSignIn: L("请在浏览器中登录 Tailscale。", "Sign in to Tailscale in your browser.")
        case .needsApproval: L("请 Tailscale 网络的管理员批准这台 Mac。", "Ask an admin of your Tailscale network to approve this Mac.")
        case .failed: L("无法连接 Tailscale。", "Couldn’t connect to Tailscale.")
        case .app: L("这台 Mac 正在使用 Tailscale App。", "This Mac is using the Tailscale app.")
        case .running(_, let account?): L("要从其他网络连接，请在另一台设备上使用 \(account) 登录 Tailscale。", "To connect from another network, sign in to Tailscale as \(account) on the other device.")
        case .running: L("要从其他网络连接，请在另一台设备上使用同一账号登录 Tailscale。", "To connect from another network, sign in to the same Tailscale account on the other device.")
        }
    }
}

// MARK: - The real system

final class RealSetup: SetupSystem {
    let earlierHost: Bool

    init() {
        // Read before this run writes its own status file.
        earlierHost = FileManager.default.fileExists(atPath: PaperboatPaths.support.appendingPathComponent("host-status.json").path)
    }

    func check(_ completion: @escaping (HostSetup.Facts) -> Void) {
        Permissions.checkScreenRecording { screen in
            completion(HostSetup.Facts(screenRecording: screen,
                                       accessibility: Permissions.accessibility ? .granted : .missing,
                                       asked: Permissions.askedPermissions,
                                       startsAtLogin: LoginItem.isOn))
        }
    }

    func ask(_ permission: HostSetup.Permission) { Permissions.ask(permission) }

    func openSettings(_ permission: HostSetup.Permission) {
        NSWorkspace.shared.open(HostSetup.settingsURL(permission))
    }

    func setLoginItem(_ on: Bool) { LoginItem.set(on) }

    var tailscale: BuiltInTailscale.Card? { BuiltInTailscale.shared.card }

    func perform(_ action: TailscaleCard.Action) {
        switch action {
        case .turn(let on): BuiltInTailscale.shared.setEnabled(on)
        case .signIn: BuiltInTailscale.shared.signIn()
        case .signOut: BuiltInTailscale.shared.signOut()
        }
    }

    func openLink(_ url: URL) { NSWorkspace.shared.open(url) }

    func relaunch() { Self.reopen() }

    /// Quits, and opens the app again from its place once it is gone: for
    /// a permission that takes effect only then, and for a Paperboat Host whose
    /// bundle an update has replaced.
    ///
    /// The new one is opened first, as a process of its own, and waits for
    /// this one to be gone (`--after <pid>`, in main.swift). A helper process
    /// that waited and then opened it would not survive: launchd ends the
    /// other processes of an app's job when the app quits. A test run's home
    /// folder (CFFIXED_USER_HOME) goes along.
    static func reopen() {
        let bundle = Bundle.main.bundleURL
        // Run outside a bundle (swift run), there is nothing to open again.
        guard bundle.pathExtension == "app" else { return NSApp.terminate(nil) }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.activates = false
        configuration.arguments = ["--after", String(ProcessInfo.processInfo.processIdentifier)]
        if let home = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] {
            configuration.environment = ["CFFIXED_USER_HOME": home]
        }
        // Its launch counts as done only once it has stopped waiting, so
        // this one does not wait for that.
        NSWorkspace.shared.openApplication(at: bundle, configuration: configuration) { _, error in
            if let error { Log.error("setup: cannot open a new Paperboat Host: \(error)") }
        }
        Log.info("setup: quitting; a new one waits for this one")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { NSApp.terminate(nil) }
    }

    var computerName: String { DeviceIdentity.localName }
    var localHostName: String? { Discovery.localHostName }

    var record: HostSetup.Record {
        get { UserDefaults.standard.string(forKey: "setupRecord").flatMap(HostSetup.Record.init) ?? .none }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "setupRecord") }
    }

    var reopening: Bool {
        get { UserDefaults.standard.bool(forKey: "setupReopening") }
        set { UserDefaults.standard.set(newValue, forKey: "setupReopening") }
    }

    func report(_ state: [String: Any]) {}
}

// MARK: - Made-up facts, for looking at every state

/// `--setup-test <dir>`: the setup window with the facts in `<dir>/facts.json`,
/// read again at every check, so editing the file is like flipping a switch:
///
///     {"screenRecording": "missing" | "restart" | "granted",
///      "accessibility": "missing" | "granted", "loginItem": false,
///      "computerName": "…", "localHostName": "….local",
///      "tailscale": "off" | "connecting" | "signIn" | "approval" | "failed" |
///                   "app" | "running",      (left out: the card is not offered)
///      "tailscaleAddress": "….ts.net", "tailscaleAccount": "…"}
///
/// What the window keeps between launches is in `<dir>/store.json`
/// (`record`, `asked`, `reopening`, `earlierHost`), written by the app and
/// seeded by a test. Buttons do not reach the system: each logs what it
/// would do. The window's state goes to `<dir>/state.json` at each check, and
/// `<dir>/command.json`, `{"seq": 1, "press": "…"}`, presses a button: a
/// permission's name, `relaunch`, `login`, `done`, `link`, `help` (the
/// "?" popover, open or closed) or `menu` (the menu's item). A row's `shows`
/// in `state.json` says what its button area shows: `allow`, `waiting` (just
/// asked, for `HostSetup.askPatience`), `openSettings`, `reopen`, `allowed`.
/// `{"seq": 2, "press": "shot", "name": "x"}` captures the window into
/// `<dir>/x.png`.
final class MadeUpSetup: SetupSystem {
    let directory: URL
    private var factsFile: URL { directory.appendingPathComponent("facts.json") }
    private var storeFile: URL { directory.appendingPathComponent("store.json") }
    private var stateFile: URL { directory.appendingPathComponent("state.json") }
    /// Set by the window's own switch; the file's value until then.
    private var loginItem: Bool?
    private var store: [String: Any]

    init(directory: URL) {
        self.directory = directory
        store = (try? Data(contentsOf: directory.appendingPathComponent("store.json")))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
    }

    private var facts: [String: Any] {
        (try? Data(contentsOf: factsFile)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
    }

    private var asked: Set<HostSetup.Permission> {
        get { Set((store["asked"] as? [String] ?? []).compactMap(HostSetup.Permission.init)) }
        set { store["asked"] = newValue.map(\.rawValue).sorted(); save() }
    }

    private func save() {
        guard let data = try? JSONSerialization.data(withJSONObject: store, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(to: storeFile, options: .atomic)
    }

    func check(_ completion: @escaping (HostSetup.Facts) -> Void) {
        let facts = self.facts
        func grant(_ key: String) -> HostSetup.Grant {
            (facts[key] as? String).flatMap(HostSetup.Grant.init) ?? .missing
        }
        completion(HostSetup.Facts(screenRecording: grant("screenRecording"), accessibility: grant("accessibility"),
                                   asked: asked, startsAtLogin: loginItem ?? facts["loginItem"] as? Bool ?? false))
    }

    func ask(_ permission: HostSetup.Permission) {
        asked.insert(permission)
        Log.info("setup-test: would ask the system for \(permission.rawValue)")
    }

    func openSettings(_ permission: HostSetup.Permission) {
        Log.info("setup-test: would open \(HostSetup.settingsURL(permission).absoluteString)")
    }

    func setLoginItem(_ on: Bool) {
        loginItem = on
        Log.info("setup-test: would turn the login item \(on ? "on" : "off")")
    }

    var tailscale: BuiltInTailscale.Card? {
        let facts = self.facts
        switch facts["tailscale"] as? String {
        case "off": return .init(status: .off)
        case "connecting": return .init(status: .connecting)
        case "signIn": return .init(status: .needsSignIn)
        case "approval": return .init(status: .needsApproval)
        case "failed": return .init(status: .failed)
        case "app": return .init(status: .app)
        case "running":
            return .init(status: .running(address: facts["tailscaleAddress"] as? String ?? "paperboat-mac-mini.tail1234.ts.net",
                                          account: facts["tailscaleAccount"] as? String))
        default: return nil
        }
    }

    func perform(_ action: TailscaleCard.Action) {
        Log.info("setup-test: would do \(action) with built-in Tailscale")
    }

    func openLink(_ url: URL) {
        Log.info("setup-test: would open \(url.absoluteString)")
    }

    func relaunch() {
        Log.info("setup-test: would quit and open \(Bundle.main.bundleURL.path) again (a new one, --after \(ProcessInfo.processInfo.processIdentifier))")
        NSApp.terminate(nil)
    }

    var computerName: String { facts["computerName"] as? String ?? "Mac mini" }
    var localHostName: String? { facts["localHostName"] as? String }

    var record: HostSetup.Record {
        get { (store["record"] as? String).flatMap(HostSetup.Record.init) ?? .none }
        set { store["record"] = newValue.rawValue; save() }
    }

    var reopening: Bool {
        get { store["reopening"] as? Bool ?? false }
        set { store["reopening"] = newValue; save() }
    }

    var earlierHost: Bool { store["earlierHost"] as? Bool ?? false }

    func report(_ state: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: state, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(to: stateFile, options: .atomic)
    }

    /// Presses whatever `command.json` names, once per new `seq`.
    func watchCommands(window: SetupWindow, menu: @escaping () -> Void) -> Timer {
        var seen = 0
        let file = directory.appendingPathComponent("command.json")
        return Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self, weak window] _ in
            guard let self, let window,
                  let data = try? Data(contentsOf: file),
                  let command = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let seq = command["seq"] as? Int, seq > seen, let press = command["press"] as? String else { return }
            seen = seq
            if press == "shot" {
                return window.shot(to: self.directory.appendingPathComponent("\(command["name"] as? String ?? "shot").png"))
            }
            Log.info("setup-test: pressing \(press)")
            self.check { facts in
                switch press {
                case "menu": menu()
                case "done": window.pressDone()
                case "link": window.pressLink()
                case "help": window.toggleHelp()
                case "login": window.setLoginItem(!facts.startsAtLogin)
                case "relaunch": window.perform(.relaunch)
                default:
                    guard let permission = HostSetup.Permission(rawValue: press),
                          let action = HostSetup.rows(facts).first(where: { $0.permission == permission })?.action else {
                        return Log.error("setup-test: nothing to press for \(press)")
                    }
                    window.perform(action)
                }
            }
        }
    }
}
