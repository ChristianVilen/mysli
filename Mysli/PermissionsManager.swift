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

    var urls: [URL] {
        let anchor: String
        switch self {
        case .accessibility: anchor = "Privacy_Accessibility"
        case .screenCapture: anchor = "Privacy_ScreenCapture"
        case .microphone: anchor = "Privacy_Microphone"
        case .calendars: anchor = "Privacy_Calendars"
        case .inputMonitoring: anchor = "Privacy_ListenEvent"
        case .keyboard:
            return [URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension")!]
        case .notifications:
            return [URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!]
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

/// macOS offers no callback when the user grants a permission in System
/// Settings, so status is re-read either on demand (`refresh()`) or on a
/// short timer while the Permissions page or the permission guide needs it
/// (`startPolling(for:)`).
@MainActor
final class PermissionsManager {
    enum PollingNeed { case permissionsPage, guide }

    private(set) var accessibility = false
    private(set) var screenRecording = false
    private(set) var microphone = MicrophoneAccess.notDetermined
    private(set) var calendar = CalendarAccess.notDetermined
    private(set) var notifications = NotificationAccess.notDetermined
    private(set) var inputMonitoring = false

    /// Notification reads can call this after `refresh()` returns.
    var onChange: (@MainActor () -> Void)?
    /// Called each time a System Settings pane opens for a permission. Not for a system prompt,
    /// and not for the keyboard panes.
    var onPaneOpened: (@MainActor (MysliPermission) -> Void)?
    /// Called on each poll tick, after `refresh()`.
    var onPollTick: (@MainActor () -> Void)?

    private let isAccessibilityTrusted: () -> Bool
    private let hasScreenCaptureAccess: () -> Bool
    private let microphoneAccess: () -> MicrophoneAccess
    private let inputMonitoringAccess: () -> Bool
    private let requestMicrophoneAccess: @MainActor () async -> Bool
    private let calendarAccess: () -> CalendarAccess
    private let requestCalendarAccess: @MainActor () async -> Bool
    private let notificationAccess: @MainActor () async -> NotificationAccess
    private let requestNotificationAccess: @MainActor () async -> Bool
    private let openURL: (URL) -> Bool
    private let pollInterval: TimeInterval
    private var pollingNeeds: Set<PollingNeed> = []
    private var timer: Timer?
    private var notificationRevision = 0
    private var notificationRefresh: Task<Void, Never>?

    var snapshot: PermissionSnapshot {
        PermissionSnapshot(accessibility: accessibility, screenRecording: screenRecording,
                           microphone: microphone, calendar: calendar, notifications: notifications,
                           inputMonitoring: inputMonitoring)
    }

    /// The probes and the opener default to the real system calls; tests inject stand-ins.
    /// Calendar and notification probes are supplied by the app, so their defaults never reach
    /// EventKit or the notification center.
    init(
        isAccessibilityTrusted: @escaping () -> Bool = { AXIsProcessTrusted() },
        hasScreenCaptureAccess: @escaping () -> Bool = { CGPreflightScreenCaptureAccess() },
        microphoneAccess: @escaping () -> MicrophoneAccess = { MicrophoneAccess(AVCaptureDevice.authorizationStatus(for: .audio)) },
        inputMonitoringAccess: @escaping () -> Bool = { CGPreflightListenEventAccess() },
        requestMicrophoneAccess: @escaping @MainActor () async -> Bool = { await AVCaptureDevice.requestAccess(for: .audio) },
        calendarAccess: @escaping () -> CalendarAccess = { .notDetermined },
        requestCalendarAccess: @escaping @MainActor () async -> Bool = { false },
        notificationAccess: @escaping @MainActor () async -> NotificationAccess = { .notDetermined },
        requestNotificationAccess: @escaping @MainActor () async -> Bool = { false },
        openURL: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) },
        pollInterval: TimeInterval = 0.5
    ) {
        self.isAccessibilityTrusted = isAccessibilityTrusted
        self.hasScreenCaptureAccess = hasScreenCaptureAccess
        self.microphoneAccess = microphoneAccess
        self.inputMonitoringAccess = inputMonitoringAccess
        self.requestMicrophoneAccess = requestMicrophoneAccess
        self.calendarAccess = calendarAccess
        self.requestCalendarAccess = requestCalendarAccess
        self.notificationAccess = notificationAccess
        self.requestNotificationAccess = requestNotificationAccess
        self.openURL = openURL
        self.pollInterval = pollInterval
    }

    /// Re-read every status without prompting the user.
    func refresh() {
        let before = snapshot
        accessibility = isAccessibilityTrusted()
        screenRecording = hasScreenCaptureAccess()
        microphone = microphoneAccess()
        inputMonitoring = inputMonitoringAccess()
        calendar = calendarAccess()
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
        }
    }

    /// Asks macOS for calendar access when it never asked; macOS asks only once, so after a
    /// refusal this opens the Calendars pane instead. Calendar reminders stay as they are.
    func requestCalendar() async {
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

    /// Opens the Accessibility pane without a system prompt. Opening the pane does not put Mysli in
    /// its list, so the permission guide offers the app icon to drag into the list.
    func requestAccessibility() {
        openPane(for: .accessibility)
    }

    /// Opens the Screen Recording pane without a system prompt. Opening the pane does not put Mysli
    /// in its list, so the permission guide offers the app icon to drag into the list.
    func requestScreenRecording() {
        openPane(for: .screenRecording)
    }

    /// Opens the Input Monitoring pane without a system prompt. Opening the pane does not put Mysli
    /// in its list, so the permission guide offers the app icon to drag into the list.
    func requestInputMonitoring() {
        openPane(for: .inputMonitoring)
    }

    /// Shows the system prompt when the user was never asked; macOS shows it
    /// only once, so after a refusal this opens the Microphone pane instead.
    func requestMicrophone() async -> Bool {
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
    func openPane(for permission: MysliPermission) {
        guard openSettings(permission.settingsPane) else { return }
        onPaneOpened?(permission)
    }

    /// Keep status fresh outside the Permissions page: re-read whenever the
    /// app becomes active — catches grants (or revocations) made in System
    /// Settings while we weren't polling. Runs for the app's lifetime.
    func startMonitoring() {
        _ = NotificationCenter.default.addObserver(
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

    /// Poll every `pollInterval` (0.5s) so a grant made in System Settings
    /// shows up live. The timer runs while at least one need has started and not stopped.
    func startPolling(for need: PollingNeed) {
        pollingNeeds.insert(need)
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) { [weak self] _ in
            // Timers scheduled from the main thread fire on the main run loop.
            MainActor.assumeIsolated {
                self?.refresh()
                self?.onPollTick?()
            }
        }
    }

    func stopPolling(for need: PollingNeed) {
        pollingNeeds.remove(need)
        guard pollingNeeds.isEmpty else { return }
        timer?.invalidate()
        timer = nil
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
        }
    }
}
