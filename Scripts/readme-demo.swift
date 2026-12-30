import AppKit

// Draws the frames of the README's animation: two screens, one behind the
// other. In front, this Mac with the real client, from pictures of it
// (Scripts/readme-demo.sh takes them): Paperboat's window list, the windows it
// fetched and the bar outside one are those pictures, unchanged; only the
// desktop around them is drawn here (wallpaper, menu bar, the Dock with this
// Mac's icons, the pointer). Behind it, the Mac mini running Paperboat Host, with
// the mock host's demo windows as it renders them (<captures>/mini, from
// PaperboatMock --demo-pictures): a window brought over leaves its screen at the
// moment it arrives in front, and comes back to its place when sent back.
//
//   readme-demo <captures> <frames-out> <light|dark> <Paperboat.app>
//
// Writes frame-0000.png … at 1280 by 800 pixels, 20 a second.

let arguments = CommandLine.arguments
guard arguments.count == 5 else {
    FileHandle.standardError.write("usage: readme-demo <captures> <frames-out> <light|dark> <Paperboat.app>\n".data(using: .utf8)!)
    exit(2)
}
let captures = URL(fileURLWithPath: arguments[1])
let output = URL(fileURLWithPath: arguments[2])
let dark = arguments[3] == "dark"
let paperboatApp = arguments[4]
_ = NSApplication.shared
NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)

/// The frame, in pixels.
let canvas = CGRect(x: 0, y: 0, width: 1280, height: 800)
/// Each screen's desktop, in its own points; it is drawn smaller.
let width = 1280.0, height = 800.0
/// Pixels per point of the screen being drawn, for shadows, which are set in
/// pixels whatever the drawing's scale.
var scale = 1.0
let fps = 20.0
let duration = 12.0

// MARK: - The pictures

func fail(_ message: String) -> Never {
    FileHandle.standardError.write("readme-demo: \(message)\n".data(using: .utf8)!)
    exit(1)
}

func json(_ name: String) -> [String: Any] {
    guard let data = try? Data(contentsOf: captures.appendingPathComponent(name)),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { fail("cannot read \(name)") }
    return object
}

func image(_ name: String) -> CGImage {
    guard let source = CGImageSourceCreateWithURL(captures.appendingPathComponent(name) as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { fail("cannot read \(name)") }
    return image
}

struct Shot {
    var image: CGImage
    /// Where it was on the screen, in points.
    var frame: CGRect
    var details: [String: Any]
}

/// One `shots` step's pictures, by role ("list", "bar", or a window id).
func shots(_ name: String) -> [String: Shot] {
    var result: [String: Shot] = [:]
    for entry in json("\(name)-shots.json")["windows"] as? [[String: Any]] ?? [] {
        guard let file = entry["file"] as? String, let frame = entry["frame"] as? [Double], frame.count == 4,
              let role = entry["role"] as? String else { continue }
        let key = role == "window" ? "\(entry["id"] as? Int ?? 0)" : role
        result[key] = Shot(image: image(file), frame: CGRect(x: frame[0], y: frame[1], width: frame[2], height: frame[3]),
                           details: entry)
    }
    return result
}

let start = shots("s0"), startBusy = shots("s0busy"), notesHere = shots("s1"), listAgain = shots("s1list"),
    secondBusy = shots("s1busy"), both = shots("s2")
let notesID = "201", terminalID = "202"
guard let listPicture = start["list"], let listBusy = startBusy["list"], let listNotesHere = listAgain["list"],
      let listSecondBusy = secondBusy["list"], let notesFront = notesHere[notesID], let notesBar = notesHere["bar"],
      let notesBehind = both[notesID], let terminalFront = both[terminalID], let terminalBar = both["bar"] else {
    fail("a picture is missing from \(captures.path)")
}

func tileIcon(_ name: String, pid: Int) -> CGImage { image("\(name)-tile-\(pid).png") }
let notesTile = tileIcon("s1", pid: 21), terminalTile = tileIcon("s2", pid: 22)

/// The menu bar's titles: Paperboat's own (the first is its app menu), and with
/// a fetched window in front Paperboat's app menu followed by the remote app's
/// menus, as MenuProxy shows them.
func menuTitles(_ name: String, remote: Bool) -> [String] {
    let state = json("\(name).json")
    if remote {
        let titles = (state["menus"] as? [String] ?? []).map { title -> String in
            guard let open = title.range(of: " (", options: .backwards) else { return title }
            return String(title[..<open.lowerBound])
        }
        return ["Paperboat"] + titles
    }
    return ["Paperboat"] + (state["menuBar"] as? [String] ?? []).dropFirst()
}
let ownMenus = menuTitles("s0", remote: false)
let notesMenus = menuTitles("s1", remote: true)
let terminalMenus = menuTitles("s2", remote: true)

/// The order of the list's cards (the window ids).
let listOrder = json("s0.json")["listOrder"] as? [Int] ?? []

// MARK: - Layout, in points from the top left corner

let menuBarHeight = 24.0
let listOrigin = CGPoint(x: 64, y: 78)
let notesStart = CGPoint(x: 600, y: 112)
let dragBy = CGPoint(x: -40, y: 22)
let notesMoved = CGPoint(x: notesStart.x + dragBy.x, y: notesStart.y + dragBy.y)
/// Where Terminal lies against Notes, the same as on the stage, so that what
/// Notes' picture shows of Terminal is under the real Terminal.
let terminalOrigin: CGPoint = {
    let offset = CGPoint(x: terminalFront.frame.minX - notesBehind.frame.minX, y: terminalFront.frame.minY - notesBehind.frame.minY)
    return CGPoint(x: notesMoved.x + offset.x, y: notesMoved.y + offset.y)
}()

/// The bar against the window it belongs to.
func barOffset(_ bar: Shot, _ window: Shot) -> CGPoint {
    CGPoint(x: bar.frame.minX - window.frame.minX, y: bar.frame.minY - window.frame.minY)
}

/// The middle of a card's picture in the list, from the list's own layout
/// (Picker.swift: 22 points of margin, two columns 18 apart, 4:3 boxes, the
/// picture at the bottom of its box).
func cardCenter(_ id: Int, size: CGSize) -> CGPoint {
    let index = listOrder.firstIndex(of: id) ?? 0
    let column = index % 2, row = index / 2
    let boxWidth = (listPicture.frame.width - 44 - 18) / 2
    let boxHeight = boxWidth * 3 / 4
    let boxTop = 141.0 + Double(row) * 218
    let fit = min(boxWidth / size.width, boxHeight / size.height)
    let picture = CGSize(width: size.width * fit, height: size.height * fit)
    let x = 22 + Double(column) * (boxWidth + 18) + boxWidth / 2
    let y = boxTop + boxHeight - picture.height / 2
    return CGPoint(x: listOrigin.x + x, y: listOrigin.y + y)
}

// MARK: - Drawing helpers

func color(_ hex: Int, _ alpha: Double = 1) -> NSColor {
    NSColor(srgbRed: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255, alpha: alpha)
}

func clamp(_ value: Double) -> Double { min(max(value, 0), 1) }
func ease(_ x: Double) -> Double { x < 0.5 ? 4 * x * x * x : 1 - pow(-2 * x + 2, 3) / 2 }
func easeOut(_ x: Double) -> Double { 1 - pow(1 - x, 3) }
/// 0 before `from`, 1 after `to`, eased between.
func progress(_ t: Double, _ from: Double, _ to: Double, _ curve: (Double) -> Double = ease) -> Double {
    curve(clamp((t - from) / (to - from)))
}
func mix(_ a: CGPoint, _ b: CGPoint, _ x: Double) -> CGPoint { CGPoint(x: a.x + (b.x - a.x) * x, y: a.y + (b.y - a.y) * x) }

/// The current context, flipped: y grows downwards, in points.
var context: CGContext!

func draw(_ image: CGImage, in rect: CGRect) {
    context.saveGState()
    context.translateBy(x: rect.minX, y: rect.maxY)
    context.scaleBy(x: 1, y: -1)
    context.interpolationQuality = .high
    context.draw(image, in: CGRect(origin: .zero, size: rect.size))
    context.restoreGState()
}

func draw(_ image: NSImage, in rect: CGRect) {
    image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high])
}

/// A window shadow as macOS draws one, in points; shadows are set in pixels.
func setShadow(blur: Double, y: Double, alpha: Double) {
    context.setShadow(offset: CGSize(width: 0, height: -y * scale), blur: blur * scale,
                      color: NSColor.black.withAlphaComponent(alpha).cgColor)
}

/// A window picture with its shadow, faded and scaled about its middle.
func drawWindow(_ image: CGImage, at origin: CGPoint, size: CGSize, active: Bool, opacity: Double = 1, zoom: Double = 1) {
    guard opacity > 0.001 else { return }
    let rect = CGRect(origin: origin, size: size)
    context.saveGState()
    context.setAlpha(opacity)
    context.beginTransparencyLayer(auxiliaryInfo: nil)
    context.translateBy(x: rect.midX, y: rect.midY)
    context.scaleBy(x: zoom, y: zoom)
    context.translateBy(x: -rect.midX, y: -rect.midY)
    // A wide soft shadow and a tight one that marks the edge.
    context.saveGState()
    setShadow(blur: active ? 40 : 22, y: active ? 18 : 9, alpha: dark ? (active ? 0.55 : 0.4) : (active ? 0.32 : 0.2))
    draw(image, in: rect)
    context.restoreGState()
    context.saveGState()
    setShadow(blur: 2, y: 0.5, alpha: dark ? 0.6 : 0.22)
    draw(image, in: rect)
    context.restoreGState()
    context.endTransparencyLayer()
    context.restoreGState()
}

/// The list's three buttons in colour: the list is the key window whenever
/// it shows here, and a window that is not key draws them grey.
func drawButtons(of shot: Shot, at origin: CGPoint, opacity: Double, zoom: Double) {
    let buttons = shot.details["buttons"] as? [[Double]] ?? []
    let rect = CGRect(origin: origin, size: shot.frame.size)
    context.saveGState()
    context.setAlpha(opacity)
    context.translateBy(x: rect.midX, y: rect.midY)
    context.scaleBy(x: zoom, y: zoom)
    context.translateBy(x: -rect.midX, y: -rect.midY)
    for (button, (fill, edge)) in zip(buttons, [(0xFF5F57, 0xE2463F), (0xFEBC2E, 0xE1A116), (0x28C840, 0x14AE2B)]) {
        guard button.count == 4 else { continue }
        let side = 14.0
        let center = CGPoint(x: origin.x + button[0] + button[2] / 2, y: origin.y + button[1] + button[3] / 2)
        let circle = CGRect(x: center.x - side / 2, y: center.y - side / 2, width: side, height: side)
        color(fill).setFill()
        NSBezierPath(ovalIn: circle.insetBy(dx: -0.3, dy: -0.3)).fill()
        color(edge).setStroke()
        let ring = NSBezierPath(ovalIn: circle.insetBy(dx: 0.25, dy: 0.25))
        ring.lineWidth = 0.5
        ring.stroke()
    }
    context.restoreGState()
}

// MARK: - The desktop

/// Calm: a soft diagonal wash of three colours with two broad glows, no
/// picture. Glows are (centre, radius, colour, alpha), y from the bottom.
func wallpaper(_ base: [Int], _ glows: [(CGPoint, Double, Int, Double)], size: CGSize = CGSize(width: width, height: height)) -> CGImage {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let bitmap = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0, space: space,
                           bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let gradient = CGGradient(colorsSpace: space, colors: base.map { color($0).cgColor } as CFArray,
                              locations: base.count == 3 ? [0, 0.55, 1] : nil)!
    bitmap.drawLinearGradient(gradient, start: CGPoint(x: 0, y: size.height), end: CGPoint(x: size.width, y: 0), options: [])
    for (center, radius, hex, alpha) in glows {
        let glow = CGGradient(colorsSpace: space, colors: [color(hex, alpha).cgColor, color(hex, 0).cgColor] as CFArray, locations: [0, 1])!
        bitmap.drawRadialGradient(glow, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [])
    }
    return bitmap.makeImage()!
}

/// This Mac's: blue to rose.
let frontWallpaper = dark
    ? wallpaper([0x101B2E, 0x1C2340, 0x2A2140], [(CGPoint(x: 1050, y: 640), 620, 0x3B5C8A, 0.45), (CGPoint(x: 180, y: 120), 520, 0x4A3168, 0.35)])
    : wallpaper([0xC9DCF0, 0xDCE3F2, 0xF0DCE4], [(CGPoint(x: 1080, y: 650), 640, 0xFFFFFF, 0.55), (CGPoint(x: 160, y: 90), 560, 0xF6D3C2, 0.45)])
/// The Mac mini's: sage green, so the two screens tell apart at a glance.
let miniWallpaper = dark
    ? wallpaper([0x0E2125, 0x142629, 0x1A2530], [(CGPoint(x: 1000, y: 620), 620, 0x2E6A62, 0.4), (CGPoint(x: 200, y: 140), 520, 0x2F4E66, 0.3)])
    : wallpaper([0xC8E2DA, 0xDCE8E2, 0xEFE6D2], [(CGPoint(x: 1060, y: 640), 640, 0xFFFFFF, 0.55), (CGPoint(x: 180, y: 100), 560, 0xF2DDB8, 0.4)])
/// What the two screens stand on: a soft neutral wash.
let backdrop = dark
    ? wallpaper([0x1B1C1F, 0x0A0A0B], [(CGPoint(x: 640, y: 520), 700, 0x26282D, 0.5)], size: canvas.size)
    : wallpaper([0xF4F5F7, 0xDDE0E5], [(CGPoint(x: 640, y: 520), 700, 0xFFFFFF, 0.6)], size: canvas.size)

let ink = dark ? NSColor.white : NSColor(white: 0, alpha: 0.85)

func symbol(_ name: String, size: Double, weight: NSFont.Weight = .regular) -> NSImage? {
    NSImage(systemSymbolName: name, accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: size, weight: weight).applying(.init(paletteColors: [ink])))
}

/// This Mac's status icons and the Mac mini's (no battery; Paperboat Host's own
/// boat is its only extra), nearest the clock first.
let frontStatus = ["switch.2", "magnifyingglass", "wifi", "battery.75percent"]
let miniStatus = ["switch.2", "magnifyingglass", "wifi", "paperboat"]

/// Paperboat Host's own icon in the menu bar's ink.
let hostGlyph: NSImage? = {
    let glyph = PaperboatGlyph.menuBar()
    return NSImage(size: glyph.size, flipped: false) { rect in
        glyph.draw(in: rect)
        ink.set()
        rect.fill(using: .sourceAtop)
        return true
    }
}()

func drawMenuBar(_ titles: [String], status: [String]) {
    var x = 18.0
    if let apple = symbol("apple.logo", size: 15) {
        draw(apple, in: CGRect(x: x, y: (menuBarHeight - apple.size.height) / 2, width: apple.size.width, height: apple.size.height))
        x += apple.size.width + 20
    }
    for (index, title) in titles.enumerated() {
        let font = NSFont.systemFont(ofSize: 13, weight: index == 0 ? .bold : .regular)
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: ink]
        let size = (title as NSString).size(withAttributes: attributes)
        (title as NSString).draw(at: CGPoint(x: x, y: (menuBarHeight - size.height) / 2), withAttributes: attributes)
        x += size.width + 20
    }
    // The right side: the clock, and the usual few icons before it.
    let clock = "Tue 25 Nov  9:41"
    let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: ink]
    let clockSize = (clock as NSString).size(withAttributes: attributes)
    var right = width - 16 - clockSize.width
    (clock as NSString).draw(at: CGPoint(x: right, y: (menuBarHeight - clockSize.height) / 2), withAttributes: attributes)
    for name in status {
        guard let icon = name == "paperboat" ? hostGlyph : symbol(name, size: 13) else { continue }
        right -= 18 + icon.size.width
        draw(icon, in: CGRect(x: right, y: (menuBarHeight - icon.size.height) / 2, width: icon.size.width, height: icon.size.height))
    }
}

/// An app's icon as the Dock shows it. Safari is a link into a cryptex,
/// which would add an alias arrow.
func appIcon(_ path: String) -> NSImage {
    let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
    // Paperboat's own, from the bundle just built (not registered with Launch Services).
    if let bundle = Bundle(url: url), let name = bundle.object(forInfoDictionaryKey: "CFBundleIconFile") as? String,
       let file = bundle.url(forResource: name, withExtension: name.hasSuffix(".icns") ? nil : "icns"),
       let image = NSImage(contentsOf: file), !url.path.hasPrefix("/System") {
        return image
    }
    return NSWorkspace.shared.icon(forFile: url.path)
}

let pinned: [(NSImage, Bool)] = [
    (appIcon("/System/Library/CoreServices/Finder.app"), true),
    (appIcon("/Applications/Safari.app"), false),
    (appIcon("/System/Applications/Messages.app"), false),
    (appIcon("/System/Applications/Mail.app"), false),
    (appIcon("/System/Applications/Maps.app"), false),
    (appIcon("/System/Applications/Photos.app"), false),
    (appIcon("/System/Applications/System Settings.app"), false),
    (appIcon(paperboatApp), true),
]
/// Paperboat's Dock icon while another Mac's windows are here: the same picture
/// with a green light (ClientApp.showControlling).
let controllingIcon = NSImage(contentsOfFile: paperboatApp + "/Contents/Resources/PaperboatControlling.png") ?? pinned[pinned.count - 1].0
let trash = NSImage(named: NSImage.trashEmptyName) ?? appIcon("/System/Library/CoreServices/Dock.app")
let iconSide = 50.0, slot = 56.0, dockPadding = 7.0
let dockHeight = iconSide + dockPadding * 2 + 4
let dockTop = height - 6 - dockHeight

/// Where Paperboat's own icon is in the Dock (it is the last of the pinned).
func paperboatIconCenter(tiles: Double) -> CGPoint {
    let count = Double(pinned.count) + tiles + 1
    let dockWidth = count * slot + 21 + dockPadding * 2
    let left = (width - dockWidth) / 2 + dockPadding
    return CGPoint(x: left + Double(pinned.count - 1) * slot + slot / 2, y: dockTop + dockPadding + iconSide / 2)
}

/// `tiles`: the remote apps' icons, each with how far it has come in.
func drawDock(_ pinned: [(NSImage, Bool)], _ tiles: [(CGImage, Double)]) {
    let shown = tiles.map { ($0.0, easeOut($0.1)) }.filter { $0.1 > 0.001 }
    let count = Double(pinned.count) + shown.reduce(0) { $0 + $1.1 } + 1
    let dockWidth = count * slot + 21 + dockPadding * 2
    let rect = CGRect(x: (width - dockWidth) / 2, y: dockTop, width: dockWidth, height: dockHeight)
    let shape = NSBezierPath(roundedRect: rect, xRadius: 22, yRadius: 22)
    context.saveGState()
    setShadow(blur: 18, y: 4, alpha: dark ? 0.35 : 0.12)
    (dark ? NSColor(white: 0.16, alpha: 0.55) : NSColor(white: 1, alpha: 0.38)).setFill()
    shape.fill()
    context.restoreGState()
    (dark ? NSColor(white: 1, alpha: 0.16) : NSColor(white: 1, alpha: 0.7)).setStroke()
    let edge = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 21.5, yRadius: 21.5)
    edge.lineWidth = 1
    edge.stroke()

    var x = rect.minX + dockPadding
    let iconTop = rect.minY + dockPadding
    func dot(_ center: Double) {
        (dark ? NSColor(white: 1, alpha: 0.85) : NSColor(white: 0, alpha: 0.6)).setFill()
        NSBezierPath(ovalIn: CGRect(x: center - 2, y: rect.maxY - 6.5, width: 4, height: 4)).fill()
    }
    func place(_ draw: (CGRect) -> Void, running: Bool, fraction: Double = 1) {
        let side = iconSide * fraction
        let center = x + slot * fraction / 2
        draw(CGRect(x: center - side / 2, y: iconTop + (iconSide - side), width: side, height: side))
        if running, fraction > 0.5 { dot(center) }
        x += slot * fraction
    }
    for (icon, running) in pinned {
        place({ draw(icon, in: $0) }, running: running)
    }
    for (icon, fraction) in shown {
        place({ draw(icon, in: $0) }, running: true, fraction: fraction)
    }
    // The divider, then the Trash.
    (dark ? NSColor(white: 1, alpha: 0.22) : NSColor(white: 0, alpha: 0.16)).setFill()
    CGRect(x: x + 10, y: iconTop + 4, width: 1, height: iconSide - 8).fill()
    x += 21
    place({ draw(trash, in: $0) }, running: false)
}

let arrow = NSCursor.arrow
func drawPointer(at point: CGPoint, pressed: Bool) {
    let image = arrow.image
    let zoom = pressed ? 0.9 : 1
    let size = CGSize(width: image.size.width * zoom, height: image.size.height * zoom)
    let hot = CGPoint(x: arrow.hotSpot.x * zoom, y: arrow.hotSpot.y * zoom)
    draw(image, in: CGRect(x: point.x - hot.x, y: point.y - hot.y, width: size.width, height: size.height))
}

// MARK: - The story

/// Where the pointer goes: at each time, the place it is to be by then.
/// Between two places it moves eased, along a slight curve.
struct Stop { var time: Double; var point: CGPoint }

let rest = CGPoint(x: 820, y: 600)
let notesCard = cardCenter(201, size: notesFront.frame.size)
let terminalCard = cardCenter(202, size: terminalFront.frame.size)
/// An empty spot of Notes' toolbar, to drag it by.
let grip = CGPoint(x: 268, y: 26)
let notesBarOffset = barOffset(notesBar, notesHere[notesID]!)
let terminalBarOffset = barOffset(terminalBar, terminalFront)
func sendBackButton(_ bar: Shot) -> CGPoint { CGPoint(x: (bar.frame.width - 36) / 2 + 3, y: bar.frame.height / 2) }
func listButton(_ bar: Shot) -> CGPoint { CGPoint(x: bar.frame.width - 18, y: bar.frame.height / 2) }
func plus(_ a: CGPoint, _ b: CGPoint) -> CGPoint { CGPoint(x: a.x + b.x, y: a.y + b.y) }

// Moments, in seconds.
let clickNotes = 1.45, notesArrives = 2.05
let dragStart = 3.35, dragEnd = 4.05
let clickList = 4.95
let clickTerminal = 6.25, terminalArrives = 6.85
let sendTerminal = 8.05, sendNotes = 9.35
let clickPaperboat = 10.65

let stops: [Stop] = [
    Stop(time: 0, point: rest),
    Stop(time: 0.45, point: rest),
    Stop(time: clickNotes - 0.12, point: notesCard),
    Stop(time: 2.55, point: notesCard),
    Stop(time: dragStart - 0.1, point: plus(notesStart, grip)),
    Stop(time: dragStart, point: plus(notesStart, grip)),
    Stop(time: dragEnd, point: plus(notesMoved, grip)),
    Stop(time: 4.25, point: plus(notesMoved, grip)),
    Stop(time: clickList - 0.12, point: plus(plus(notesMoved, notesBarOffset), listButton(notesBar))),
    Stop(time: 5.45, point: plus(plus(notesMoved, notesBarOffset), listButton(notesBar))),
    Stop(time: clickTerminal - 0.12, point: terminalCard),
    Stop(time: 7.35, point: terminalCard),
    Stop(time: sendTerminal - 0.12, point: plus(plus(terminalOrigin, terminalBarOffset), sendBackButton(terminalBar))),
    Stop(time: 8.65, point: plus(plus(terminalOrigin, terminalBarOffset), sendBackButton(terminalBar))),
    Stop(time: sendNotes - 0.12, point: plus(plus(notesMoved, notesBarOffset), sendBackButton(notesBar))),
    Stop(time: 9.85, point: plus(plus(notesMoved, notesBarOffset), sendBackButton(notesBar))),
    Stop(time: clickPaperboat - 0.12, point: paperboatIconCenter(tiles: 0)),
    Stop(time: 11.2, point: paperboatIconCenter(tiles: 0)),
    Stop(time: duration - 0.2, point: rest),
    Stop(time: duration, point: rest),
]

func pointer(at t: Double) -> CGPoint {
    guard let next = stops.firstIndex(where: { $0.time > t }), next > 0 else { return stops.last!.point }
    let a = stops[next - 1], b = stops[next]
    let x = (t - a.time) / (b.time - a.time)
    // The drag follows the window exactly; other moves bow a little.
    if a.time == dragStart { return mix(a.point, b.point, ease(x)) }
    let along = ease(x)
    let straight = mix(a.point, b.point, along)
    let distance = hypot(b.point.x - a.point.x, b.point.y - a.point.y)
    let bow = sin(along * .pi) * distance * 0.06
    let normal = distance > 0 ? CGPoint(x: -(b.point.y - a.point.y) / distance, y: (b.point.x - a.point.x) / distance) : .zero
    return CGPoint(x: straight.x + normal.x * bow, y: straight.y + normal.y * bow)
}

func pressed(at t: Double) -> Bool {
    for click in [clickNotes, clickList, clickTerminal, sendTerminal, sendNotes, clickPaperboat] where t >= click - 0.04 && t < click + 0.08 {
        return true
    }
    return t >= dragStart - 0.06 && t < dragEnd + 0.04
}

/// This Mac's desktop, in its own points.
func drawFront(at t: Double) {
    draw(frontWallpaper, in: CGRect(x: 0, y: 0, width: width, height: height))

    // Notes: arrives, is dragged, goes behind Terminal, comes forward, goes.
    let notesIn = progress(t, notesArrives, notesArrives + 0.25, easeOut)
    let notesOut = progress(t, sendNotes + 0.05, sendNotes + 0.3)
    let notesOrigin = mix(notesStart, notesMoved, progress(t, dragStart, dragEnd))
    let terminalIn = progress(t, terminalArrives, terminalArrives + 0.25, easeOut)
    let terminalOut = progress(t, sendTerminal + 0.05, sendTerminal + 0.3)
    let terminalHere = t >= terminalArrives && terminalOut < 1
    let notesPicture = terminalHere ? notesBehind : notesFront
    let notesOpacity = notesIn * (1 - notesOut)
    drawWindow(notesPicture.image, at: notesOrigin, size: notesPicture.frame.size, active: !terminalHere,
               opacity: notesOpacity, zoom: (0.96 + 0.04 * notesIn) * (1 - 0.1 * notesOut))
    let terminalOpacity = terminalIn * (1 - terminalOut)
    drawWindow(terminalFront.image, at: terminalOrigin, size: terminalFront.frame.size, active: true,
               opacity: terminalOpacity, zoom: (0.96 + 0.04 * terminalIn) * (1 - 0.1 * terminalOut))

    // The list: in front at the start, closed by a fetched window, opened
    // again from the bar and from Paperboat's Dock icon.
    let listShown: (Shot, Double)? = {
        if t < notesArrives + 0.15 {
            let out = progress(t, notesArrives, notesArrives + 0.15)
            return (t >= clickNotes + 0.06 ? listBusy : listPicture, 1 - out)
        }
        if t >= clickList + 0.06 && t < terminalArrives + 0.15 {
            let open = progress(t, clickList + 0.06, clickList + 0.22)
            let out = progress(t, terminalArrives, terminalArrives + 0.15)
            return (t >= clickTerminal + 0.06 ? listSecondBusy : listNotesHere, open * (1 - out))
        }
        if t >= clickPaperboat + 0.06 {
            return (listPicture, progress(t, clickPaperboat + 0.06, clickPaperboat + 0.22))
        }
        return nil
    }()
    let listFront = listShown != nil && t >= clickList

    // The bar: on the fetched window with the keyboard, not while the list is.
    var bar: (Shot, CGPoint, Double)?
    if terminalHere && terminalIn > 0 {
        bar = (terminalBar, plus(terminalOrigin, terminalBarOffset), terminalIn * (1 - terminalOut))
    } else if notesOpacity > 0 && !(listFront && listShown!.1 > 0.5) && !(t >= sendTerminal && t < sendTerminal + 0.3) {
        bar = (notesBar, plus(notesOrigin, notesBarOffset), notesOpacity)
    }
    if let (shot, origin, opacity) = bar, opacity > 0.01 {
        context.saveGState()
        context.setAlpha(opacity)
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        setShadow(blur: 8, y: 2, alpha: dark ? 0.5 : 0.22)
        draw(shot.image, in: CGRect(origin: origin, size: shot.frame.size))
        context.endTransparencyLayer()
        context.restoreGState()
    }

    if let (shot, opacity) = listShown, opacity > 0.001 {
        let zoom = 0.98 + 0.02 * opacity
        drawWindow(shot.image, at: listOrigin, size: shot.frame.size, active: true, opacity: opacity, zoom: zoom)
        drawButtons(of: shot, at: listOrigin, opacity: opacity, zoom: zoom)
    }

    // The menu bar shows the app in front: Paperboat's list, or a fetched window.
    let menus: [String]
    if listShown.map({ $0.1 > 0.5 }) == true {
        menus = ownMenus
    } else if terminalHere {
        menus = terminalMenus
    } else if t >= notesArrives && notesOut < 0.5 {
        menus = notesMenus
    } else {
        menus = ownMenus
    }
    drawMenuBar(menus, status: frontStatus)

    var tiles: [(CGImage, Double)] = []
    tiles.append((notesTile, progress(t, notesArrives, notesArrives + 0.35) * (1 - progress(t, sendNotes + 0.1, sendNotes + 0.45))))
    tiles.append((terminalTile, progress(t, terminalArrives, terminalArrives + 0.35)
                    * (1 - progress(t, sendTerminal + 0.1, sendTerminal + 0.45))))
    // Paperboat's icon turns while a window of the Mac mini is here.
    let controlling = (t >= notesArrives && t < sendNotes + 0.1) || (t >= terminalArrives && t < sendTerminal + 0.1)
    var dockApps = pinned
    if controlling { dockApps[dockApps.count - 1].0 = controllingIcon }
    drawDock(dockApps, tiles)

    drawPointer(at: pointer(at: t), pressed: pressed(at: t))
}

// MARK: - The Mac mini

/// One of the Mac mini's windows: where it is on its screen, its pictures
/// as its front window and as one behind, its app's menus.
struct MiniWindow {
    var id: Int
    var origin: CGPoint
    var size: CGSize
    var active: CGImage
    var inactive: CGImage
    var menus: [String]
}

/// Where each window is on the Mac mini, back to front: every one shows at
/// least its title bar where this Mac's screen does not cover it.
let miniPlaces: [Int: CGPoint] = [203: CGPoint(x: 968, y: 66), 204: CGPoint(x: 52, y: 74),
                                  202: CGPoint(x: 112, y: 334), 201: CGPoint(x: 468, y: 104)]
let miniWindows: [MiniWindow] = {
    let list = json("mini/windows.json")["windows"] as? [[String: Any]] ?? []
    let byID = Dictionary(uniqueKeysWithValues: list.compactMap { entry in (entry["id"] as? Int).map { ($0, entry) } })
    return [203, 204, 202, 201].map { id in
        guard let entry = byID[id], let w = entry["width"] as? Double, let h = entry["height"] as? Double else {
            fail("window \(id) is missing from mini/windows.json")
        }
        return MiniWindow(id: id, origin: miniPlaces[id]!, size: CGSize(width: w, height: h),
                          active: image("mini/\(id)-active.png"), inactive: image("mini/\(id)-inactive.png"),
                          menus: entry["menus"] as? [String] ?? [])
    }
}()

func miniIcon(_ pid: Int) -> NSImage {
    NSImage(contentsOf: captures.appendingPathComponent("mini/\(pid)-icon.png")) ?? NSImage()
}
let miniPinned: [(NSImage, Bool)] = [
    (appIcon("/System/Library/CoreServices/Finder.app"), true),
    (appIcon("/Applications/Safari.app"), false),
    (miniIcon(21), true),
    (miniIcon(22), true),
    (miniIcon(23), true),
    (miniIcon(24), true),
    (appIcon("/System/Applications/System Settings.app"), false),
]

/// How much of a window is on the Mac mini's screen: it leaves as it
/// arrives on this Mac and comes back as it is sent back.
func miniPresence(_ id: Int, at t: Double) -> Double {
    switch "\(id)" {
    case notesID: return 1 - progress(t, notesArrives, notesArrives + 0.25) + progress(t, sendNotes + 0.05, sendNotes + 0.3)
    case terminalID: return 1 - progress(t, terminalArrives, terminalArrives + 0.25) + progress(t, sendTerminal + 0.05, sendTerminal + 0.3)
    default: return 1
    }
}

/// The Mac mini's desktop, in its own points. Nobody uses it meanwhile, so
/// it has no pointer.
func drawMini(at t: Double) {
    draw(miniWallpaper, in: CGRect(x: 0, y: 0, width: width, height: height))
    let shown = miniWindows.map { ($0, miniPresence($0.id, at: t)) }
    // The front window is the top one still there.
    let front = shown.last { $0.1 > 0.5 }?.0
    for (window, presence) in shown {
        let isFront = window.id == front?.id
        drawWindow(isFront ? window.active : window.inactive, at: window.origin, size: window.size, active: isFront, opacity: presence)
    }
    drawMenuBar(front?.menus ?? ["Finder"], status: miniStatus)
    drawDock(miniPinned, [])
}

// MARK: - The two screens

/// Each screen's picture on the frame, in pixels. The Mac mini's is behind,
/// at the top left; this Mac's in front, at the bottom right, over the
/// Mac mini's lower right part.
let backScreen = CGRect(x: 28, y: 28, width: width * 0.58, height: height * 0.58)
let frontScreen = CGRect(x: 356, y: 212, width: width * 0.7, height: height * 0.7)

/// A display: a thin dark bezel with rounded corners and a shadow, and the
/// desktop drawn into it at its scale.
func drawDisplay(_ screen: CGRect, bezel: Double, shadow: (blur: Double, y: Double, alpha: Double), _ desktop: () -> Void) {
    let outer = NSBezierPath(roundedRect: screen.insetBy(dx: -bezel, dy: -bezel), xRadius: 10 + bezel, yRadius: 10 + bezel)
    let inner = NSBezierPath(roundedRect: screen, xRadius: 7, yRadius: 7)
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -shadow.y), blur: shadow.blur,
                      color: NSColor.black.withAlphaComponent(shadow.alpha).cgColor)
    color(dark ? 0x2A2B2E : 0x1C1C1E).setFill()
    outer.fill()
    context.restoreGState()
    context.saveGState()
    inner.addClip()
    context.translateBy(x: screen.minX, y: screen.minY)
    scale = screen.width / width
    context.scaleBy(x: scale, y: scale)
    desktop()
    scale = 1
    context.restoreGState()
    // The bezel's edge catches a little light.
    (dark ? NSColor(white: 1, alpha: 0.14) : NSColor(white: 1, alpha: 0.18)).setStroke()
    let edge = NSBezierPath(roundedRect: screen.insetBy(dx: -bezel + 0.5, dy: -bezel + 0.5), xRadius: 9.5 + bezel, yRadius: 9.5 + bezel)
    edge.lineWidth = 1
    edge.stroke()
}

/// A screen's name: a small pill with the Mac's symbol, its left or right
/// edge at `x` and its top at `y`.
func drawLabel(_ text: String, symbol name: String, x: Double, y: Double, alignRight: Bool) {
    let ink = dark ? NSColor(white: 1, alpha: 0.88) : NSColor(white: 0.12, alpha: 1)
    let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13, weight: .medium), .foregroundColor: ink]
    let textSize = (text as NSString).size(withAttributes: attributes)
    let icon = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 13, weight: .medium).applying(.init(paletteColors: [ink])))
    let iconWidth = icon.map { $0.size.width + 7 } ?? 0
    let pillHeight = 26.0
    let pillWidth = 12 + iconWidth + textSize.width + 13
    let pill = CGRect(x: alignRight ? x - pillWidth : x, y: y, width: pillWidth, height: pillHeight)
    let shape = NSBezierPath(roundedRect: pill, xRadius: pillHeight / 2, yRadius: pillHeight / 2)
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -1), blur: 4, color: NSColor.black.withAlphaComponent(dark ? 0.4 : 0.08).cgColor)
    (dark ? NSColor(white: 1, alpha: 0.1) : NSColor(white: 1, alpha: 0.85)).setFill()
    shape.fill()
    context.restoreGState()
    (dark ? NSColor(white: 1, alpha: 0.14) : NSColor(white: 0, alpha: 0.08)).setStroke()
    shape.lineWidth = 1
    shape.stroke()
    var left = pill.minX + 12
    if let icon {
        draw(icon, in: CGRect(x: left, y: pill.midY - icon.size.height / 2, width: icon.size.width, height: icon.size.height))
        left += iconWidth
    }
    (text as NSString).draw(at: CGPoint(x: left, y: pill.midY - textSize.height / 2), withAttributes: attributes)
}

func frame(at t: Double) {
    draw(backdrop, in: canvas)
    let backBezel = 6.0, frontBezel = 7.0
    drawDisplay(backScreen, bezel: backBezel, shadow: (blur: 24, y: 8, alpha: dark ? 0.5 : 0.16)) { drawMini(at: t) }
    drawDisplay(frontScreen, bezel: frontBezel, shadow: (blur: 44, y: 18, alpha: dark ? 0.7 : 0.3)) { drawFront(at: t) }
    drawLabel("Mac mini · Paperboat Host", symbol: "macmini", x: backScreen.minX - backBezel,
              y: backScreen.maxY + backBezel + 12, alignRight: false)
    drawLabel("MacBook Pro · Paperboat", symbol: "laptopcomputer", x: frontScreen.maxX + frontBezel,
              y: frontScreen.minY - frontBezel - 12 - 26, alignRight: true)
}

// MARK: - Frames

try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
let pixels = (Int(canvas.width), Int(canvas.height))
let space = CGColorSpace(name: CGColorSpace.sRGB)!
let count = Int(duration * fps)
for index in 0..<count {
    autoreleasepool {
        let bitmap = CGContext(data: nil, width: pixels.0, height: pixels.1, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        bitmap.translateBy(x: 0, y: Double(pixels.1))
        bitmap.scaleBy(x: 1, y: -1)
        context = bitmap
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: bitmap, flipped: true)
        NSApp.effectiveAppearance.performAsCurrentDrawingAppearance {
            frame(at: Double(index) / fps)
        }
        NSGraphicsContext.restoreGraphicsState()
        let url = output.appendingPathComponent(String(format: "frame-%04d.png", index))
        guard let image = bitmap.makeImage(),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { fail("cannot write \(url.path)") }
        CGImageDestinationAddImage(destination, image, nil)
        CGImageDestinationFinalize(destination)
    }
}
print("readme-demo: \(count) frames in \(output.path)")
