import SwiftUI

/// What a tab is doing, as one small tile: the detected process, the moon
/// for a sleeping tab, or a terminal when idle. The same badge everywhere a
/// tab shows: sidebar, pane header, ⌘T palette and Ctrl-Tab switcher.
///
/// The PNGs contain the Adaptive artwork from the 14 Dec icon kit, exported
/// exported without the tile so we can draw it in the active space's colour.
///
/// Light or dark finish follows the environment's colour scheme, so the pane
/// header, whose scheme is the terminal's, matches the terminal.
struct ProcessBadge: View {
    static let size = CGSize(width: 20, height: 20)

    let process: TabProcess?
    var isSleeping = false

    /// Sleep outranks whatever was running.
    private var artwork: String {
        isSleeping ? "BadgeSleep" : process?.badge ?? "BadgeTerminal"
    }

    var body: some View {
        Image(artwork)
            .resizable()
            .frame(width: Self.size.width, height: Self.size.height)
            .background(BadgeTile().fill(BadgeTileStyle()))
    }
}

/// Scale the kit's 40-unit outline to match the exported rim.
private struct BadgeTile: Shape {
    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: 14, y: 0))
        for quarter in 0..<4 {
            let turn = CGAffineTransform(translationX: 20, y: 20)
                .rotated(by: .pi / 2 * CGFloat(quarter))
                .translatedBy(x: -20, y: -20)
            func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y).applying(turn) }
            path.addLine(to: at(26, 0))
            path.addCurve(to: at(35.3, 2.05), control1: at(30.9, 0), control2: at(33, 0.5))
            path.addQuadCurve(to: at(37.95, 4.7), control: at(36.88, 3.12))
            path.addCurve(to: at(40, 14), control1: at(39.5, 7), control2: at(40, 9.1))
        }
        path.closeSubpath()
        return path.applying(
            CGAffineTransform(translationX: rect.minX, y: rect.minY)
                .scaledBy(x: rect.width / 40, y: rect.height / 40)
        )
    }
}

/// The tile's graphite, carrying a hint of the active space's colour. A
/// ShapeStyle for the same reason ToneStyle is one: a crossfade frame
/// redraws the tile without touching any view's body. Where no space tone is
/// set (the pane header, the palette) it stays neutral.
nonisolated struct BadgeTileStyle: ShapeStyle {
    func resolve(in environment: EnvironmentValues) -> LinearGradient {
        let isDark = environment.colorScheme == .dark
        let palette = environment.spaceTone.palette(dark: isDark)
        return LinearGradient(
            colors: Self.stops(accent: palette.terminalTint, presence: palette.presence, dark: isDark).map(\.color),
            startPoint: .top, endPoint: .bottom
        )
    }

    /// The kit's `adaptiveStops` mixes each 10%-tinted Graphite stop halfway
    /// toward grey. Round at both steps to match the exported SVG colours.
    static func stops(accent: ToneRGB, presence: Double, dark: Bool) -> [ToneRGB] {
        let graphite: [UInt32] = dark ? [0x424345, 0x28282A, 0x101011] : [0xFCFCFD, 0xE5E7EB, 0xC4C8CF]
        let grey: Double = dark ? 41 : 230
        let weights = dark ? [0.10, 0.12, 0.055] : [0.05, 0.115, 0.09]
        let high = max(accent.r, accent.g, accent.b), low = min(accent.r, accent.g, accent.b)
        let strength = min(1, 180 / max(1, high - low)) * 10 / 12 * min(1, max(0, presence))
        return zip(graphite, weights).map { hex, weight in
            let base = ToneRGB(hex: hex)
            func shifted(_ channel: Double, by hue: Double) -> Double {
                let shift = (hue - (high + low) / 2) * strength * weight
                let tinted = min(255, max(0, (channel + shift).rounded()))
                return ((tinted + grey) / 2).rounded()
            }
            return ToneRGB(
                shifted(base.r, by: accent.r), shifted(base.g, by: accent.g), shifted(base.b, by: accent.b)
            )
        }
    }
}
