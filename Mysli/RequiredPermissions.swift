import Foundation

enum MysliPermission: CaseIterable {
    case accessibility, screenRecording, microphone, calendar, notifications, inputMonitoring, filesAndFolders

    var title: String { title(on: ProcessInfo.processInfo.operatingSystemVersion) }

    /// The name of the list in System Settings.
    func title(on osVersion: OperatingSystemVersion) -> String {
        switch self {
        case .accessibility: osVersion.hasProtectionOverrideList ? "System & App Protection Override" : "Accessibility"
        case .screenRecording: "Screen Recording"
        case .microphone: "Microphone"
        case .calendar: "Calendar"
        case .notifications: "Notifications"
        case .inputMonitoring: "Input Monitoring"
        case .filesAndFolders: "Files and Folders"
        }
    }

    var explanation: String {
        switch self {
        case .accessibility: "Move windows, paste clipboard items, emoji, and dictation, search menus, read text near the cursor, and read Teams speaker names."
        case .screenRecording: "Take screenshots and record Mac audio for meeting notes. macOS may ask you to quit and reopen Mysli. Unfinished setup returns to its saved step."
        case .microphone: "Record your voice for meeting notes and dictation."
        case .calendar: "Read event titles and times for calendar reminders. Mysli never changes your calendar."
        case .notifications: "Show calendar reminders when an event starts or ends."
        case .inputMonitoring: "Listen for the Fn key for dictation. Control + Option + D does not need this permission."
        case .filesAndFolders: "Search files in Desktop, Documents, and Downloads from Launcher. Other home folders work without asking."
        }
    }
}

struct RequiredPermissions {
    let permissions: [MysliPermission]

    init(tools: Set<MysliTool>, calendarReminders: Bool, dictationKeyMode: DictationKeyMode = .fn) {
        var needed: Set<MysliPermission> = []
        if tools.contains(.screenshots) { needed.insert(.screenRecording) }
        if !tools.isDisjoint(with: [.clipboard, .windows]) { needed.insert(.accessibility) }
        if tools.contains(.meetings) {
            needed.formUnion([.screenRecording, .microphone])
            if calendarReminders { needed.formUnion([.calendar, .notifications]) }
        }
        if tools.contains(.dictation) {
            needed.formUnion([.accessibility, .microphone])
            if dictationKeyMode == .fn { needed.insert(.inputMonitoring) }
        }
        if tools.contains(.launcher) { needed.formUnion([.accessibility, .filesAndFolders]) }
        permissions = MysliPermission.allCases.filter { needed.contains($0) }
    }

    func allGranted(in snapshot: PermissionSnapshot) -> Bool {
        permissions.allSatisfy { snapshot.status(for: $0) == .granted }
    }

    /// The permissions that the menu asks for. Launcher works without Files and Folders until the user allows it,
    /// so that one counts only after a refusal.
    func missing(in snapshot: PermissionSnapshot) -> [MysliPermission] {
        permissions.filter { permission in
            let status = snapshot.status(for: permission)
            return status != .granted && !(permission == .filesAndFolders && status == .notAsked)
        }
    }
}

struct PermissionSnapshot: Equatable {
    enum Status {
        case granted
        /// macOS allows Mysli in only some apps, and Mysli needs the whole Mac.
        case someApps
        /// macOS reports only that the permission is off, so the user can have refused it or never seen it.
        case missing
        /// The user refused the macOS prompt or turned the permission off.
        case denied
        case notAsked
    }

    let accessibilityTrust: AccessibilityTrust
    let screenRecording: Bool
    let microphone: MicrophoneAccess
    let calendar: CalendarAccess
    let notifications: NotificationAccess
    var inputMonitoring: Bool = false
    var filesAndFolders: ProtectedFolderAccess = .notDetermined

    var accessibility: Bool { status(for: .accessibility) == .granted }

    func status(for permission: MysliPermission) -> Status {
        switch permission {
        case .accessibility:
            switch accessibilityTrust {
            case .wholeMac: return .granted
            case .someApps: return .someApps
            case .off: return .missing
            }
        case .screenRecording: return screenRecording ? .granted : .missing
        case .inputMonitoring: return inputMonitoring ? .granted : .missing
        case .microphone:
            switch microphone {
            case .granted: return .granted
            case .denied: return .denied
            case .notDetermined: return .notAsked
            }
        case .calendar:
            switch calendar {
            case .full: return .granted
            case .denied: return .denied
            case .notDetermined: return .notAsked
            }
        case .notifications:
            switch notifications {
            case .granted: return .granted
            case .denied: return .denied
            case .notDetermined: return .notAsked
            }
        case .filesAndFolders:
            switch filesAndFolders {
            case .granted: return .granted
            case .denied: return .denied
            case .notDetermined: return .notAsked
            }
        }
    }
}

extension PermissionSnapshot {
    init(accessibility: Bool, screenRecording: Bool, microphone: MicrophoneAccess, calendar: CalendarAccess,
         notifications: NotificationAccess, inputMonitoring: Bool = false,
         filesAndFolders: ProtectedFolderAccess = .notDetermined) {
        self.init(accessibilityTrust: accessibility ? .wholeMac : .off, screenRecording: screenRecording,
                  microphone: microphone, calendar: calendar, notifications: notifications,
                  inputMonitoring: inputMonitoring, filesAndFolders: filesAndFolders)
    }
}
