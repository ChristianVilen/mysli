import Foundation

/// Curated macOS 26 System Settings panes for the launcher.
/// Static URLs are more reliable and faster than scanning ExtensionKit bundles.
enum LauncherSystemSettings {
    struct Pane: Sendable, Equatable, Identifiable {
        let id: String
        let title: String
        let url: URL
        let symbolName: String
        let aliases: [String]

        init(id: String, title: String, urlString: String, symbolName: String, aliases: [String]) {
            self.id = id
            self.title = title
            // Every curated pane URL is a compile-time constant verified by unit tests.
            self.url = URL(string: urlString)!
            self.symbolName = symbolName
            self.aliases = aliases
        }
    }

    private static let commonAliases = ["prefs", "preferences", "settings", "system settings", "system preferences"]

    static let panes: [Pane] = [
        Pane(
            id: "settings.general",
            title: "General",
            urlString: "x-apple.systempreferences:com.apple.systempreferences.GeneralSettings",
            symbolName: "gear",
            aliases: ["about", "airdrop", "handoff", "language", "region", "date", "time"]
        ),
        Pane(
            id: "settings.appearance",
            title: "Appearance",
            urlString: "x-apple.systempreferences:com.apple.Appearance-Settings.extension",
            symbolName: "paintbrush",
            aliases: ["dark mode", "light mode", "accent color", "theme", "highlight color", "scroll bars"]
        ),
        Pane(
            id: "settings.accessibility",
            title: "Accessibility",
            urlString: "x-apple.systempreferences:com.apple.Accessibility-Settings.extension",
            symbolName: "accessibility",
            aliases: ["voiceover", "zoom", "reduce motion", "reduce transparency", "display", "captions"]
        ),
        Pane(
            id: "settings.privacy-security",
            title: "Privacy & Security",
            urlString: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension",
            symbolName: "hand.raised.fill",
            aliases: ["permissions", "security", "filevault", "firewall", "screen recording", "microphone", "camera", "location"]
        ),
        Pane(
            id: "settings.keyboard",
            title: "Keyboard",
            urlString: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension",
            symbolName: "keyboard",
            aliases: ["key repeat", "input sources", "dictation", "fn key", "globe key", "text replacement"]
        ),
        Pane(
            id: "settings.keyboard-shortcuts",
            title: "Keyboard Shortcuts",
            urlString: "x-apple.systempreferences:com.apple.preference.keyboard?Shortcuts",
            symbolName: "command",
            aliases: ["shortcuts", "hotkeys", "keybindings", "spotlight shortcut", "screenshots shortcut"]
        ),
        Pane(
            id: "settings.displays",
            title: "Displays",
            urlString: "x-apple.systempreferences:com.apple.Displays-Settings.extension",
            symbolName: "display",
            aliases: ["monitor", "screen", "resolution", "brightness", "night shift", "true tone", "arrangement"]
        ),
        Pane(
            id: "settings.sound",
            title: "Sound",
            urlString: "x-apple.systempreferences:com.apple.Sound-Settings.extension",
            symbolName: "speaker.wave.3.fill",
            aliases: ["audio", "volume", "microphone", "input", "output", "speakers", "headphones"]
        ),
        Pane(
            id: "settings.network",
            title: "Network",
            urlString: "x-apple.systempreferences:com.apple.Network-Settings.extension",
            symbolName: "network",
            aliases: ["ethernet", "vpn", "dns", "proxy", "firewall", "ip address"]
        ),
        Pane(
            id: "settings.wifi",
            title: "Wi-Fi",
            urlString: "x-apple.systempreferences:com.apple.wifi-settings-extension",
            symbolName: "wifi",
            aliases: ["wifi", "wireless", "internet", "network"]
        ),
        Pane(
            id: "settings.bluetooth",
            title: "Bluetooth",
            urlString: "x-apple.systempreferences:com.apple.BluetoothSettings",
            symbolName: "dot.radiowaves.left.and.right",
            aliases: ["bluetooth", "airpods", "headphones", "devices", "wireless"]
        ),
        Pane(
            id: "settings.battery",
            title: "Battery",
            urlString: "x-apple.systempreferences:com.apple.Battery-Settings.extension",
            symbolName: "battery.100percent",
            aliases: ["power", "energy", "low power mode", "charging", "sleep"]
        ),
        Pane(
            id: "settings.notifications",
            title: "Notifications",
            urlString: "x-apple.systempreferences:com.apple.Notifications-Settings.extension",
            symbolName: "bell.badge.fill",
            aliases: ["alerts", "banners", "badges", "do not disturb"]
        ),
        Pane(
            id: "settings.focus",
            title: "Focus",
            urlString: "x-apple.systempreferences:com.apple.Focus-Settings.extension",
            symbolName: "moon.fill",
            aliases: ["do not disturb", "dnd", "work", "personal", "sleep"]
        ),
        Pane(
            id: "settings.lock-screen",
            title: "Lock Screen",
            urlString: "x-apple.systempreferences:com.apple.Lock-Screen-Settings.extension",
            symbolName: "lock.fill",
            aliases: ["screensaver", "screen saver", "password", "sleep", "idle"]
        ),
        Pane(
            id: "settings.desktop-dock",
            title: "Desktop & Dock",
            urlString: "x-apple.systempreferences:com.apple.Desktop-Settings.extension",
            symbolName: "dock.rectangle",
            aliases: ["dock", "stage manager", "mission control", "hot corners", "widgets", "spaces", "tiling"]
        ),
        Pane(
            id: "settings.control-center",
            title: "Control Center",
            urlString: "x-apple.systempreferences:com.apple.ControlCenter-Settings.extension",
            symbolName: "switch.2",
            aliases: ["menu bar", "clock", "siri", "spotlight icon", "status bar"]
        ),
        Pane(
            id: "settings.wallpaper",
            title: "Wallpaper",
            urlString: "x-apple.systempreferences:com.apple.Wallpaper-Settings.extension",
            symbolName: "photo.on.rectangle",
            aliases: ["background", "desktop picture", "screensaver", "screen saver"]
        ),
        Pane(
            id: "settings.users-groups",
            title: "Users & Groups",
            urlString: "x-apple.systempreferences:com.apple.Users-Groups-Settings.extension",
            symbolName: "person.2.fill",
            aliases: ["accounts", "admin", "guest", "password", "login"]
        ),
        Pane(
            id: "settings.software-update",
            title: "Software Update",
            urlString: "x-apple.systempreferences:com.apple.Software-Update-Settings.extension",
            symbolName: "arrow.triangle.2.circlepath",
            aliases: ["macos update", "upgrade", "updates", "system update"]
        ),
        Pane(
            id: "settings.login-items",
            title: "Login Items & Extensions",
            urlString: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension",
            symbolName: "rectangle.badge.plus",
            aliases: ["startup", "launch at login", "background items", "extensions"]
        ),
        Pane(
            id: "settings.spotlight",
            title: "Spotlight",
            urlString: "x-apple.systempreferences:com.apple.Spotlight-Settings.extension",
            symbolName: "magnifyingglass",
            aliases: ["search", "indexing", "search privacy"]
        ),
        Pane(
            id: "settings.trackpad",
            title: "Trackpad",
            urlString: "x-apple.systempreferences:com.apple.Trackpad-Settings.extension",
            symbolName: "rectangle.and.hand.point.up.left.filled",
            aliases: ["gestures", "tap to click", "natural scrolling", "pointer", "cursor"]
        ),
        Pane(
            id: "settings.mouse",
            title: "Mouse",
            urlString: "x-apple.systempreferences:com.apple.Mouse-Settings.extension",
            symbolName: "computermouse.fill",
            aliases: ["pointer", "scrolling", "tracking speed", "secondary click"]
        ),
        Pane(
            id: "settings.printers-scanners",
            title: "Printers & Scanners",
            urlString: "x-apple.systempreferences:com.apple.Print-Scan-Settings.extension",
            symbolName: "printer.fill",
            aliases: ["print", "printer", "scanner", "airprint"]
        ),
        Pane(
            id: "settings.time-machine",
            title: "Time Machine",
            urlString: "x-apple.systempreferences:com.apple.Time-Machine-Settings.extension",
            symbolName: "clock.arrow.circlepath",
            aliases: ["backup", "restore", "disk"]
        ),
        Pane(
            id: "settings.storage",
            title: "Storage",
            urlString: "x-apple.systempreferences:com.apple.settings.Storage",
            symbolName: "internaldrive.fill",
            aliases: ["disk space", "free space", "clean up", "drive"]
        ),
        Pane(
            id: "settings.apple-account",
            title: "Apple Account",
            urlString: "x-apple.systempreferences:com.apple.systempreferences.AppleIDSettings",
            symbolName: "person.crop.circle.fill",
            aliases: ["apple id", "icloud", "media & purchases", "find my"]
        ),
    ]

    static let items: [LauncherItem] = panes.map { pane in
        LauncherItem(
            id: pane.id,
            category: .systemSetting,
            title: pane.title,
            subtitle: "System Settings",
            searchAliases: pane.aliases + commonAliases,
            symbolName: pane.symbolName,
            primaryAction: .openSystemSetting(url: pane.url),
            allowInEmptySuggestions: true
        )
    }
}
