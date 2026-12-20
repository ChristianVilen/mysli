import Cocoa

@MainActor
final class FeatureSpotlightCoordinator {
    enum Target {
        case workspace
        case settings
    }

    struct Services {
        var onboardingFinished: () -> Bool
        var hasActiveSheet: (Target) -> Bool
        var accessibilityGranted: () -> Bool
        var onDeviceSummaryAvailable: () -> Bool
        var isRecordingOrDictating: () -> Bool
        var isScreenSharing: () -> Bool
        var requestAccessibility: () -> Void
        var onAvailabilityChanged: (Bool) -> Void
    }

    private let store: FeatureSpotlightStore
    private let settings: Settings
    private let workspaceWindow: WorkspaceWindowController
    private let settingsWindow: SettingsWindowController
    private let services: Services
    private let catalog: [FeatureSpotlight]

    init(store: FeatureSpotlightStore,
         settings: Settings,
         workspaceWindow: WorkspaceWindowController,
         settingsWindow: SettingsWindowController,
         services: Services,
         catalog: [FeatureSpotlight] = FeatureSpotlight.all) {
        self.store = store
        self.settings = settings
        self.workspaceWindow = workspaceWindow
        self.settingsWindow = settingsWindow
        self.services = services
        self.catalog = catalog
    }

    func start() {
        workspaceWindow.onHomeOpened = { [weak self] in
            self?.maybePresentAutomatic(in: .workspace)
        }
        settingsWindow.onWindowOpened = { [weak self] page in
            guard page == .general else { return }
            self?.maybePresentAutomatic(in: .settings)
        }
        settingsWindow.onShowWhatsNew = { [weak self] in
            self?.presentManual(in: .settings, fallbackToCatalog: true)
        }
        refreshMenuAvailability()
    }

    func refreshMenuAvailability() {
        let context = makeContext()
        services.onAvailabilityChanged(store.hasAvailableSpotlights(for: context, catalog: catalog))
        settingsWindow.setWhatsNewHighlightsEnabled(store.hasFeatureEligibleSpotlights(for: context, catalog: catalog))
    }

    @discardableResult
    func maybePresentAutomatic(in target: Target) -> Bool {
        guard services.onboardingFinished() else { return false }
        guard !services.hasActiveSheet(target) else { return false }
        guard workspaceWindow.spotlightOverlay == nil, settingsWindow.spotlightOverlay == nil else { return false }
        guard !services.isRecordingOrDictating() else { return false }
        guard let spotlight = store.nextAutomaticSpotlight(for: makeContext(), catalog: catalog) else {
            return false
        }
        guard !services.isScreenSharing() else { return false }
        present(spotlight, in: target)
        return true
    }

    @discardableResult
    func presentManual(in target: Target = .workspace, fallbackToCatalog: Bool = false) -> Bool {
        guard services.onboardingFinished() else { return false }
        guard !services.hasActiveSheet(target) else { return false }
        guard let spotlight = store.nextManualSpotlight(
            for: makeContext(),
            catalog: catalog,
            fallbackToCatalog: fallbackToCatalog
        ) else {
            return false
        }
        switch target {
        case .workspace:
            if !workspaceWindow.isWindowShowingHome {
                workspaceWindow.show(.home, spotlight: .suppress)
            }
        case .settings:
            if !settingsWindow.isWindowShowingSettings {
                settingsWindow.show(.general, spotlight: .suppress)
            }
        }
        present(spotlight, in: target)
        return true
    }

    func makeContext() -> FeatureSpotlightContext {
        FeatureSpotlightContext(
            onboardingFinished: services.onboardingFinished(),
            onboardingFinishedVersion: settings.onboardingFinishedVersion,
            meetingsEnabled: settings.meetingsEnabled,
            teamsSpeakerNamesEnabled: settings.teamsSpeakerNamesEnabled,
            accessibilityGranted: services.accessibilityGranted(),
            hasKnowledgeBases: !settings.knowledgeBases.isEmpty,
            onDeviceSummaryAvailable: services.onDeviceSummaryAvailable(),
            summaryTool: settings.summaryTool
        )
    }

    private func present(_ spotlight: FeatureSpotlight, in target: Target) {
        store.notePresentedInSession()
        let canRemind = store.canRemindLater(for: spotlight.id)
        let onPrimaryAction: () -> Void = { [weak self] in
            guard let self else { return }
            self.store.markCompleted(spotlight.id)
            let restoresFocus = self.shouldRestoreFocus(for: spotlight.action, in: target)
            self.dismiss(in: target, restoreFocus: restoresFocus)
            self.execute(spotlight.action)
            self.refreshMenuAvailability()
        }
        let onRemindOrDismiss: () -> Void = { [weak self] in
            guard let self else { return }
            self.store.remindLaterOrDismiss(spotlight.id)
            self.dismiss(in: target, restoreFocus: true)
            self.refreshMenuAvailability()
        }
        let onDismissPermanently: () -> Void = { [weak self] in
            guard let self else { return }
            self.store.dismissPermanently(spotlight.id)
            self.dismiss(in: target, restoreFocus: true)
            self.refreshMenuAvailability()
        }

        switch target {
        case .workspace:
            workspaceWindow.presentSpotlight(
                spotlight,
                canRemindLater: canRemind,
                onPrimaryAction: onPrimaryAction,
                onRemindOrDismiss: onRemindOrDismiss,
                onDismissPermanently: onDismissPermanently
            )
        case .settings:
            settingsWindow.presentSpotlight(
                spotlight,
                canRemindLater: canRemind,
                onPrimaryAction: onPrimaryAction,
                onRemindOrDismiss: onRemindOrDismiss,
                onDismissPermanently: onDismissPermanently
            )
        }
    }

    private func dismiss(in target: Target, restoreFocus: Bool) {
        switch target {
        case .workspace:
            workspaceWindow.dismissSpotlight(animated: true, restoreFocus: restoreFocus)
        case .settings:
            settingsWindow.dismissSpotlight(animated: true, restoreFocus: restoreFocus)
        }
    }

    private var sharesHostWindow: Bool {
        settingsWindow.activeWindow === workspaceWindow.window
    }

    private func shouldRestoreFocus(for action: FeatureSpotlightAction, in target: Target) -> Bool {
        if sharesHostWindow {
            switch action {
            case .enableTeamsSpeakerNames:
                return !services.accessibilityGranted()
            case .openSettingsPage, .openWorkspaceAsk:
                return false
            }
        }
        return switch action {
        case .enableTeamsSpeakerNames: !services.accessibilityGranted() || target == .workspace
        case .openSettingsPage: target == .workspace
        case .openWorkspaceAsk: target == .settings
        }
    }

    private func execute(_ action: FeatureSpotlightAction) {
        switch action {
        case .enableTeamsSpeakerNames:
            settings.teamsSpeakerNamesEnabled = true
            settingsWindow.refresh()
            if !services.accessibilityGranted() {
                services.requestAccessibility()
            } else {
                settingsWindow.show(.meetings, spotlight: .suppress)
            }
        case .openSettingsPage(let page):
            settingsWindow.show(page, spotlight: .suppress)
        case .openWorkspaceAsk:
            workspaceWindow.show(.ask, spotlight: .suppress)
        }
    }
}
