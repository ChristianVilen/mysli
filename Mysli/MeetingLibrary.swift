import Foundation

/// One meeting in the list of the meeting viewer.
struct MeetingLibraryRow: Equatable {
    enum State: Equatable {
        case done
        case inProgress
        case failed
        case recording
    }

    let meeting: MeetingFolder
    let title: String
    /// The start of the meeting from the folder name, or nil for a folder with another name.
    let start: Date?
    let state: State
}

/// The rules of the meeting list: which meetings show, in which order and state, and what the
/// filter leaves. Only `load` and `read` touch the disk, so the sidebar only draws the result.
enum MeetingLibrary {
    /// The rows for these folders, newest first.
    static func rows(_ meetings: [(MeetingFolder, MeetingStage)], recording: MeetingFolder?,
                     titles: (MeetingFolder) -> String, calendar: Calendar) -> [MeetingLibraryRow] {
        meetings.map { meeting, stage in
            let name = MeetingFolder.StartName(meeting.name, calendar: calendar)
            let row = MeetingLibraryRow(meeting: meeting, title: titles(meeting), start: name?.start,
                                        state: meeting == recording ? .recording : MeetingLibraryRow.State(stage))
            return (row: row, name: name)
        }
        .sorted { lhs, rhs in
            switch (lhs.name, rhs.name) {
            case let (left?, right?):
                return left.start != right.start ? left.start > right.start : left.number > right.number
            case (.some, nil):
                return true
            case (nil, .some):
                return false
            case (nil, nil):
                let order = lhs.row.meeting.name.compare(rhs.row.meeting.name, options: [.numeric, .caseInsensitive])
                return order == .orderedSame ? lhs.row.meeting.name < rhs.row.meeting.name : order == .orderedAscending
            }
        }
        .map(\.row)
    }

    /// The rows of the meetings in `root`. It reads the disk, so call it off the main actor.
    static func load(from root: URL, recording: MeetingFolder?, calendar: Calendar) -> [MeetingLibraryRow] {
        rows(MeetingFolder.all(in: root), recording: recording, titles: \.title, calendar: calendar)
    }

    /// It throws when the folder exists but cannot be read.
    @concurrent
    static func read(from root: URL, recording: MeetingFolder?, calendar: Calendar) async throws -> [MeetingLibraryRow] {
        rows(try MeetingFolder.list(in: root), recording: recording, titles: \.title, calendar: calendar)
    }

    /// The rows that the filter text leaves, in their order.
    static func filter(_ rows: [MeetingLibraryRow], by text: String, now: Date, calendar: Calendar,
                       locale: Locale) -> [MeetingLibraryRow] {
        MeetingSearch.search(rows, by: text, cache: nil, now: now, calendar: calendar, locale: locale).map(\.row)
    }

    /// The date line that a row shows and that the filter matches.
    static func dateText(_ start: Date?, now: Date, calendar: Calendar, locale: Locale) -> String {
        guard let start else { return "" }
        let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        let day: String
        if calendar.isDate(start, inSameDayAs: now) {
            day = "Today"
        } else if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
                  calendar.isDate(start, inSameDayAs: yesterday) {
            day = "Yesterday"
        } else if calendar.isDate(start, equalTo: now, toGranularity: .year) {
            day = start.formatted(style.weekday(.abbreviated).day().month(.abbreviated))
        } else {
            day = start.formatted(style.weekday(.abbreviated).day().month(.abbreviated).year())
        }
        return "\(day), \(start.formatted(style.hour().minute()))"
    }
}

/// Shared reader and budget rules for finished `summary.md` collections used by background generation
/// and cross-meeting Ask. Reads only `meeting.json` and `summary.md`.
enum FinishedMeetingSummaries {
    static let maximumMeetings = 30
    static let maximumSummaryBytes = 128 * 1024

    static func usableSummary(in meeting: MeetingFolder, maxBytes: Int = maximumSummaryBytes) -> String? {
        guard case .loaded(let raw) = RegularTextFile.read(meeting.url(for: .summary), maxBytes: maxBytes) else {
            return nil
        }
        guard !raw.utf8.contains(0) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(SummaryDocument.noSpeechBody) else { return nil }
        return trimmed
    }

    static func heading(for row: MeetingLibraryRow, calendar: Calendar) -> String {
        guard let start = row.start else { return row.title }
        let components = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: start)
        let dateText = String(format: "%04d-%02d-%02d %02d:%02d",
                              components.year ?? 0, components.month ?? 0, components.day ?? 0,
                              components.hour ?? 0, components.minute ?? 0)
        return "\(dateText) · \(row.title)"
    }

    static func takeWithinLimits<Entry>(_ entries: [Entry],
                                        maxMeetings: Int = maximumMeetings,
                                        maxBytes: Int = maximumSummaryBytes,
                                        byteCount: (Entry) -> Int) -> [Entry] {
        var selected: [Entry] = []
        var usedBytes = 0
        for entry in entries {
            if selected.count >= maxMeetings { break }
            let bytes = byteCount(entry)
            guard bytes <= maxBytes, usedBytes + bytes <= maxBytes else { continue }
            usedBytes += bytes
            selected.append(entry)
        }
        return selected
    }
}

private extension MeetingLibraryRow.State {
    init(_ stage: MeetingStage) {
        switch stage {
        case .done: self = .done
        case .pending: self = .inProgress
        case .failed: self = .failed
        }
    }
}
