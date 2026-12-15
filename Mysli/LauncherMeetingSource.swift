import Foundation

/// Lightweight reader that exposes recent meeting titles to the launcher without reading
/// transcript or summary bodies. Every item is marked `allowInEmptySuggestions: false` so
/// screen sharing never reveals meeting titles before the user types.
struct LauncherMeetingSource: Sendable {
    typealias Loader = @Sendable (URL) -> [MeetingLibraryRow]

    private let loadRows: Loader
    private let limit: Int?
    private let now: @Sendable () -> Date
    private let calendar: Calendar
    private let locale: Locale

    init(
        loadRows: @escaping Loader = { LauncherMeetingSource.defaultLoader(root: $0) },
        limit: Int? = 50,
        now: @escaping @Sendable () -> Date = { Date() },
        calendar: Calendar = .current,
        locale: Locale = .current
    ) {
        self.loadRows = loadRows
        self.limit = limit
        self.now = now
        self.calendar = calendar
        self.locale = locale
    }

    /// Reads meeting folder metadata and display titles only (`MeetingLibrary.load` never reads
    /// `transcript.md`, `summary.md`, or `notes.md`).
    static func defaultLoader(root: URL) -> [MeetingLibraryRow] {
        MeetingLibrary.load(from: root, recording: nil, calendar: .current)
    }

    func items(in root: URL) -> [LauncherItem] {
        let rows = loadRows(root)
        let capped = limit.map { Array(rows.prefix(max(0, $0))) } ?? rows
        let currentNow = now()
        return capped.map { makeItem(from: $0, now: currentNow) }
    }

    @concurrent
    func loadItems(in root: URL) async -> [LauncherItem] {
        items(in: root)
    }

    private func makeItem(from row: MeetingLibraryRow, now: Date) -> LauncherItem {
        let dateText = MeetingLibrary.dateText(row.start, now: now, calendar: calendar, locale: locale)
        let subtitle: String
        switch (row.state, dateText.isEmpty) {
        case (.recording, false): subtitle = "Recording · \(dateText)"
        case (.recording, true): subtitle = "Recording"
        case (_, false): subtitle = "Meeting · \(dateText)"
        case (_, true): subtitle = "Meeting"
        }

        var aliases: [String] = []
        var seen: Set<String> = [row.title.lowercased()]
        for candidate in [row.meeting.name, dateText, "meeting"] where !candidate.isEmpty {
            let key = candidate.lowercased()
            if seen.insert(key).inserted {
                aliases.append(candidate)
            }
        }

        return LauncherItem(
            id: row.meeting.url.path,
            category: .meeting,
            title: row.title,
            subtitle: subtitle,
            searchAliases: aliases,
            iconPath: nil,
            symbolName: MysliTool.meetings.symbolName,
            isRunning: false,
            primaryAction: .openMeeting(folderURL: row.meeting.url),
            secondaryActions: [.revealInFinder, .copyPath],
            allowInEmptySuggestions: false
        )
    }
}
