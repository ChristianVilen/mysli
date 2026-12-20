import Cocoa

/// A tool that the menu and the window group their items by. The square colours are the pieces
/// of the app icon. Case order is the app-wide priority order: core voice tools first, then utilities.
enum MysliTool: String, CaseIterable {
    case meetings, dictation, launcher, screenshots, clipboard, windows, keepAwake

    enum Tier {
        case core
        case utility
    }

    var tier: Tier {
        switch self {
        case .meetings, .dictation: .core
        case .launcher, .screenshots, .clipboard, .windows, .keepAwake: .utility
        }
    }

    static let coreTools: [Self] = allCases.filter { $0.tier == .core }
    static let utilityTools: [Self] = allCases.filter { $0.tier == .utility }
    static let defaultSelection: Set<Self> = [.meetings, .dictation]

    var title: String {
        switch self {
        case .screenshots: "Screenshots"
        case .clipboard: "Clipboard"
        case .windows: "Windows"
        case .keepAwake: "Keep Awake"
        case .meetings: "Meetings"
        case .dictation: "Dictation"
        case .launcher: "Launcher"
        }
    }

    var symbolName: String {
        switch self {
        case .screenshots: "camera.viewfinder"
        case .clipboard: "list.clipboard"
        case .windows: "rectangle.split.2x1"
        case .keepAwake: "cup.and.saucer.fill"
        case .meetings: "waveform"
        case .dictation: "mic.fill"
        case .launcher: "magnifyingglass"
        }
    }

    private var colors: (square: NSColor, symbol: NSColor) {
        switch self {
        case .screenshots: (Self.rgb(0xE2B07A), Self.roast)
        case .clipboard: (Self.rgb(0xE9CE96), Self.roast)
        case .windows: (Self.rgb(0xD9A441), Self.roast)
        case .keepAwake: (Self.rgb(0x5A3A24), .white)
        case .meetings: (Self.rgb(0xB4233C), .white)
        case .dictation: (Self.rgb(0x5F7F56), .white)
        case .launcher: (Self.rgb(0x3D6E73), .white)
        }
    }

    /// Restrained per-tool accent tint used on selected onboarding Liquid Glass cards and checkmarks.
    var onboardingTint: NSColor {
        switch self {
        case .screenshots: Self.rgb(0x0EA5E9) // sky
        case .clipboard: Self.rgb(0xD97706)   // amber
        case .windows: Self.rgb(0x6366F1)     // indigo
        case .keepAwake: Self.rgb(0x10B981)   // emerald
        case .meetings: Self.rgb(0xE11D48)    // rose
        case .dictation: Self.rgb(0x8B5CF6)   // violet
        case .launcher: Self.rgb(0x0D9488)    // teal
        }
    }

    private static let roast = rgb(0x2E2118)

    private static func rgb(_ hex: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }

    private static let iconCache = NSCache<NSString, NSImage>()

    /// A rounded square in the tool's colour with its symbol on top.
    func icon(size: CGFloat) -> NSImage {
        let key = "tool.\(rawValue).\(size)" as NSString
        if let cached = Self.iconCache.object(forKey: key) { return cached }
        let image = Self.square(symbolName: symbolName, colors: colors, size: size, description: title)
        Self.iconCache.setObject(image, forKey: key)
        return image
    }

    /// The same square in a neutral brown, for the pages that are not a tool.
    static func neutralIcon(symbolName: String, size: CGFloat, description: String) -> NSImage {
        let key = "neutral.\(symbolName).\(size).\(description)" as NSString
        if let cached = iconCache.object(forKey: key) { return cached }
        let image = square(symbolName: symbolName, colors: (rgb(0x6F5B47), .white), size: size, description: description)
        iconCache.setObject(image, forKey: key)
        return image
    }

    /// The same square in the user's accent colour, for Home.
    static func accentIcon(symbolName: String, size: CGFloat, description: String) -> NSImage {
        square(symbolName: symbolName, colors: (.controlAccentColor, .white), size: size, description: description)
    }

    private static func square(symbolName: String, colors: (square: NSColor, symbol: NSColor), size: CGFloat,
                               description: String) -> NSImage {
        let (square, symbol) = colors
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            square.setFill()
            NSBezierPath(roundedRect: rect, xRadius: size / 4, yRadius: size / 4).fill()
            let configuration = NSImage.SymbolConfiguration(pointSize: size * 0.55, weight: .semibold)
                .applying(NSImage.SymbolConfiguration(paletteColors: [symbol]))
            guard let glyph = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
                .withSymbolConfiguration(configuration) else { return true }
            glyph.draw(in: NSRect(x: rect.midX - glyph.size.width / 2, y: rect.midY - glyph.size.height / 2,
                                  width: glyph.size.width, height: glyph.size.height))
            return true
        }
        image.accessibilityDescription = description
        return image
    }
}
