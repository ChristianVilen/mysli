import Cocoa

struct ScreenShareWindow: Equatable, Sendable {
    let ownerPID: Int32
    let ownerName: String
    let title: String
    let layer: Int
    /// Global NS screen coordinates (bottom-left origin).
    let frame: CGRect
}

@MainActor
protocol ScreenShareObserving: AnyObject {
    func reconcile()
    func stop()
}

enum ScreenShareDetector {
    private static let borderTolerance: CGFloat = 16
    private static let minimumBorderDimension: CGFloat = 200
    private static let teamsBarWidthRange: ClosedRange<CGFloat> = 160...900
    private static let teamsBarHeightRange: ClosedRange<CGFloat> = 20...96
    private static let teamsBarMaxWidthMargin: CGFloat = 64
    private static let teamsBarTopBelowVisibleTolerance: CGFloat = 40
    private static let teamsBarTopAboveFrameTolerance: CGFloat = 8
    private static let teamsBarCenterHalfWidthFraction: CGFloat = 0.25

    static func isSharing(windows: [ScreenShareWindow], screens: [ScreenGeometry], ownPID: Int32) -> Bool {
        windows.contains { matchesPresenterWindow($0, screens: screens, ownPID: ownPID) }
    }

    private static func matchesPresenterWindow(_ window: ScreenShareWindow,
                                               screens: [ScreenGeometry],
                                               ownPID: Int32) -> Bool {
        guard window.ownerPID != ownPID, window.layer > 0 else { return false }
        let owner = window.ownerName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !owner.isEmpty else { return false }

        if owner == "screensharingagent" {
            return window.frame.width > 0 && window.frame.height > 0
        }
        if isBrowser(owner) {
            return window.title.localizedCaseInsensitiveContains("is sharing your screen")
        }
        if isTeams(owner) {
            return isDisplaySizedBorder(window.frame, screens: screens)
                || isTeamsPresenterBar(window, screens: screens)
        }
        if isZoom(owner) {
            return window.title.localizedCaseInsensitiveContains("zoom share")
                || isDisplaySizedBorder(window.frame, screens: screens)
        }
        if isSlack(owner) {
            return window.title.localizedCaseInsensitiveContains("sharing your screen")
                || isDisplaySizedBorder(window.frame, screens: screens)
        }
        return false
    }

    private static func isBrowser(_ owner: String) -> Bool {
        owner == "arc"
            || owner == "arc browser"
            || owner.contains("chrome")
            || owner.contains("edge")
            || owner.contains("brave")
            || owner.contains("safari")
            || owner.contains("firefox")
            || owner.contains("vivaldi")
    }

    private static func isTeams(_ owner: String) -> Bool {
        owner.contains("microsoft teams") || owner == "msteams" || owner == "teams"
    }

    private static func isZoom(_ owner: String) -> Bool {
        owner.contains("zoom")
    }

    private static func isSlack(_ owner: String) -> Bool {
        owner == "slack" || owner.hasPrefix("slack ")
    }

    private static func isDisplaySizedBorder(_ frame: CGRect, screens: [ScreenGeometry]) -> Bool {
        guard frame.width >= minimumBorderDimension, frame.height >= minimumBorderDimension else { return false }
        return screens.contains { screen in
            matchesEdges(frame, screen.frame, tolerance: borderTolerance)
                || matchesEdges(frame, screen.visibleFrame, tolerance: borderTolerance)
        }
    }

    private static func matchesEdges(_ lhs: CGRect, _ rhs: CGRect, tolerance: CGFloat) -> Bool {
        rhs.width >= minimumBorderDimension
            && rhs.height >= minimumBorderDimension
            && abs(lhs.minX - rhs.minX) <= tolerance
            && abs(lhs.minY - rhs.minY) <= tolerance
            && abs(lhs.maxX - rhs.maxX) <= tolerance
            && abs(lhs.maxY - rhs.maxY) <= tolerance
    }

    /// Teams draws a floating presenter bar near the top center of the shared display.
    /// Restricting `midX` to the middle half of the screen excludes top-right notification toasts.
    private static func isTeamsPresenterBar(_ window: ScreenShareWindow, screens: [ScreenGeometry]) -> Bool {
        let frame = window.frame
        guard teamsBarWidthRange.contains(frame.width), teamsBarHeightRange.contains(frame.height) else { return false }
        let hasPresenterTitle = window.title.localizedCaseInsensitiveContains("sharing")
            || window.title.localizedCaseInsensitiveContains("presenting")
            || window.title.localizedCaseInsensitiveContains("control bar")
        return screens.contains { screen in
            guard frame.width < screen.frame.width - teamsBarMaxWidthMargin,
                  frame.minX >= screen.frame.minX - borderTolerance,
                  frame.maxX <= screen.frame.maxX + borderTolerance,
                  frame.maxY >= screen.visibleFrame.maxY - teamsBarTopBelowVisibleTolerance,
                  frame.maxY <= screen.frame.maxY + teamsBarTopAboveFrameTolerance else { return false }
            return hasPresenterTitle || abs(frame.midX - screen.frame.midX) <= screen.frame.width * teamsBarCenterHalfWidthFraction
        }
    }
}

/// Best-effort screen-share detector using on-screen CG window metadata.
/// Runs only while `Settings.autoHidePillWhenSharing` is enabled and a meeting starts or records.
/// A share that outlasts the recording is watched until it ends, so the panel can bring back the
/// notes only then.
/// Never requests Accessibility, never writes AX attributes, and never logs window titles or owner names.
@MainActor
final class ScreenShareObserver: ScreenShareObserving {
    typealias RepeatingPoll = @MainActor (_ interval: TimeInterval, _ poll: @escaping @MainActor () -> Void) -> () -> Void
    typealias WindowReader = @MainActor (_ primaryScreenHeight: CGFloat) -> [ScreenShareWindow]

    private static let restoreNegativeThreshold = 2

    private let isRecorderBusy: @MainActor () -> Bool
    private let isEnabled: @MainActor () -> Bool
    private let onSharingChanged: @MainActor (Bool) -> Void
    private let screens: any Screens
    private let ownPID: Int32
    private let readWindows: WindowReader
    private let pollInterval: TimeInterval
    private let startTimer: RepeatingPoll

    private var stopTimer: (() -> Void)?
    private(set) var isSharing = false
    private var consecutiveNegatives = 0

    init(isRecorderBusy: @escaping @MainActor () -> Bool,
         isEnabled: @escaping @MainActor () -> Bool,
         onSharingChanged: @escaping @MainActor (Bool) -> Void,
         screens: any Screens = SystemScreens(),
         ownPID: Int32 = ProcessInfo.processInfo.processIdentifier,
         readWindows: @escaping WindowReader = ScreenShareObserver.systemWindows,
         pollInterval: TimeInterval = 1.0,
         startTimer: @escaping RepeatingPoll = ScreenShareObserver.everyInterval) {
        self.isRecorderBusy = isRecorderBusy
        self.isEnabled = isEnabled
        self.onSharingChanged = onSharingChanged
        self.screens = screens
        self.ownPID = ownPID
        self.readWindows = readWindows
        self.pollInterval = pollInterval
        self.startTimer = startTimer
    }

    isolated deinit {
        stopTimer?()
    }

    private var shouldWatch: Bool { isEnabled() && (isRecorderBusy() || isSharing) }

    func reconcile() {
        guard shouldWatch else {
            stop()
            return
        }
        guard stopTimer == nil else { return }
        pollNow()
        guard shouldWatch else { return }
        stopTimer = startTimer(pollInterval) { [weak self] in
            self?.pollNow()
        }
    }

    func stop() {
        stopTimer?()
        stopTimer = nil
        consecutiveNegatives = 0
        setSharing(false)
    }

    private func pollNow() {
        defer { if !shouldWatch { stop() } }
        guard shouldWatch else { return }
        let layout = screens.all
        let primaryHeight = layout.first?.frame.height ?? 0
        let windows = readWindows(primaryHeight)
        let detected = ScreenShareDetector.isSharing(windows: windows, screens: layout, ownPID: ownPID)
        if detected {
            consecutiveNegatives = 0
            setSharing(true)
        } else if isSharing {
            consecutiveNegatives += 1
            if consecutiveNegatives >= Self.restoreNegativeThreshold {
                consecutiveNegatives = 0
                setSharing(false)
            }
        }
    }

    private func setSharing(_ active: Bool) {
        guard isSharing != active else { return }
        isSharing = active
        Log.meeting.notice("Screen share active: \(active, privacy: .public)")
        onSharingChanged(active)
    }

    static func everyInterval(_ interval: TimeInterval, _ poll: @escaping @MainActor () -> Void) -> () -> Void {
        let timer = Timer(timeInterval: interval, repeats: true) { _ in
            MainActor.assumeIsolated { poll() }
        }
        RunLoop.main.add(timer, forMode: .common)
        return { timer.invalidate() }
    }

    static func isSharingNow(screens: any Screens = SystemScreens(),
                             ownPID: Int32 = ProcessInfo.processInfo.processIdentifier,
                             readWindows: WindowReader = ScreenShareObserver.systemWindows) -> Bool {
        let layout = screens.all
        let primaryHeight = layout.first?.frame.height ?? 0
        let windows = readWindows(primaryHeight)
        return ScreenShareDetector.isSharing(windows: windows, screens: layout, ownPID: ownPID)
    }

    static func systemWindows(primaryScreenHeight: CGFloat) -> [ScreenShareWindow] {
        guard let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[CFString: Any]] else {
            return []
        }
        return list.compactMap { dict -> ScreenShareWindow? in
            guard let pid = dict[kCGWindowOwnerPID] as? Int32,
                  let layer = dict[kCGWindowLayer] as? Int,
                  let bounds = dict[kCGWindowBounds] as? NSDictionary,
                  let cgRect = CGRect(dictionaryRepresentation: bounds) else { return nil }
            let frame = ScreenCoordinates.flipVertical(cgRect, primaryScreenHeight: primaryScreenHeight)
            let ownerName = dict[kCGWindowOwnerName] as? String ?? ""
            let title = dict[kCGWindowName] as? String ?? ""
            return ScreenShareWindow(ownerPID: pid, ownerName: ownerName, title: title, layer: layer, frame: frame)
        }
    }
}
