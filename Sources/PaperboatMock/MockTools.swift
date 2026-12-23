import AppKit
import PaperboatKit

/// The Remote tab's tools on the made-up Mac: a status that moves a little
/// over time, a few running apps (the demo's names, with this Mac's icons
/// for them), quitting that takes them off the list, links that are only
/// printed, and made-up network interfaces to wake it by. Every command is
/// printed. Nothing here touches this Mac: no app quits, no link opens.
final class MockTools {
    static let shared = MockTools()

    /// Made-up interfaces: locally administered hardware addresses and a
    /// documentation network (192.0.2.0/24), which no real Mac has.
    static let wake = [WakeTarget(hardware: "02:00:5e:10:00:01", broadcast: "192.0.2.255"),
                       WakeTarget(hardware: "02:00:5e:10:00:02", broadcast: "192.0.2.255")]

    private struct App {
        var pid: Int32
        var name: String
        var chinese: String
        var bundleID: String
        var path: String
        var notResponding = false
    }

    private var apps = [
        App(pid: 501, name: "Finder", chinese: "访达", bundleID: RunningApps.finder, path: "/System/Library/CoreServices/Finder.app"),
        App(pid: 502, name: "Notes", chinese: "备忘录", bundleID: "com.apple.Notes", path: "/System/Applications/Notes.app"),
        App(pid: 503, name: "Terminal", chinese: "终端", bundleID: "com.apple.Terminal", path: "/System/Applications/Utilities/Terminal.app"),
        App(pid: 504, name: "Calculator", chinese: "计算器", bundleID: "com.apple.calculator", path: "/System/Applications/Calculator.app"),
        // Hangs: a quit is asked for and it stays; a force quit ends it.
        App(pid: 505, name: "TextEdit", chinese: "文本编辑", bundleID: "com.apple.TextEdit", path: "/System/Applications/TextEdit.app",
            notResponding: true),
        App(pid: 506, name: "Music", chinese: "音乐", bundleID: "com.apple.Music", path: "/System/Applications/Music.app"),
        App(pid: 507, name: "Safari", chinese: "Safari浏览器", bundleID: "com.apple.Safari", path: "/Applications/Safari.app"),
    ]
    private let started = Date()
    private var icons: [String: Data] = [:]

    /// `chinese`: the apps named as a Mac set to Chinese names them (`--demo-language zh`).
    func handle(_ request: MacToolsRequest, chinese: Bool, send: @escaping (MacToolsReply) -> Void) {
        switch request {
        case .status:
            print("mock: tools status")
            send(.status(status()))
        case .runningApps:
            print("mock: tools running apps (\(apps.count))")
            send(.runningApps(list(chinese: chinese)))
        case .appIcons(let pids, let side):
            print("mock: tools icons of \(pids.map(String.init).joined(separator: ",")) at \(side) px")
            send(.appIcons(pids.compactMap { pid in
                apps.first { $0.pid == pid }.flatMap { icon($0, side: min(max(side, 16), 256)) }.map { AppIcon(pid: pid, png: $0) }
            }))
        case .quit(let pid, let force):
            let listed = list(chinese: chinese)
            guard let index = apps.firstIndex(where: { $0.pid == pid }), RunningApps.permits(quit: pid, force: force, in: listed) else {
                print("mock: tools quit \(pid)\(force ? " (force)" : "") refused: not an app it offers to quit")
                return send(.quit(AppQuitResult(pid: pid, name: "", force: force, ended: false)))
            }
            let app = apps[index]
            let name = chinese ? app.chinese : app.name
            print("mock: tools \(app.bundleID == RunningApps.finder ? "relaunch" : force ? "force quit" : "quit") \(app.name) (\(pid))")
            // A real app takes a moment; one that hangs ignores a plain quit.
            let ended = force || !app.notResponding
            DispatchQueue.main.asyncAfter(deadline: .now() + (ended ? 0.6 : 2)) {
                if ended, let index = self.apps.firstIndex(where: { $0.pid == pid }) {
                    if app.bundleID == RunningApps.finder {
                        // Finder starts again by itself, as another process.
                        self.apps[index].pid = (self.apps.map(\.pid).max() ?? 500) + 1
                    } else {
                        self.apps.remove(at: index)
                    }
                }
                print("mock: tools \(app.name) \(ended ? "ended" : "is still running")")
                send(.quit(AppQuitResult(pid: pid, name: name, force: force, ended: ended)))
            }
        case .openLink(let text):
            guard let url = WebLink.accepted(text) else {
                print("mock: tools open link refused: \(text.debugDescription)")
                return send(.linkOpened(LinkOpenResult(url: text, opened: false)))
            }
            print("mock: tools open link \(url.absoluteString)")
            send(.linkOpened(LinkOpenResult(url: text, opened: true)))
        }
    }

    private func list(chinese: Bool) -> [RunningApp] {
        RunningApps.list(apps.map { RunningApps.Candidate(pid: $0.pid, name: chinese ? $0.chinese : $0.name, bundleID: $0.bundleID, regular: true) },
                         host: 0, notResponding: { pid in self.apps.first { $0.pid == pid }?.notResponding ?? false })
    }

    /// Made-up readings that drift with the seconds since it started.
    private func status() -> MacStatus {
        let t = Date().timeIntervalSince(started)
        let wave = sin(t / 9)
        // Charging from 76 %, a point every 20 seconds; warm for 20 seconds a minute.
        let level = 76 + Int(t / 20) % 24
        let warm = Int(t / 20) % 3 == 1
        return MacStatus(battery: MacStatus.Battery(level: level, charging: true, onPower: true),
                         cpu: 0.18 + 0.12 * wave + 0.03 * sin(t * 1.7),
                         memory: Int(t / 30) % 4 == 2 ? .elevated : .normal,
                         disk: MacStatus.Disk(free: 123_400_000_000 - Int64(t) * 1_000_000, total: 494_380_000_000),
                         uptime: 3 * 86_400 + 4 * 3_600 + 17 * 60 + t,
                         thermal: warm ? .elevated : .normal)
    }

    /// The app's icon as this Mac has it, as the demo windows' icons are.
    private func icon(_ app: App, side: Int) -> Data? {
        let key = "\(app.path)-\(side)"
        if let png = icons[key] { return png }
        // Safari is a link into the system's own volume; a link's icon wears an arrow.
        let image = NSWorkspace.shared.icon(forFile: (app.path as NSString).resolvingSymlinksInPath)
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        NSGraphicsContext.restoreGraphicsState()
        let png = rep.representation(using: .png, properties: [:])
        icons[key] = png
        return png
    }
}
