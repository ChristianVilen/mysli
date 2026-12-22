import AVFoundation
import Cocoa
import UserNotifications

/// The System Settings panes Mysli opens for permissions and shortcut setup.
enum SettingsPane {
    case accessibility
    case screenCapture
    case microphone
    case calendars
    case notifications
    case keyboardShortcuts
    case keyboard
    case inputMonitoring
    case filesAndFolders

    var urls: [URL] {
        urls(bundleIdentifier: Bundle.main.bundleIdentifier)
    }

    func urls(bundleIdentifier: String?) -> [URL] {
        let anchor: String
        switch self {
        case .accessibility: anchor = "Privacy_Accessibility"
        case .screenCapture: anchor = "Privacy_ScreenCapture"
        case .microphone: anchor = "Privacy_Microphone"
        case .calendars: anchor = "Privacy_Calendars"
        case .inputMonitoring: anchor = "Privacy_ListenEvent"
        case .filesAndFolders: anchor = "Privacy_FilesAndFolders"
        case .keyboard:
            return [URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension")!]
        case .notifications:
            let base = "x-apple.systempreferences:com.apple.Notifications-Settings.extension"
            let fallback = URL(string: base)!
            let allowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&="))
            guard let bundleIdentifier, !bundleIdentifier.isEmpty,
                  let encoded = bundleIdentifier.addingPercentEncoding(withAllowedCharacters: allowed),
                  let deepLink = URL(string: "\(base)?id=\(encoded)") else {
                return [fallback]
            }
            return [deepLink, fallback]
        case .keyboardShortcuts:
            return [
                URL(string: "x-apple.systempreferences:com.apple.preference.keyboard?Shortcuts")!,
                URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension")!,
            ]
        }
        return [
            URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?" + anchor)!,
            URL(string: "x-apple.systempreferences:com.apple.preference.security?" + anchor)!,
        ]
    }
}

enum MicrophoneAccess: Equatable {
    case granted
    case denied
    case notDetermined

    init(_ status: AVAuthorizationStatus) {
        switch status {
        case .authorized: self = .granted
        case .notDetermined: self = .notDetermined
        case .denied, .restricted: self = .denied
        @unknown default: self = .denied
        }
    }
}

enum NotificationAccess: Equatable {
    case granted, denied, notDetermined

    init(_ status: UNAuthorizationStatus) {
        switch status {
        case .authorized, .provisional: self = .granted
        case .notDetermined: self = .notDetermined
        case .denied: self = .denied
        @unknown default: self = .denied
        }
    }
}

/// The Files and Folders state of Desktop, Documents, and Downloads together. macOS has no call that reads
/// it, so Mysli reads it by opening the folders, and only after the user asked from Launcher.
enum ProtectedFolderAccess: Equatable, Sendable {
    case granted, denied, notDetermined
}

/// macOS offers no callback when the user grants a permission in System
/// Settings, so status is re-read either on demand (`refresh()`) or on a
/// short timer while the Permissions page or the permission guide needs it
/// (`startPolling(for:)`).
@MainActor
final class PermissionsManager {
    enum PollingNeed { case permissionsPage, guide }

    /// Starts a repeating timer that runs `tick` on the main actor. The returned closure stops it.
    typealias PollTimer = @MainActor (_ tick: @escaping @MainActor () -> Void) -> () -> Void

    private(set) var accessibilityTrust = AccessibilityTrust.off
    private(set) var screenRecording = false
    private(set) var microphone = MicrophoneAccess.notDetermined
    private(set) var calendar = CalendarAccess.notDetermined
    private(set) var notifications = NotificationAccess.notDetermined
    private(set) var inputMonitoring = false
    private(set) var filesAndFolders = ProtectedFolderAccess.notDetermined

    /// Notification reads can call this after `refresh()` returns.
    var onChange: (@MainActor () -> Void)?
    /// Called each time a System Settings pane opens for a permission. Not for a system prompt,
    /// and not for the keyboard panes.
    var onPaneOpened: (@MainActor (MysliPermission) -> Void)?

    private let readAccessibilityTrust: () -> AccessibilityTrust
    private let hasScreenCaptureAccess: () -> Bool
    private let microphoneAccess: () -> MicrophoneAccess
    private let inputMonitoringAccess: () -> Bool
    private let requestMicrophoneAccess: @MainActor () async -> Bool
    private let calendarAccess: () -> CalendarAccess
    private let requestCalendarAccess: @MainActor () async -> Bool
    private let notificationAccess: @MainActor () async -> NotificationAccess
    private let requestNotificationAccess: @MainActor () async -> Bool
    private let filesAndFoldersAccess: () -> ProtectedFolderAccess
    private let requestFilesAndFoldersAccess: @MainActor () async -> ProtectedFolderAccess
    private let openURL: (URL) -> Bool
    private let startPollTimer: PollTimer
    private var pollingNeeds: Set<PollingNeed> = []
    private var stopPollTimer: (() -> Void)?
    private var notificationRevision = 0
    private var notificationRefresh: Task<Void, Never>?
    private var activationObserver: NSObjectProtocol?

    var accessibility: Bool { snapshot.accessibility }

    var snapshot: PermissionSnapshot {
        PermissionSnapshot(accessibilityTrust: accessibilityTrust, screenRecording: screenRecording,
                           microphone: microphone, calendar: calendar, notifications: notifications,
                           inputMonitoring: inputMonitoring, filesAndFolders: filesAndFolders)
    }

    /// The probes and the opener default to the real system calls; tests inject stand-ins.
    /// Calendar, notification, and Files and Folders probes are supplied by the app, so their defaults
    /// never reach EventKit, the notification center, or a protected home folder.
    init(
        accessibilityTrust: @escaping () -> AccessibilityTrust = { .current() },
        hasScreenCaptureAccess: @escaping () -> Bool = { CGPreflightScreenCaptureAccess() },
        microphoneAccess: @escaping () -> MicrophoneAccess = { MicrophoneAccess(AVCaptureDevice.authorizationStatus(for: .audio)) },
        inputMonitoringAccess: @escaping () -> Bool = { CGPreflightListenEventAccess() },
        requestMicrophoneAccess: @escaping @MainActor () async -> Bool = { await AVCaptureDevice.requestAccess(for: .audio) },
        calendarAccess: @escaping () -> CalendarAccess = { .notDetermined },
        requestCalendarAccess: @escaping @MainActor () async -> Bool = { false },
        notificationAccess: @escaping @MainActor () async -> NotificationAccess = { .notDetermined },
        requestNotificationAccess: @escaping @MainActor () async -> Bool = { false },
        filesAndFoldersAccess: @escaping () -> ProtectedFolderAccess = { .notDetermined },
        requestFilesAndFoldersAccess: @escaping @MainActor () async -> ProtectedFolderAccess = { .notDetermined },
        openURL: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) },
        startPollTimer: @escaping PollTimer = PermissionsManager.everyHalfSecond
    ) {
        readAccessibilityTrust = accessibilityTrust
        self.hasScreenCaptureAccess = hasScreenCaptureAccess
        self.microphoneAccess = microphoneAccess
        self.inputMonitoringAccess = inputMonitoringAccess
        self.requestMicrophoneAccess = requestMicrophoneAccess
        self.calendarAccess = calendarAccess
        self.requestCalendarAccess = requestCalendarAccess
        self.notificationAccess = notificationAccess
        self.requestNotificationAccess = requestNotificationAccess
        self.filesAndFoldersAccess = filesAndFoldersAccess
        self.requestFilesAndFoldersAccess = requestFilesAndFoldersAccess
        self.openURL = openURL
        self.startPollTimer = startPollTimer
    }

    isolated deinit {
        stopPollTimer?()
        notificationRefresh?.cancel()
        if let activationObserver { NotificationCenter.default.removeObserver(activationObserver) }
    }

    /// Re-read every status without prompting the user.
    func refresh() {
        let before = snapshot
        accessibilityTrust = readAccessibilityTrust()
        screenRecording = hasScreenCaptureAccess()
        microphone = microphoneAccess()
        inputMonitoring = inputMonitoringAccess()
        calendar = calendarAccess()
        filesAndFolders = filesAndFoldersAccess()
        notificationRevision += 1
        let revision = notificationRevision
        notificationRefresh = Task { [weak self, notificationAccess] in
            let access = await notificationAccess()
            guard let self, revision == notificationRevision else { return }
            notificationRefresh = nil
            guard access != notifications else { return }
            notifications = access
            onChange?()
        }
        if snapshot != before { onChange?() }
    }

    func refreshAndWait() async {
        refresh()
        while let pending = notificationRefresh { await pending.value }
    }

    func requestNotifications() async {
        await refreshAndWait()
        switch notifications {
        case .granted: return
        case .denied: openPane(for: .notifications)
        case .notDetermined:
            _ = await requestNotificationAccess()
            await refreshAndWait()
            if notifications == .notDetermined { openPane(for: .notifications) }
        }
    }

    /// Asks macOS for calendar access when it never asked; macOS asks only once, so after a
    /// refusal this opens the Calendars pane instead. Calendar reminders stay as they are.
    func requestCalendar() async {
        refresh()
        switch calendar {
        case .full:
            return
        case .denied:
            openPane(for: .calendar)
        case .notDetermined:
            _ = await requestCalendarAccess()
            refresh()
        }
    }

    func requestAccessibility() {
        openPane(for: .accessibility)
    }

    func requestScreenRecording() {
        openPane(for: .screenRecording)
    }

    func requestInputMonitoring() {
        openPane(for: .inputMonitoring)
    }

    /// Reads one entry of each protected home folder when macOS never asked, so macOS shows its one-time
    /// Files and Folders prompt. After a refusal this opens the Files and Folders pane instead.
    func requestFilesAndFolders() async {
        refresh()
        switch filesAndFolders {
        case .granted:
            return
        case .denied:
            openPane(for: .filesAndFolders)
        case .notDetermined:
            _ = await requestFilesAndFoldersAccess()
            refresh()
        }
    }

    nonisolated static let protectedFolderNames = ["Desktop", "Documents", "Downloads"]

    /// Reads the Files and Folders state without a prompt. Until the user asked from Launcher, it opens no
    /// protected folder, because macOS can show its prompt for any open. After that, macOS remembers the
    /// answer, so an open of an existing folder only reports it. A missing folder does not count.
    nonisolated static func systemFilesAndFoldersAccess(
        requested: () -> Bool,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> ProtectedFolderAccess {
        guard requested() else { return .notDetermined }
        for name in protectedFolderNames {
            let path = homeDirectory.appendingPathComponent(name, isDirectory: true).path
            let descriptor = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            if descriptor >= 0 {
                Darwin.close(descriptor)
                continue
            }
            if errno == EPERM || errno == EACCES { return .denied }
        }
        return .granted
    }

    /// Marks the request first, so later reads open the folders, then reads one entry of each existing
    /// protected folder off the main actor. macOS shows its one-time prompt for the first read that needs it
    /// and blocks that read until the user answers.
    static func systemRequestFilesAndFoldersAccess(
        markRequested: @MainActor () -> Void,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) async -> ProtectedFolderAccess {
        markRequested()
        return await readProtectedFolders(in: homeDirectory)
    }

    @concurrent
    private static func readProtectedFolders(in homeDirectory: URL) async -> ProtectedFolderAccess {
        var access = ProtectedFolderAccess.granted
        for name in protectedFolderNames {
            let path = homeDirectory.appendingPathComponent(name, isDirectory: true).path
            guard let directory = opendir(path) else {
                if errno == EPERM || errno == EACCES { access = .denied }
                continue
            }
            errno = 0
            if readdir(directory) == nil, errno == EPERM || errno == EACCES { access = .denied }
            closedir(directory)
        }
        return access
    }

    /// Shows the system prompt when the user was never asked; macOS shows it
    /// only once, so after a refusal this opens the Microphone pane instead.
    func requestMicrophone() async -> Bool {
        refresh()
        switch microphone {
        case .granted:
            return true
        case .denied:
            openPane(for: .microphone)
            return false
        case .notDetermined:
            _ = await requestMicrophoneAccess()
            refresh()
            return microphone == .granted
        }
    }

    /// Returns false when no URL of the pane opened.
    @discardableResult
    func openSettings(_ pane: SettingsPane) -> Bool {
        for url in pane.urls where openURL(url) { return true }
        Log.permissions.error("Could not open the System Settings pane for \(String(describing: pane), privacy: .public)")
        return false
    }

    /// Opens the System Settings pane of `permission` and tells the guide. It never shows a system prompt.
    /// Opening a pane does not put Mysli in its list, so the permission guide offers the app icon to drag.
    func openPane(for permission: MysliPermission) {
        guard openSettings(permission.settingsPane) else { return }
        onPaneOpened?(permission)
    }

    /// Keep status fresh outside the Permissions page: re-read whenever the
    /// app becomes active — catches grants (or revocations) made in System
    /// Settings while we weren't polling. Runs for the app's lifetime, and a second call adds no observer.
    func startMonitoring() {
        guard activationObserver == nil else { return }
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // The .main queue delivers on the main thread.
            MainActor.assumeIsolated {
                self?.refresh()
            }
        }
    }

    /// Poll on the injected timer (every 0.5s by default) so a grant made in System Settings
    /// shows up live. The timer runs while at least one need has started and not stopped.
    func startPolling(for need: PollingNeed) {
        pollingNeeds.insert(need)
        guard stopPollTimer == nil else { return }
        stopPollTimer = startPollTimer { [weak self] in
            self?.refresh()
        }
    }

    func stopPolling(for need: PollingNeed) {
        pollingNeeds.remove(need)
        guard pollingNeeds.isEmpty else { return }
        stopPollTimer?()
        stopPollTimer = nil
    }

    static let pollPeriod: TimeInterval = 0.5

    static let everyHalfSecond: PollTimer = { tick in
        let timer = Timer.scheduledTimer(withTimeInterval: pollPeriod, repeats: true) { _ in
            // Timers scheduled from the main thread fire on the main run loop.
            MainActor.assumeIsolated { tick() }
        }
        return { timer.invalidate() }
    }
}

private extension MysliPermission {
    var settingsPane: SettingsPane {
        switch self {
        case .accessibility: .accessibility
        case .screenRecording: .screenCapture
        case .microphone: .microphone
        case .calendar: .calendars
        case .notifications: .notifications
        case .inputMonitoring: .inputMonitoring
        case .filesAndFolders: .filesAndFolders
        }
    }
}
