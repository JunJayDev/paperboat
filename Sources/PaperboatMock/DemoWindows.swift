import AppKit

// What `--demo` serves instead of the test windows: four windows that
// look like ordinary Mac apps (Notes, Terminal, Calculator, TextEdit), for
// pictures of the client such as the README's animation. `--demo-set code`
// serves a Mac someone writes an app on instead, for the App Store
// pictures of the iPhone and iPad app: in Terminal a coding agent at work,
// another waiting to be allowed an edit, and a build; and Xcode. None of
// them is an app the iPhone or iPad has itself.
// All but Calculator take the size a client lays them out to, as the apps'
// own windows do, and Terminal's lines wrap to it. In Chinese, the apps,
// their menus and what is in them are as a Mac set to Chinese shows them
// (Xcode has no Chinese).
//
// Each window is a real AppKit window that is never shown: its frame view,
// title bar and toolbar included, is drawn once into a picture at twice its
// size. Only the contents are drawn by hand, and the three buttons of the
// front window are painted in their colours, since a window that was never
// key draws them grey.

struct DemoApp {
    var id: UInt32
    var pid: Int32
    var name: String
    var bundleID: String
    /// Where the app is on this Mac, for its icon.
    var path: String
    var title: String
    /// Where it is put on the stage when fetched: Terminal lies over the
    /// lower left of Notes, as in the README's animation.
    var origin: CGPoint
    var size: CGSize
    /// The menu bar's titles, the app menu first, each with a few items.
    var menus: [(title: String, items: [String])]
    var kind: DemoKind
}

/// What a demo window is drawn as.
enum DemoKind {
    case notes, terminal, calculator, textEdit, xcode
    /// A coding agent in Terminal at work; and one waiting to be allowed an edit.
    case agent, agentAsking
    /// A picture from a folder (`--demo-windows`), at its own size only.
    case picture
}

/// Which Mac the demo windows make up (`--demo-set`).
enum DemoSet: String {
    /// Notes, Terminal, Calculator and TextEdit: the README's animation.
    case everyday
    /// Someone writing an app: the App Store pictures.
    case code
}

/// Whether the windows' contents are in Chinese (`--demo-language zh`).
private var chinese = false

/// Which set of windows this is.
private var demoSet = DemoSet.everyday

/// `english`, or `chinese` when the windows are in Chinese.
private func t(_ english: String, _ inChinese: String) -> String { chinese ? inChinese : english }

final class DemoWindows {
    let dark: Bool
    let apps: [DemoApp]
    private var pictures: [String: CGImage] = [:]
    /// Where each window's close button is, from its top-left corner.
    private var closeButtons: [UInt32: CGRect] = [:]
    private var icons: [String: Data] = [:]

    /// `font`: `--demo-set code`'s Terminal font, in points.
    init(dark: Bool, language: String? = nil, set: DemoSet = .everyday, font: Double? = nil) {
        self.dark = dark
        chinese = language?.hasPrefix("zh") == true
        demoSet = set
        if let font { codeFont = max(9, min(32, font)) }
        _ = NSApplication.shared
        func menus(_ list: [(String, [String])]) -> [(title: String, items: [String])] { list.map { (title: $0.0, items: $0.1) } }
        if set == .code {
            apps = Self.codeApps(menus)
            return
        }
        apps = [
            DemoApp(id: 201, pid: 21, name: t("Notes", "备忘录"), bundleID: "com.apple.Notes",
                    path: "/System/Applications/Notes.app", title: t("Notes", "备忘录"), origin: CGPoint(x: 120, y: 90),
                    size: CGSize(width: 640, height: 420),
                    menus: menus(chinese
                        ? [("备忘录", ["关于备忘录", "设置…", "退出备忘录"]), ("文件", ["新建备忘录", "新建文件夹"]),
                           ("编辑", ["撤销", "拷贝", "粘贴", "全选"]), ("格式", ["标题", "正文", "核对清单"]),
                           ("显示", ["显示文件夹", "以列表显示"]), ("窗口", ["最小化", "缩放"]), ("帮助", ["备忘录帮助"])]
                        : [("Notes", ["About Notes", "Settings…", "Quit Notes"]), ("File", ["New Note", "New Folder"]),
                           ("Edit", ["Undo", "Copy", "Paste", "Select All"]), ("Format", ["Title", "Body", "Checklist"]),
                           ("View", ["Show Folders", "as List"]), ("Window", ["Minimize", "Zoom"]), ("Help", ["Notes Help"])]),
                    kind: .notes),
            DemoApp(id: 202, pid: 22, name: t("Terminal", "终端"), bundleID: "com.apple.Terminal",
                    path: "/System/Applications/Utilities/Terminal.app", title: "paperboat — -zsh — 80×24", origin: CGPoint(x: 60, y: 270),
                    size: CGSize(width: 600, height: 380),
                    menus: menus(chinese
                        ? [("终端", ["关于终端", "设置…", "退出终端"]), ("Shell", ["新建窗口", "新建标签页"]),
                           ("编辑", ["拷贝", "粘贴", "全选"]), ("显示", ["放大", "缩小"]),
                           ("窗口", ["最小化", "缩放"]), ("帮助", ["终端帮助"])]
                        : [("Terminal", ["About Terminal", "Settings…", "Quit Terminal"]), ("Shell", ["New Window", "New Tab"]),
                           ("Edit", ["Copy", "Paste", "Select All"]), ("View", ["Bigger", "Smaller"]),
                           ("Window", ["Minimize", "Zoom"]), ("Help", ["Terminal Help"])]),
                    kind: .terminal),
            DemoApp(id: 203, pid: 23, name: t("Calculator", "计算器"), bundleID: "com.apple.calculator",
                    path: "/System/Applications/Calculator.app", title: t("Calculator", "计算器"), origin: CGPoint(x: 900, y: 90),
                    size: CGSize(width: 232, height: 400),
                    menus: menus(chinese
                        ? [("计算器", ["关于计算器", "退出计算器"]), ("编辑", ["拷贝", "粘贴"]),
                           ("显示", ["基本", "科学"]), ("转换", ["货币", "长度"]),
                           ("窗口", ["最小化"]), ("帮助", ["计算器帮助"])]
                        : [("Calculator", ["About Calculator", "Quit Calculator"]), ("Edit", ["Copy", "Paste"]),
                           ("View", ["Basic", "Scientific"]), ("Convert", ["Currency", "Length"]),
                           ("Window", ["Minimize"]), ("Help", ["Calculator Help"])]),
                    kind: .calculator),
            DemoApp(id: 204, pid: 24, name: t("TextEdit", "文本编辑"), bundleID: "com.apple.TextEdit",
                    path: "/System/Applications/TextEdit.app", title: t("Island Weekend.rtf", "海岛周末.rtf"), origin: CGPoint(x: 200, y: 200),
                    size: CGSize(width: 580, height: 400),
                    menus: menus(chinese
                        ? [("文本编辑", ["关于文本编辑", "设置…", "退出文本编辑"]), ("文件", ["新建", "打开…"]),
                           ("编辑", ["撤销", "拷贝", "粘贴"]), ("格式", ["字体", "文本"]), ("显示", ["实际大小"]),
                           ("窗口", ["最小化", "缩放"]), ("帮助", ["文本编辑帮助"])]
                        : [("TextEdit", ["About TextEdit", "Settings…", "Quit TextEdit"]), ("File", ["New", "Open…"]),
                           ("Edit", ["Undo", "Copy", "Paste"]), ("Format", ["Font", "Text"]), ("View", ["Actual Size"]),
                           ("Window", ["Minimize", "Zoom"]), ("Help", ["TextEdit Help"])]),
                    kind: .textEdit),
        ]
    }

    /// The windows of `--demo-set code`. The Terminal windows belong to one Terminal.
    private static func codeApps(_ menus: ([(String, [String])]) -> [(title: String, items: [String])]) -> [DemoApp] {
        let terminalPath = "/System/Applications/Utilities/Terminal.app"
        let terminalMenus = menus(chinese
            ? [("终端", ["关于终端", "设置…", "退出终端"]), ("Shell", ["新建窗口", "新建标签页"]),
               ("编辑", ["拷贝", "粘贴", "全选"]), ("显示", ["放大", "缩小"]),
               ("窗口", ["最小化", "缩放"]), ("帮助", ["终端帮助"])]
            : [("Terminal", ["About Terminal", "Settings…", "Quit Terminal"]), ("Shell", ["New Window", "New Tab"]),
               ("Edit", ["Copy", "Paste", "Select All"]), ("View", ["Bigger", "Smaller"]),
               ("Window", ["Minimize", "Zoom"]), ("Help", ["Terminal Help"])])
        return [
            DemoApp(id: 301, pid: 31, name: t("Terminal", "终端"), bundleID: "com.apple.Terminal", path: terminalPath,
                    title: "tides — agent — 96×28", origin: CGPoint(x: 70, y: 70), size: CGSize(width: 700, height: 470),
                    menus: terminalMenus, kind: .agent),
            DemoApp(id: 302, pid: 31, name: t("Terminal", "终端"), bundleID: "com.apple.Terminal", path: terminalPath,
                    title: "tides — -zsh — 80×24", origin: CGPoint(x: 820, y: 430), size: CGSize(width: 600, height: 380),
                    menus: terminalMenus, kind: .terminal),
            // Xcode has no Chinese: its menus are the same on a Mac set to Chinese.
            DemoApp(id: 303, pid: 33, name: "Xcode", bundleID: "com.apple.dt.Xcode", path: "/Applications/Xcode.app",
                    title: "Tides — TideRow.swift", origin: CGPoint(x: 260, y: 150), size: CGSize(width: 980, height: 600),
                    menus: menus([("Xcode", ["About Xcode", "Settings…", "Quit Xcode"]), ("File", ["New", "Open…", "Save"]),
                                  ("Edit", ["Undo", "Copy", "Paste", "Select All"]), ("View", ["Navigators", "Editor"]),
                                  ("Find", ["Find…", "Find in Project…"]), ("Navigate", ["Jump to Definition"]),
                                  ("Editor", ["Show Completions", "Structure"]),
                                  ("Product", ["Run", "Test", "Build", "Clean Build Folder…"]),
                                  ("Debug", ["Pause", "Continue"]), ("Window", ["Minimize", "Zoom"]), ("Help", ["Xcode Help"])]),
                    kind: .xcode),
            DemoApp(id: 304, pid: 31, name: t("Terminal", "终端"), bundleID: "com.apple.Terminal", path: terminalPath,
                    title: "tides-release — agent — 80×24", origin: CGPoint(x: 900, y: 100), size: CGSize(width: 600, height: 400),
                    menus: terminalMenus, kind: .agentAsking),
        ]
    }

    /// `--demo-windows <folder>`: pictures as windows, for the App Store
    /// pictures. `windows.json` there says
    /// `{"windows": [{"app", "title", "image", "icon", "close"}]}`, with PNGs
    /// beside it, each at twice its window's size; `close`: where the close
    /// button is, [x, y, width, height] in points.
    init(folder: URL) throws {
        struct Manifest: Decodable {
            struct Window: Decodable { var app, title, image, icon: String; var close: [Double] }
            var windows: [Window]
        }
        func unreadable(_ name: String) -> CocoaError {
            CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: folder.appendingPathComponent(name).path])
        }
        dark = false
        _ = NSApplication.shared
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: folder.appendingPathComponent("windows.json")))
        var apps: [DemoApp] = []
        for (index, window) in manifest.windows.enumerated() {
            guard let source = CGImageSourceCreateWithURL(folder.appendingPathComponent(window.image) as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw unreadable(window.image) }
            let id = UInt32(401 + index)
            pictures["\(id)-false"] = image
            pictures["\(id)-true"] = image
            if window.close.count == 4 {
                closeButtons[id] = CGRect(x: window.close[0], y: window.close[1], width: window.close[2], height: window.close[3])
            }
            apps.append(DemoApp(id: id, pid: Int32(41 + index), name: window.app, bundleID: "dev.paperboat.demo.\(index)",
                                path: folder.appendingPathComponent(window.icon).path, title: window.title,
                                origin: CGPoint(x: 40 * index, y: 40 * index),
                                size: CGSize(width: Double(image.width) / 2, height: Double(image.height) / 2), menus: [], kind: .picture))
        }
        self.apps = apps
    }

    var inChinese: Bool { chinese }

    func app(_ id: UInt32) -> DemoApp? { apps.first { $0.id == id } }

    /// The app's icon as this Mac has it, a PNG `side` pixels square.
    func icon(pid: Int32, side: Int) -> Data? {
        guard let app = apps.first(where: { $0.pid == pid }) else { return nil }
        let key = "\(pid)-\(side)"
        if let png = icons[key] { return png }
        guard let image = app.kind == .picture ? NSImage(contentsOfFile: app.path) : NSWorkspace.shared.icon(forFile: app.path) else { return nil }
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

    /// The window at twice its size, as the front window (`active`) or one
    /// behind it. `size`: the whole window's, title bar included, when it
    /// was asked for another than its own (a client lays it out to fit).
    func picture(_ id: UInt32, active: Bool, size: CGSize? = nil) -> CGImage? {
        // A copy made by --windows looks like the window it is of.
        let id = id % MockHost.copies
        var wanted = size.map { CGSize(width: $0.width.rounded(), height: $0.height.rounded()) }
        if let own = pictures["\(id)-false"], wanted == CGSize(width: Double(own.width) / 2, height: Double(own.height) / 2) {
            wanted = nil
        }
        let key = wanted.map { "\(id)-\(active)-\(Int($0.width))x\(Int($0.height))" } ?? "\(id)-\(active)"
        if let image = pictures[key] { return image }
        guard let app = app(id) else { return nil }
        if app.kind == .picture { return pictures["\(id)-false"] }
        // A window dragged to many sizes leaves many pictures; its own stay.
        if pictures.count > 48 { pictures = pictures.filter { $0.key.split(separator: "-").count == 2 } }
        let image = render(app, active: active, size: wanted)
        pictures[key] = image
        return image
    }

    /// Whether the window can be made larger or smaller, as its app's can:
    /// Calculator's cannot, nor a picture.
    func resizable(_ id: UInt32) -> Bool { app(id)?.kind != .calculator && app(id)?.kind != .picture }

    /// The smallest whole window the app allows.
    func minimumSize(_ id: UInt32) -> CGSize {
        guard resizable(id) else { return windowSize(id) }
        switch app(id)?.kind {
        case .notes: return CGSize(width: 420, height: 300)
        case .xcode: return CGSize(width: 480, height: 300)
        default: return CGSize(width: 320, height: 200)
        }
    }

    /// Writes every window's pictures, front and behind (`<id>-active.png`,
    /// `<id>-inactive.png`), its app's icon (`<pid>-icon.png`, 256 pixels)
    /// and `windows.json` (id, pid, app, title, size in points, the menu
    /// bar's titles), for drawing the host's own screen without the mock
    /// (Scripts/readme-demo.swift). `size`: every window that size, title
    /// bar included, instead of its own.
    func export(to directory: URL, size: CGSize? = nil) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        func write(_ image: CGImage, _ name: String) throws {
            let url = directory.appendingPathComponent(name)
            guard let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
            }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path]) }
        }
        var entries: [[String: Any]] = []
        for app in apps {
            guard let active = picture(app.id, active: true, size: size),
                  let inactive = picture(app.id, active: false, size: size) else { continue }
            try write(active, "\(app.id)-active.png")
            try write(inactive, "\(app.id)-inactive.png")
            try icon(pid: app.pid, side: 256)?.write(to: directory.appendingPathComponent("\(app.pid)-icon.png"))
            let size = size ?? windowSize(app.id)
            entries.append(["id": app.id, "pid": app.pid, "app": app.name, "title": app.title,
                            "width": size.width, "height": size.height,
                            "menus": app.menus.map(\.title)])
        }
        let data = try JSONSerialization.data(withJSONObject: ["windows": entries], options: [.prettyPrinted, .sortedKeys])
        try data.write(to: directory.appendingPathComponent("windows.json"))
    }

    /// Where the window's close button is, in points from its top-left
    /// corner: lower in a window with a toolbar than in a plain title bar.
    func closeButton(_ id: UInt32) -> CGRect? {
        if closeButtons[id] == nil { _ = picture(id, active: false) }
        return closeButtons[id]
    }

    /// The whole window's size in points, title bar included, as its
    /// pictures show it (`DemoApp.size` is its contents').
    func windowSize(_ id: UInt32) -> CGSize {
        guard let image = picture(id, active: false) else { return app(id)?.size ?? .zero }
        return CGSize(width: Double(image.width) / 2, height: Double(image.height) / 2)
    }

    // MARK: Windows

    private final class Window: NSWindow {
        // Draws as the key window would, as far as AppKit asks.
        override var isKeyWindow: Bool { true }
        override var isMainWindow: Bool { true }
    }

    private func render(_ app: DemoApp, active: Bool, size: CGSize?) -> CGImage? {
        let window: NSWindow
        switch app.kind {
        case .picture: return nil
        case .notes: window = notes(app, width: size?.width)
        case .terminal: window = terminal(app, view: demoSet == .code ? TerminalText(lines: tidesBuild, size: codeFont)
                                                                       : TerminalText(lines: paperboatBuild))
        case .agent: window = terminal(app, view: AgentText(asking: false))
        case .agentAsking: window = terminal(app, view: AgentText(asking: true))
        case .calculator: window = calculator(app)
        case .textEdit: window = textEdit(app)
        case .xcode: window = xcode(app, width: size?.width)
        }
        if let size {
            window.setFrame(NSRect(origin: .zero, size: size), display: false)
            if let text = window.contentView as? AgentText {
                window.title = window.title.replacingOccurrences(of: "[0-9]+×[0-9]+", with: text.grid, options: .regularExpression)
            }
        } else {
            window.setContentSize(app.size)
        }
        guard let frameView = window.contentView?.superview else { return nil }
        frameView.layoutSubtreeIfNeeded()
        let size = frameView.bounds.size
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = size
        frameView.cacheDisplay(in: frameView.bounds, to: rep)
        if let button = window.standardWindowButton(.closeButton), let superview = button.superview {
            let frame = frameView.convert(superview.convert(button.frame, to: nil), from: nil)
            closeButtons[app.id] = CGRect(x: frame.minX, y: size.height - frame.maxY, width: frame.width, height: frame.height)
        }
        if active {
            // The title as the key window's: in the label colour, not grey.
            func titleField(in view: NSView) -> NSTextField? {
                if let field = view as? NSTextField, field.stringValue == window.title, !field.isHidden { return field }
                return view.subviews.lazy.compactMap(titleField).first
            }
            let field = window.titleVisibility == .visible ? titleField(in: frameView) : nil
            if let field {
                field.isHidden = true
                frameView.cacheDisplay(in: frameView.bounds, to: rep)
            }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            if let field, let superview = field.superview, let font = field.font {
                let frame = frameView.convert(field.frame, from: superview)
                window.effectiveAppearance.performAsCurrentDrawingAppearance {
                    (window.title as NSString).draw(at: CGPoint(x: frame.minX + 2, y: frame.minY),
                                                    withAttributes: [.font: font, .foregroundColor: NSColor.labelColor])
                }
            }
            for (kind, fill, edge) in [(NSWindow.ButtonType.closeButton, 0xFF5F57, 0xE2463F),
                                       (.miniaturizeButton, 0xFEBC2E, 0xE1A116), (.zoomButton, 0x28C840, 0x14AE2B)] {
                guard let button = window.standardWindowButton(kind), let superview = button.superview else { continue }
                let frame = frameView.convert(superview.convert(button.frame, to: nil), from: nil)
                let side = 14.0
                let circle = NSRect(x: frame.midX - side / 2, y: frame.midY - side / 2, width: side, height: side)
                color(fill).setFill()
                NSBezierPath(ovalIn: circle.insetBy(dx: -0.25, dy: -0.25)).fill()
                color(edge).setStroke()
                let ring = NSBezierPath(ovalIn: circle.insetBy(dx: 0.25, dy: 0.25))
                ring.lineWidth = 0.5
                ring.stroke()
            }
            NSGraphicsContext.restoreGraphicsState()
        }
        return rep.cgImage
    }

    private func color(_ hex: Int, alpha: Double = 1) -> NSColor {
        NSColor(srgbRed: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255,
                blue: Double(hex & 0xFF) / 255, alpha: alpha)
    }

    private func window(_ app: DemoApp, style: NSWindow.StyleMask, dark: Bool) -> NSWindow {
        let window = Window(contentRect: NSRect(origin: .zero, size: app.size), styleMask: style, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.title = app.title
        window.isReleasedWhenClosed = false
        return window
    }

    // MARK: Notes

    private let toolbars = Toolbars()

    /// Narrower than `width` Notes folds its folders away, as it does.
    private func notes(_ app: DemoApp, width: CGFloat?) -> NSWindow {
        let window = window(app, style: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], dark: dark)
        let split = NSSplitViewController()
        let folders = NSSplitViewItem(sidebarWithViewController: controller(NotesFolders()))
        folders.minimumThickness = 192
        folders.maximumThickness = 192
        let list = NSSplitViewItem(contentListWithViewController: controller(NotesList()))
        list.minimumThickness = 186
        list.maximumThickness = 186
        folders.isCollapsed = (width ?? .infinity) < 700
        split.addSplitViewItem(folders)
        split.addSplitViewItem(list)
        split.addSplitViewItem(NSSplitViewItem(viewController: controller(NoteBody())))
        window.contentViewController = split
        toolbars.splitView = split.splitView
        let toolbar = NSToolbar(identifier: "notes")
        toolbar.delegate = toolbars
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        window.titleVisibility = .hidden
        return window
    }

    private func controller(_ view: NSView) -> NSViewController {
        let controller = NSViewController()
        controller.view = view
        return controller
    }

    // MARK: Terminal

    private func terminal(_ app: DemoApp, view: NSView) -> NSWindow {
        // Terminal's dark profile, whatever the appearance.
        let window = window(app, style: [.titled, .closable, .miniaturizable, .resizable], dark: true)
        window.contentView = view
        return window
    }

    // MARK: Calculator

    private func calculator(_ app: DemoApp) -> NSWindow {
        let window = window(app, style: [.titled, .closable, .miniaturizable, .fullSizeContentView], dark: dark)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.contentView = CalculatorKeys(dark: dark)
        return window
    }

    // MARK: TextEdit

    private func textEdit(_ app: DemoApp) -> NSWindow {
        let window = window(app, style: [.titled, .closable, .miniaturizable, .resizable], dark: dark)
        let scroll = NSScrollView(frame: NSRect(origin: .zero, size: app.size))
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        let text = NSTextView(frame: NSRect(origin: .zero, size: app.size))
        text.isRichText = true
        text.usesRuler = true
        text.textContainerInset = NSSize(width: 18, height: 14)
        text.autoresizingMask = [.width]
        scroll.documentView = text
        window.contentView = scroll
        scroll.hasHorizontalRuler = true
        scroll.rulersVisible = true
        text.isRulerVisible = true
        let body = NSFont.systemFont(ofSize: 13)
        let ink = NSColor.textColor
        let paragraph = NSMutableParagraphStyle()
        paragraph.paragraphSpacing = 8
        paragraph.lineSpacing = 2
        let document = NSMutableAttributedString()
        func add(_ string: String, _ font: NSFont) {
            document.append(NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: ink, .paragraphStyle: paragraph]))
        }
        if demoSet == .code {
            add("Tides 2.0\n", NSFont.boldSystemFont(ofSize: 20))
            add(t("Dark mode, with a switch in Settings.\n", "深色模式，在设置里切换。\n"), body)
            add(t("Tide times for 300 more harbours.\n", "新增 300 个港口的潮汐时间。\n"), body)
            add(t("The chart shows the moon’s phase.\n", "潮汐图会显示月相。\n"), body)
        } else {
            add(t("Weekend on the Island\n", "海岛周末\n"), NSFont.boldSystemFont(ofSize: 20))
            add(t("Saturday: the 9:40 ferry from pier 3, back on the last boat at 17:15.\n",
                  "周六：坐 3 号码头 9:40 的渡轮过去，17:15 坐末班船回来。\n"), body)
            add(t("Walk the cliff path to the lighthouse, then lunch at the harbour café. Swim if the water is warm.\n",
                  "沿悬崖小路走到灯塔，再去港口的咖啡馆吃午饭。水不凉就下去游一会儿。\n"), body)
            add(t("Bring: camera, a jacket, sunscreen, the tickets.\n", "要带：相机、外套、防晒霜、船票。\n"), body)
        }
        text.textStorage?.setAttributedString(document)
        return window
    }

    // MARK: Xcode

    private let xcodeToolbar = XcodeToolbar()

    /// Xcode in its light theme, whatever the appearance. Narrower than 640
    /// points it folds its navigator away.
    private func xcode(_ app: DemoApp, width: CGFloat?) -> NSWindow {
        let window = window(app, style: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], dark: false)
        let split = NSSplitViewController()
        let navigator = NSSplitViewItem(sidebarWithViewController: controller(XcodeNavigator()))
        navigator.minimumThickness = 230
        navigator.maximumThickness = 230
        navigator.isCollapsed = (width ?? .infinity) < 640
        split.addSplitViewItem(navigator)
        split.addSplitViewItem(NSSplitViewItem(viewController: controller(XcodeEditor())))
        window.contentViewController = split
        let toolbar = NSToolbar(identifier: "xcode")
        toolbar.delegate = xcodeToolbar
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        window.titleVisibility = .hidden
        return window
    }
}

// MARK: - Notes' parts

/// The toolbar items Notes has, as AppKit draws them.
private final class Toolbars: NSObject, NSToolbarDelegate {
    weak var splitView: NSSplitView?
    private static let symbols = ["sidebar": "sidebar.left", "compose": "square.and.pencil", "format": "textformat", "checklist": "checklist",
                                  "table": "tablecells", "share": "square.and.arrow.up", "search": "magnifyingglass"]

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        // The sidebar's button drawn like the others: AppKit's own draws as
        // pressed in a window that was never shown.
        [.init("sidebar"), .sidebarTrackingSeparator, .init("compose"), .init("listEnd"),
         .init("format"), .init("checklist"), .init("table"), .flexibleSpace, .init("share"), .init("search")]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        if id.rawValue == "listEnd" {
            // Where the list's column ends, as in Notes.
            return splitView.map { NSTrackingSeparatorToolbarItem(identifier: id, splitView: $0, dividerIndex: 1) }
        }
        guard let symbol = Self.symbols[id.rawValue] else { return nil }
        let item = NSToolbarItem(itemIdentifier: id)
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        item.isBordered = true
        item.label = id.rawValue
        return item
    }
}

/// A flipped view that knows where the toolbar ends.
private class Pane: NSView {
    override var isFlipped: Bool { true }

    /// The height the title bar and toolbar take from the top.
    var top: CGFloat {
        guard let window else { return 52 }
        let layout = convert(window.contentLayoutRect, from: nil)
        return max(0, layout.minY)
    }

    func text(_ string: String, at point: CGPoint, size: CGFloat, weight: NSFont.Weight = .regular,
              color: NSColor = .labelColor, width: CGFloat? = nil) {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: size, weight: weight),
                                                         .foregroundColor: color, .paragraphStyle: style]
        let string = string as NSString
        if let width {
            string.draw(with: CGRect(x: point.x, y: point.y, width: width, height: size * 1.6),
                        options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attributes)
        } else {
            string.draw(at: point, withAttributes: attributes)
        }
    }

    func symbol(_ name: String, in rect: CGRect, color: NSColor, size: CGFloat = 13, colors: [NSColor]? = nil) {
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: size, weight: .regular).applying(.init(paletteColors: colors ?? [color]))) else { return }
        let fitted = CGRect(x: rect.midX - image.size.width / 2, y: rect.midY - image.size.height / 2,
                            width: image.size.width, height: image.size.height)
        image.draw(in: fitted, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
}

private final class NotesFolders: Pane {
    override func draw(_ dirtyRect: NSRect) {
        var y = top + 8
        text("iCloud", at: CGPoint(x: 18, y: y), size: 11, weight: .semibold, color: .secondaryLabelColor)
        y += 22
        let rows = [("folder", t("Notes", "备忘录"), "12"), ("folder", t("Travel", "旅行"), "4"), ("folder", t("Home", "家"), "7"),
                    ("trash", t("Recently Deleted", "最近删除"), "2")]
        for (index, row) in rows.enumerated() {
            let rect = CGRect(x: 10, y: y, width: bounds.width - 20, height: 26)
            if index == 1 {
                NSColor.labelColor.withAlphaComponent(0.09).setFill()
                NSBezierPath(roundedRect: rect, xRadius: 7, yRadius: 7).fill()
            }
            symbol(row.0, in: CGRect(x: rect.minX + 6, y: rect.minY, width: 18, height: rect.height),
                   color: .systemYellow)
            let count = (row.2 as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12)]).width
            text(row.1, at: CGPoint(x: rect.minX + 30, y: rect.minY + 5), size: 13, width: rect.width - 48 - count)
            text(row.2, at: CGPoint(x: rect.maxX - 12 - count, y: rect.minY + 5), size: 12, color: .secondaryLabelColor)
            y += 28
        }
    }
}

private final class NotesList: Pane {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.textBackgroundColor.setFill()
        bounds.fill()
        var y = top + 6
        let notes = chinese
            ? [("周六", "9:12", "3 号码头 9:40 的渡轮"), ("采购清单", "昨天", "橙子、面包、咖啡"),
               ("想读的书", "星期一", "《老人与海》"), ("礼物点子", "2026/12/11", "给爸爸买个潮汐钟")]
            : [("Saturday", "9:12", "9:40 ferry from pier 3"), ("Groceries", "Yesterday", "Oranges, bread, coffee"),
               ("Books to Read", "Monday", "The Old Man and the Sea"), ("Gift Ideas", "12/11/26", "A tide clock for Dad")]
        for (index, note) in notes.enumerated() {
            let rect = CGRect(x: 8, y: y, width: bounds.width - 16, height: 52)
            if index == 0 {
                NSColor.systemYellow.withAlphaComponent(0.85).setFill()
                NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8).fill()
            }
            let ink: NSColor = index == 0 ? NSColor(white: 0.1, alpha: 1) : .labelColor
            let soft: NSColor = index == 0 ? NSColor(white: 0.1, alpha: 0.6) : .secondaryLabelColor
            text(note.0, at: CGPoint(x: rect.minX + 12, y: rect.minY + 8), size: 13, weight: .bold, color: ink, width: rect.width - 24)
            text(note.1, at: CGPoint(x: rect.minX + 12, y: rect.minY + 28), size: 12, color: ink)
            let dateWidth = (note.1 as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12)]).width
            text(note.2, at: CGPoint(x: rect.minX + 18 + dateWidth, y: rect.minY + 28), size: 12, color: soft,
                 width: rect.width - 30 - dateWidth)
            if index > 1 {
                NSColor.separatorColor.setFill()
                CGRect(x: rect.minX + 12, y: rect.minY - 1, width: rect.width - 24, height: 1).fill()
            }
            y += 54
        }
    }
}

private final class NoteBody: Pane {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.textBackgroundColor.setFill()
        bounds.fill()
        let date = t("25 November 2026 at 9:12", "2026年11月25日 9:12")
        let dateSize = (date as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11)])
        text(date, at: CGPoint(x: (bounds.width - dateSize.width) / 2, y: top + 10), size: 11, color: .tertiaryLabelColor)
        var y = top + 38
        text(t("Saturday", "周六"), at: CGPoint(x: 24, y: y), size: 22, weight: .bold)
        y += 40
        text(t("9:40 ferry from pier 3", "3 号码头 9:40 的渡轮"), at: CGPoint(x: 24, y: y), size: 14)
        y += 30
        let checks = [(t("Tickets in Wallet", "船票放进钱包 App"), true), (t("Camera and a jacket", "相机和外套"), true),
                      (t("Lunch on the island, 12:30", "12:30 在岛上吃午饭"), false), (t("Last boat back 17:15", "17:15 末班船回来"), false)]
        for (title, done) in checks {
            symbol(done ? "checkmark.circle.fill" : "circle", in: CGRect(x: 24, y: y, width: 18, height: 20),
                   color: done ? .systemYellow : .tertiaryLabelColor, size: 15, colors: done ? [.white, .systemYellow] : nil)
            text(title, at: CGPoint(x: 50, y: y + 1), size: 14, color: done ? .secondaryLabelColor : .labelColor)
            y += 28
        }
    }
}

// MARK: - Terminal's text

/// Part of a line in one look.
private struct Run {
    var text: String
    var color: NSColor
    var bold = false
}

/// A line of monospaced text: its parts, and how many columns the rows it
/// wraps onto are indented.
private struct MonoLine {
    var runs: [Run]
    var indent = 0
    init(_ runs: [Run], indent: Int = 0) {
        self.runs = runs
        self.indent = indent
    }
}

private let termPlain = NSColor(white: 0.92, alpha: 1)
private let termDim = NSColor(white: 0.62, alpha: 1)
private let termGreen = NSColor(srgbRed: 0.42, green: 0.85, blue: 0.45, alpha: 1)
private let termRed = NSColor(srgbRed: 0.96, green: 0.47, blue: 0.44, alpha: 1)

private func run(_ text: String, _ color: NSColor = termPlain, bold: Bool = false) -> Run {
    Run(text: text, color: color, bold: bold)
}

/// The columns a character takes in a terminal: two for Chinese and the like.
private func columns(_ character: Character) -> Int {
    guard let scalar = character.unicodeScalars.first?.value else { return 1 }
    switch scalar {
    case 0x1100...0x115F, 0x2E80...0xA4CF, 0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE30...0xFE4F, 0xFF00...0xFF60, 0xFFE0...0xFFE6:
        return 2
    default:
        return 1
    }
}

/// The rows `line` takes `width` columns wide. With `words` a row ends at a
/// space where it can, as a program that lays out its own text does;
/// without, at the last column, as Terminal wraps what a program prints.
private func rows(_ line: MonoLine, width: Int, words: Bool) -> [[Run]] {
    typealias Cell = (character: Character, look: Run)
    var cells: [Cell] = []
    for part in line.runs { for character in part.text { cells.append((character, part)) } }
    var result: [[Cell]] = []
    var row: [Cell] = []
    var used = 0, lead = 0, index = 0
    while index < cells.count {
        let wide = columns(cells[index].character)
        if used + wide > width, row.count > lead {
            // Chinese breaks between any two characters, but no row begins
            // with a mark that ends a phrase.
            let chinese = wide == 2 || row.last.map { columns($0.character) == 2 } == true
            if words, !chinese, let space = row.lastIndex(where: { $0.character == " " }), space > lead {
                index -= row.count - space - 1
                row.removeSubrange(space...)
            } else if words, chinese, "，。：；、！？”’）".contains(cells[index].character), row.count > lead + 1 {
                index -= 1
                row.removeLast()
            }
            result.append(row)
            let blank: Cell = (" ", cells[index].look)
            row = Array(repeating: blank, count: min(line.indent, width / 2))
            lead = row.count
            used = lead
            // The space a row breaks at goes with neither row.
            while index < cells.count, cells[index].character == " " { index += 1 }
            continue
        }
        row.append(cells[index])
        used += wide
        index += 1
    }
    result.append(row)
    return result.map { row in
        var runs: [Run] = []
        for cell in row {
            if let last = runs.last, last.color == cell.look.color, last.bold == cell.look.bold {
                runs[runs.count - 1].text.append(cell.character)
            } else {
                runs.append(Run(text: String(cell.character), color: cell.look.color, bold: cell.look.bold))
            }
        }
        return runs
    }
}

/// Draws `rows` one under another from `origin`; where the last one ends.
@discardableResult
private func drawRows(_ rows: [[Run]], at origin: CGPoint, lineHeight: CGFloat, size: CGFloat = 12) -> CGPoint {
    let font = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    let bold = NSFont.monospacedSystemFont(ofSize: size, weight: .bold)
    var y = origin.y
    var end = origin
    for row in rows {
        var x = origin.x
        for part in row {
            let attributes: [NSAttributedString.Key: Any] = [.font: part.bold ? bold : font, .foregroundColor: part.color]
            (part.text as NSString).draw(at: CGPoint(x: x, y: y), withAttributes: attributes)
            x += (part.text as NSString).size(withAttributes: attributes).width
        }
        end = CGPoint(x: x, y: y)
        y += lineHeight
    }
    return end
}

/// How many columns of 12-point monospaced text fit in `width` points.
private func columnsIn(_ width: CGFloat, size: CGFloat = 12) -> Int {
    let cell = ("M" as NSString).size(withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: size, weight: .regular)]).width
    return max(12, Int(width / cell))
}

private let terminalBackground = NSColor(srgbRed: 0.11, green: 0.11, blue: 0.12, alpha: 1)

/// `--demo-set code`'s Terminal font (`--demo-font`), larger than
/// Terminal's own, as someone sets it who reads it on a phone too; Xcode's
/// editor a little smaller.
private var codeFont: CGFloat = 15
private var editorFont: CGFloat { (codeFont * 0.9).rounded() }

/// A shell's lines, wrapped to the window, the newest in sight, in
/// Terminal's font at `size` points.
private final class TerminalText: NSView {
    let lines: [MonoLine]
    let size: CGFloat
    init(lines: [MonoLine], size: CGFloat = 12) {
        self.lines = lines
        self.size = size
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        terminalBackground.setFill()
        bounds.fill()
        let line = (size * 4 / 3).rounded()
        let all = lines.flatMap { rows($0, width: columnsIn(bounds.width - 16, size: size), words: false) }
        let top = min(6, bounds.height - 6 - CGFloat(all.count) * line)
        let cursor = drawRows(all, at: CGPoint(x: 8, y: top), lineHeight: line, size: size)
        NSColor(white: 0.85, alpha: 1).setFill()
        CGRect(x: cursor.x + 1, y: cursor.y + 1, width: (size * 0.6).rounded(), height: line - 2).fill()
    }
}

/// `--demo`'s build: this project's.
private let paperboatBuild: [MonoLine] = {
    let prompt = "dev@mini paperboat % "
    return [
        MonoLine([run("Last login: Tue Nov 25 09:38:12 on ttys001")]),
        MonoLine([run(prompt), run("git pull")]),
        MonoLine([run("Already up to date.")]),
        MonoLine([run(prompt), run("swift build")]),
        MonoLine([run("Building for debugging...", termDim)]),
        MonoLine([run("[1/9] Write sources", termDim)]),
        MonoLine([run("[4/9] Compiling PaperboatKit Messages.swift", termDim)]),
        MonoLine([run("[7/9] Compiling Paperboat ClientApp.swift", termDim)]),
        MonoLine([run("[9/9] Linking Paperboat", termDim)]),
        MonoLine([run("Build complete! ", termGreen), run("(12.84s)")]),
        MonoLine([run(prompt)]),
    ]
}()

/// `--demo-set code`'s build: the app being written, Tides.
private let tidesBuild: [MonoLine] = {
    let prompt = "dev@studio tides % "
    return [
        MonoLine([run("Last login: Wed Nov 25 09:38:12 on ttys002")]),
        MonoLine([run(prompt), run("git pull")]),
        MonoLine([run("Already up to date.")]),
        MonoLine([run(prompt), run("swift build")]),
        MonoLine([run("Building for debugging...", termDim)]),
        MonoLine([run("[1/9] Write sources", termDim)]),
        MonoLine([run("[4/9] Compiling Tides TideRow.swift", termDim)]),
        MonoLine([run("[7/9] Compiling Tides SettingsView.swift", termDim)]),
        MonoLine([run("[9/9] Linking Tides", termDim)]),
        MonoLine([run("Build complete! ", termGreen), run("(12.84s)")]),
        MonoLine([run(prompt)]),
    ]
}()

/// A coding agent in Terminal: what was asked and what it did, then a box
/// under it: the next request being typed, or (`asking`) the agent asking
/// to be allowed an edit.
private final class AgentText: NSView {
    let asking: Bool
    init(asking: Bool) {
        self.asking = asking
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    /// Its columns and rows, as Terminal's title says them.
    var grid: String {
        "\(columnsIn(bounds.width - 16, size: codeFont))×\(Int((bounds.height - 12) / (codeFont * 1.4).rounded()))"
    }

    private func step(_ verb: String, _ file: String, _ added: String? = nil, _ removed: String? = nil) -> MonoLine {
        var parts = [run("● ", termGreen), run(verb, bold: true), run(" " + file)]
        if let added { parts.append(run("  " + added, termGreen)) }
        if let removed { parts.append(run(" " + removed, termRed)) }
        return MonoLine(parts, indent: 2)
    }

    /// The other agent: release notes from the commits, the file not yet written.
    private var releaseNotes: [MonoLine] {
        [
            MonoLine([run("› ", termDim), run(t("Write the release notes for 2.0 from the commits since 1.4.",
                                                  "根据 1.4 以来的提交，写 2.0 的更新说明。"))], indent: 2),
            MonoLine([]),
            step(t("Read", "读取"), "git log 1.4..HEAD"),
            MonoLine([run("  └ ", termDim), run(t("37 commits", "37 个提交"), termDim)], indent: 4),
            MonoLine([]),
            MonoLine([run("● "), run(t("I’ll sort them into new features and fixes, one short line each.",
                                       "我会按新功能和修复分组，每条一句话。"))], indent: 2),
            MonoLine([]),
            step(t("Write", "写入"), "CHANGELOG.md", "+24"),
        ]
    }

    private var conversation: [MonoLine] {
        if asking { return releaseNotes }
        let blank = MonoLine([])
        return [
            MonoLine([run("› ", termDim), run(t("Pull the latest and run the tests.", "拉取最新代码，跑一遍测试。"))], indent: 2),
            blank,
            step(t("Run", "运行"), "git pull"),
            MonoLine([run("  └ ", termDim), run(t("Already up to date.", "已是最新。"), termDim)], indent: 4),
            step(t("Run", "运行"), "swift test"),
            MonoLine([run("  └ ", termDim), run(t("41 tests passed in 3.0s", "41 项测试全部通过，用时 3.0 秒"), termDim)], indent: 4),
            blank,
            MonoLine([run("› ", termDim), run(t("The tide chart jumps at midnight. Can you find out why?",
                                                  "潮汐图到午夜会跳一下，帮我查查原因。"))], indent: 2),
            blank,
            MonoLine([run("● "), run(t("The chart starts a new day at midnight UTC instead of in the harbour’s time zone, so the curve breaks in two.",
                                       "图表按 UTC 的午夜换天，没有用港口所在的时区，所以曲线断成了两段。"))], indent: 2),
            blank,
            step(t("Read", "读取"), "TideChart.swift"),
            step(t("Update", "修改"), "TideChart.swift", "+6", "−3"),
            step(t("Run", "运行"), "swift test"),
            MonoLine([run("  └ ", termDim), run(t("41 tests passed in 3.0s", "41 项测试全部通过，用时 3.0 秒"), termDim)], indent: 4),
            blank,
            MonoLine([run("● "), run(t("Fixed: the chart now turns the day in the harbour’s own time zone.",
                                       "已修复：图表现在按港口所在的时区换天。"))], indent: 2),
            blank,
            MonoLine([run("› ", termDim), run(t("Add a dark mode switch to Settings, and remember the choice.",
                                                  "在设置里加一个深色模式开关，并记住用户的选择。"))], indent: 2),
            blank,
            MonoLine([run("● "), run(t("I’ll add a toggle to SettingsView and keep the choice in AppStorage.",
                                       "我会在 SettingsView 里加一个开关，用 AppStorage 保存选择。"))], indent: 2),
            blank,
            step(t("Read", "读取"), "SettingsView.swift"),
            step(t("Update", "修改"), "SettingsView.swift", "+18", "−2"),
            step(t("Update", "修改"), "TidesApp.swift", "+4", "−1"),
            step(t("Run", "运行"), "swift test"),
            MonoLine([run("  └ ", termDim), run(t("42 tests passed in 3.1s", "42 项测试全部通过，用时 3.1 秒"), termDim)], indent: 4),
            blank,
            MonoLine([run("● "), run(t("Done. The switch is under Appearance, and the app changes the moment it is flipped.",
                                       "完成。开关在“外观”下面，打开后立即生效。"))], indent: 2),
        ]
    }

    override func draw(_ dirtyRect: NSRect) {
        terminalBackground.setFill()
        bounds.fill()
        let size = codeFont
        let line = (size * 1.4).rounded()
        let width = columnsIn(bounds.width - 16, size: size)
        let inBox = asking
            ? [MonoLine([run(t("Allow this edit to CHANGELOG.md?", "允许修改 CHANGELOG.md 吗？"), bold: true)], indent: 0),
               MonoLine([run("› 1. ", termGreen), run(t("Yes", "允许"), termGreen)], indent: 5),
               MonoLine([run("  2. ", termDim), run(t("No", "不允许"), termDim)], indent: 5)]
            : [MonoLine([run("› ", termDim), run(t("Now put the same switch in the iPad sidebar",
                                                   "再把这个开关加到 iPad 的侧边栏"))], indent: 2)]
        let typed = inBox.flatMap { rows($0, width: width - 3, words: true) }
        let said = conversation.flatMap { rows($0, width: width, words: true) }
        // The box follows the conversation, as the agent prints it; once they
        // fill the window it stays at the bottom and the conversation scrolls.
        let boxHeight = CGFloat(typed.count) * line + 14
        let follows = 6 + CGFloat(said.count) * line + 10
        let box = CGRect(x: 6, y: min(follows, bounds.height - 10 - boxHeight), width: bounds.width - 12, height: boxHeight)
        NSColor(white: 0.42, alpha: 1).setStroke()
        let edge = NSBezierPath(roundedRect: box.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
        edge.lineWidth = 1
        edge.stroke()
        let cursor = drawRows(typed, at: CGPoint(x: box.minX + 9, y: box.minY + 7), lineHeight: line, size: size)
        if !asking {
            NSColor(white: 0.85, alpha: 1).setFill()
            CGRect(x: cursor.x + 1, y: cursor.y + 1, width: (size * 0.6).rounded(), height: line - 2).fill()
        }
        // The conversation above the box, the newest in sight.
        let room = box.minY - 10
        NSGraphicsContext.saveGraphicsState()
        CGRect(x: 0, y: 0, width: bounds.width, height: room).clip()
        drawRows(said, at: CGPoint(x: 8, y: min(6, room - CGFloat(said.count) * line)), lineHeight: line, size: size)
        NSGraphicsContext.restoreGraphicsState()
    }
}

// MARK: - Xcode's parts

private func code(_ hex: Int) -> NSColor {
    NSColor(srgbRed: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255, alpha: 1)
}

/// A line of Swift in Xcode's light theme; its wrapped rows indented four
/// past the line's own indent, as Xcode wraps.
private func swift(_ source: String) -> MonoLine {
    let keywords: Set = ["import", "struct", "let", "var", "some", "if", "else", "return", "func", "private"]
    let system: Set = ["View", "HStack", "VStack", "Text", "Image", "Spacer", "SwiftUI"]
    let project: Set = ["Tide", "TideRow"]
    let characters = Array(source)
    var runs: [Run] = []
    func add(_ text: String, _ hex: Int, bold: Bool = false) { runs.append(Run(text: text, color: code(hex), bold: bold)) }
    var index = 0
    while index < characters.count {
        let character = characters[index]
        if character == "/", index + 1 < characters.count, characters[index + 1] == "/" {
            add(String(characters[index...]), 0x5D6C79)
            break
        }
        var end = index + 1
        if character == "\"" {
            while end < characters.count, characters[end] != "\"" { end += 1 }
            end = min(end + 1, characters.count)
            add(String(characters[index..<end]), 0xC41A16)
        } else if character.isNumber {
            while end < characters.count, characters[end].isNumber || characters[end] == "." { end += 1 }
            add(String(characters[index..<end]), 0x1C00CF)
        } else if character.isLetter || character == "_" {
            while end < characters.count, characters[end].isLetter || characters[end].isNumber || characters[end] == "_" { end += 1 }
            let word = String(characters[index..<end])
            if keywords.contains(word) {
                add(word, 0x9B2393, bold: true)
            } else if system.contains(word) {
                add(word, 0x6C36A9)
            } else if project.contains(word) {
                add(word, 0x0B4F79)
            } else if index > 0, characters[index - 1] == "." {
                add(word, 0x5B269A)
            } else {
                add(word, 0x1F1F24)
            }
        } else {
            add(String(character), 0x1F1F24)
        }
        index = end
    }
    return MonoLine(runs, indent: source.prefix(while: { $0 == " " }).count + 4)
}

private let tideRow = [
    "//",
    "//  TideRow.swift",
    "//  Tides",
    "//",
    "",
    "import SwiftUI",
    "",
    "struct TideRow: View {",
    "    let tide: Tide",
    "",
    "    var body: some View {",
    "        HStack(spacing: 12) {",
    "            Image(systemName: tide.isHigh ? \"arrow.up\" : \"arrow.down\")",
    "                .foregroundStyle(tide.isHigh ? .blue : .teal)",
    "            VStack(alignment: .leading) {",
    "                Text(tide.isHigh ? \"High tide\" : \"Low tide\")",
    "                    .font(.headline)",
    "                Text(tide.time, style: .time)",
    "                    .foregroundStyle(.secondary)",
    "            }",
    "            Spacer()",
    "            Text(tide.height.formatted(.number.precision(.fractionLength(1))) + \" m\")",
    "                .monospacedDigit()",
    "        }",
    "        .padding(.vertical, 4)",
    "    }",
    "}",
]

/// The project navigator: the app's files, TideRow.swift chosen.
private final class XcodeNavigator: Pane {
    override func draw(_ dirtyRect: NSRect) {
        var y = top + 6
        let tabs = ["folder.fill", "arrow.triangle.branch", "square.stack.3d.up", "magnifyingglass", "exclamationmark.triangle",
                    "diamond", "list.bullet.rectangle"]
        for (index, name) in tabs.enumerated() {
            symbol(name, in: CGRect(x: 14 + Double(index) * 29, y: y, width: 22, height: 20),
                   color: index == 0 ? .controlAccentColor : .secondaryLabelColor, size: 12)
        }
        y += 30
        NSColor.separatorColor.setFill()
        CGRect(x: 0, y: y - 4, width: bounds.width, height: 1).fill()
        let files: [(level: Double, icon: String, tint: Int, name: String, open: Bool?)] = [
            (0, "app.badge", 0x3478F6, "Tides", true),
            (1, "folder.fill", 0x5B9BD5, "Tides", true),
            (2, "swift", 0xF05138, "TidesApp.swift", nil),
            (2, "swift", 0xF05138, "ContentView.swift", nil),
            (2, "swift", 0xF05138, "TideRow.swift", nil),
            (2, "swift", 0xF05138, "TideChart.swift", nil),
            (2, "swift", 0xF05138, "SettingsView.swift", nil),
            (2, "square.stack.3d.up.fill", 0x3478F6, "Assets", nil),
            (1, "folder.fill", 0x5B9BD5, "TidesTests", false),
        ]
        for file in files {
            let x = 10 + file.level * 16
            let rect = CGRect(x: 8, y: y, width: bounds.width - 16, height: 24)
            if file.name == "TideRow.swift" {
                NSColor.labelColor.withAlphaComponent(0.1).setFill()
                NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
            }
            if let open = file.open {
                symbol(open ? "chevron.down" : "chevron.right", in: CGRect(x: x, y: y, width: 12, height: 24),
                       color: .secondaryLabelColor, size: 9)
            }
            symbol(file.icon, in: CGRect(x: x + 14, y: y, width: 18, height: 24), color: code(file.tint), size: 12)
            text(file.name, at: CGPoint(x: x + 38, y: y + 4), size: 13, width: bounds.width - x - 50)
            y += 26
        }
    }
}

/// The editor: the jump bar, then TideRow.swift with its line numbers.
private final class XcodeEditor: Pane {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.setFill()
        bounds.fill()
        var y = top
        text("Tides  ›  Tides  ›  TideRow.swift", at: CGPoint(x: 14, y: y + 7), size: 11.5, color: .secondaryLabelColor,
             width: bounds.width - 28)
        NSColor.separatorColor.setFill()
        CGRect(x: 0, y: y + 28, width: bounds.width, height: 1).fill()
        y += 38
        let gutter = 44.0
        let size = editorFont
        let line = (size * 4 / 3).rounded()
        let width = columnsIn(bounds.width - gutter - 20, size: size)
        let numbers: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: size - 1, weight: .regular),
                                                      .foregroundColor: NSColor.tertiaryLabelColor]
        for (index, source) in tideRow.enumerated() where y < bounds.height {
            let lines = rows(swift(source), width: width, words: true)
            if index == 13 {
                // The line being edited.
                code(0xE8F2FF).setFill()
                CGRect(x: 0, y: y - 1, width: bounds.width, height: CGFloat(lines.count) * line).fill()
            }
            let number = "\(index + 1)" as NSString
            number.draw(at: CGPoint(x: gutter - 8 - number.size(withAttributes: numbers).width, y: y + 1), withAttributes: numbers)
            drawRows(lines, at: CGPoint(x: gutter + 8, y: y), lineHeight: line, size: size)
            y += CGFloat(lines.count) * line
        }
    }
}

/// A label in a rounded field, as Xcode's activity view shows what it did last.
private final class Pill: NSView {
    let label: String
    let field: Bool
    /// `field`: in a rounded field, in grey (Xcode's activity view); else
    /// bold on the toolbar (the scheme).
    init(_ label: String, field: Bool = true) {
        self.label = label
        self.field = field
        super.init(frame: NSRect(origin: .zero, size: field ? NSSize(width: 230, height: 26) : NSSize(width: 54, height: 26)))
    }
    required init?(coder: NSCoder) { fatalError() }
    override var intrinsicContentSize: NSSize { frame.size }

    override func draw(_ dirtyRect: NSRect) {
        if field {
            NSColor.labelColor.withAlphaComponent(0.06).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 7, yRadius: 7).fill()
        }
        let attributes: [NSAttributedString.Key: Any] = field
            ? [.font: NSFont.systemFont(ofSize: 11.5), .foregroundColor: NSColor.secondaryLabelColor]
            : [.font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.labelColor]
        let size = (label as NSString).size(withAttributes: attributes)
        (label as NSString).draw(at: CGPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2),
                                 withAttributes: attributes)
    }
}

/// Xcode's toolbar: the navigator's button, run and stop, the scheme, what
/// it did last, the library and the inspector's button.
private final class XcodeToolbar: NSObject, NSToolbarDelegate {
    private static let symbols = ["navigator": "sidebar.left", "run": "play.fill", "stop": "stop.fill", "library": "plus",
                                  "inspector": "sidebar.right"]

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.init("navigator"), .sidebarTrackingSeparator, .init("run"), .init("stop"), .init("scheme"), .flexibleSpace,
         .init("activity"), .flexibleSpace, .init("library"), .init("inspector")]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = id.rawValue
        switch id.rawValue {
        case "scheme":
            item.view = Pill("Tides", field: false)
        case "activity":
            item.view = Pill("Tides  |  Build Succeeded")
        default:
            guard let symbol = Self.symbols[id.rawValue] else { return nil }
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            item.isBordered = true
        }
        return item
    }
}

// MARK: - Calculator's keys

private final class CalculatorKeys: NSView {
    let dark: Bool
    init(dark: Bool) {
        self.dark = dark
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        (dark ? NSColor(white: 0.13, alpha: 1) : NSColor(white: 0.95, alpha: 1)).setFill()
        bounds.fill()
        let ink: NSColor = dark ? .white : .black
        let display = "1,284" as NSString
        let displayFont = NSFont.systemFont(ofSize: 50, weight: .light)
        let size = display.size(withAttributes: [.font: displayFont])
        display.draw(at: CGPoint(x: bounds.width - 18 - size.width, y: 52), withAttributes: [.font: displayFont, .foregroundColor: ink])
        let rows = [["⌫", "AC", "%", "÷"], ["7", "8", "9", "×"], ["4", "5", "6", "−"], ["1", "2", "3", "+"], ["±", "0", ".", "="]]
        let gap = 10.0
        let side = (bounds.width - 16 - gap * 3) / 4
        var y = bounds.height - 12 - Double(rows.count) * side - Double(rows.count - 1) * gap
        let orange = NSColor(srgbRed: 1, green: 0.62, blue: 0.04, alpha: 1)
        for (row, keys) in rows.enumerated() {
            for (column, key) in keys.enumerated() {
                let rect = CGRect(x: 8 + Double(column) * (side + gap), y: y, width: side, height: side)
                let fill: NSColor
                var label = ink
                if column == 3 {
                    fill = orange
                    label = .white
                } else if row == 0 {
                    fill = dark ? NSColor(white: 0.36, alpha: 1) : NSColor(white: 0.83, alpha: 1)
                } else {
                    fill = dark ? NSColor(white: 0.24, alpha: 1) : .white
                }
                fill.setFill()
                NSBezierPath(ovalIn: rect).fill()
                let font = NSFont.systemFont(ofSize: column == 3 ? 24 : 20, weight: .regular)
                let text = key as NSString
                let textSize = text.size(withAttributes: [.font: font])
                text.draw(at: CGPoint(x: rect.midX - textSize.width / 2, y: rect.midY - textSize.height / 2),
                          withAttributes: [.font: font, .foregroundColor: label])
            }
            y += side + gap
        }
    }
}
