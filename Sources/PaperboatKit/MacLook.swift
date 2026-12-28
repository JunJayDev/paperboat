#if os(macOS)
import AppKit
import SwiftUI

/// What the Mac apps' own screens are made of: the setup window, the list
/// before a host is chosen, the window list.
///
/// The window and its cards are the system's own colours (the owner,
/// 2026-11-25: no colour scheme of our own on the main screens). The icon's
/// sea, a deep teal (also the README's badges), is the one colour of Paperboat's own: the one
/// prominent button per screen, symbols in tinted rounded squares, badges,
/// the ring of a window that is here.
public enum MacLook {
    /// Symbols, rings, links.
    public static let accent = dynamic(light: (0x0b, 0x6f, 0x86), dark: (0x5a, 0xc0, 0xd3))
    /// Behind white words on a button: one colour dark enough to read on in
    /// either appearance, as in the iPhone app.
    public static let action = Color(red: 0.040, green: 0.450, blue: 0.545)
    /// The ground of a window: the system's window background.
    public static let ground = Color(nsColor: .windowBackgroundColor)
    /// What stands on it: a card, a field. The system's colour for content
    /// on a window (white in light, a lighter grey in dark).
    public static let surface = Color(nsColor: .controlBackgroundColor)
    /// A line where two surfaces meet.
    public static let hairline = Color.primary.opacity(0.08)
    public static let success = Color(nsColor: .systemGreen)
    public static let warning = Color(nsColor: .systemOrange)

    public static let cardCorner: CGFloat = 14
    /// A low field, one row high.
    public static let rowCorner: CGFloat = 11
    /// A Mac window's own corners, at the size of a picture of it.
    public static let windowCorner: CGFloat = 8

    private static func dynamic(light: (Int, Int, Int), dark: (Int, Int, Int)) -> Color {
        func color(_ c: (Int, Int, Int)) -> NSColor {
            NSColor(srgbRed: CGFloat(c.0) / 255, green: CGFloat(c.1) / 255, blue: CGFloat(c.2) / 255, alpha: 1)
        }
        return Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? color(dark) : color(light)
        })
    }
}

/// An SF Symbol in a tinted rounded square.
public struct SymbolTile: View {
    let symbol: String
    let tint: Color
    let side: CGFloat

    public init(_ symbol: String, tint: Color = MacLook.accent, side: CGFloat = 40) {
        self.symbol = symbol
        self.tint = tint
        self.side = side
    }

    public var body: some View {
        RoundedRectangle(cornerRadius: side * 0.28, style: .continuous)
            .fill(tint.opacity(0.15))
            .frame(width: side, height: side)
            .overlay {
                Image(systemName: symbol)
                    .font(.system(size: side * 0.46, weight: .medium))
                    .foregroundStyle(tint)
            }
            .accessibilityHidden(true)
    }
}

/// A word or two in a capsule: "Paired", "Nearby", "Allowed".
public struct Badge: View {
    let text: String
    let tint: Color
    let symbol: String?

    public init(_ text: String, tint: Color = MacLook.accent, symbol: String? = nil) {
        self.text = text
        self.tint = tint
        self.symbol = symbol
    }

    public var body: some View {
        HStack(spacing: 3) {
            if let symbol { Image(systemName: symbol) }
            Text(text).lineLimit(1)
        }
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(tint)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(tint.opacity(0.14), in: Capsule())
        .fixedSize()
    }
}

/// A small "?": the support page, which has the setup questions.
public struct HelpButton: View {
    let action: () -> Void

    public init(action: @escaping () -> Void) {
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            Image(systemName: "questionmark.circle")
                .font(.system(size: 16, weight: .regular))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L("访问 Paperboat 支持页面", "Paperboat Support"))
        .help(L("访问 Paperboat 支持页面", "Paperboat Support"))
    }
}

public extension View {
    /// The surface cards share.
    func cardSurface(highlighted: Bool = false, corner: CGFloat = MacLook.cardCorner) -> some View {
        background(MacLook.surface, in: RoundedRectangle(cornerRadius: corner, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: corner, style: .continuous)
                    .strokeBorder(highlighted ? AnyShapeStyle(MacLook.accent.opacity(0.6)) : AnyShapeStyle(MacLook.hairline),
                                  lineWidth: highlighted ? 1.5 : 1)
            }
            .shadow(color: .black.opacity(0.05), radius: 3, y: 1)
    }

    /// Scroll bars that float over the content and fade, as with a trackpad,
    /// also when a mouse makes the system give them a lane of their own,
    /// which narrows the content beside fixed parts above it (the owner,
    /// 2026-11-26). Put it inside the scroll view.
    func overlayScrollers() -> some View {
        background(OverlayScrollers())
    }

    /// The ground of a window, under the title bar too.
    func windowGround() -> some View {
        background(MacLook.ground, ignoresSafeAreaEdges: .all)
            .tint(MacLook.action)
    }
}

private struct OverlayScrollers: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { Probe() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    final class Probe: NSView {
        private var observer: NSObjectProtocol?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
            if observer == nil {
                // AppKit puts the system's style back on every scroll view
                // when a mouse comes or goes.
                observer = NotificationCenter.default.addObserver(forName: NSScroller.preferredScrollerStyleDidChangeNotification,
                                                                  object: nil, queue: .main) { [weak self] _ in
                    DispatchQueue.main.async { self?.apply() }
                }
            }
        }

        override func layout() {
            super.layout()
            apply()
        }

        private func apply() {
            guard let scrollView = enclosingScrollView, scrollView.scrollerStyle != .overlay else { return }
            scrollView.scrollerStyle = .overlay
        }

        deinit { observer.map(NotificationCenter.default.removeObserver) }
    }
}

/// Still looking: a faint halo behind a symbol that slowly brightens and
/// dims. Nothing spreads outward (the owner, 2026-11-25, on rings growing one
/// after another: too much like an AI effect; keep it restrained). A still
/// halo when Reduce Motion is on.
public struct SearchPulse<Center: View>: View {
    let center: Center
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(@ViewBuilder center: () -> Center) {
        self.center = center()
    }

    public var body: some View {
        ZStack {
            if reduceMotion {
                halo(0.5)
            } else {
                TimelineView(.animation) { context in
                    // 0 → 1 → 0 every 3 seconds, eased at both ends.
                    let time = context.date.timeIntervalSinceReferenceDate
                    halo((1 - cos(time / 3 * 2 * .pi)) / 2)
                }
            }
            center
        }
        .frame(width: 140, height: 140)
        .accessibilityHidden(true)
    }

    /// The halo at a brightness from 0 (faintest) to 1.
    private func halo(_ level: Double) -> some View {
        Circle()
            .fill(RadialGradient(colors: [MacLook.accent.opacity(0.10 + 0.10 * level), MacLook.accent.opacity(0)],
                                 center: .center, startRadius: 30, endRadius: 64))
            .frame(width: 128, height: 128)
    }
}

public extension SearchPulse where Center == SymbolTile {
    init(symbol: String = "desktopcomputer") {
        self.init { SymbolTile(symbol, side: 56) }
    }
}

/// A green check that springs in when it appears; just there with Reduce Motion.
public struct AppearingCheck: View {
    let side: CGFloat
    @State private var shown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(side: CGFloat = 22) {
        self.side = side
    }

    public var body: some View {
        Image(systemName: "checkmark.circle.fill")
            .font(.system(size: side, weight: .semibold))
            .symbolRenderingMode(.palette)
            .foregroundStyle(.white, MacLook.success)
            .scaleEffect(shown || reduceMotion ? 1 : 0.4)
            .opacity(shown || reduceMotion ? 1 : 0)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.spring(response: 0.35, dampingFraction: 0.6)) { shown = true }
            }
    }
}

/// The buttons of these screens. Drawn here rather than by the system, so
/// that the one prominent button keeps its teal while the window is not the
/// key one (the system greys it out), and so that both kinds have the same
/// generous size.
public struct PaperboatButtonStyle: ButtonStyle {
    public enum Kind { case prominent, secondary }
    let kind: Kind
    @Environment(\.isEnabled) private var isEnabled

    public init(_ kind: Kind) {
        self.kind = kind
    }

    public func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return configuration.label
            .font(.system(size: 13, weight: .semibold))
            .lineLimit(1)
            .padding(.horizontal, 16)
            .frame(minHeight: 30)
            .foregroundStyle(kind == .prominent ? AnyShapeStyle(Color.white) : AnyShapeStyle(.primary))
            .background {
                switch kind {
                case .prominent: shape.fill(MacLook.action)
                case .secondary: shape.fill(MacLook.surface).overlay(shape.strokeBorder(Color.primary.opacity(0.14), lineWidth: 1))
                }
            }
            .overlay(shape.fill(Color.black.opacity(configuration.isPressed ? 0.15 : 0)))
            .opacity(isEnabled ? 1 : 0.5)
            .contentShape(shape)
            .fixedSize()
    }
}

public extension ButtonStyle where Self == PaperboatButtonStyle {
    static var prominent: PaperboatButtonStyle { PaperboatButtonStyle(.prominent) }
    static var secondary: PaperboatButtonStyle { PaperboatButtonStyle(.secondary) }
}

/// A card that gives a little under the pointer: a lighter surface on hover.
public struct CardButtonStyle: ButtonStyle {
    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.8 : 1)
            .scaleEffect(configuration.isPressed ? 0.985 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// The app's own icon, large: the focal point of a screen with nothing else
/// to show.
public struct AppIconView: View {
    let side: CGFloat

    public init(side: CGFloat = 72) {
        self.side = side
    }

    public var body: some View {
        Image(nsImage: NSApp.applicationIconImage ?? NSImage())
            .resizable()
            .interpolation(.high)
            .frame(width: side, height: side)
            .accessibilityHidden(true)
    }
}

/// A label with its icon after the words: "Get Paperboat ↗".
public struct TrailingIconLabelStyle: LabelStyle {
    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.title
            configuration.icon.imageScale(.small)
        }
    }
}

#endif
