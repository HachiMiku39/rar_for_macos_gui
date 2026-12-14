import SwiftUI

/// Uses the same 32-point open and sealed carton outlines as the iOS action icons.
enum ArchiveBoxIcon: Shape {
    case open, sealed

    func path(in rect: CGRect) -> Path {
        let side = min(rect.width, rect.height)
        let scale = side / 32
        var lines = Path()
        func trace(_ points: [CGPoint], closed: Bool = false) {
            lines.addLines(points)
            if closed { lines.closeSubpath() }
        }
        switch self {
        case .open:
            trace([.init(x: 7, y: 15.5), .init(x: 16, y: 11), .init(x: 25, y: 15.5), .init(x: 16, y: 20)], closed: true)
            trace([.init(x: 7, y: 15.5), .init(x: 1, y: 9.5), .init(x: 10, y: 5), .init(x: 16, y: 11),
                   .init(x: 22, y: 5), .init(x: 31, y: 9.5), .init(x: 25, y: 15.5)])
            trace([.init(x: 7, y: 15.5), .init(x: 1, y: 18.5), .init(x: 10, y: 23), .init(x: 16, y: 20),
                   .init(x: 22, y: 23), .init(x: 31, y: 18.5), .init(x: 25, y: 15.5)])
            trace([.init(x: 7, y: 21.5), .init(x: 7, y: 25), .init(x: 16, y: 30), .init(x: 25, y: 25), .init(x: 25, y: 21.5)])
            trace([.init(x: 16, y: 20), .init(x: 16, y: 30)])
        case .sealed:
            trace([.init(x: 16, y: 3), .init(x: 28, y: 9), .init(x: 16, y: 15), .init(x: 4, y: 9)], closed: true)
            trace([.init(x: 4, y: 9), .init(x: 4, y: 23), .init(x: 16, y: 29), .init(x: 28, y: 23), .init(x: 28, y: 9)])
            trace([.init(x: 16, y: 15), .init(x: 16, y: 29)])
            trace([.init(x: 10, y: 6), .init(x: 22, y: 12), .init(x: 22, y: 17)])
        }
        return lines.strokedPath(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
            .applying(CGAffineTransform(translationX: rect.midX - side / 2, y: rect.midY - side / 2)
                .scaledBy(x: scale, y: scale))
    }
}

private struct MikuThemeKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var mikuTheme: Bool {
        get { self[MikuThemeKey.self] }
        set { self[MikuThemeKey.self] = newValue }
    }
}

/// Darker teal on light surfaces; luminous mint on dark surfaces.
/// Content and error colors remain semantic, rather than tinting every label.
struct MikuPalette {
    let dark: Bool
    var accent: Color { dark ? Color(red: 0.40, green: 0.88, blue: 0.83) : Color(red: 0.00, green: 0.46, blue: 0.43) }
    var pink: Color { dark ? Color(red: 0.95, green: 0.56, blue: 0.73) : Color(red: 0.76, green: 0.13, blue: 0.39) }
    static func primaryGradient(miku: Bool, dark: Bool) -> LinearGradient {
        let palette = MikuPalette(dark: dark)
        let colors = miku
            ? [palette.accent, Color(nsColor: .systemTeal)]
            : [Color(nsColor: .systemBlue), Color(nsColor: .systemIndigo)]
        return LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

struct ArchiveBackdrop: View {
    let miku: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let palette = MikuPalette(dark: scheme == .dark)
        let accent = miku ? palette.accent : Color(nsColor: .systemBlue)
        let secondary = miku ? palette.pink : Color(nsColor: .systemCyan)
        Color(nsColor: .windowBackgroundColor)
            .overlay {
                if !reduceTransparency {
                    ZStack {
                        RadialGradient(colors: [accent.opacity(scheme == .dark ? 0.20 : 0.13), .clear],
                                       center: .center, startRadius: 10, endRadius: 340)
                            .frame(width: 700, height: 620)
                            .offset(x: 260, y: -280)
                        RadialGradient(colors: [secondary.opacity(scheme == .dark ? 0.11 : 0.075), .clear],
                                       center: .center, startRadius: 10, endRadius: 300)
                            .frame(width: 620, height: 560)
                            .offset(x: -320, y: 300)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
                }
            }
            .ignoresSafeArea()
    }
}

struct ArchiveBrandMark: View {
    var size: CGFloat = 76
    @Environment(\.mikuTheme) private var miku
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = MikuPalette(dark: scheme == .dark)
        let colors = miku
            ? [palette.accent, Color(nsColor: .systemTeal), palette.pink]
            : [Color(nsColor: .systemCyan), Color(nsColor: .systemBlue), Color(nsColor: .systemIndigo)]
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                .fill(LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing))
            RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                .fill(LinearGradient(colors: [.white.opacity(0.32), .clear], startPoint: .top, endPoint: .center))
            ArchiveBoxIcon.open
                .frame(width: size * 0.58, height: size * 0.58)
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.16), radius: size * 0.035, y: size * 0.018)
        }
        .frame(width: size, height: size)
        .overlay {
            RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                .strokeBorder(.white.opacity(0.34), lineWidth: 0.7)
        }
        .shadow(color: (miku ? palette.accent : Color(nsColor: .systemBlue)).opacity(scheme == .dark ? 0.30 : 0.20), radius: size * 0.20, y: size * 0.10)
        .accessibilityHidden(true)
    }
}

private struct ArchiveThemeModifier: ViewModifier {
    let enabled: Bool
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        let palette = MikuPalette(dark: scheme == .dark)
        let accent = enabled ? palette.accent : Color(nsColor: .systemBlue)
        content
            .environment(\.mikuTheme, enabled)
            .tint(accent)
            .accentColor(accent)
            .background(ArchiveBackdrop(miku: enabled))
    }
}

private struct ArchiveGlassModifier: ViewModifier {
    let cornerRadius: CGFloat
    @Environment(\.mikuTheme) private var miku
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    private var accent: Color { miku ? MikuPalette(dark: scheme == .dark).accent : Color(nsColor: .systemBlue) }

    @ViewBuilder func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .overlay { border }
        } else if #available(macOS 26.0, *) {
            content
                .glassEffect(.regular.tint(accent.opacity(miku ? 0.10 : 0.025)),
                             in: .rect(cornerRadius: cornerRadius, style: .continuous))
                .overlay { border }
        } else {
            content
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .overlay { border }
        }
    }

    private var border: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .strokeBorder(miku ? accent.opacity(0.24) : .white.opacity(scheme == .dark ? 0.10 : 0.48), lineWidth: 0.7)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

extension View {
    func archiveTheme(miku: Bool) -> some View { modifier(ArchiveThemeModifier(enabled: miku)) }
    func archiveGlass(cornerRadius: CGFloat = 18) -> some View {
        modifier(ArchiveGlassModifier(cornerRadius: cornerRadius))
    }
}

struct ArchiveThemePicker: View {
    @EnvironmentObject var model: Model
    @EnvironmentObject var language: AppLanguage
    var body: some View {
        Picker(language.text("Color theme"), selection: $model.colorTheme) {
            Text(language.text("Standard colors")).tag("standard")
            Text(language.text("Miku · Teal & Pink")).tag("miku")
        }
    }
}

struct MikuThemeBadge: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let palette = MikuPalette(dark: scheme == .dark)
        Label("MIKU", systemImage: "waveform").font(.caption.weight(.semibold))
            .foregroundStyle(palette.pink).padding(.horizontal, 8).padding(.vertical, 4)
            .background(palette.accent.opacity(0.10), in: Capsule())
            .accessibilityLabel("Miku")
    }
}
