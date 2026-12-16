import Foundation

enum LauncherMode: String, CaseIterable, Sendable, Equatable, Hashable {
    case all
    case menu
    case emoji

    var title: String {
        switch self {
        case .all: "All"
        case .menu: "Menu"
        case .emoji: "Emoji & Symbols"
        }
    }

    var badgeTitle: String {
        switch self {
        case .all: "All"
        case .menu: "Menu"
        case .emoji: "Emoji"
        }
    }
}

enum LauncherItemCategory: String, Sendable, Equatable, Hashable {
    case app
    case systemSetting
    case mysliAction
    case meeting
    case menuItem
}

enum LauncherPrimaryAction: Sendable, Equatable, Hashable {
    case openApp(url: URL, bundleID: String?)
    case openSystemSetting(url: URL)
    case runMysliAction(LauncherMysliActionID)
    case openMeeting(folderURL: URL)
    case switchMode(LauncherMode)
    case runMenuItem(id: String, fullPath: String)
}

enum LauncherSecondaryActionKind: String, Sendable, Equatable, Hashable {
    case revealInFinder
    case quitApp
    case hideApp
    case forceQuitApp
    case copyPath
    case copyMenuPath
}

struct LauncherSecondaryAction: Sendable, Equatable, Hashable, Identifiable {
    var id: LauncherSecondaryActionKind { kind }
    let title: String
    let symbolName: String
    let kind: LauncherSecondaryActionKind
    let shortcutHint: String?

    init(
        title: String,
        symbolName: String,
        kind: LauncherSecondaryActionKind,
        shortcutHint: String? = nil
    ) {
        self.title = title
        self.symbolName = symbolName
        self.kind = kind
        self.shortcutHint = shortcutHint
    }

    static let revealInFinder = LauncherSecondaryAction(
        title: "Reveal in Finder",
        symbolName: "folder",
        kind: .revealInFinder,
        shortcutHint: "⌘↵"
    )

    static let copyPath = LauncherSecondaryAction(
        title: "Copy Path",
        symbolName: "doc.on.doc",
        kind: .copyPath
    )

    static let hideApp = LauncherSecondaryAction(
        title: "Hide",
        symbolName: "eye.slash",
        kind: .hideApp
    )

    static let quitApp = LauncherSecondaryAction(
        title: "Quit",
        symbolName: "xmark.circle",
        kind: .quitApp
    )

    static let forceQuitApp = LauncherSecondaryAction(
        title: "Force Quit",
        symbolName: "xmark.octagon",
        kind: .forceQuitApp
    )

    static let copyMenuPath = LauncherSecondaryAction(
        title: "Copy Menu Path",
        symbolName: "doc.on.doc",
        kind: .copyMenuPath,
        shortcutHint: "⌘↵"
    )
}

struct LauncherItem: Sendable, Equatable, Identifiable {
    let id: String
    let category: LauncherItemCategory
    let title: String
    let subtitle: String
    let searchAliases: [String]
    let iconPath: String?
    let symbolName: String?
    let shortcutHint: String?
    let isRunning: Bool
    let primaryAction: LauncherPrimaryAction
    let secondaryActions: [LauncherSecondaryAction]
    /// Meeting titles never appear in empty-query suggestions so screen sharing cannot
    /// expose recent meeting names before the user types.
    let allowInEmptySuggestions: Bool
    /// Ephemeral or permission CTA items never write to Launcher frecency history.
    let recordsFrecency: Bool

    init(
        id: String,
        category: LauncherItemCategory,
        title: String,
        subtitle: String,
        searchAliases: [String] = [],
        iconPath: String? = nil,
        symbolName: String? = nil,
        shortcutHint: String? = nil,
        isRunning: Bool = false,
        primaryAction: LauncherPrimaryAction,
        secondaryActions: [LauncherSecondaryAction] = [],
        allowInEmptySuggestions: Bool = true,
        recordsFrecency: Bool = true
    ) {
        self.id = id
        self.category = category
        self.title = title
        self.subtitle = subtitle
        self.searchAliases = searchAliases
        self.iconPath = iconPath
        self.symbolName = symbolName
        self.shortcutHint = shortcutHint
        self.isRunning = isRunning
        self.primaryAction = primaryAction
        self.secondaryActions = secondaryActions
        self.allowInEmptySuggestions = category == .meeting ? false : allowInEmptySuggestions
        self.recordsFrecency = category == .menuItem ? false : recordsFrecency
    }

    static let menuModeEntry = LauncherItem(
        id: "mysli.mode.menu",
        category: .mysliAction,
        title: "Search Menu Items",
        subtitle: "Search the frontmost app's menu bar",
        searchAliases: ["menu", "menubar", "menu bar", "commands", "actions"],
        symbolName: "menubar.rectangle",
        primaryAction: .switchMode(.menu),
        allowInEmptySuggestions: true
    )

    static let emojiModeEntry = LauncherItem(
        id: "mysli.mode.emoji",
        category: .mysliAction,
        title: "Emoji & Symbols",
        subtitle: "Search emoji and symbols (⌃⌘Space)",
        searchAliases: ["emoji", "symbols", "emoticons", "unicode", "glyphs", "icons"],
        symbolName: "face.smiling",
        primaryAction: .switchMode(.emoji),
        allowInEmptySuggestions: true
    )

    static let modeEntries: [LauncherItem] = [
        .menuModeEntry,
        .emojiModeEntry,
    ]
}

struct LauncherMatchedItem: Equatable, Sendable {
    let item: LauncherItem
    let matchedUTF16Ranges: [NSRange]
    let score: Double
}

enum LauncherRow: Equatable, Sendable {
    case sectionHeader(String)
    case item(LauncherMatchedItem)

    var isSelectable: Bool {
        if case .item = self { return true }
        return false
    }

    var matchedItem: LauncherMatchedItem? {
        if case .item(let matched) = self { return matched }
        return nil
    }
}

struct LauncherActionMenuItem: Equatable, Sendable, Identifiable {
    enum Execution: Equatable, Sendable {
        case primary(LauncherItem)
        case secondary(LauncherSecondaryAction, LauncherItem)
        case copyCalculation(value: String)
        case insertEmoji(entry: LauncherEmojiEntry, tone: LauncherEmojiSkinTone)
        case copyEmoji(entry: LauncherEmojiEntry, tone: LauncherEmojiSkinTone)
        case copyText(String)
    }

    let id: String
    let title: String
    let symbolName: String
    let shortcutHint: String?
    let execution: Execution

    static func items(for calc: LauncherCalculationResult) -> [LauncherActionMenuItem] {
        var items = [
            LauncherActionMenuItem(
                id: "calc.copy",
                title: "Copy Result",
                symbolName: "doc.on.doc",
                shortcutHint: "↵",
                execution: .copyCalculation(value: calc.copyValue)
            )
        ]
        if calc.formattedValue != calc.copyValue {
            items.append(LauncherActionMenuItem(
                id: "calc.copyFormatted",
                title: "Copy Formatted (\(calc.formattedValue))",
                symbolName: "doc.on.clipboard",
                shortcutHint: nil,
                execution: .copyCalculation(value: calc.formattedValue)
            ))
        }
        return items
    }

    static func items(for item: LauncherItem) -> [LauncherActionMenuItem] {
        let (primaryTitle, primarySymbol): (String, String) = switch item.primaryAction {
        case .openApp:
            ("Open \(item.title)", "arrow.up.forward.app")
        case .openSystemSetting:
            ("Open Settings Pane", "gearshape")
        case .runMysliAction(.openPermissions):
            ("Open Permissions", "lock.shield")
        case .runMysliAction:
            ("Run Action", "play")
        case .openMeeting:
            ("Open Meeting", "doc.text")
        case .switchMode:
            ("Open \(item.title)", item.symbolName ?? "arrow.right.circle")
        case .runMenuItem:
            ("Run \(item.title)", "menubar.rectangle")
        }

        var result = [
            LauncherActionMenuItem(
                id: "primary.\(item.id)",
                title: primaryTitle,
                symbolName: primarySymbol,
                shortcutHint: "↵",
                execution: .primary(item)
            )
        ]
        for secondary in item.secondaryActions {
            result.append(LauncherActionMenuItem(
                id: "secondary.\(secondary.kind.rawValue)",
                title: secondary.title,
                symbolName: secondary.symbolName,
                shortcutHint: secondary.shortcutHint,
                execution: .secondary(secondary, item)
            ))
        }
        return result
    }

    static func items(
        for entry: LauncherEmojiEntry,
        tone: LauncherEmojiSkinTone,
        canInsertDirectly: Bool
    ) -> [LauncherActionMenuItem] {
        let glyph = entry.glyph(for: tone)
        var items: [LauncherActionMenuItem] = []
        if canInsertDirectly {
            items.append(LauncherActionMenuItem(
                id: "emoji.insert",
                title: "Insert \(glyph)",
                symbolName: "text.cursor",
                shortcutHint: "↵",
                execution: .insertEmoji(entry: entry, tone: tone)
            ))
            items.append(LauncherActionMenuItem(
                id: "emoji.copy",
                title: "Copy \(glyph)",
                symbolName: "doc.on.doc",
                shortcutHint: "⌘↵",
                execution: .copyEmoji(entry: entry, tone: tone)
            ))
        } else {
            items.append(LauncherActionMenuItem(
                id: "emoji.copy",
                title: "Copy \(glyph)",
                symbolName: "doc.on.doc",
                shortcutHint: "↵",
                execution: .copyEmoji(entry: entry, tone: tone)
            ))
        }

        items.append(LauncherActionMenuItem(
            id: "emoji.copyName",
            title: "Copy Name",
            symbolName: "textformat",
            shortcutHint: nil,
            execution: .copyText(entry.name)
        ))
        items.append(LauncherActionMenuItem(
            id: "emoji.copyUnicode",
            title: "Copy Unicode",
            symbolName: "number",
            shortcutHint: nil,
            execution: .copyText(entry.unicodeDescription(for: tone))
        ))

        if entry.supportsSkinTone {
            let verb = canInsertDirectly ? "Insert" : "Copy"
            for overrideTone in LauncherEmojiSkinTone.allCases where overrideTone != tone {
                let overrideGlyph = entry.glyph(for: overrideTone)
                items.append(LauncherActionMenuItem(
                    id: "emoji.tone.\(overrideTone.rawValue)",
                    title: "\(verb) \(overrideGlyph) \(overrideTone.title)",
                    symbolName: "hand.raised",
                    shortcutHint: nil,
                    execution: canInsertDirectly
                        ? .insertEmoji(entry: entry, tone: overrideTone)
                        : .copyEmoji(entry: entry, tone: overrideTone)
                ))
            }
        }
        return items
    }
}
