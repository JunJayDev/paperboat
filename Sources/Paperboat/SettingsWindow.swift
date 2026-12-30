import AppKit
import PaperboatKit
import SwiftUI

/// Paperboat's settings as the Settings window shows them. ClientApp keeps them
/// current and does what a switch or button asks.
final class SettingsModel: ObservableObject {
    enum Switch: String { case closeSendsBack, dockTiles, sound, microphone, sharing, handOver }

    @Published var closeSendsBack = false
    @Published var dockTiles = true
    @Published var playSound = true
    @Published var shareMicrophone = true
    /// What the microphone is doing now, under its switch.
    @Published var microphoneStatus: String?
    /// The other Mac has no virtual microphone: a button to the help.
    @Published var microphoneNeedsHelp = false
    /// This copy of Paperboat can share this Mac (Paperboat Host is inside it).
    @Published var canShare = false
    @Published var sharing = false
    /// How sharing stands, under its switch, and whether that is good news.
    @Published var sharingStatus: String?
    @Published var sharingReady = false
    /// A window held against the edge that faces the Mac using this Mac's
    /// windows opens there.
    @Published var handOver = true
    /// Other devices pair with this Mac by a password set here, not by a
    /// number on its screen.
    @Published var hasPairingPassword = false
    /// A new one is being typed.
    @Published var choosingPassword = false
    /// A release build with an update feed.
    @Published var hasUpdates = false
    let version = AppBundle.version

    var onSwitch: ((Switch, Bool) -> Void)?
    var onMicrophoneHelp: (() -> Void)?
    var onHostSettings: (() -> Void)?
    var onCheckForUpdates: (() -> Void)?
    /// A new password for pairing, or nil for none.
    var onPairingPassword: ((String?) -> Void)?

    func value(_ which: Switch) -> Bool {
        switch which {
        case .closeSendsBack: closeSendsBack
        case .dockTiles: dockTiles
        case .sound: playSound
        case .microphone: shareMicrophone
        case .sharing: sharing
        case .handOver: handOver
        }
    }

    /// For tests.
    var summary: [String: Any] {
        ["closeSendsBack": closeSendsBack, "dockTiles": dockTiles, "playSound": playSound,
         "shareMicrophone": shareMicrophone, "microphoneStatus": microphoneStatus ?? "",
         "microphoneNeedsHelp": microphoneNeedsHelp, "canShare": canShare, "sharing": sharing,
         "sharingStatus": sharingStatus ?? "", "handOver": handOver, "hasPairingPassword": hasPairingPassword,
         "hasUpdates": hasUpdates]
    }
}

/// A standard Mac settings window: groups of switches, each with a short
/// name and a line under it that says what it does (the owner, 2026-11-26:
/// the long menu items read like no other app).
struct SettingsView: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Form {
            Section(L("远程窗口", "Remote Windows")) {
                toggle(.closeSendsBack, L("点按关闭按钮时送回窗口", "Close Button Returns Window"),
                       note: L("开启时，点按红色关闭按钮会将窗口送回另一台 Mac 并保持打开；按住 Option 键点按则会关闭窗口。未开启时，红色关闭按钮将直接关闭窗口。",
                               "When on, the close button returns the window to the other Mac and leaves it open there. Option-click to close the window instead. When off, the close button closes the window."))
                toggle(.dockTiles, L("在程序坞中单独显示 App 图标", "Show App Icons in Dock"),
                       note: L("未开启时，所有远程窗口都会归在程序坞中的 Paperboat 图标下。",
                               "When off, all remote windows are grouped under the Paperboat icon in the Dock."))
            }
            Section(L("声音与麦克风", "Sound & Microphone")) {
                toggle(.sound, L("播放另一台 Mac 的声音", "Play Remote Audio"), note: nil)
                toggle(.microphone, L("使用此 Mac 的麦克风", "Use This Mac’s Microphone"),
                       note: L("仅当另一台 Mac 上有 App 正在录音时，才会启用此 Mac 的麦克风。",
                               "This Mac’s microphone is only active while an app on the other Mac is recording."))
                if model.shareMicrophone, let status = model.microphoneStatus {
                    statusRow(status, symbol: model.microphoneNeedsHelp ? "exclamationmark.triangle.fill" : "mic.fill",
                              tint: model.microphoneNeedsHelp ? MacLook.warning : .secondary) {
                        if model.microphoneNeedsHelp {
                            Button(L("如何设置", "How to Set Up")) { model.onMicrophoneHelp?() }
                        }
                    }
                }
            }
            if model.canShare {
                Section(L("共享", "Sharing")) {
                    toggle(.sharing, L("共享此 Mac 的窗口", "Share This Mac’s Windows"),
                           note: L("其他 Mac 上的 Paperboat 可以使用此 Mac 的窗口。共享由后台的 Paperboat Host 提供，即使退出 Paperboat 也会继续运行。",
                                   "Paperboat on other Macs can use windows from this Mac. Sharing runs in the background through Paperboat Host and continues after you quit Paperboat."))
                    if let status = model.sharingStatus {
                        statusRow(status, symbol: model.sharingReady ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                                  tint: model.sharingReady ? MacLook.success : MacLook.warning) {
                            if model.sharing {
                                Button(L("Paperboat Host 设置…", "Paperboat Host Settings…")) { model.onHostSettings?() }
                            }
                        }
                    }
                    if model.sharing {
                        PairingPasswordRows(model: model)
                        toggle(.handOver, L("拖动窗口跨过屏幕边缘", "Drag Windows Across Screen Edge"),
                               note: L("通过标题栏将窗口拖到朝向已连接 Mac 的屏幕边缘并停留片刻，即可在那台 Mac 的对应边缘打开。使用通用控制时，按“系统设置”>“显示器”中的排列判断方向；使用其他鼠标共享软件时，会在指针首次移至另一台 Mac 时自动识别。",
                                       "Drag a window by its title bar to the screen edge facing the connected Mac and pause briefly to open it there. With Universal Control, Paperboat uses your arrangement in System Settings > Displays; with other mouse-sharing apps, it detects the edge automatically the first time your pointer moves to the other Mac."))
                    }
                }
            }
            Section(L("更新", "Updates")) {
                LabeledContent(L("版本", "Version")) {
                    Text(model.version).monospacedDigit()
                }
                if model.hasUpdates {
                    HStack {
                        Spacer()
                        Button(L("检查更新…", "Check for Updates…")) { model.onCheckForUpdates?() }
                    }
                } else {
                    Text(L("此版本不提供自动更新。", "Automatic updates aren’t available for this build."))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
        .tint(MacLook.action)
    }

    private func toggle(_ which: SettingsModel.Switch, _ title: String, note: String?) -> some View {
        Toggle(isOn: Binding(get: { model.value(which) }, set: { model.onSwitch?(which, $0) })) {
            Text(title)
            if let note { Text(note) }
        }
        .toggleStyle(.switch)
    }

    private func statusRow<Trailing: View>(_ text: String, symbol: String, tint: Color,
                                           @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).foregroundStyle(tint)
            Text(text)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            trailing()
        }
        .font(.callout)
    }
}

/// The switch for pairing by a password, and the password itself while it is
/// being chosen. What is kept cannot be shown again (`PairingPassword`).
private struct PairingPasswordRows: View {
    @ObservedObject var model: SettingsModel
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        Toggle(isOn: Binding(get: { model.hasPairingPassword || model.choosingPassword }, set: { on in
            if on { choose() } else { finish(nil) }
        })) {
            Text(L("使用密码配对", "Pair with a Password"))
            Text(L("新设备输入此密码即可配对，无需输入此 Mac 上显示的数字。",
                   "New devices pair by entering this password instead of a number shown on this Mac."))
        }
        .toggleStyle(.switch)
        if model.choosingPassword {
            HStack(spacing: 8) {
                TextField(L("新密码", "New Password"), text: $text,
                          prompt: Text(L("至少 \(PairingPassword.shortest) 个字符", "At least \(PairingPassword.shortest) characters")))
                    .focused($focused)
                    .onSubmit(save)
                Button(L("设定", "Set"), action: save)
                    .disabled(!PairingPassword.isLongEnough(text))
            }
        } else if model.hasPairingPassword {
            LabeledContent(L("配对密码", "Pairing Password")) {
                Button(L("更改…", "Change…"), action: choose)
            }
        }
    }

    private func choose() {
        text = ""
        model.choosingPassword = true
        focused = true
    }

    private func save() {
        guard PairingPassword.isLongEnough(text) else { return }
        finish(text)
    }

    private func finish(_ password: String?) {
        model.choosingPassword = false
        text = ""
        if password != nil || model.hasPairingPassword { model.onPairingPassword?(password) }
    }
}

/// The window that holds SettingsView: one, reused, where it was left.
final class SettingsWindowController {
    private var window: NSWindow?
    let model: SettingsModel

    init(model: SettingsModel) {
        self.model = model
    }

    var shownWindow: NSWindow? { window?.isVisible == true ? window : nil }

    func show() {
        if window == nil {
            let host = NSHostingController(rootView: SettingsView(model: model))
            host.sizingOptions = [.preferredContentSize]
            let window = NSWindow(contentViewController: host)
            window.title = L("设置", "Settings")
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            window.setFrameAutosaveName("Settings")
            self.window = window
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}
