import AppKit
import PaperboatClientKit
import PaperboatKit
import SwiftUI

/// A window of one of the Macs: the Mac (`MacLink.id`) and the window's
/// number there. Two Macs may have windows of the same number.
struct WindowKey: Hashable {
    var mac: Int
    var id: UInt32
}

/// An app one of the Macs could open, by where it is there.
struct AppPath: Hashable {
    var mac: Int
    var path: String
}

/// What the window list shows.
final class PickerModel: ObservableObject {
    /// What the window shows when it is about one Mac, or none: with several
    /// Macs it is `ready`, and each Mac's own state is in `macs`.
    enum Status: Equatable {
        /// No host chosen yet: the Macs to choose from.
        case choosing
        case connecting
        case ready
        case failed(String)
        /// Another device connected to the host and has this Mac's place.
        case replaced
        case pairing(Pairing)
    }

    /// One Mac this Mac is connected to, or trying to be, and what the list
    /// shows of it.
    struct MacGroup: Identifiable, Equatable {
        enum State: Equatable {
            case connecting
            case ready
            case failed(String)
            /// An older host, which serves one device at a time, gave this
            /// Mac's place to another device.
            case replaced
            /// There is no key for it yet.
            case needsPairing
        }

        /// `MacLink.id`.
        let id: Int
        var name: String
        var address: String
        /// The id the Mac is paired under, when known: what its card in the
        /// list of Macs is.
        var hostID: String?
        var state: State = .connecting
        /// The failure is one pairing again could mend.
        var canPair = true
        var windows: [WindowInfo] = [] {
            didSet {
                // Keep the same picture when a window moves in the list.
                var kept: [UInt32: Picture] = [:]
                for window in windows {
                    kept[window.id] = pictures[window.id] ?? Picture()
                }
                pictures = kept
            }
        }
        /// Its apps' small icons, by process.
        var icons: [Int32: NSImage] = [:]
        /// A round of pictures comes one at a time. Only the card showing
        /// one needs to hear about it, not the list or the window's title.
        final class Picture: ObservableObject, Equatable {
            @Published var image: NSImage?
            static func == (lhs: Picture, rhs: Picture) -> Bool { lhs === rhs }
        }
        private(set) var pictures: [UInt32: Picture] = [:]

        var previews: [UInt32: NSImage] { pictures.compactMapValues(\.image) }

        /// A picture can beat the first list here. After that, a missing
        /// window has left and a late picture must not put it back.
        mutating func picture(for id: UInt32, beforeList: Bool) -> Picture? {
            if beforeList, pictures[id] == nil { pictures[id] = Picture() }
            return pictures[id]
        }
        /// The apps it could open, and their icons by where each is.
        var apps: [LaunchableApp] = []
        var appIcons: [String: NSImage] = [:]
    }

    /// In the order they were connected.
    @Published var macs: [MacGroup] = []
    /// The list of Macs is shown while connected, to connect another.
    @Published var addingMac = false

    /// Changes one Mac's part of the list; nothing is published when nothing changed.
    func update(mac id: Int, _ change: (inout MacGroup) -> Void) {
        guard let index = macs.firstIndex(where: { $0.id == id }) else { return }
        var group = macs[index]
        change(&group)
        if group != macs[index] { macs[index] = group }
    }

    /// The Mac whose card this is, when it is connected or being connected.
    func group(for card: HostCard) -> MacGroup? {
        let address = Discovery.normalized(card.host.address)
        return macs.first { $0.hostID == card.id || Discovery.normalized($0.address) == address }
    }

    /// Each Mac under a heading of its own: only when there are several.
    var showsMacHeaders: Bool { macs.count > 1 }

    /// The title bar's name: the connected Mac's, or how many there are.
    var titleName: String {
        macs.count > 1 ? L("\(macs.count) 台 Mac", "\(macs.count) Macs") : hostName
    }

    enum Pairing: Equatable {
        /// Reaching the host's pairing port.
        case contacting(String)
        /// The number both Macs show, for the host's user to compare.
        case confirming(code: String, host: String)
        /// The host's number or password, to be typed here. `left`: how many
        /// more tries, after a wrong one.
        case asking(PairingAsk, host: String, left: Int?)
    }

    @Published var status: Status = .connecting
    /// The one Mac's name, while the window is about one.
    @Published var hostName = ""
    /// The address field, and the one Mac's address.
    @Published var address = ""
    @Published var search = ""
    @Published var notice: String?
    /// The failure is one pairing again could mend: not when the host
    /// turned this Mac away with a reason (missing permissions there).
    @Published var failureCanPair = true
    @Published var pulling: WindowKey?
    /// The app being opened on one of the Macs, until its window is here.
    @Published var opening: AppPath?
    /// What the list shows of the other Mac while nothing is searched for:
    /// its open windows, or the apps it could open. Under the windows the
    /// apps were out of sight below everything that is open there.
    enum Scope: String { case windows, apps }
    @Published var scope = Scope.windows
    /// Paperboat Hosts on this network, and which of them this Mac is paired with.
    @Published var hosts: [DiscoveredHost] = []
    @Published var pairedIDs: Set<String> = []
    /// Still in the first seconds of looking for them.
    @Published var searching = true
    /// The system does not let Paperboat look on the local network.
    @Published var localNetworkDenied = false
    /// What Tailscale on this Mac says (nil: not asked yet), and the Macs
    /// on it that run Paperboat Host: the way to a Mac on another network.
    @Published var tailscale: TailscaleStatus?
    @Published var tailscaleHosts: [DiscoveredHost] = []
    @Published var checkingTailscale = false
    /// Tailscale here is the app, which a click can open.
    @Published var tailscaleHasApp = true
    /// The connected Mac can also be reached when this one is elsewhere.
    @Published var reachableFromAnywhere = false
    /// The rows under the list of Macs that are open: typing an address,
    /// and the way to a Mac on another network.
    @Published var showingAddress = false
    @Published var showingTailscale = false
    /// The row for sharing this Mac's own windows is open; whether sharing
    /// is on (Sharing), and whether this build can share at all.
    @Published var showingShare = false
    @Published var sharing = false
    @Published var canShare = true
    /// Whether Paperboat Host, sharing this Mac, has both permissions (nil:
    /// not known, or not sharing).
    @Published var sharingIssue: String?
    @Published var sharingReady: Bool?

    /// What the list says about this Mac's microphone, which apps on the
    /// other Mac can record from.
    enum MicrophoneNote: Equatable {
        /// These apps are hearing it now.
        case inUse([String])
        /// These apps want it, and Paperboat may not record.
        case denied([String])
        /// It would not open.
        case failed(String)
    }
    @Published var microphone: MicrophoneNote?

    /// How the windows are shown: pictures in a grid, or a list grouped by
    /// app. Kept for the next launch.
    enum ListStyle: String { case grid, list }
    @Published var listStyle = ListStyle(rawValue: UserDefaults.standard.string(forKey: "windowListStyle") ?? "") ?? .grid {
        didSet { UserDefaults.standard.set(listStyle.rawValue, forKey: "windowListStyle") }
    }

    /// The gear: the Settings window.
    var onOpenSettings: (() -> Void)?

    /// A window of a Mac (`MacGroup.id`) is clicked, or sent back.
    var onPull: ((Int, WindowInfo) -> Void)?
    var onRelease: ((Int, WindowInfo) -> Void)?
    /// Opens an app on a Mac and fetches its window.
    var onOpenApp: ((Int, LaunchableApp) -> Void)?
    var onConnect: ((String) -> Void)?
    var onChoose: ((DiscoveredHost) -> Void)?
    /// Leaves every connected Mac for the list of Macs.
    var onDisconnect: (() -> Void)?
    /// One Mac of several: tried again (also to take it back), paired, left.
    var onReconnect: ((Int) -> Void)?
    var onPairMac: ((Int) -> Void)?
    var onDisconnectMac: ((Int) -> Void)?
    /// Shows the list of Macs, to connect another one.
    var onAddMac: (() -> Void)?
    /// The list of Macs, with its row on Tailscale open.
    var onShowAway: (() -> Void)?
    var onPair: ((String) -> Void)?
    var onCancelPairing: (() -> Void)?
    /// What was typed for `Pairing.asking`.
    var onEnterPairing: ((String) -> Void)?
    /// Opens the Tailscale app, or the page to get it from.
    var onOpenTailscale: (() -> Void)?
    var onCheckTailscale: (() -> Void)?
    /// Opens System Settings at Privacy > Microphone.
    var onOpenMicrophoneSettings: (() -> Void)?
    /// Opens System Settings at Privacy > Local Network.
    var onOpenLocalNetworkSettings: (() -> Void)?
    /// Looks for hosts on this network again.
    var onSearchAgain: (() -> Void)?
    /// Opens one of `PaperboatLinks`.
    var onOpenLink: ((URL) -> Void)?
    /// Turns sharing this Mac's windows on or off.
    var onShare: ((Bool) -> Void)?
    /// Opens Paperboat Host's setup window.
    var onOpenHostSetup: (() -> Void)?

    /// What the part of the list for this network shows.
    var nearby: HostSearch.Nearby {
        HostSearch.nearby(found: hosts.count, searching: searching, localNetworkDenied: localNetworkDenied)
    }

    /// Whether this Mac has paired with a host before: then the one it
    /// looks for is that one, not a new one.
    var guide: HostSearch.Guide {
        HostSearch.guide(found: hosts.count, reachable: tailscaleHosts.count, paired: !pairedIDs.isEmpty,
                         searching: searching, localNetworkDenied: localNetworkDenied)
    }

    /// One card per Mac, found on this network, over Tailscale, or both.
    struct HostCard: Identifiable {
        let host: DiscoveredHost
        var nearby: Bool
        var overTailscale: Bool
        var id: String { host.id }
    }

    /// A Mac on this network that Tailscale also reaches says both: that is
    /// what tells it can be reached from elsewhere.
    var hostCards: [HostCard] {
        var cards = hosts.map { HostCard(host: $0, nearby: true, overTailscale: false) }
        for host in tailscaleHosts {
            if let index = cards.firstIndex(where: { $0.id == host.id }) {
                cards[index].overTailscale = true
            } else {
                cards.append(HostCard(host: host, nearby: false, overTailscale: true))
            }
        }
        return cards
    }

    /// Every Mac's windows, in the order of the Macs.
    var windows: [WindowInfo] { macs.flatMap(\.windows) }

    /// Every Mac's windows the search lets through, as the list shows them.
    var shownWindows: [WindowInfo] { macs.flatMap(shownWindows(of:)) }

    /// The windows of one Mac the search lets through, in the order of their
    /// apps' names, each app's windows together.
    func shownWindows(of group: MacGroup) -> [WindowInfo] {
        let windows = group.windows
        let needle = search.trimmingCharacters(in: .whitespaces).lowercased()
        let shown = needle.isEmpty ? windows : windows.filter {
            $0.app.lowercased().contains(needle) || $0.title.lowercased().contains(needle)
        }
        var order: [Int32] = []
        var byApp: [Int32: [WindowInfo]] = [:]
        for window in shown {
            if byApp[window.pid] == nil { order.append(window.pid) }
            byApp[window.pid, default: []].append(window)
        }
        return order
            .sorted { (byApp[$0]?.first?.app ?? "").localizedCaseInsensitiveCompare(byApp[$1]?.first?.app ?? "") == .orderedAscending }
            .flatMap { byApp[$0] ?? [] }
    }

    /// The apps of one Mac the search lets through.
    func shownApps(of group: MacGroup) -> [LaunchableApp] {
        let needle = search.trimmingCharacters(in: .whitespaces)
        return needle.isEmpty ? group.apps : group.apps.filter { $0.matches(needle) }
    }

    /// Some Mac says which apps it could open.
    var listsApps: Bool { macs.contains { !$0.apps.isEmpty } }
}

/// The texts about several Macs at once.
enum MacsCopy {
    static var connecting: String { L("正在连接…", "Connecting…") }
    static var connected: String { L("已连接", "Connected") }
    static var notConnected: String { L("未连接", "Not Connected") }
    static var replaced: String { L("已被另一台设备接管", "Taken Over by Another Device") }
    static var replacedDetail: String { L("这台 Mac 一次只能连接一台设备。", "This Mac serves one device at a time.") }
    static var needsPairing: String { L("需要配对", "Pairing Required") }
    static var noWindows: String { L("没有打开的窗口。", "No open windows.") }
    static var connectAnother: String { L("连接其他 Mac…", "Connect Another Mac…") }
    static var disconnectAll: String { L("断开所有 Mac", "Disconnect All Macs") }
    static var back: String { L("返回", "Back") }
    /// A window another device has now; fetching it takes it from there.
    static func elsewhere(_ device: String) -> String { L("正在 \(device) 上", "On \(device)") }
    static func taken(_ title: String, by device: String) -> String {
        L("「\(title)」已移到 \(device) 上。", "“\(title)” moved to \(device).")
    }
    static var limit: String {
        L("最多可同时连接 \(Paperboat.maxDevices) 台 Mac。请先断开其中一台。",
          "You can connect to up to \(Paperboat.maxDevices) Macs at once. Disconnect one first.")
    }
    /// A notice from one of several Macs says which.
    static func from(_ mac: String, _ text: String) -> String { L("\(mac)：\(text)", "\(mac): \(text)") }
    static func sendBack(_ window: String, mac: String?) -> String {
        guard let mac else { return L("送回：\(window)", "Send Back: \(window)") }
        return L("送回：\(window)（\(mac)）", "Send Back: \(window) (\(mac))")
    }
}

/// The texts of the part of the list that opens apps on the other Mac.
enum DropCopy {
    static var folders: String { L("不支持发送文件夹，请先压缩。", "Folders cannot be sent. Compress them first.") }
    static var failed: String { L("无法将文件发送到另一台 Mac。", "The files could not be sent to the other Mac.") }
    static var tooLarge: String { L("一次最多发送 4 GB、500 个文件。", "You can send up to 4 GB and 500 files at a time.") }
    static var saved: String { L("文件未被窗口接收，已存入另一台 Mac 的“下载”文件夹。", "The window did not accept the files. They were saved to the Downloads folder on the other Mac.") }
}

enum LaunchCopy {
    static var heading: String { L("另一台 Mac 上的 App", "Apps on the Other Mac") }
    static func tooltip(_ name: String) -> String { L("在另一台 Mac 上打开“\(name)”，并将窗口移到这台 Mac", "Open \(name) on the other Mac and bring its window to this Mac") }
    static var noMatches: String { L("没有匹配的 App 或窗口。", "No matching apps or windows.") }
    static func noWindow(_ name: String) -> String { L("“\(name)”已在另一台 Mac 上打开，但未显示可移到这台 Mac 的窗口。", "\(name) opened on the other Mac, but it did not show a window that could be brought to this Mac.") }
    static func failed(_ name: String, reason: String) -> String {
        reason.isEmpty ? L("无法在另一台 Mac 上打开“\(name)”。", "Could not open \(name) on the other Mac.") : L("无法在另一台 Mac 上打开“\(name)”。\(reason)", "Could not open \(name) on the other Mac. \(reason)")
    }
}

struct PickerView: View {
    @ObservedObject var model: PickerModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var pairing: Bool {
        if case .pairing = model.status { return true }
        return false
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                screen.transition(.opacity)
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: model.status)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: model.addingMac)
            if let banner = microphoneBanner {
                banner
            }
            if showsFooter {
                footer.transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: model.notice)
        .frame(minWidth: 440, minHeight: 460)
        .windowGround()
        // In the row of the window's three buttons while connected (the
        // app sets whether the title shows).
        .toolbar {
            // The connected list has its own row of buttons (WindowList),
            // the gear at its end; the other screens have the gear alone.
            if model.addingMac && !pairing {
                // The list of Macs while connected: back to the windows.
                ToolbarItem(placement: .navigation) {
                    Button { model.addingMac = false } label: {
                        Label(MacsCopy.back, systemImage: "chevron.left")
                    }
                    .help(MacsCopy.back)
                }
                if #available(macOS 26.0, *) { ToolbarSpacer(.flexible) }
                ToolbarItem(placement: .automatic) { SettingsMenu(model: model) }
            } else if model.status == .ready {
                // The connected Mac's name, its windows' count and a ⌄: a
                // click switches to another Mac. Drawn here, as the window's
                // own title shows no menu (the window keeps the name for
                // Mission Control; ClientApp sets it and hides it).
                ToolbarItem(placement: .navigation) {
                    Menu { SwitchMacItems(model: model) } label: {
                        HStack(spacing: 6) {
                            VStack(alignment: .leading, spacing: 0) {
                                Text(model.titleName).font(.headline).lineLimit(1)
                                Text(windowCount).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Image(systemName: "chevron.down")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .menuIndicator(.hidden)
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .fixedSize()
                    .help(L("连接或断开 Mac", "Connect or Disconnect Macs"))
                }
                // What the hidden title used to fill: the buttons stay at the
                // right end, here and on the other screens.
                if #available(macOS 26.0, *) { ToolbarSpacer(.flexible) }
            } else {
                if #available(macOS 26.0, *) { ToolbarSpacer(.flexible) }
                ToolbarItem(placement: .automatic) { SettingsMenu(model: model) }
            }
        }
    }

    @ViewBuilder private var screen: some View {
        switch model.status {
        case .pairing(let pairing):
            pairingView(pairing)
        case _ where model.addingMac:
            Chooser(model: model)
        case .ready:
            WindowList(model: model)
        case .choosing, .failed:
            Chooser(model: model)
        case .connecting:
            WaitingScreen(title: L("正在连接到 \(target)…", "Connecting to \(target)…"))
        case .replaced:
            replacedView
        }
    }

    /// Every connected Mac's together.
    private var windowCount: String { Self.windowCount(model.windows.count) }

    static func windowCount(_ count: Int) -> String {
        count == 1 ? L("1 个打开的窗口", "1 open window") : L("\(count) 个打开的窗口", "\(count) open windows")
    }

    /// The host's name once it said it, its address until then.
    private var target: String { model.hostName.isEmpty ? model.address : model.hostName }

    /// Said when an app on the other Mac wants the microphone and does not
    /// get it, with what to do.
    private var microphoneBanner: AnyView? {
        let content: AnyView
        switch model.microphone {
        case .denied(let apps):
            let who = apps.isEmpty ? L("另一台 Mac 上的某个 App", "An app on the other Mac") : apps.map { L("「\($0)」", "“\($0)”") }.joined(separator: L("、", ", "))
            content = AnyView(HStack(spacing: 12) {
                SymbolTile("mic.slash", tint: MacLook.warning, side: 30)
                Text(L("\(who) 请求使用这台 Mac 的麦克风，但 Paperboat 没有麦克风权限。", "\(who) requested this Mac's microphone, but Paperboat does not have Microphone permission."))
                    .font(.system(size: 12))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button(L("打开系统设置", "Open System Settings")) { model.onOpenMicrophoneSettings?() }
                    .buttonStyle(.secondary)
                    .help(L("前往“隐私与安全性”→“麦克风”打开 Paperboat。", "Turn on Paperboat in Privacy & Security → Microphone."))
            })
        case .failed(let text):
            content = AnyView(HStack(spacing: 12) {
                SymbolTile("mic.slash", tint: MacLook.warning, side: 30)
                Text(text).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            })
        case .inUse, nil:
            return nil
        }
        return AnyView(content
            .padding(12)
            .cardSurface()
            .padding(.horizontal, 16)
            .padding(.bottom, 12))
    }

    /// The host serves one device at a time, and the newest one wins. Coming
    /// straight back would take the Mac from whoever just picked it up, so
    /// this waits to be asked.
    private var replacedView: some View {
        let name = target
        return CenteredScreen {
            SymbolTile("arrow.left.arrow.right", side: 72)
        } title: {
            L("另一台设备已接管 \(name)", "Another Device Took Over \(name)")
        } line: {
            L("另一台 Mac 一次只能连接一台设备。待该设备使用完毕后，点击下方按钮即可重新接管。", "The other Mac serves one device at a time. When that device is done, click below to take it back.")
        } actions: {
            Button(L("重新接管", "Take Back")) { model.onConnect?(model.address) }
                .buttonStyle(.prominent)
                .keyboardShortcut(.defaultAction)
        }
    }

    @ViewBuilder private func pairingView(_ pairing: PickerModel.Pairing) -> some View {
        switch pairing {
        case .contacting(let host):
            WaitingScreen(title: L("正在联系 \(host)…", "Contacting \(host)…")) {
                Button(L("取消", "Cancel")) { model.onCancelPairing?() }
                    .buttonStyle(.secondary)
                    .keyboardShortcut(.cancelAction)
            }
        case .confirming(let code, let host):
            CenteredScreen {
                CodeDigits(code: code)
            } title: {
                L("正在与 \(host) 配对", "Pairing with \(host)")
            } line: {
                L("请确认 \(host) 显示了相同的数字，然后在 \(host) 上点击“允许”。", "Check that \(host) shows the same number, then click Allow on \(host).")
            } actions: {
                HStack(spacing: 12) {
                    ProgressView().controlSize(.small)
                    Button(L("取消", "Cancel")) { model.onCancelPairing?() }
                        .buttonStyle(.secondary)
                        .keyboardShortcut(.cancelAction)
                }
            }
        case .asking(let asks, let host, let left):
            PairingEntry(asks: asks, host: host, left: left, enter: { model.onEnterPairing?($0) },
                         cancel: { model.onCancelPairing?() })
        }
    }

    private var showsFooter: Bool {
        if model.notice != nil { return true }
        if case .inUse = model.microphone, model.status == .ready { return true }
        return false
    }

    /// A short line at the bottom: what the host said, or who is using the
    /// microphone.
    private var footer: some View {
        HStack(spacing: 8) {
            if let notice = model.notice {
                Image(systemName: "info.circle.fill").foregroundStyle(MacLook.accent)
                Text(notice)
                    .lineLimit(2)
                    .contentTransition(.opacity)
                    .help(notice)
            }
            Spacer(minLength: 8)
            if case .inUse(let apps) = model.microphone, model.status == .ready {
                // Modest, like the system's own indicator: who is listening.
                let names = apps.joined(separator: L("、", ", "))
                Label {
                    Text(apps.isEmpty
                         ? L("另一台 Mac 上的 App 正在使用麦克风", "An app on the other Mac is using this Mac's microphone")
                         : L("\(names) 正在使用麦克风", "Microphone in use by \(names)"))
                        .lineLimit(1)
                } icon: {
                    Image(systemName: "mic.fill").foregroundStyle(MacLook.warning)
                }
                // Whole: the notice beside it gives way instead.
                .fixedSize()
                .help(L("另一台 Mac 上的这些 App 正在使用这台 Mac 的麦克风。你可以在 Paperboat 菜单中关闭此功能。", "These apps on the other Mac are using this Mac's microphone. You can turn this off in the Paperboat menu."))
            }
        }
        .font(.system(size: 12))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 18)
        .padding(.vertical, 9)
        .background(MacLook.surface.opacity(0.6))
        .overlay(alignment: .top) { Rectangle().fill(MacLook.hairline).frame(height: 1) }
    }
}

// MARK: - Before a host is chosen

/// Choosing a Mac: the Macs found as large cards, or a pulse while still
/// looking, or what to do when there are none; below, typing an address
/// and the way to a Mac on another network, each one quiet row.
private struct Chooser: View {
    @ObservedObject var model: PickerModel

    private var failure: String? {
        if case .failed(let reason) = model.status { return reason }
        return nil
    }

    // Anchored at the top, a little way down the window, not centred: a
    // row that opens pushes what is under it down, and the rest stays
    // where it was (the owner, 2026-11-25).
    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                content
                    .padding(.top, max(0, geometry.size.height * 0.1))
                    .frame(maxWidth: .infinity, alignment: .top)
                    .overlayScrollers()
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    private var content: some View {
        VStack(spacing: 0) {
                header
                if !model.hostCards.isEmpty {
                    VStack(spacing: 10) {
                        ForEach(model.hostCards) { card in
                            HostCardView(card: card, paired: model.pairedIDs.contains(card.id),
                                         connected: model.group(for: card)?.state == .ready) { model.onChoose?(card.host) }
                        }
                    }
                    .padding(.top, 24)
                }
                MoreRows(model: model, prominentConnect: failure == nil && model.hostCards.isEmpty == false)
                    .padding(.top, 24)
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 24)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
    }

    /// One focal point, one title, at most one line, at most one prominent button.
    @ViewBuilder private var header: some View {
        if let failure {
            Hero {
                SymbolTile("exclamationmark.triangle.fill", tint: MacLook.warning, side: 64)
            } title: {
                L("未连接", "Not Connected")
            } line: {
                failure
            } actions: {
                HStack(spacing: 10) {
                    Button(L("重试", "Try Again")) { model.onConnect?(model.address) }
                        .buttonStyle(.prominent)
                        .keyboardShortcut(.defaultAction)
                    if model.failureCanPair {
                        Button(L("配对", "Pair")) { model.onPair?(model.address) }
                            .buttonStyle(.secondary)
                            .help(L("与该地址的 Mac 配对。", "Pair with the Mac at this address."))
                    }
                }
            }
        } else if model.sharing && model.hostCards.isEmpty {
            // This Mac shares its windows and nothing is here to connect
            // to: say how sharing stands, not that no Mac was found.
            Hero {
                AppIconView(side: 72)
            } title: {
                model.sharingReady != true ? L("窗口共享尚未就绪", "Window Sharing Isn’t Ready") : L("窗口共享已就绪", "Window Sharing Is Ready")
            } line: {
                model.sharingReady != true
                    ? (model.sharingIssue ?? L("正在检查共享状态…", "Checking sharing status…"))
                    : L("现可在另一台 Mac 的 Paperboat 中使用这台 Mac 的窗口。", "You can now use this Mac’s windows in Paperboat on another Mac.")
            } actions: {
                if model.sharingReady != true {
                    Button(L("打开 Paperboat Host 设置", "Open Paperboat Host Settings")) { model.onOpenHostSetup?() }
                        .buttonStyle(.prominent)
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button(L("打开 Paperboat Host 设置", "Open Paperboat Host Settings")) { model.onOpenHostSetup?() }
                        .buttonStyle(.secondary)
                }
            }
        } else {
            switch model.guide {
            case .choose where !model.hostCards.isEmpty:
                Hero {
                    AppIconView(side: 72)
                } title: {
                    L("选择一台 Mac", "Choose a Mac")
                } line: {
                    L("以下 Mac 正在共享其窗口。", "These Macs are sharing their windows.")
                }
            case .choose:
                Hero {
                    SearchPulse()
                        .padding(-24)
                } title: {
                    L("正在查找 Mac…", "Looking for Macs…")
                } line: {
                    L("另一台 Mac 必须在 Paperboat 中打开窗口共享。", "Window sharing must be turned on in Paperboat on the other Mac.")
                }
            case .localNetworkDenied:
                Hero {
                    SymbolTile("network.slash", tint: MacLook.warning, side: 64)
                } title: {
                    L("无本地网络权限", "No Local Network Permission")
                } line: {
                    L("没有此权限，Paperboat 将无法查找此网络上的 Mac。", "Without this permission, Paperboat cannot find Macs on this network.")
                } actions: {
                    Button(L("打开系统设置", "Open System Settings")) { model.onOpenLocalNetworkSettings?() }
                        .buttonStyle(.prominent)
                        .keyboardShortcut(.defaultAction)
                        .help(L("前往“隐私与安全性”→“本地网络”打开 Paperboat。", "Turn on Paperboat in Privacy & Security → Local Network."))
                }
            case .install, .notFound:
                Hero {
                    SymbolTile("desktopcomputer.trianglebadge.exclamationmark", tint: .secondary, side: 64)
                } title: {
                    model.guide == .notFound ? L("未找到已配对的 Mac", "Paired Mac Not Found") : L("未找到 Mac", "No Macs Found")
                } line: {
                    model.guide == .notFound
                        ? L("请检查已配对的 Mac 是否已开机、已在 Paperboat 中打开窗口共享，并处于同一网络。", "Check that your paired Mac is on, sharing its windows in Paperboat, and on the same network.")
                        : L("在另一台 Mac 上打开 Paperboat 并打开“共享这台 Mac 的窗口”后，它会显示在这里。", "Open Paperboat on the other Mac and turn on “Share This Mac’s Windows”. It will appear here.")
                } actions: {
                    HStack(spacing: 8) {
                        Button(L("重新查找", "Search Again")) { model.onSearchAgain?() }
                            .buttonStyle(.prominent)
                            .keyboardShortcut(.defaultAction)
                        HelpButton { model.onOpenLink?(PaperboatLinks.support) }
                    }
                }
            }
        }
    }
}

/// One Paperboat Host: a large card with its name and what is known of it.
private struct HostCardView: View {
    let card: PickerModel.HostCard
    let paired: Bool
    /// This Mac uses its windows now: choosing it shows them.
    var connected = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                SymbolTile("desktopcomputer", side: 44)
                VStack(alignment: .leading, spacing: 5) {
                    Text(card.host.name)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    HStack(spacing: 5) {
                        if connected {
                            Badge(MacsCopy.connected, tint: MacLook.success, symbol: "link")
                        }
                        if paired {
                            Badge(L("已配对", "Paired"), tint: MacLook.success, symbol: "checkmark")
                        }
                        if card.nearby {
                            Badge(L("本地网络", "Local Network"))
                        }
                        if card.overTailscale {
                            Badge(L("Tailscale", "Tailscale"), tint: .secondary)
                        }
                    }
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 13)
            .frame(maxWidth: .infinity, alignment: .leading)
            .cardSurface(highlighted: hovering)
            .contentShape(Rectangle())
        }
        .buttonStyle(CardButtonStyle())
        .help(card.host.address)
        .onHover { hovering = $0 }
    }
}

/// Below the Macs: typing an address, and the way to a Mac on another
/// network. Each is one row that opens in place.
private struct MoreRows: View {
    @ObservedObject var model: PickerModel
    /// Connect is the screen's one prominent button only when nothing
    /// else is.
    let prominentConnect: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            row(symbol: "network", title: L("另一网络上的 Mac（Tailscale）", "Mac on another network (Tailscale)"), open: $model.showingTailscale) {
                tailscaleSummary
            }
            if model.showingTailscale {
                tailscalePanel
                    .padding(.horizontal, 16)
                    .padding(.bottom, 14)
                    .transition(.opacity)
            }
            Rectangle().fill(MacLook.hairline).frame(height: 1).padding(.leading, 50)
            row(symbol: "keyboard", title: L("手动输入地址", "Enter an address manually"), open: $model.showingAddress) {
                EmptyView()
            }
            if model.showingAddress {
                addressField
                    .padding(.horizontal, 16)
                    .padding(.bottom, 14)
                    .transition(.opacity)
            }
            // The other way round: this Mac lends its windows.
            if model.canShare {
                Rectangle().fill(MacLook.hairline).frame(height: 1).padding(.leading, 50)
                row(symbol: "macwindow.on.rectangle", title: L("共享这台 Mac 的窗口", "Share this Mac's windows"), open: $model.showingShare) {
                    if model.sharing {
                        HStack(spacing: 5) {
                            Circle().fill(MacLook.success).frame(width: 6, height: 6)
                            Text(L("已打开", "On"))
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                if model.showingShare {
                    sharePanel
                        .padding(.horizontal, 16)
                        .padding(.bottom, 14)
                        .transition(.opacity)
                }
            }
        }
        .cardSurface()
        .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: model.showingAddress)
        .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: model.showingTailscale)
        .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: model.showingShare)
    }

    private var sharePanel: some View {
        HStack(spacing: 8) {
            Text(L("打开后，另一台 Mac 上的 Paperboat 可以使用这台 Mac 的窗口。", "When on, Paperboat on another Mac can use this Mac's windows."))
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Toggle("", isOn: Binding(get: { model.sharing }, set: { model.onShare?($0) }))
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 34)
    }

    private func row<Trailing: View>(symbol: String, title: String, open: Binding<Bool>,
                                     @ViewBuilder trailing: () -> Trailing) -> some View {
        Button { open.wrappedValue.toggle() } label: {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(MacLook.accent)
                    .frame(width: 22)
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                Spacer(minLength: 8)
                trailing()
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(open.wrappedValue ? 90 : 0))
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// Tailscale's state in a word, beside the row's title.
    @ViewBuilder private var tailscaleSummary: some View {
        if model.checkingTailscale && model.tailscale == nil {
            ProgressView().controlSize(.mini)
        } else if let summary = tailscaleSummaryText {
            HStack(spacing: 5) {
                Circle().fill(summary.on ? MacLook.success : Color.secondary.opacity(0.6)).frame(width: 6, height: 6)
                Text(summary.text)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private var tailscaleSummaryText: (text: String, on: Bool)? {
        guard let tailscale = model.tailscale else { return nil }
        switch tailscale.state {
        case .notInstalled: return (L("未安装", "Not Installed"), false)
        case .stopped: return (L("未运行", "Not Running"), false)
        case .needsLogin: return (L("未登录", "Not Signed In"), false)
        case .running: return (L("已连接", "Connected"), true)
        }
    }

    /// What Tailscale says, and what to do about it: on one line when
    /// there is no button, on two when there is.
    private var tailscalePanel: some View {
        let advice = TailscaleAdvice(model: model)
        let status = Text(advice?.text ?? L("通过 Tailscale 找到的 Mac 已显示在上方列表中。", "Macs found over Tailscale are listed above."))
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        return Group {
            if let button = advice?.button {
                VStack(alignment: .leading, spacing: 10) {
                    status
                    HStack(spacing: 8) {
                        Button(button) { model.onOpenTailscale?() }
                            .buttonStyle(.secondary)
                        Spacer(minLength: 0)
                        refreshTailscale
                    }
                }
            } else {
                HStack(spacing: 8) {
                    status
                    Spacer(minLength: 8)
                    refreshTailscale
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 34)
    }

    @ViewBuilder private var refreshTailscale: some View {
            if model.checkingTailscale {
                ProgressView().controlSize(.small).frame(width: 24)
            } else {
                Button { model.onCheckTailscale?() } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 13, weight: .medium))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help(L("重新检查 Tailscale", "Check Tailscale Again"))
            }
    }

    private var addressField: some View {
        HStack(spacing: 8) {
            TextField(L("主机名或 IP 地址", "Hostname or IP address"), text: $model.address)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .padding(.horizontal, 10)
                .frame(minHeight: 30)
                .background(MacLook.ground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(0.12)))
                .onSubmit { model.onConnect?(model.address) }
            if prominentConnect {
                Button(L("连接", "Connect")) { model.onConnect?(model.address) }
                    .buttonStyle(.prominent)
            } else {
                Button(L("连接", "Connect")) { model.onConnect?(model.address) }
                    .buttonStyle(.secondary)
            }
            Button(L("配对", "Pair")) { model.onPair?(model.address) }
                .buttonStyle(.secondary)
                .help(L("与该地址的 Mac 配对。", "Pair with the Mac at this address."))
        }
        .padding(.leading, 34)
    }
}

/// What to do about Tailscale, in one sentence, and the button that does it.
struct TailscaleAdvice {
    var text: String
    var button: String?

    /// What the other Mac needs when nothing is missing on this one.
    static var otherMac: String {
        L("要从其他网络连接，请在另一台 Mac 上打开 Tailscale 并登录同一账号。", "To connect from another network, open Tailscale on the other Mac and sign in to the same account.")
    }

    /// Nothing to say once it shows Macs that run Paperboat Host.
    init?(model: PickerModel) {
        guard let tailscale = model.tailscale else {
            text = L("正在检查 Tailscale…", "Checking Tailscale…")
            return
        }
        switch tailscale.state {
        case .notInstalled:
            text = L("要从其他网络连接，请在两台 Mac 上安装 Tailscale 并登录同一账号。", "To connect from another network, install Tailscale on both Macs and sign in to the same account.")
            button = L("下载 Tailscale", "Download Tailscale")
        case .stopped:
            text = model.tailscaleHasApp
                ? L("要从其他网络连接，请打开 Tailscale。", "To connect from another network, open Tailscale.")
                : L("要从其他网络连接，请在“终端”中运行 tailscale up。", "To connect from another network, run \"tailscale up\" in Terminal.")
            button = model.tailscaleHasApp ? L("打开 Tailscale", "Open Tailscale") : nil
        case .needsLogin:
            text = model.tailscaleHasApp
                ? L("要从其他网络连接，请登录 Tailscale。", "To connect from another network, sign in to Tailscale.")
                : L("要从其他网络连接，请在“终端”中运行 tailscale up 并登录。", "To connect from another network, run \"tailscale up\" in Terminal and sign in.")
            button = model.tailscaleHasApp ? L("打开 Tailscale", "Open Tailscale") : nil
        case .running:
            if !model.tailscaleHosts.isEmpty { return nil }
            let macs = tailscale.peers.filter(\.isMac)
            let online = macs.filter(\.online).map(\.name)
            if !online.isEmpty {
                let names = online.joined(separator: L("、", ", "))
                text = L("\(names) 无响应，请检查是否已打开窗口共享。", "No response from \(names). Check that window sharing is turned on.")
            } else if !macs.isEmpty {
                let names = macs.map(\.name).joined(separator: L("、", ", "))
                text = L("\(names) 当前离线，请将其唤醒并打开 Tailscale。", "\(names) is offline. Wake it and open Tailscale.")
            } else {
                text = Self.otherMac
            }
        }
    }
}

/// A screen with one thing in the middle: a focal point, a title, a line,
/// the buttons.
private struct CenteredScreen<Focus: View, Actions: View>: View {
    let focus: Focus
    let title: String
    let line: String?
    let actions: Actions

    init(@ViewBuilder focus: () -> Focus, title: () -> String, line: () -> String? = { nil },
         @ViewBuilder actions: () -> Actions = { EmptyView() }) {
        self.focus = focus()
        self.title = title()
        self.line = line()
        self.actions = actions()
    }

    var body: some View {
        VStack {
            Spacer(minLength: 20)
            Hero { focus } title: { title } line: { line } actions: { actions }
                .padding(.horizontal, 32)
            Spacer(minLength: 20)
        }
        .frame(maxWidth: .infinity)
    }
}

/// The top of a screen: a focal point, one title, at most one line, then
/// the buttons.
private struct Hero<Focus: View, Actions: View>: View {
    let focus: Focus
    let title: String
    let line: String?
    let actions: Actions

    init(@ViewBuilder focus: () -> Focus, title: () -> String, line: () -> String? = { nil },
         @ViewBuilder actions: () -> Actions = { EmptyView() }) {
        self.focus = focus()
        self.title = title()
        self.line = line()
        self.actions = actions()
    }

    var body: some View {
        VStack(spacing: 0) {
            focus
            Text(title)
                .font(.system(size: 22, weight: .bold))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 18)
            if let line {
                Text(line)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 440)
                    .padding(.top, 6)
            }
            actions
                .padding(.top, 18)
        }
    }
}

/// Connecting, or reaching the host to pair: the app's icon in a pulse.
private struct WaitingScreen<Actions: View>: View {
    let title: String
    let actions: Actions

    init(title: String, @ViewBuilder actions: () -> Actions = { EmptyView() }) {
        self.title = title
        self.actions = actions()
    }

    var body: some View {
        CenteredScreen {
            SearchPulse { AppIconView(side: 64) }
                .padding(-16)
        } title: {
            title
        } actions: {
            actions
        }
    }
}

/// The other Mac's number or password, typed here to pair with it. The
/// number goes off with its last digit.
private struct PairingEntry: View {
    let asks: PairingAsk
    let host: String
    let left: Int?
    let enter: (String) -> Void
    let cancel: () -> Void
    @State private var text = ""
    /// Typed and on its way to the other Mac.
    @State private var sent = false
    @FocusState private var focused: Bool

    var body: some View {
        CenteredScreen {
            switch asks {
            case .number: number
            case .password: password
            }
        } title: {
            L("与 \(host) 配对", "Pair with \(host)")
        } line: {
            line
        } actions: {
            HStack(spacing: 12) {
                Button(L("取消", "Cancel"), action: cancel)
                    .buttonStyle(.secondary)
                    .keyboardShortcut(.cancelAction)
                if asks == .password {
                    Button(L("配对", "Pair"), action: send)
                        .buttonStyle(.prominent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(text.isEmpty || sent)
                }
            }
        }
        .onAppear { focused = true }
        .onChange(of: left) {
            text = ""
            sent = false
            focused = true
        }
    }

    private var line: String {
        switch (asks, left) {
        case (.number, nil): L("请输入那台 Mac 上显示的数字。", "Enter the number shown on that Mac.")
        case (.number, _): L("数字不对，请重新输入。", "That number isn’t right. Try again.")
        case (.password, nil): L("请输入那台 Mac 的配对密码。", "Enter that Mac’s pairing password.")
        case (.password, _): L("密码不对，请重新输入。", "That password isn’t right. Try again.")
        }
    }

    private var number: some View {
        CodeDigits(code: text.padding(toLength: 6, withPad: " ", startingAt: 0), next: focused && !sent ? text.count : nil)
            .opacity(sent ? 0.5 : 1)
            .overlay {
                // Takes the keys; the boxes show them.
                TextField("", text: $text)
                    .textFieldStyle(.plain)
                    .foregroundStyle(.clear)
                    .tint(.clear)
                    .focused($focused)
                    .accessibilityLabel(L("请输入那台 Mac 上显示的数字。", "Enter the number shown on that Mac."))
            }
            .onChange(of: text) {
                let digits = String(text.filter { $0.isASCII && $0.isNumber }.prefix(6))
                if digits != text { return text = digits }
                if digits.count == 6 { send() }
            }
    }

    private var password: some View {
        SecureField(L("密码", "Password"), text: $text)
            .textFieldStyle(.plain)
            .font(.system(size: 17))
            .focused($focused)
            .disabled(sent)
            .padding(.horizontal, 14)
            .frame(width: 300, height: 44)
            .cardSurface()
    }

    private func send() {
        guard !sent, !text.isEmpty else { return }
        sent = true
        enter(text)
    }
}

/// The six digits of a pairing, large, in a monospaced face, in two groups
/// of three.
private struct CodeDigits: View {
    let code: String
    /// The box the next digit goes into, while they are typed.
    var next: Int?

    var body: some View {
        let digits = Array(code)
        HStack(spacing: 14) {
            group(digits.prefix(3), from: 0)
            group(digits.dropFirst(3), from: 3)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(PairingCode.display(code)))
    }

    private func group(_ digits: ArraySlice<Character>, from first: Int) -> some View {
        HStack(spacing: 6) {
            ForEach(Array(digits.enumerated()), id: \.offset) { place, digit in
                Text(String(digit))
                    .font(.system(size: 40, weight: .semibold, design: .monospaced))
                    .foregroundStyle(MacLook.accent)
                    .frame(width: 46, height: 60)
                    .cardSurface(highlighted: next == first + place)
            }
        }
    }
}

// MARK: - The connected window list

private enum PickerMatch: Hashable {
    case window(WindowKey)
    case app(AppPath)
}

private extension View {
    func pickerMatch(_ match: PickerMatch, selection: PickerMatch?, outset: CGFloat = 0) -> some View {
        overlay {
            if selection == match {
                RoundedRectangle(cornerRadius: 7 + outset, style: .continuous)
                    .strokeBorder(Color.accentColor, lineWidth: 2)
                    .padding(-outset)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityAddTraits(selection == match ? .isSelected : [])
        .id(match)
    }
}

/// The windows of the connected Mac, as pictures the way the iPhone app
/// shows them, or as a list grouped by app. The host's name and how many
/// windows it has are in the title bar row; at its right, the remote access
/// button, the switch between the two views and the settings.
private struct WindowList: View {
    @ObservedObject var model: PickerModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var selection: PickerMatch?
    @State private var resultsWidth: CGFloat = 0

    /// One measure for the edges and one for the space between things, so
    /// the search field and the cards share their edges and every gap is
    /// the same (the owner, 2026-11-26: gaps of all sizes; 2026-12-28: much
    /// smaller ones).
    static let gutter: CGFloat = 12
    /// Every space from top to bottom: under the search field, between a row
    /// of pictures and the next.
    static let gap: CGFloat = 10
    /// A row of the list view, a window's or an app's.
    static let rowHeight: CGFloat = 34
    private static let windowColumn = GridItem(.adaptive(minimum: 140, maximum: 240), spacing: gutter, alignment: .top)
    private static let tileColumn = GridItem(.adaptive(minimum: 84, maximum: 120), spacing: 8, alignment: .top)
    private static let appColumn = GridItem(.adaptive(minimum: 200), spacing: 0)

    /// One Mac's part of the list: what of it the search and the scope let through.
    private struct Section: Identifiable {
        let group: PickerModel.MacGroup
        let windows: [WindowInfo]
        let apps: [LaunchableApp]
        var id: Int { group.id }
        var isEmpty: Bool { windows.isEmpty && apps.isEmpty }
        var windowKeys: [WindowKey] { windows.map { WindowKey(mac: id, id: $0.id) } }
        var appKeys: [AppPath] { apps.map { AppPath(mac: id, path: $0.path) } }
    }

    private var searching: Bool { !model.search.trimmingCharacters(in: .whitespaces).isEmpty }

    /// A search looks through both; otherwise the one chosen beside the
    /// search field. A host that lists no apps always shows its windows.
    private var sections: [Section] {
        let both = searching
        return model.macs.map { group in
            Section(group: group,
                    windows: both || model.scope == .windows || group.apps.isEmpty ? model.shownWindows(of: group) : [],
                    apps: both || model.scope == .apps ? model.shownApps(of: group) : [])
        }
    }

    var body: some View {
        let shown = sections
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                searchField
                // Only for a host that says which apps it could open.
                if model.listsApps {
                    Picker(selection: $model.scope) {
                        Text(L("窗口", "Windows")).tag(PickerModel.Scope.windows)
                        Text(L("App", "Apps")).tag(PickerModel.Scope.apps)
                    } label: {
                        EmptyView()
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.large)
                    .fixedSize()
                    // A search shows both.
                    .disabled(searching)
                }
            }
                // The title bar has room of its own under its buttons.
                .padding(.horizontal, Self.gutter)
                .padding(.bottom, Self.gap)
            ScrollViewReader { proxy in
                ZStack {
                    results(shown, searching: searching)
                }
                .onChange(of: destination(in: shown)) { _, target in
                    if let target {
                        proxy.scrollTo(target.match)
                    } else {
                        selection = nil
                    }
                }
            }
            // Follow the windows as the Mac rearranges them. Typing or
            // clearing a search changes the same order but must keep up.
            .animation(nil, value: model.search)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: shown.flatMap(\.windowKeys))
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: model.listStyle)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: model.scope)
        }
        .onChange(of: model.search) { selection = nil }
        .onChange(of: model.scope) { selection = nil }
        .toolbar {
            // .automatic: at the right end of the row (.primaryAction is the
            // left end on the Mac).
            ToolbarItemGroup(placement: .automatic) {
                // About the one Mac connected: with several it would not say which.
                if model.tailscale != nil && !model.showsMacHeaders { awayButton }
                Picker(selection: $model.listStyle) {
                    Label(L("网格视图", "Grid View"), systemImage: "square.grid.2x2").tag(PickerModel.ListStyle.grid)
                        .help(L("网格视图", "Grid View"))
                    Label(L("列表视图", "List View"), systemImage: "list.bullet").tag(PickerModel.ListStyle.list)
                        .help(L("列表视图", "List View"))
                } label: {
                    Text(L("网格视图", "Grid View"))
                }
                .pickerStyle(.segmented)
                .labelStyle(.iconOnly)
                SettingsMenu(model: model)
            }
        }
    }

    @ViewBuilder private func results(_ sections: [Section], searching: Bool) -> some View {
        if !model.showsMacHeaders && sections.allSatisfy(\.isEmpty) {
            VStack(spacing: 0) {
                Spacer()
                if !searching {
                    ContentUnavailableView(L("另一台 Mac 上没有打开的窗口。", "No open windows on the other Mac."), systemImage: "macwindow")
                } else if !model.listsApps {
                    ContentUnavailableView(L("没有匹配的窗口。", "No matching windows."), systemImage: "magnifyingglass")
                } else {
                    ContentUnavailableView(LaunchCopy.noMatches, systemImage: "magnifyingglass")
                }
                Spacer()
            }
            .transition(.opacity)
        } else {
            ScrollView {
                VStack(spacing: Self.gap) {
                    ForEach(sections) { section in
                        // Several Macs: each under its name and state.
                        if model.showsMacHeaders {
                            MacHeader(group: section.group, model: model)
                            if section.isEmpty, section.group.state == .ready {
                                Text(searching ? (model.listsApps ? LaunchCopy.noMatches : L("没有匹配的窗口。", "No matching windows.")) : MacsCopy.noWindows)
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, WindowRow.inset)
                            }
                        }
                        if !section.windows.isEmpty {
                            switch model.listStyle {
                            case .grid: grid(section.windows, of: section.group).transition(.opacity)
                            case .list: list(section.windows, of: section.group).transition(.opacity)
                            }
                        }
                        if !section.apps.isEmpty {
                            launcher(section.apps, of: section.group, heading: searching)
                                .transition(.opacity)
                        }
                    }
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { resultsWidth = $0 }
                .padding(.horizontal, Self.gutter)
                .padding(.bottom, Self.gutter)
                .overlayScrollers()
            }
            .transition(.opacity)
        }
    }

    private func grid(_ shown: [WindowInfo], of group: PickerModel.MacGroup) -> some View {
        // As on the iPad: every picture stands in a box of one size, so a
        // tall window leaves no hole above the ones beside it.
        LazyVGrid(columns: [Self.windowColumn], spacing: Self.gap) {
            ForEach(shown) { window in
                let key = WindowKey(mac: group.id, id: window.id)
                WindowCard(window: window, icon: group.icons[window.pid], picture: group.pictures[window.id, default: .init()],
                           busy: model.pulling == key,
                           action: { model.onPull?(group.id, window) },
                           release: { model.onRelease?(group.id, window) })
                    .pickerMatch(.window(key), selection: selection, outset: 4)
                    .transition(.opacity)
            }
        }
    }

    /// A row per window, all alike and without boxes, an app's windows one
    /// after another (the owner's choice, 2026-12-28, over a card per app).
    private func list(_ shown: [WindowInfo], of group: PickerModel.MacGroup) -> some View {
        LazyVStack(spacing: 0) {
            ForEach(shown) { window in
                let key = WindowKey(mac: group.id, id: window.id)
                WindowRow(window: window, icon: group.icons[window.pid], busy: model.pulling == key,
                          action: { model.onPull?(group.id, window) },
                          release: { model.onRelease?(group.id, window) })
                    .pickerMatch(.window(key), selection: selection)
                    .transition(.opacity)
            }
        }
    }

    /// The other Mac's apps: a click opens one there and brings its window
    /// here. Icons with their names under them where windows are pictures,
    /// rows where they are rows. With a heading under the windows
    /// a search found.
    private func launcher(_ apps: [LaunchableApp], of group: PickerModel.MacGroup, heading: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if heading {
                Text(LaunchCopy.heading)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, WindowRow.inset)
                    .padding(.top, 4)
            }
            switch model.listStyle {
            case .grid:
                LazyVGrid(columns: [Self.tileColumn], spacing: 12) {
                    ForEach(apps) { app in
                        let key = AppPath(mac: group.id, path: app.path)
                        AppTile(app: app, icon: group.appIcons[app.path], busy: model.opening == key) {
                            model.onOpenApp?(group.id, app)
                        }
                        .pickerMatch(.app(key), selection: selection)
                    }
                }
            case .list:
                LazyVGrid(columns: [Self.appColumn], spacing: 0) {
                    ForEach(apps) { app in
                        let key = AppPath(mac: group.id, path: app.path)
                        AppRow(app: app, icon: group.appIcons[app.path], busy: model.opening == key) {
                            model.onOpenApp?(group.id, app)
                        }
                        .frame(height: Self.rowHeight)
                        .pickerMatch(.app(key), selection: selection)
                    }
                }
            }
        }
    }

    private var host: String { model.hostName }

    /// The iPad's icon for remote access, coloured once the Mac can be
    /// reached from anywhere. A click goes to the row on Tailscale under the
    /// list of Macs, which says how it stands and what to do.
    private var awayButton: some View {
        Button { model.onShowAway?() } label: {
            Label(L("远程访问", "Remote Access"), systemImage: "point.3.connected.trianglepath.dotted")
                .foregroundStyle(model.reachableFromAnywhere ? AnyShapeStyle(MacLook.accent) : AnyShapeStyle(.primary))
        }
        .accessibilityValue(model.reachableFromAnywhere ? L("跨网络可用", "Any Network") : L("仅限当前网络", "This Network Only"))
        .help(L("显示这台 Mac 切换到其他网络后是否仍可连接 \(host)。", "Whether this Mac can still reach \(host) from another network."))
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            PickerSearchField(prompt: L("搜索 App 和窗口", "Search apps and windows"), text: $model.search,
                              move: moveSelection, open: openSelection, deselect: { selection = nil })
                .frame(maxWidth: .infinity, alignment: .leading)
            if !model.search.isEmpty {
                Button { model.search = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, WindowRow.inset)
        .frame(height: 30)
        .cardSurface(corner: MacLook.rowCorner)
    }

    /// Use the same columns as the pictures and the launcher. Even in
    /// list view the apps can stand several to a row.
    private func rows(in shown: [Section]) -> [[PickerMatch]] {
        func columns(_ item: GridItem) -> Int {
            guard case .adaptive(let minimum, _) = item.size else { return 1 }
            let gap = item.spacing ?? 0
            return max(1, Int((resultsWidth + gap) / (minimum + gap)))
        }
        var rows: [[PickerMatch]] = []
        func append(_ matches: [PickerMatch], across count: Int) {
            for start in stride(from: 0, to: matches.count, by: count) {
                rows.append(Array(matches[start..<min(start + count, matches.count)]))
            }
        }
        let grid = model.listStyle == .grid
        let windows = grid ? columns(Self.windowColumn) : 1
        let apps = grid ? columns(Self.tileColumn) : columns(Self.appColumn)
        for section in shown where section.group.state == .ready {
            append(section.windowKeys.map(PickerMatch.window), across: windows)
            append(section.appKeys.map(PickerMatch.app), across: apps)
        }
        return rows
    }

    /// Keep the selection in sight when the list changes under it or
    /// switches between pictures and rows. A closed window loses its ring.
    private struct Destination: Equatable {
        let match: PickerMatch
        let row: Int
        let style: PickerModel.ListStyle
    }

    private func destination(in shown: [Section]) -> Destination? {
        guard let selection, let row = rows(in: shown).firstIndex(where: { $0.contains(selection) }) else { return nil }
        return Destination(match: selection, row: row, style: model.listStyle)
    }

    private func moveSelection(_ direction: MoveCommandDirection) -> Bool {
        // Left and Right move the insertion point until Up or Down has
        // taken the user into the results. Typing puts it back in the field.
        if selection == nil && (direction == .left || direction == .right) { return false }
        let rows = self.rows(in: sections)
        guard !rows.isEmpty else { return false }
        guard let current = selection, let row = rows.firstIndex(where: { $0.contains(current) }),
              let column = rows[row].firstIndex(of: current) else {
            selection = direction == .up ? rows.last?.last : rows.first?.first
            return true
        }
        switch direction {
        case .left:
            if column > 0 { selection = rows[row][column - 1] }
            else if row > 0 { selection = rows[row - 1].last }
        case .right:
            if column + 1 < rows[row].count { selection = rows[row][column + 1] }
            else if row + 1 < rows.count { selection = rows[row + 1].first }
        case .up, .down:
            let next = row + (direction == .up ? -1 : 1)
            if rows.indices.contains(next) { selection = rows[next][min(column, rows[next].count - 1)] }
        @unknown default:
            return false
        }
        return true
    }

    private func openSelection() {
        // A refresh can have moved or closed the window since the last
        // arrow. Look it up by number on the Mac that listed it.
        let shown = sections
        guard model.status == .ready, !model.addingMac,
              let match = selection ?? rows(in: shown).first?.first else { return }
        switch match {
        case .window(let key):
            guard let section = shown.first(where: { $0.id == key.mac }), section.group.state == .ready,
                  let window = section.windows.first(where: { $0.id == key.id }) else { return }
            model.onPull?(key.mac, window)
        case .app(let key):
            guard let section = shown.first(where: { $0.id == key.mac }), section.group.state == .ready,
                  let app = section.apps.first(where: { $0.path == key.path }) else { return }
            model.onOpenApp?(key.mac, app)
        }
    }
}

/// The menu under the connected Mac's name in the title bar: the Macs that
/// share their windows, the connected ones checked. A click on another
/// connects it as well; a click on a checked one leaves it. Disconnect
/// leaves them all and goes back to the list of Macs.
private struct SwitchMacItems: View {
    @ObservedObject var model: PickerModel

    var body: some View {
        ForEach(model.hostCards) { card in
            Toggle(isOn: Binding(get: { model.group(for: card) != nil }, set: { on in
                if let group = model.group(for: card) {
                    if !on { model.onDisconnectMac?(group.id) }
                } else if on {
                    model.onChoose?(card.host)
                }
            })) {
                Text(card.host.name)
            }
        }
        // Macs reached at an address typed in, which no card stands for.
        ForEach(typedIn) { group in
            Toggle(isOn: Binding(get: { true }, set: { on in if !on { model.onDisconnectMac?(group.id) } })) {
                Text(group.name)
            }
        }
        Divider()
        Button(MacsCopy.connectAnother) { model.onAddMac?() }
        Divider()
        Button(model.macs.count > 1 ? MacsCopy.disconnectAll : L("断开连接", "Disconnect")) { model.onDisconnect?() }
    }

    private var typedIn: [PickerModel.MacGroup] {
        model.macs.filter { group in !model.hostCards.contains { model.group(for: $0)?.id == group.id } }
    }
}

/// One Mac's heading in the list while several are connected: its name,
/// how its connection stands, and what can be done about that.
private struct MacHeader: View {
    let group: PickerModel.MacGroup
    @ObservedObject var model: PickerModel

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "desktopcomputer")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(MacLook.accent)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(group.name)
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    stateLabel
                }
                if let detail {
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .help(detail)
                }
            }
            Spacer(minLength: 8)
            actions
            Button(L("断开连接", "Disconnect")) { model.onDisconnectMac?(group.id) }
                .buttonStyle(.secondary)
                .controlSize(.small)
        }
        .padding(.horizontal, WindowRow.inset)
        .padding(.top, 4)
        .help(group.address)
    }

    @ViewBuilder private var stateLabel: some View {
        HStack(spacing: 5) {
            switch group.state {
            case .connecting:
                ProgressView().controlSize(.mini)
                Text(MacsCopy.connecting)
            case .ready:
                Circle().fill(MacLook.success).frame(width: 6, height: 6)
                Text(MacsCopy.connected)
            case .failed:
                Circle().fill(MacLook.warning).frame(width: 6, height: 6)
                Text(MacsCopy.notConnected)
            case .replaced:
                Circle().fill(Color.secondary.opacity(0.6)).frame(width: 6, height: 6)
                Text(MacsCopy.replaced)
            case .needsPairing:
                Circle().fill(MacLook.warning).frame(width: 6, height: 6)
                Text(MacsCopy.needsPairing)
            }
        }
        .font(.system(size: 12))
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }

    private var detail: String? {
        switch group.state {
        case .failed(let reason): return reason
        case .replaced: return MacsCopy.replacedDetail
        case .connecting, .ready, .needsPairing: return nil
        }
    }

    @ViewBuilder private var actions: some View {
        switch group.state {
        case .failed:
            Button(L("重试", "Try Again")) { model.onReconnect?(group.id) }
                .buttonStyle(.secondary)
                .controlSize(.small)
            if group.canPair {
                Button(L("配对", "Pair")) { model.onPairMac?(group.id) }
                    .buttonStyle(.secondary)
                    .controlSize(.small)
            }
        case .replaced:
            Button(L("重新接管", "Take Back")) { model.onReconnect?(group.id) }
                .buttonStyle(.secondary)
                .controlSize(.small)
        case .needsPairing:
            Button(L("配对", "Pair")) { model.onPairMac?(group.id) }
                .buttonStyle(.secondary)
                .controlSize(.small)
        case .connecting, .ready:
            EmptyView()
        }
    }
}

/// The gear at the right of the title bar row: the Settings window.
private struct SettingsMenu: View {
    @ObservedObject var model: PickerModel

    var body: some View {
        Button { model.onOpenSettings?() } label: {
            Label(L("设置", "Settings"), systemImage: "gearshape")
        }
        .help(L("设置", "Settings"))
    }
}

/// One window in the list view: its app's icon, its title with the app's name
/// in grey after it, where it is, and Send Back for one that is on this Mac.
/// A click brings it over.
private struct WindowRow: View {
    /// Between a row's highlight and what is in it.
    static let inset: CGFloat = 10
    /// The icon at the head of a row, a window's or an app's.
    static let iconSide: CGFloat = 22
    let window: WindowInfo
    let icon: NSImage?
    let busy: Bool
    let action: () -> Void
    let release: () -> Void
    @State private var hovering = false

    /// Many apps call their window by their own name, or not at all.
    private var named: Bool { !window.title.isEmpty && window.title != window.app }

    var body: some View {
        HStack(spacing: 8) {
            Button(action: action) {
                HStack(spacing: 10) {
                    AppGlyph(icon: icon, side: Self.iconSide)
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(named ? window.title : window.app)
                            .font(.system(size: 13))
                            .lineLimit(5)
                            .truncationMode(.middle)
                            .fixedSize(horizontal: false, vertical: true)
                        if named {
                            // Whole: a long title beside it wraps.
                            Text(window.app)
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .layoutPriority(1)
                        }
                    }
                    .padding(.vertical, 6)
                    Spacer(minLength: 0)
                    if busy {
                        ProgressView().controlSize(.small)
                    } else if window.onStage {
                        Badge(L("在此 Mac 上", "On This Mac")).fixedSize()
                    } else if let device = window.elsewhere {
                        Text(MacsCopy.elsewhere(device))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .layoutPriority(1)
                    } else if window.minimized {
                        Text(L("已最小化", "Minimized"))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    }
                }
                .frame(maxWidth: .infinity, minHeight: WindowList.rowHeight, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if window.onStage && !busy {
                Button(L("送回", "Send Back"), action: release)
                    .buttonStyle(.secondary)
                    .controlSize(.small)
                    .help(L("将此窗口送回另一台 Mac，窗口会保持打开。", "Send this window back to the other Mac. It stays open."))
            }
        }
        .padding(.horizontal, Self.inset)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(hovering ? Color.primary.opacity(0.08) : .clear))
        .onHover { hovering = $0 }
        .help(window.title.isEmpty ? window.app : window.app + " — " + window.title)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(window.title.isEmpty ? window.app : window.app + ", " + window.title)
    }
}

/// One app the other Mac could open, among the pictures: its icon, its name
/// under it.
private struct AppTile: View {
    let app: LaunchableApp
    let icon: NSImage?
    let busy: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                AppGlyph(icon: icon, side: 48)
                    .opacity(busy ? 0.35 : 1)
                    .overlay { if busy { ProgressView().controlSize(.small) } }
                Text(app.name)
                    .font(.system(size: 11))
                    .multilineTextAlignment(.center)
                    .lineLimit(2, reservesSpace: true)
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(hovering ? MacLook.accent.opacity(0.10) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(CardButtonStyle())
        .onHover { hovering = $0 }
        .help(LaunchCopy.tooltip(app.name))
        .accessibilityLabel(app.name)
    }
}

/// The same app among the rows.
private struct AppRow: View {
    let app: LaunchableApp
    let icon: NSImage?
    let busy: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                AppGlyph(icon: icon, side: WindowRow.iconSide)
                Text(app.name)
                    .font(.system(size: 13))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                if busy { ProgressView().controlSize(.small) }
            }
            .padding(.horizontal, WindowRow.inset)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(hovering ? Color.primary.opacity(0.08) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(LaunchCopy.tooltip(app.name))
        .accessibilityLabel(app.name)
    }
}

/// An app's icon, or its place until the icon has come.
private struct AppGlyph: View {
    let icon: NSImage?
    let side: CGFloat

    var body: some View {
        if let icon {
            Image(nsImage: icon).resizable().interpolation(.high).frame(width: side, height: side)
        } else {
            RoundedRectangle(cornerRadius: side * 0.22, style: .continuous)
                .fill(Color.primary.opacity(0.06))
                .padding(side * 0.08)
                .frame(width: side, height: side)
        }
    }
}

/// One window, as the iPad's list shows it: its picture in its own shape,
/// standing at the bottom of a box that is the same for every window, and
/// under it the app's icon and the window's title. A window that is on this
/// Mac has a teal ring and a button in its picture to send it back.
private struct WindowCard: View {
    let window: WindowInfo
    let icon: NSImage?
    @ObservedObject var picture: PickerModel.MacGroup.Picture
    let busy: Bool
    let action: () -> Void
    /// Sends a window that is here back to the other Mac.
    let release: () -> Void
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: MacLook.windowCorner, style: .continuous) }

    private var state: String? {
        if window.onStage { return nil }
        if let device = window.elsewhere { return MacsCopy.elsewhere(device) }
        return window.minimized ? L("已最小化", "Minimized") : nil
    }

    /// The part of a card the picture stands in, the same for all.
    private static let pictureShape: CGFloat = 4.0 / 3

    /// The window's own shape, width over height, for its place before the
    /// picture comes.
    private var windowShape: CGFloat {
        guard window.width > 0, window.height > 0 else { return 1.5 }
        return max(0.4, min(3, CGFloat(window.width) / CGFloat(window.height)))
    }

    var body: some View {
        VStack(spacing: 9) {
            Button(action: action) {
                Color.clear
                    .aspectRatio(Self.pictureShape, contentMode: .fit)
                    .overlay(alignment: .bottom) { thumbnail }
                    .contentShape(Rectangle())
            }
            .buttonStyle(CardButtonStyle())
            .overlay(alignment: .bottom) {
                if window.onStage && !busy {
                    Button(action: release) {
                        Text(L("送回", "Send Back"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white)
                            .fixedSize()
                            .padding(.horizontal, 11)
                            .padding(.vertical, 5)
                            .background(MacLook.action, in: Capsule())
                            // As easy to hit as a larger one.
                            .padding(8)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(L("将此窗口送回另一台 Mac，窗口会保持打开。", "Send this window back to the other Mac. It stays open."))
                }
            }
            HStack(alignment: .top, spacing: 6) {
                // The title should wrap the same way before the icon comes.
                Color.clear
                    .frame(width: 16, height: 16)
                    .overlay { if let icon { Image(nsImage: icon).resizable() } }
                VStack(alignment: .leading, spacing: 2) {
                    Text(window.title.isEmpty ? window.app : window.title)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(5)
                        .truncationMode(.middle)
                    // Another device has it (a click takes it from there), or
                    // it is minimized. Not on the picture: a phone's window is
                    // narrower than these words.
                    if let state {
                        Text(state)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(window.title.isEmpty ? window.app : window.app + " — " + window.title)
        }
        .onHover { hovering = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(window.title.isEmpty ? window.app : window.app + ", " + window.title)
        .accessibilityValue(window.onStage ? L("在此 Mac 上", "On This Mac") : state ?? "")
    }

    @ViewBuilder private var thumbnail: some View {
        ZStack(alignment: .bottom) {
            if let preview = picture.image {
                Image(nsImage: preview)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .transition(.opacity)
            } else {
                // Not here yet: the window's place, in its shape, with what is known of it.
                MacLook.surface
                    .aspectRatio(windowShape, contentMode: .fit)
                    .overlay {
                        if let icon {
                            Image(nsImage: icon).resizable().frame(width: 40, height: 40)
                        } else {
                            Image(systemName: "macwindow").font(.title).foregroundStyle(.tertiary)
                        }
                    }
                    .transition(.opacity)
            }
        }
        // Fade in the first picture. The rest replace it in place.
        .animation(picture.image == nil ? nil : .easeOut(duration: 0.18), value: picture.image != nil)
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(window.onStage ? AnyShapeStyle(MacLook.accent) : AnyShapeStyle(hovering ? MacLook.accent.opacity(0.5) : MacLook.hairline),
                               lineWidth: window.onStage ? 2.5 : (hovering ? 1.5 : 1))
        }
        .shadow(color: .black.opacity(hovering ? 0.22 : 0.14), radius: hovering ? 12 : 8, y: hovering ? 5 : 3)
        .overlay {
            if busy {
                ProgressView()
                    .controlSize(.regular)
                    .padding(12)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
        .opacity(window.minimized && !window.onStage ? 0.7 : 1)
        .scaleEffect(hovering && !reduceMotion ? 1.015 : 1)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: hovering)
    }
}
