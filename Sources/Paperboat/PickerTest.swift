import AppKit
import PaperboatClientKit
import PaperboatKit

/// `--picker-script <file>`, with `--network-fixture` and `--dump <dir>`:
/// steps run on the window list at launch, for looking at every screen
/// before a host is chosen and pressing its buttons. Nothing reaches the
/// network or the system: no host is connected to, every button only logs
/// what it would do (`picker-test: would …` in client.log).
///
///     {"wait": 1.0}
///     {"state": {"status": "choosing" | "connecting" | "failed" | "replaced"
///                | "contacting" | "confirming" | "askingNumber"
///                | "askingPassword", "reason": "…", "code": "123456", "left": 2,
///                "host": "Mac mini", "address": "mac-mini.local",
///                "sharing": true, "sharingReady": false}}
///     {"press": "connect" | "pair" | "cancel" | "takeBack" | "searchAgain"
///               | "openLocalNetwork" | "openTailscale" | "checkTailscale"
///               | "link" | "shareOn" | "shareOff" | "address" | "tailscale"
///               | "share"}
///                                   what that button does; the last three open
///                                   or close the address row, the Tailscale
///                                   row and the row for sharing this Mac
///     {"press": "choose", "host": "Mac mini"}   a click on that Mac's card
///     {"type": "mac-mini.local"}    the address field's text
///     {"shot": "name"}              the window as name.png, the state as
///                                   name.json, in --dump
///     {"quit": true}
final class PickerTest {
    private let steps: [[String: Any]]
    private let model: PickerModel
    private weak var app: ClientApp?
    private var index = 0

    init?(file: String, model: PickerModel, app: ClientApp) {
        guard let data = FileManager.default.contents(atPath: file),
              let steps = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            Log.error("picker-test: cannot read \(file)")
            return nil
        }
        self.steps = steps
        self.model = model
        self.app = app
        model.onConnect = { Log.info("picker-test: would connect to \($0)") }
        model.onChoose = { Log.info("picker-test: would connect to \($0.name) at \($0.address)") }
        model.onPair = { Log.info("picker-test: would pair with \($0)") }
        model.onCancelPairing = { Log.info("picker-test: would cancel pairing") }
        model.onEnterPairing = { Log.info("picker-test: would pair with \($0.count) characters") }
        model.onSearchAgain = { Log.info("picker-test: would look for hosts again") }
        model.onOpenLocalNetworkSettings = { Log.info("picker-test: would open \(HostSearch.localNetworkSettingsURL.absoluteString)") }
        model.onOpenTailscale = { Log.info("picker-test: would open Tailscale") }
        model.onCheckTailscale = { Log.info("picker-test: would check Tailscale again") }
        model.onOpenMicrophoneSettings = { Log.info("picker-test: would open microphone settings") }
        model.onOpenLink = { Log.info("picker-test: would open \($0.absoluteString)") }
        model.onShare = { Log.info("picker-test: would turn sharing \($0 ? "on" : "off")") }
        model.onPull = { Log.info("picker-test: would bring over \($1.id) of Mac \($0)") }
        model.onRelease = { Log.info("picker-test: would send back \($1.id) of Mac \($0)") }
    }

    func start() {
        Log.info("picker-test: \(steps.count) steps")
        next()
    }

    private func next() {
        guard index < steps.count else { return }
        let step = steps[index]
        index += 1
        var delay = 0.15
        if let seconds = step["wait"] as? Double {
            delay = seconds
        } else if let state = step["state"] as? [String: Any] {
            apply(state)
            delay = 0.6
        } else if let text = step["type"] as? String {
            model.address = text
        } else if let press = step["press"] as? String {
            Log.info("picker-test: pressing \(press)")
            self.press(press, host: step["host"] as? String)
            delay = 0.8
        } else if let name = step["shot"] as? String {
            app?.dump(name: name)
            app?.shootPicker(named: name)
            delay = 1.0
        } else if step["quit"] as? Bool == true {
            app?.quit()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.next() }
    }

    private func apply(_ state: [String: Any]) {
        let host = state["host"] as? String ?? "Mac mini"
        if let address = state["address"] as? String { model.address = address }
        model.hostName = state["hostName"] as? String ?? model.hostName
        switch state["status"] as? String ?? "choosing" {
        case "connecting": model.status = .connecting
        case "failed": model.status = .failed(state["reason"] as? String ?? "")
        case "replaced": model.status = .replaced
        case "contacting": model.status = .pairing(.contacting(host))
        case "confirming": model.status = .pairing(.confirming(code: state["code"] as? String ?? "000000", host: host))
        case "askingNumber": model.status = .pairing(.asking(.number, host: host, left: state["left"] as? Int))
        case "askingPassword": model.status = .pairing(.asking(.password, host: host, left: state["left"] as? Int))
        default: model.status = .choosing
        }
        if let sharing = state["sharing"] as? Bool { model.sharing = sharing }
        if let ready = state["sharingReady"] as? Bool { model.sharingReady = ready }
        Log.info("picker-test: status \(model.status)")
    }

    private func press(_ name: String, host: String?) {
        switch name {
        case "connect", "tryAgain", "takeBack": model.onConnect?(model.address)
        case "pair": model.onPair?(model.address)
        case "cancel": model.onCancelPairing?()
        case "searchAgain": model.onSearchAgain?()
        case "openLocalNetwork": model.onOpenLocalNetworkSettings?()
        case "openTailscale": model.onOpenTailscale?()
        case "checkTailscale": model.onCheckTailscale?()
        case "link": model.onOpenLink?(PaperboatLinks.support)
        case "address": model.showingAddress.toggle()
        case "tailscale": model.showingTailscale.toggle()
        case "share": model.showingShare.toggle()
        case "shareOn": model.onShare?(true)
        case "shareOff": model.onShare?(false)
        case "choose":
            guard let card = model.hostCards.first(where: { $0.host.name == host }) else {
                return Log.error("picker-test: no card for \(host ?? "nil")")
            }
            model.onChoose?(card.host)
        default:
            Log.error("picker-test: nothing to press for \(name)")
        }
    }
}
