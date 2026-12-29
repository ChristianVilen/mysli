import Foundation

struct HomeAttentionItem: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case missingPermissions(title: String)
        case missingAITool(title: String)
        case wordsToCheck(count: Int)
        case keepAwakeActive(remaining: String)
        case updateReady(version: String, waitingForIdle: Bool)
    }

    let kind: Kind

    var title: String {
        switch kind {
        case .missingPermissions(let title): return title
        case .missingAITool(let title): return title
        case .wordsToCheck(let count):
            return count == 1 ? "1 word to check" : "\(count) words to check"
        case .keepAwakeActive(let remaining):
            return "Awake · \(remaining)"
        case .updateReady(let version, let waitingForIdle):
            return waitingForIdle ? "Updating when idle…" : "Update \(version) · Restart"
        }
    }

    var symbolName: String {
        switch kind {
        case .missingPermissions: return "exclamationmark.triangle.fill"
        case .missingAITool: return "sparkles"
        case .wordsToCheck: return "text.magnifyingglass"
        case .keepAwakeActive: return "cup.and.saucer.fill"
        case .updateReady: return "arrow.down.circle.fill"
        }
    }

    var accessibilityLabel: String {
        switch kind {
        case .missingPermissions(let title): return "\(title). Open Permissions."
        case .missingAITool(let title): return "\(title). Open AI settings."
        case .wordsToCheck: return "\(title). Open Word Review."
        case .keepAwakeActive: return "\(title). Turn off Keep Awake."
        case .updateReady(let version, let waitingForIdle):
            return waitingForIdle
                ? "Update \(version) waiting to restart when idle."
                : "Update \(version) ready. Restart to update."
        }
    }
}

struct HomeUpcomingMeeting: Equatable, Sendable {
    let occurrence: CalendarOccurrence
    let isAutoRecordEnabled: Bool
    var hasPrepNotes: Bool = false
}

struct HomeQuickAction: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case recordMeeting
        case keepAwake(activeRemaining: String?)
        case screenshot
        case clipboard
        case launcher
    }

    let kind: Kind

    var title: String {
        switch kind {
        case .recordMeeting: return "Record"
        case .keepAwake(let remaining):
            if let remaining, !remaining.isEmpty {
                return "Awake · \(remaining)"
            }
            return "Keep Awake"
        case .screenshot: return "Screenshot"
        case .clipboard: return "Clipboard"
        case .launcher: return "Launcher"
        }
    }

    var symbolName: String {
        switch kind {
        case .recordMeeting: return "record.circle"
        case .keepAwake(let remaining):
            return (remaining?.isEmpty == false) ? "cup.and.saucer.fill" : "cup.and.saucer"
        case .screenshot: return "camera.viewfinder"
        case .clipboard: return "doc.on.clipboard"
        case .launcher: return "magnifyingglass"
        }
    }

    var isActive: Bool {
        if case .keepAwake(let remaining) = kind {
            return remaining?.isEmpty == false
        }
        return false
    }

    var accessibilityLabel: String {
        switch kind {
        case .recordMeeting: return "Start Recording Meeting"
        case .keepAwake(let remaining):
            if let remaining, !remaining.isEmpty {
                return "Keep Awake, \(remaining) remaining. Turn off."
            }
            return "Keep Awake for 1 hour"
        case .screenshot: return "Take Screenshot"
        case .clipboard: return "Open Clipboard History"
        case .launcher: return "Open Launcher"
        }
    }
}

enum HomeQuickActionsBuilder {
    static func build(meetingsEnabled: Bool,
                      isRecording: Bool,
                      keepAwakeEnabled: Bool,
                      keepAwakeRemaining: String?,
                      screenshotsEnabled: Bool,
                      clipboardEnabled: Bool,
                      launcherEnabled: Bool) -> [HomeQuickAction] {
        var actions: [HomeQuickAction] = []
        if meetingsEnabled && !isRecording {
            actions.append(HomeQuickAction(kind: .recordMeeting))
        }
        if keepAwakeEnabled {
            let trimmed = keepAwakeRemaining?.trimmingCharacters(in: .whitespacesAndNewlines)
            let active = (trimmed?.isEmpty == false) ? trimmed : nil
            actions.append(HomeQuickAction(kind: .keepAwake(activeRemaining: active)))
        }
        if screenshotsEnabled {
            actions.append(HomeQuickAction(kind: .screenshot))
        }
        if clipboardEnabled {
            actions.append(HomeQuickAction(kind: .clipboard))
        }
        if launcherEnabled {
            actions.append(HomeQuickAction(kind: .launcher))
        }
        return actions
    }
}

struct HomeRecentMeeting: Equatable, Sendable {
    enum Status: Equatable, Sendable {
        case summarized
        case wordsToCheck(Int)
        case processing
        case failed
        case recording

        var label: String {
            switch self {
            case .summarized: return "Summarized"
            case .wordsToCheck(let count):
                return count == 1 ? "1 word to check" : "\(count) words to check"
            case .processing: return "Processing…"
            case .failed: return "Failed"
            case .recording: return "Recording"
            }
        }

        var isFinished: Bool {
            switch self {
            case .summarized, .wordsToCheck: return true
            case .processing, .failed, .recording: return false
            }
        }
    }

    let folder: MeetingFolder
    let title: String
    let date: Date?
    let status: Status
    var filedInKnowledgeBases: [String] = []
}

struct HomeLiveRecording: Equatable, Sendable {
    let title: String
    let isPaused: Bool
}

/// How far the read of the meetings folder is.
enum HomeRecentMeetingsState: Equatable, Sendable {
    /// The first read did not end yet.
    case loading
    case loaded
    /// The meetings folder exists, but it cannot be read.
    case unreadable
}

struct HomeSnapshot: Equatable, Sendable {
    var now: Date = Date()
    var calendar: Calendar = .current
    var meetingsEnabled: Bool = true
    var liveRecording: HomeLiveRecording? = nil
    var calendarAccess: CalendarAccess = .notDetermined
    var upcomingMeetings: [HomeUpcomingMeeting] = []
    var recentMeetings: [HomeRecentMeeting] = []
    var recentMeetingsState: HomeRecentMeetingsState = .loaded
    var attentionItems: [HomeAttentionItem] = []
    var lastDictationText: String? = nil
    var canAsk: Bool = false
    var hasAskKnowledgeBases: Bool = false
    var canSendToKnowledgeBase: Bool = false
    var quickActions: [HomeQuickAction] = []
    var dictationHint: String? = nil

    static let empty = HomeSnapshot()
}

struct HomeActions {
    var onOpenPermissions: () -> Void = {}
    var onOpenAI: () -> Void = {}
    var onOpenCalendarSettings: () -> Void = {}
    var onOpenMeetingsSettings: () -> Void = {}
    var onOpenWordReview: () -> Void = {}
    var onRestartToUpdate: () -> Void = {}
    var onTurnOffKeepAwake: () -> Void = {}
    var onToggleKeepAwake: () -> Void = {}
    var onStartAdHocRecording: () -> Void = {}
    var onTogglePauseRecording: () -> Void = {}
    var onShowRecordingControls: () -> Void = {}
    var onStopRecording: () -> Void = {}
    var onRecordOccurrence: (CalendarOccurrence) -> Void = { _ in }
    var onPrepOccurrence: (CalendarOccurrence) -> Void = { _ in }
    var onToggleAutoRecord: (CalendarOccurrence, Bool) -> Void = { _, _ in }
    var onOpenMeeting: (MeetingFolder) -> Void = { _ in }
    var onSendMeetingToKB: (MeetingFolder) -> Void = { _ in }
    var onOpenAllMeetings: () -> Void = {}
    var onSubmitAsk: (String) -> Void = { _ in }
    var onCopyLastDictation: (String) -> Void = { _ in }
    var onTakeScreenshot: () -> Void = {}
    var onOpenClipboard: () -> Void = {}
    var onOpenLauncher: () -> Void = {}
}

enum HomeRecentMeetingLoader {
    static let limit = 5

    struct Result: Equatable, Sendable {
        let recent: [HomeRecentMeeting]
        let openWordReviewCount: Int
        /// The meetings folder exists, but it cannot be read.
        var isUnreadable = false
    }

    /// Reads only folder metadata, stage, and review question counts — never transcript or summary text.
    static func load(in root: URL,
                     knownWords: KnownWordsList,
                     activeRecording: MeetingFolder?,
                     processingMeetings: Set<MeetingFolder>,
                     calendar: Calendar = .current) -> Result {
        let all: [(MeetingFolder, MeetingStage)]
        do {
            all = try MeetingFolder.list(in: root)
        } catch {
            Log.meeting.error("Could not read the meetings folder for Home: \(ErrorTag(error), privacy: .public)")
            return Result(recent: [], openWordReviewCount: 0, isUnreadable: true)
        }
        var totalOpenQuestions = 0
        var openCountByMeeting: [MeetingFolder: Int] = [:]

        for (meeting, stage) in all where stage == .done {
            let open = WordReview.openQuestionCount(of: meeting, knownWords: knownWords)
            totalOpenQuestions += open
            if open > 0 { openCountByMeeting[meeting] = open }
        }

        let recent: [HomeRecentMeeting] = all.suffix(limit).reversed().map { meeting, stage in
            let status: HomeRecentMeeting.Status
            if activeRecording == meeting {
                status = .recording
            } else if processingMeetings.contains(meeting) {
                status = .processing
            } else {
                switch stage {
                case .done:
                    let count = openCountByMeeting[meeting] ?? 0
                    status = count > 0 ? .wordsToCheck(count) : .summarized
                case .pending:
                    status = .processing
                case .failed:
                    status = .failed
                }
            }
            return HomeRecentMeeting(
                folder: meeting,
                title: meeting.title,
                date: meeting.start(calendar: calendar),
                status: status
            )
        }

        return Result(recent: recent, openWordReviewCount: totalOpenQuestions)
    }

    @concurrent
    static func loadOffMainActor(in root: URL,
                                 knownWords: @escaping @Sendable () -> KnownWordsList,
                                 activeRecording: MeetingFolder?,
                                 processingMeetings: Set<MeetingFolder>,
                                 calendar: Calendar = .current) async -> Result {
        load(
            in: root,
            knownWords: knownWords(),
            activeRecording: activeRecording,
            processingMeetings: processingMeetings,
            calendar: calendar
        )
    }

    /// Queries enabled knowledge bases for each finished recent meeting without reading summaries or transcripts.
    @concurrent
    static func loadFiledKnowledgeBases(
        for meetings: [HomeRecentMeeting],
        knowledgeBases: [KnowledgeBaseProfile],
        makeStore: @escaping @Sendable (KnowledgeBaseProfile) -> any KnowledgeBaseStore
    ) async -> [MeetingFolder: [String]] {
        let finished = meetings.filter { $0.status.isFinished }
        guard !finished.isEmpty, !knowledgeBases.isEmpty else { return [:] }

        return await withTaskGroup(of: (MeetingFolder, [String]).self, returning: [MeetingFolder: [String]].self) { group in
            for meeting in finished {
                let folder = meeting.folder
                let folderName = folder.name
                let date = meeting.date
                let title = meeting.title
                group.addTask {
                    var matched: [String] = []
                    for profile in knowledgeBases {
                        if Task.isCancelled { break }
                        let store = makeStore(profile)
                        let duplicates = try? await store.findDuplicates(
                            meetingFolderName: folderName,
                            date: date,
                            title: title
                        )
                        if duplicates?.isEmpty == false {
                            matched.append(profile.displayName)
                        }
                    }
                    return (folder, matched)
                }
            }
            var result: [MeetingFolder: [String]] = [:]
            for await (folder, names) in group {
                if !names.isEmpty {
                    result[folder] = names
                }
            }
            return result
        }
    }
}

enum HomeAttentionBuilder {
    @MainActor
    static func build(requiredPermissions: RequiredPermissions,
                      permissionSnapshot: PermissionSnapshot?,
                      meetingsEnabled: Bool,
                      dictationEnabled: Bool,
                      summaryTool: SummaryTool,
                      ollamaModel: String?,
                      dictationPolishTool: DictationPolishTool,
                      hasKey: (LLMProvider) -> Bool,
                      keyRejected: (LLMProvider) -> Bool,
                      shellPaths: ShellToolPaths,
                      onDeviceAvailable: Bool,
                      openWordReviewCount: Int,
                      keepAwakeRemaining: String?,
                      readyUpdate: ReadyUpdate? = nil) -> [HomeAttentionItem] {
        var items: [HomeAttentionItem] = []

        if let permissionSnapshot {
            let missing = requiredPermissions.permissions.filter { permission in
                if permission == .filesAndFolders && permissionSnapshot.status(for: permission) == .notAsked {
                    return false
                }
                return permissionSnapshot.status(for: permission) != .granted
            }
            if missing.count == 1, let only = missing.first {
                items.append(HomeAttentionItem(kind: .missingPermissions(title: "\(only.title) needed")))
            } else if missing.count > 1 {
                items.append(HomeAttentionItem(kind: .missingPermissions(title: "Permissions needed")))
            }
        }

        let summaryMissing = meetingsEnabled && MissingToolNote.summary(
            for: summaryTool,
            hasKey: hasKey,
            ollamaModel: ollamaModel,
            shellPaths: shellPaths,
            onDeviceAvailable: onDeviceAvailable
        ) != nil
        let dictationMissing = dictationEnabled && MissingToolNote.dictation(
            for: dictationPolishTool,
            hasKey: hasKey,
            keyRejected: keyRejected,
            shellPaths: shellPaths,
            onDeviceAvailable: onDeviceAvailable
        ) != nil
        if summaryMissing && dictationMissing {
            items.append(HomeAttentionItem(kind: .missingAITool(title: "AI setup needed")))
        } else if summaryMissing {
            items.append(HomeAttentionItem(kind: .missingAITool(title: "Summary tool needed")))
        } else if dictationMissing {
            items.append(HomeAttentionItem(kind: .missingAITool(title: "Dictation polish needed")))
        }

        if openWordReviewCount > 0 {
            items.append(HomeAttentionItem(kind: .wordsToCheck(count: openWordReviewCount)))
        }

        if let remaining = keepAwakeRemaining?.trimmingCharacters(in: .whitespacesAndNewlines), !remaining.isEmpty {
            items.append(HomeAttentionItem(kind: .keepAwakeActive(remaining: remaining)))
        }

        if let readyUpdate {
            items.append(HomeAttentionItem(kind: .updateReady(
                version: readyUpdate.version,
                waitingForIdle: readyUpdate.isWaitingForIdle
            )))
        }

        return items
    }
}

enum HomeFormatting {
    static let imminentThreshold: TimeInterval = 15 * 60

    enum RecencyGroup: CaseIterable, Equatable {
        case today
        case yesterday
        case thisWeek
        case earlier

        var title: String {
            switch self {
            case .today: return "Today"
            case .yesterday: return "Yesterday"
            case .thisWeek: return "This week"
            case .earlier: return "Earlier"
            }
        }
    }

    static func headerDate(_ date: Date, calendar: Calendar, locale: Locale = .current) -> String {
        date.formatted(
            Date.FormatStyle(date: .omitted, time: .omitted, locale: locale, calendar: calendar, timeZone: calendar.timeZone)
                .weekday(.wide).month(.wide).day()
        )
    }

    static func shortDate(_ date: Date, calendar: Calendar, locale: Locale = .current) -> String {
        date.formatted(
            Date.FormatStyle(date: .omitted, time: .omitted, locale: locale, calendar: calendar, timeZone: calendar.timeZone)
                .month(.abbreviated).day()
        )
    }

    static func weekdayShortDate(_ date: Date, calendar: Calendar, locale: Locale = .current) -> String {
        date.formatted(
            Date.FormatStyle(date: .omitted, time: .omitted, locale: locale, calendar: calendar, timeZone: calendar.timeZone)
                .weekday(.abbreviated).month(.abbreviated).day()
        )
    }

    static func clockTime(_ date: Date, calendar: Calendar) -> String {
        let components = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", components.hour ?? 0, components.minute ?? 0)
    }

    static func timeRange(start: Date, end: Date, calendar: Calendar) -> String {
        "\(clockTime(start, calendar: calendar)) – \(clockTime(end, calendar: calendar))"
    }

    static func relativeCountdown(until start: Date, now: Date) -> String? {
        let remaining = start.timeIntervalSince(now)
        guard remaining > 0 else { return nil }
        let totalMinutes = max(1, Int((remaining / 60).rounded(.up)))
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours == 0 {
            return "in \(minutes)m"
        }
        if minutes == 0 {
            return "in \(hours)h"
        }
        return "in \(hours)h \(minutes)m"
    }

    static func isImminent(_ occurrence: CalendarOccurrence, now: Date) -> Bool {
        occurrence.start <= now.addingTimeInterval(imminentThreshold)
    }

    static func recencyGroup(for date: Date?, now: Date, calendar: Calendar) -> RecencyGroup {
        guard let date else { return .earlier }
        let todayStart = calendar.startOfDay(for: now)
        if date >= todayStart {
            return .today
        }
        if let yesterdayStart = calendar.date(byAdding: .day, value: -1, to: todayStart),
           date >= yesterdayStart {
            return .yesterday
        }
        if let weekStart = calendar.date(byAdding: .day, value: -7, to: todayStart),
           date >= weekStart {
            return .thisWeek
        }
        return .earlier
    }

    static func recentMeetingTime(_ date: Date?, now: Date, calendar: Calendar, locale: Locale = .current) -> String {
        guard let date else { return "" }
        let time = clockTime(date, calendar: calendar)
        switch recencyGroup(for: date, now: now, calendar: calendar) {
        case .today:
            return time
        case .yesterday:
            return "Yesterday · \(time)"
        case .thisWeek:
            let weekday = date.formatted(
                Date.FormatStyle(date: .omitted, time: .omitted, locale: locale, calendar: calendar, timeZone: calendar.timeZone)
                    .weekday(.abbreviated)
            )
            return "\(weekday) · \(time)"
        case .earlier:
            return "\(shortDate(date, calendar: calendar, locale: locale)) · \(time)"
        }
    }

    static func eventMetadata(_ occurrence: CalendarOccurrence,
                              calendar: Calendar? = nil,
                              hasPrepNotes: Bool = false) -> String {
        var parts: [String] = []
        if let calendar {
            parts.append(timeRange(start: occurrence.start, end: occurrence.end, calendar: calendar))
        }
        if occurrence.videoLink { parts.append("Video link") }
        if occurrence.seriesID != nil { parts.append("Recurring") }
        if hasPrepNotes { parts.append("Prep notes") }
        return parts.joined(separator: " · ")
    }

    static func collapsedSingleLine(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
    }
}
