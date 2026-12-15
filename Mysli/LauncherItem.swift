import Foundation

enum LauncherItemCategory: String, Sendable, Equatable, Hashable, CaseIterable {
    case app
    case systemSetting
    case mysliAction
    case meeting
    case submode
}

enum LauncherPrimaryAction: Sendable, Equatable, Hashable {
    case openApp(url: URL, bundleID: String?)
    case openSystemSetting(url: URL)
    case runMysliAction(LauncherMysliActionID)
    case openMeeting(folderURL: URL)
    case enterMode(String)
}

enum LauncherSecondaryActionKind: String, Sendable, Equatable, Hashable, CaseIterable {
    case revealInFinder
    case quitApp
    case hideApp
    case forceQuitApp
    case copyPath
}

struct LauncherSecondaryAction: Sendable, Equatable, Hashable, Identifiable {
    let id: String
    let title: String
    let symbolName: String
    let kind: LauncherSecondaryActionKind
    let shortcutHint: String?

    init(
        id: String? = nil,
        title: String,
        symbolName: String,
        kind: LauncherSecondaryActionKind,
        shortcutHint: String? = nil
    ) {
        self.id = id ?? kind.rawValue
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
}

struct LauncherItem: Sendable, Equatable, Identifiable {
    let id: String
    let category: LauncherItemCategory
    let title: String
    let subtitle: String
    let searchAliases: [String]
    let iconPath: String?
    let symbolName: String?
    let isRunning: Bool
    let primaryAction: LauncherPrimaryAction
    let secondaryActions: [LauncherSecondaryAction]
    /// Meeting titles never appear in empty-query suggestions so screen sharing cannot
    /// expose recent meeting names before the user types.
    let allowInEmptySuggestions: Bool

    init(
        id: String,
        category: LauncherItemCategory,
        title: String,
        subtitle: String,
        searchAliases: [String] = [],
        iconPath: String? = nil,
        symbolName: String? = nil,
        isRunning: Bool = false,
        primaryAction: LauncherPrimaryAction,
        secondaryActions: [LauncherSecondaryAction] = [],
        allowInEmptySuggestions: Bool = true
    ) {
        self.id = id
        self.category = category
        self.title = title
        self.subtitle = subtitle
        self.searchAliases = searchAliases
        self.iconPath = iconPath
        self.symbolName = symbolName
        self.isRunning = isRunning
        self.primaryAction = primaryAction
        self.secondaryActions = secondaryActions
        self.allowInEmptySuggestions = category == .meeting ? false : allowInEmptySuggestions
    }
}
