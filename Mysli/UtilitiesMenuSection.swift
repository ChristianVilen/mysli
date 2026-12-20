import Cocoa

/// Groups enabled menu-bearing utilities (Screenshots and Keep Awake) into a `Utilities` submenu.
/// When Keep Awake is actively running, surfaces its status and Turn Off control at the top level
/// so the user can see the countdown and stop it in one click.
@MainActor
final class UtilitiesMenuSection: NSObject, MenuSection {
    let utilitiesItem = NSMenuItem(title: "Utilities", action: nil, keyEquivalent: "")
    private let utilitiesSubmenu = NSMenu(title: "Utilities")
    private let screenshotsSection: EnabledMenuSection
    private let keepAwakeSection: EnabledMenuSection
    private let screenshotsEnabled: () -> Bool
    private let keepAwake: KeepAwakeController
    private let keepAwakeEnabled: () -> Bool

    private weak var menu: NSMenu?
    private let anchor = NSMenuItem.separator()
    private let activeHeaderItem: NSMenuItem = .toolHeader(.keepAwake)
    private let activeTurnOffItem = NSMenuItem(title: "Turn Off", action: nil, keyEquivalent: "")
    private let activeRekkuStatusItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let activeCancelRekkuItem = NSMenuItem(title: "Cancel Rekku Timer", action: nil, keyEquivalent: "")
    private let activeSeparator = NSMenuItem.separator()
    private let trailingSeparator = NSMenuItem.separator()
    private var topLevelItems: [NSMenuItem] = []
    private var utilitiesVisible = false

    init(screenshots: ScreenshotsMenuSection,
         screenshotsEnabled: @escaping () -> Bool,
         keepAwake: KeepAwakeController,
         keepAwakeEnabled: @escaping () -> Bool) {
        self.screenshotsSection = EnabledMenuSection(screenshots, isEnabled: screenshotsEnabled)
        self.keepAwakeSection = EnabledMenuSection(keepAwake, isEnabled: keepAwakeEnabled)
        self.screenshotsEnabled = screenshotsEnabled
        self.keepAwake = keepAwake
        self.keepAwakeEnabled = keepAwakeEnabled
        super.init()
        activeTurnOffItem.target = self
        activeTurnOffItem.action = #selector(turnOffKeepAwake)
        activeRekkuStatusItem.isEnabled = false
        activeCancelRekkuItem.target = self
        activeCancelRekkuItem.action = #selector(cancelRekkuTimer)
        utilitiesItem.submenu = utilitiesSubmenu
        topLevelItems = [activeHeaderItem, activeTurnOffItem, activeRekkuStatusItem, activeCancelRekkuItem,
                         activeSeparator, utilitiesItem, trailingSeparator]
    }

    func buildMenuSection(into menu: NSMenu) {
        self.menu = menu
        screenshotsSection.buildMenuSection(into: utilitiesSubmenu)
        keepAwakeSection.buildMenuSection(into: utilitiesSubmenu)
        anchor.isHidden = true
        menu.addItem(anchor)
        updateSection(refreshChildren: false)
    }

    func menuWillOpen() {
        updateSection(refreshChildren: true)
    }

    func menuTick() {
        guard utilitiesVisible else { return }
        screenshotsSection.menuTick()
        keepAwakeSection.menuTick()
        updateActiveKeepAwakeItems()
    }

    func menuDidClose() {
        screenshotsSection.menuDidClose()
        keepAwakeSection.menuDidClose()
    }

    private func updateSection(refreshChildren: Bool) {
        let hasAnyUtility = screenshotsEnabled() || keepAwakeEnabled()
        if hasAnyUtility != utilitiesVisible, let menu {
            utilitiesVisible = hasAnyUtility
            if hasAnyUtility {
                for item in topLevelItems { menu.insertItem(item, at: menu.index(of: anchor)) }
            } else {
                for item in topLevelItems { menu.removeItem(item) }
            }
        }
        if refreshChildren {
            screenshotsSection.menuWillOpen()
            keepAwakeSection.menuWillOpen()
        }
        trimTrailingSubmenuSeparators()
        updateActiveKeepAwakeItems()
    }

    /// Keeps no dangling separator at the bottom of the Utilities submenu.
    private func trimTrailingSubmenuSeparators() {
        for item in utilitiesSubmenu.items where item.isSeparatorItem {
            item.isHidden = false
        }
        var seenVisibleContent = false
        for item in utilitiesSubmenu.items.reversed() {
            if item.isSeparatorItem {
                if !seenVisibleContent { item.isHidden = true }
            } else if !item.isHidden {
                seenVisibleContent = true
            }
        }
    }

    private func updateActiveKeepAwakeItems() {
        let showActive = keepAwakeEnabled() && keepAwake.isActive
        guard showActive else {
            for item in [activeHeaderItem, activeTurnOffItem, activeRekkuStatusItem, activeCancelRekkuItem, activeSeparator] {
                item.isHidden = true
            }
            return
        }
        if let label = keepAwake.activeSessionLabel {
            activeHeaderItem.title = "Awake · \(label)"
            activeTurnOffItem.isHidden = false
        } else {
            activeHeaderItem.title = "Keep Awake"
            activeTurnOffItem.isHidden = true
        }
        activeHeaderItem.isHidden = false

        if let rekkuStatus = keepAwake.activeRekkuStatusLabel {
            activeRekkuStatusItem.title = rekkuStatus
            activeRekkuStatusItem.isHidden = false
            activeCancelRekkuItem.isHidden = !keepAwake.canCancelRekkuTimer
        } else {
            activeRekkuStatusItem.isHidden = true
            activeCancelRekkuItem.isHidden = true
        }
        activeSeparator.isHidden = false
    }

    @objc private func turnOffKeepAwake() {
        keepAwake.deactivate()
        updateActiveKeepAwakeItems()
    }

    @objc private func cancelRekkuTimer() {
        keepAwake.cancelRekkuTimer()
        updateActiveKeepAwakeItems()
    }
}
