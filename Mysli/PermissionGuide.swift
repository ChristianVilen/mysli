struct PermissionGuide {
    enum Instruction: Equatable { case dragIntoList, switchOn, notifications }
    enum Step: Equatable { case stay, closeAfterDelay, closeNow }

    /// nil means the guide is closed.
    private(set) var selected: MysliPermission?
    /// The checklist rows, in `MysliPermission.allCases` order.
    private(set) var shown: [MysliPermission] = []
    var isOpen: Bool { selected != nil }
    var instruction: Instruction? { selected.map(Self.instruction(for:)) }
    var canDrag: Bool { instruction == .dragIntoList }

    private var everSelected: Set<MysliPermission> = []
    private var closeReported = false
    /// System Settings can take a moment to show its window after Mysli asks for a pane,
    /// so an absent window means "closed by the user" only after the guide has seen it once.
    private var settingsWindowSeen = false

    /// A System Settings pane was opened for `permission`. A permission that was selected earlier
    /// stays in the checklist even when it is not required.
    mutating func paneOpened(for permission: MysliPermission, required: RequiredPermissions) {
        selected = permission
        everSelected.insert(permission)
        closeReported = false
        shown = MysliPermission.allCases.filter { required.permissions.contains($0) || everSelected.contains($0) }
    }

    /// Call when the statuses or the System Settings window can have changed. A minimized window, or one on another
    /// Space, exists. After each `paneOpened`, this returns `.closeAfterDelay` one time when every shown permission
    /// is allowed; the caller then calls `close()` after the delay. `.closeNow` has already closed the guide.
    mutating func update(snapshot: PermissionSnapshot, settingsWindowExists: Bool) -> Step {
        guard isOpen else { return .stay }
        if settingsWindowExists {
            settingsWindowSeen = true
        } else if settingsWindowSeen {
            close()
            return .closeNow
        }
        guard !closeReported, shown.allSatisfy({ snapshot.status(for: $0) == .granted }) else { return .stay }
        closeReported = true
        return .closeAfterDelay
    }

    mutating func close() {
        self = PermissionGuide()
    }

    /// After a Screen Recording grant, macOS asks the user to quit and reopen Mysli, and System Settings stays open.
    /// At launch the guide then opens again for the first required permission that is missing. A permission that macOS
    /// has not asked about yet is skipped, because it gets a system prompt, and launch never shows one.
    static func permissionToResume(required: RequiredPermissions, snapshot: PermissionSnapshot,
                                   settingsWindowVisible: Bool) -> MysliPermission? {
        guard settingsWindowVisible else { return nil }
        return required.permissions.first { [.missing, .denied].contains(snapshot.status(for: $0)) }
    }

    /// Mysli opens the microphone, calendar, files and folders, and notifications panes only after the user
    /// refused the macOS prompt. Mysli is already in those panes, so they have no list to drop into.
    private static func instruction(for permission: MysliPermission) -> Instruction {
        switch permission {
        case .accessibility, .screenRecording, .inputMonitoring: .dragIntoList
        case .microphone, .calendar, .filesAndFolders: .switchOn
        case .notifications: .notifications
        }
    }
}
