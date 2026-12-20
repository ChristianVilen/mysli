import Foundation

enum LauncherMysliActionID: String, Sendable, Equatable, Hashable, CaseIterable {
    // Meetings
    case startMeetingRecording
    case pauseMeetingRecording
    case resumeMeetingRecording
    case stopMeetingRecording
    case writeMeetingNotes
    case hideMeetingControls
    case showMeetingControls
    case openMeetings

    // Keep Awake
    case keepAwake30m
    case keepAwake1h
    case keepAwake2h
    case keepAwake4h
    case keepAwakeIndefinitely
    case keepAwakeOff

    // Window Tiling
    case tileLeft
    case tileRight
    case tileTop
    case tileBottom
    case tileMaximize
    case tileCenter

    // Screenshots
    case captureArea
    case captureFullScreen

    // Clipboard
    case openClipboardHistory

    // Dictation
    case pasteLastDictation

    // App
    case openHome
    case openSettings
    case openPermissions
    case openLogs

    var tilingAction: TilingAction? {
        switch self {
        case .tileLeft: .half(.left)
        case .tileRight: .half(.right)
        case .tileTop: .half(.up)
        case .tileBottom: .half(.down)
        case .tileMaximize: .maximize
        case .tileCenter: .center
        default: nil
        }
    }

    var wakeDuration: WakeDuration? {
        switch self {
        case .keepAwake30m: .timed(30 * 60)
        case .keepAwake1h: .timed(60 * 60)
        case .keepAwake2h: .timed(120 * 60)
        case .keepAwake4h: .timed(240 * 60)
        case .keepAwakeIndefinitely: .indefinite
        default: nil
        }
    }
}

enum MeetingRecordingState: String, Sendable, Equatable {
    case idle
    case starting
    case recording
    case paused

    init(phase: RecorderPhase) {
        switch phase {
        case .idle: self = .idle
        case .starting: self = .starting
        case .recording: self = .recording
        case .paused: self = .paused
        }
    }
}

struct LauncherMysliState: Sendable, Equatable {
    let enabledTools: Set<MysliTool>
    let meetingState: MeetingRecordingState
    let meetingControlsHidden: Bool
    let keepAwakeActive: Bool
    let keepAwakeLabel: String?
    let hasLastDictation: Bool

    init(
        enabledTools: Set<MysliTool> = MysliTool.defaultSelection,
        meetingState: MeetingRecordingState = .idle,
        meetingControlsHidden: Bool = false,
        keepAwakeActive: Bool = false,
        keepAwakeLabel: String? = nil,
        hasLastDictation: Bool = false
    ) {
        self.enabledTools = enabledTools
        self.meetingState = meetingState
        self.meetingControlsHidden = meetingControlsHidden
        self.keepAwakeActive = keepAwakeActive
        self.keepAwakeLabel = keepAwakeLabel
        self.hasLastDictation = hasLastDictation
    }
}

/// Builds dynamic Mysli launcher actions from enabled tools and live controller state.
enum LauncherMysliActions {
    static func items(
        for state: LauncherMysliState,
        appName: String = Bundle.main.appName
    ) -> [LauncherItem] {
        var result: [LauncherItem] = []

        if state.enabledTools.contains(.meetings) {
            result.append(contentsOf: meetingItems(for: state.meetingState, controlsHidden: state.meetingControlsHidden))
        }

        if state.enabledTools.contains(.keepAwake) {
            result.append(contentsOf: keepAwakeItems(active: state.keepAwakeActive, label: state.keepAwakeLabel))
        }

        if state.enabledTools.contains(.windows) {
            result.append(contentsOf: windowTilingItems())
        }

        if state.enabledTools.contains(.screenshots) {
            result.append(contentsOf: screenshotItems())
        }

        if state.enabledTools.contains(.clipboard) {
            result.append(actionItem(
                .openClipboardHistory,
                title: "Open Clipboard History",
                subtitle: "Clipboard",
                symbolName: MysliTool.clipboard.symbolName,
                aliases: ["clipboard", "paste", "history", "copied"]
            ))
        }

        if state.enabledTools.contains(.dictation), state.hasLastDictation {
            result.append(actionItem(
                .pasteLastDictation,
                title: "Paste Last Dictation",
                subtitle: "Dictation",
                symbolName: MysliTool.dictation.symbolName,
                aliases: ["dictation", "replay dictation", "paste speech", "last dictation"]
            ))
        }

        result.append(contentsOf: appItems(appName: appName))
        return result
    }

    private static func meetingItems(for state: MeetingRecordingState, controlsHidden: Bool) -> [LauncherItem] {
        var items: [LauncherItem] = []
        switch state {
        case .idle:
            items.append(actionItem(
                .startMeetingRecording,
                title: "Start Meeting Recording",
                subtitle: "Meetings",
                symbolName: "record.circle",
                aliases: ["record", "meeting", "start recording", "call"]
            ))
        case .starting:
            break
        case .recording:
            items.append(actionItem(
                .pauseMeetingRecording,
                title: "Pause Meeting Recording",
                subtitle: "Meetings · Recording",
                symbolName: "pause.circle",
                aliases: ["pause", "meeting", "recording"]
            ))
            items.append(actionItem(
                .stopMeetingRecording,
                title: "Stop Meeting Recording",
                subtitle: "Meetings · Recording",
                symbolName: "stop.circle.fill",
                aliases: ["stop", "end meeting", "finish recording"]
            ))
            items.append(actionItem(
                .writeMeetingNotes,
                title: "Write Meeting Notes",
                subtitle: "Meetings · Recording",
                symbolName: "square.and.pencil",
                aliases: ["notes", "typed notes", "meeting notes"]
            ))
            items.append(controlsActionItem(hidden: controlsHidden, subtitle: "Meetings · Recording"))
        case .paused:
            items.append(actionItem(
                .resumeMeetingRecording,
                title: "Resume Meeting Recording",
                subtitle: "Meetings · Paused",
                symbolName: "play.circle",
                aliases: ["resume", "continue", "meeting", "recording"]
            ))
            items.append(actionItem(
                .stopMeetingRecording,
                title: "Stop Meeting Recording",
                subtitle: "Meetings · Paused",
                symbolName: "stop.circle.fill",
                aliases: ["stop", "end meeting", "finish recording"]
            ))
            items.append(actionItem(
                .writeMeetingNotes,
                title: "Write Meeting Notes",
                subtitle: "Meetings · Paused",
                symbolName: "square.and.pencil",
                aliases: ["notes", "typed notes", "meeting notes"]
            ))
            items.append(controlsActionItem(hidden: controlsHidden, subtitle: "Meetings · Paused"))
        }

        items.append(actionItem(
            .openMeetings,
            title: "Open Meetings",
            subtitle: "Meetings",
            symbolName: MysliTool.meetings.symbolName,
            aliases: ["meetings", "meeting notes", "transcripts", "summaries", "recordings"]
        ))
        return items
    }

    private static func controlsActionItem(hidden: Bool, subtitle: String) -> LauncherItem {
        if hidden {
            return actionItem(
                .showMeetingControls,
                title: "Show Meeting Controls",
                subtitle: subtitle,
                symbolName: "eye",
                aliases: ["show controls", "show pill", "meeting controls", "show panel"]
            )
        }
        return actionItem(
            .hideMeetingControls,
            title: "Hide Meeting Controls",
            subtitle: subtitle,
            symbolName: "eye.slash",
            aliases: ["hide controls", "hide pill", "meeting controls", "hide panel"]
        )
    }

    private static func keepAwakeItems(active: Bool, label: String?) -> [LauncherItem] {
        var items: [LauncherItem] = []
        if active {
            let trimmedLabel = label?.trimmingCharacters(in: .whitespacesAndNewlines)
            let subtitle = (trimmedLabel?.isEmpty == false)
                ? "Keep Awake · \(trimmedLabel!)"
                : "Keep Awake · Active"
            items.append(actionItem(
                .keepAwakeOff,
                title: "Turn Off Keep Awake",
                subtitle: subtitle,
                symbolName: "moon.zzz",
                aliases: ["keep awake off", "stop awake", "sleep", "caffeinate off", "disable keep awake"]
            ))
        }

        items.append(contentsOf: [
            actionItem(
                .keepAwake30m,
                title: "Keep Awake for 30 Minutes",
                subtitle: "Keep Awake",
                symbolName: MysliTool.keepAwake.symbolName,
                aliases: ["30m", "30 min", "caffeinate", "awake", "no sleep"]
            ),
            actionItem(
                .keepAwake1h,
                title: "Keep Awake for 1 Hour",
                subtitle: "Keep Awake",
                symbolName: MysliTool.keepAwake.symbolName,
                aliases: ["1h", "1 hour", "caffeinate", "awake", "no sleep"]
            ),
            actionItem(
                .keepAwake2h,
                title: "Keep Awake for 2 Hours",
                subtitle: "Keep Awake",
                symbolName: MysliTool.keepAwake.symbolName,
                aliases: ["2h", "2 hours", "caffeinate", "awake", "no sleep"]
            ),
            actionItem(
                .keepAwake4h,
                title: "Keep Awake for 4 Hours",
                subtitle: "Keep Awake",
                symbolName: MysliTool.keepAwake.symbolName,
                aliases: ["4h", "4 hours", "caffeinate", "awake", "no sleep"]
            ),
            actionItem(
                .keepAwakeIndefinitely,
                title: "Keep Awake Indefinitely",
                subtitle: "Keep Awake",
                symbolName: MysliTool.keepAwake.symbolName,
                aliases: ["forever", "infinity", "caffeinate", "awake", "no sleep"]
            ),
        ])
        return items
    }

    private static func windowTilingItems() -> [LauncherItem] {
        [
            actionItem(
                .tileLeft,
                title: "Tile Window Left",
                subtitle: "Windows",
                symbolName: "rectangle.lefthalf.filled",
                aliases: ["window left", "left half", "snap left", "tile"]
            ),
            actionItem(
                .tileRight,
                title: "Tile Window Right",
                subtitle: "Windows",
                symbolName: "rectangle.righthalf.filled",
                aliases: ["window right", "right half", "snap right", "tile"]
            ),
            actionItem(
                .tileTop,
                title: "Tile Window Top",
                subtitle: "Windows",
                symbolName: "rectangle.tophalf.filled",
                aliases: ["window top", "top half", "snap top", "up", "tile"]
            ),
            actionItem(
                .tileBottom,
                title: "Tile Window Bottom",
                subtitle: "Windows",
                symbolName: "rectangle.bottomhalf.filled",
                aliases: ["window bottom", "bottom half", "snap bottom", "down", "tile"]
            ),
            actionItem(
                .tileMaximize,
                title: "Maximize Window",
                subtitle: "Windows",
                symbolName: "rectangle.inset.filled",
                aliases: ["window maximize", "full window", "fill screen", "tile"]
            ),
            actionItem(
                .tileCenter,
                title: "Center Window",
                subtitle: "Windows",
                symbolName: "rectangle.center.inset.filled",
                aliases: ["window center", "middle", "tile"]
            ),
        ]
    }

    private static func screenshotItems() -> [LauncherItem] {
        [
            actionItem(
                .captureArea,
                title: "Capture Area Screenshot",
                subtitle: "Screenshots",
                symbolName: MysliTool.screenshots.symbolName,
                aliases: ["screenshot", "capture", "snip", "selection", "region"]
            ),
            actionItem(
                .captureFullScreen,
                title: "Capture Full Screen",
                subtitle: "Screenshots",
                symbolName: "camera.fill",
                aliases: ["screenshot", "fullscreen", "full screen", "capture screen"]
            ),
        ]
    }

    private static func appItems(appName: String) -> [LauncherItem] {
        [
            actionItem(
                .openHome,
                title: "Open \(appName)",
                subtitle: appName,
                symbolName: "house",
                aliases: ["mysli home", "home", "workspace", "open mysli"]
            ),
            actionItem(
                .openSettings,
                title: "Open \(appName) Settings",
                subtitle: appName,
                symbolName: "gearshape",
                aliases: ["mysli settings", "preferences", "settings"]
            ),
            actionItem(
                .openPermissions,
                title: "Open \(appName) Permissions",
                subtitle: appName,
                symbolName: "lock.shield",
                aliases: ["mysli permissions", "permissions", "accessibility", "screen recording", "microphone"]
            ),
            actionItem(
                .openLogs,
                title: "Show \(appName) Log",
                subtitle: appName,
                symbolName: "doc.text.magnifyingglass",
                aliases: ["mysli logs", "logs", "diagnostics", "debug log"]
            ),
        ]
    }

    private static func actionItem(
        _ actionID: LauncherMysliActionID,
        title: String,
        subtitle: String,
        symbolName: String,
        aliases: [String]
    ) -> LauncherItem {
        LauncherItem(
            id: "mysli.\(actionID.rawValue)",
            category: .mysliAction,
            title: title,
            subtitle: subtitle,
            searchAliases: aliases,
            symbolName: symbolName,
            primaryAction: .runMysliAction(actionID),
            allowInEmptySuggestions: true
        )
    }
}
