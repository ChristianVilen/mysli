import Foundation

@MainActor
final class DictationSetup {
    private let settings: Settings
    private let permissions: PermissionsManager
    private let controller: DictationController
    private let toolsAreChosen: () -> Bool
    private let configureKey: (DictationKeyMode) -> Void
    private let requestFnPermission: () -> Void
    private var configuredMode: DictationKeyMode?

    init(settings: Settings, permissions: PermissionsManager, controller: DictationController,
         toolsAreChosen: @escaping () -> Bool,
         configureKey: @escaping (DictationKeyMode) -> Void, requestFnPermission: @escaping () -> Void) {
        self.settings = settings
        self.permissions = permissions
        self.controller = controller
        self.toolsAreChosen = toolsAreChosen
        self.configureKey = configureKey
        self.requestFnPermission = requestFnPermission
    }

    func refresh() {
        let mode = settings.dictationKeyMode
        let modeChanged = configuredMode != mode
        if modeChanged {
            configuredMode = mode
            configureKey(mode)
        }
        let required = RequiredPermissions(tools: [.dictation], calendarReminders: false, dictationKeyMode: mode)
        controller.setAccess(required.allGranted(in: permissions.snapshot))
        // After setAccess, so a new mode without its permission shows no error.
        if modeChanged { controller.restartInput() }
        // Dictation is on by default, and enabling it downloads a missing speech model.
        controller.setEnabled(settings.dictationEnabled && toolsAreChosen())
    }

    func requestAccess() async {
        guard settings.dictationEnabled else { return }
        permissions.refresh()
        refresh()
        if !permissions.accessibility { permissions.requestAccessibility() }
        if settings.dictationKeyMode == .fn && !permissions.inputMonitoring { requestFnPermission() }
        _ = await permissions.requestMicrophone()
        guard settings.dictationEnabled, !Task.isCancelled else { return }
        await permissions.refreshAndWait()
        guard settings.dictationEnabled, !Task.isCancelled else { return }
        refresh()
    }
}
