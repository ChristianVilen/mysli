import AppKit

/// Colours for small text on the window background. The plain tints and `tertiaryLabelColor` have
/// a contrast of about 2:1 there, and small text needs 4.5:1.
enum ReadableColor {
    private static let minimumContrast: CGFloat = 4.7

    /// What the text is on. The greys are measured in pictures of the app.
    enum Surface {
        case window
        /// The bezel of a button, or a card with colour in its background.
        case button

        fileprivate func grey(isDark: Bool) -> CGFloat {
            switch self {
            case .window: isDark ? 0.235 : 0.89
            case .button: isDark ? 0.29 : 0.82
            }
        }
    }

    /// A quiet grey for small headings and small text. It has no alpha, because glass draws a
    /// custom colour with alpha as strong as `labelColor`.
    static let quiet = NSColor(name: nil) { appearance in
        isDark(appearance) ? NSColor(srgbRed: 0.8, green: 0.8, blue: 0.8, alpha: 1)
            : NSColor(srgbRed: 0.3, green: 0.3, blue: 0.3, alpha: 1)
    }

    /// `tint` for text on a light fill of the same tint. It gets darker, or lighter in dark mode,
    /// only as far as it must.
    static func text(_ tint: NSColor, onFillAlpha fillAlpha: CGFloat = 0.14, on surface: Surface = .window) -> NSColor {
        NSColor(name: nil) { appearance in
            var resolved: NSColor?
            appearance.performAsCurrentDrawingAppearance { resolved = tint.usingColorSpace(.sRGB) }
            guard let resolved else { return tint }
            let isDark = isDark(appearance)
            let grey = surface.grey(isDark: isDark)
            let base = NSColor(srgbRed: grey, green: grey, blue: grey, alpha: 1)
            let background = luminance(mix(base, resolved, fillAlpha))
            let target: NSColor = isDark ? .white : .black
            for step in 0...20 {
                let candidate = mix(resolved, target, CGFloat(step) * 0.05)
                let text = luminance(candidate)
                if (max(text, background) + 0.05) / (min(text, background) + 0.05) >= minimumContrast { return candidate }
            }
            return .labelColor
        }
    }

    private static func isDark(_ appearance: NSAppearance) -> Bool {
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }

    private static func mix(_ from: NSColor, _ to: NSColor, _ fraction: CGFloat) -> NSColor {
        guard let from = from.usingColorSpace(.sRGB), let to = to.usingColorSpace(.sRGB) else { return from }
        func part(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * fraction }
        return NSColor(srgbRed: part(from.redComponent, to.redComponent),
                       green: part(from.greenComponent, to.greenComponent),
                       blue: part(from.blueComponent, to.blueComponent), alpha: 1)
    }

    /// The relative luminance of WCAG.
    private static func luminance(_ color: NSColor) -> CGFloat {
        func linear(_ value: CGFloat) -> CGFloat {
            value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(color.redComponent) + 0.7152 * linear(color.greenComponent) + 0.0722 * linear(color.blueComponent)
    }
}
