import Foundation

struct LauncherFileKindFilter: Equatable, Sendable {
    let extensions: Set<String>
    let matchFolders: Bool

    init(extensions: Set<String> = [], matchFolders: Bool = false) {
        self.extensions = extensions
        self.matchFolders = matchFolders
    }
}

struct LauncherFileDateRange: Equatable, Sendable {
    let start: Date
    let end: Date
}

struct LauncherParsedFileQuery: Equatable, Sendable {
    let kind: LauncherFileKindFilter?
    let modifiedRange: LauncherFileDateRange?
    let keywords: [String]
}

struct LauncherFileSearchQuery: Equatable, Sendable {
    let raw: String
    let parsed: LauncherParsedFileQuery?

    static func literal(_ raw: String) -> Self {
        Self(raw: raw, parsed: nil)
    }
}

/// Pure offline rule parser that extracts English kind words, relative modification-date phrases,
/// and remaining name keywords from a Launcher file query. Returns `nil` when no kind or date
/// filter is found so plain queries keep their exact existing behavior.
struct LauncherFileQueryParser: Sendable {
    private enum DatePhrase {
        case today
        case yesterday
        case thisWeek
        case lastWeek
        case thisMonth
        case lastMonth
    }

    private enum KindMatch {
        case extensions(Set<String>)
        case folder
    }

    private static let pdfExtensions: Set<String> = ["pdf"]
    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "heic", "heif", "webp", "gif", "tiff", "tif",
        "bmp", "svg", "avif", "icns", "ico", "raw", "dng", "cr2", "nef", "arw",
    ]
    private static let documentExtensions: Set<String> = [
        "pdf", "doc", "docx", "pages", "rtf", "rtfd", "txt", "md", "markdown", "odt", "epub",
    ]
    private static let spreadsheetExtensions: Set<String> = [
        "xls", "xlsx", "xlsm", "numbers", "csv", "tsv", "ods",
    ]
    private static let presentationExtensions: Set<String> = [
        "ppt", "pptx", "key", "odp",
    ]
    private static let videoExtensions: Set<String> = [
        "mp4", "mov", "m4v", "mkv", "avi", "webm", "wmv", "flv", "mpeg", "mpg",
    ]
    private static let audioExtensions: Set<String> = [
        "mp3", "m4a", "wav", "aac", "flac", "ogg", "opus", "aiff", "aif", "wma", "caf",
    ]
    private static let archiveExtensions: Set<String> = [
        "zip", "tar", "gz", "tgz", "bz2", "xz", "7z", "rar", "dmg", "zst",
    ]

    private static let fillerWords: Set<String> = [
        "a", "an", "the", "from", "about", "in", "of", "on", "for",
        "with", "by", "at", "to", "my", "file", "files", "modified", "edited", "updated",
    ]

    let now: @Sendable () -> Date
    let calendar: Calendar

    init(now: @escaping @Sendable () -> Date, calendar: Calendar) {
        self.now = now
        self.calendar = calendar
    }

    func parse(_ rawQuery: String) -> LauncherParsedFileQuery? {
        Self.parse(rawQuery, now: now, calendar: calendar)
    }

    static func parse(
        _ rawQuery: String,
        now: () -> Date,
        calendar: Calendar
    ) -> LauncherParsedFileQuery? {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("/"), !trimmed.hasPrefix("~") else { return nil }

        let tokens = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)

        var extensions: Set<String> = []
        var matchFolders = false
        var datePhrase: DatePhrase?
        var remaining: [String] = []

        var i = 0
        while i < tokens.count {
            let lower = tokens[i].lowercased()

            if datePhrase == nil, i + 1 < tokens.count {
                let nextLower = tokens[i + 1].lowercased()
                if let twoWord = Self.twoWordDatePhrase(lower, nextLower) {
                    datePhrase = twoWord
                    i += 2
                    continue
                }
            }

            if datePhrase == nil, let oneWord = Self.oneWordDatePhrase(lower) {
                datePhrase = oneWord
                i += 1
                continue
            }

            if let kindMatch = Self.kindMatch(for: lower) {
                switch kindMatch {
                case .extensions(let exts):
                    extensions.formUnion(exts)
                case .folder:
                    matchFolders = true
                }
                i += 1
                continue
            }

            remaining.append(tokens[i])
            i += 1
        }

        let kind: LauncherFileKindFilter? = (extensions.isEmpty && !matchFolders)
            ? nil
            : LauncherFileKindFilter(extensions: extensions, matchFolders: matchFolders)
        let modifiedRange = datePhrase.flatMap { Self.dateRange(for: $0, now: now, calendar: calendar) }

        guard kind != nil || modifiedRange != nil else { return nil }

        let keywords = remaining.filter { !Self.fillerWords.contains($0.lowercased()) }
        return LauncherParsedFileQuery(kind: kind, modifiedRange: modifiedRange, keywords: keywords)
    }

    private static func twoWordDatePhrase(_ first: String, _ second: String) -> DatePhrase? {
        switch (first, second) {
        case ("this", "week"): .thisWeek
        case ("last", "week"): .lastWeek
        case ("this", "month"): .thisMonth
        case ("last", "month"): .lastMonth
        default: nil
        }
    }

    private static func oneWordDatePhrase(_ word: String) -> DatePhrase? {
        switch word {
        case "today": .today
        case "yesterday": .yesterday
        default: nil
        }
    }

    private static func kindMatch(for word: String) -> KindMatch? {
        switch word {
        case "pdf", "pdfs":
            return .extensions(pdfExtensions)
        case "image", "images", "photo", "photos", "picture", "pictures", "screenshot", "screenshots":
            return .extensions(imageExtensions)
        case "document", "documents":
            return .extensions(documentExtensions)
        case "spreadsheet", "spreadsheets":
            return .extensions(spreadsheetExtensions)
        case "presentation", "presentations", "slide", "slides":
            return .extensions(presentationExtensions)
        case "video", "videos", "movie", "movies":
            return .extensions(videoExtensions)
        case "audio":
            return .extensions(audioExtensions)
        case "archive", "archives":
            return .extensions(archiveExtensions)
        case "folder", "folders", "directory", "directories":
            return .folder
        default:
            return nil
        }
    }

    private static func startOfWeek(containing dayStart: Date, calendar: Calendar) -> Date? {
        let weekday = calendar.component(.weekday, from: dayStart)
        let daysSinceStart = (weekday - calendar.firstWeekday + 7) % 7
        return calendar.date(byAdding: .day, value: -daysSinceStart, to: dayStart)
    }

    private static func dateRange(
        for phrase: DatePhrase,
        now: () -> Date,
        calendar: Calendar
    ) -> LauncherFileDateRange? {
        let reference = now()
        let todayStart = calendar.startOfDay(for: reference)

        switch phrase {
        case .today:
            guard let end = calendar.date(byAdding: .day, value: 1, to: todayStart) else { return nil }
            return LauncherFileDateRange(start: todayStart, end: end)
        case .yesterday:
            guard let start = calendar.date(byAdding: .day, value: -1, to: todayStart) else { return nil }
            return LauncherFileDateRange(start: start, end: todayStart)
        case .thisWeek:
            guard let weekStart = startOfWeek(containing: todayStart, calendar: calendar),
                  let weekEnd = calendar.date(byAdding: .day, value: 7, to: weekStart) else { return nil }
            return LauncherFileDateRange(start: weekStart, end: weekEnd)
        case .lastWeek:
            guard let thisWeekStart = startOfWeek(containing: todayStart, calendar: calendar),
                  let lastWeekStart = calendar.date(byAdding: .day, value: -7, to: thisWeekStart) else { return nil }
            return LauncherFileDateRange(start: lastWeekStart, end: thisWeekStart)
        case .thisMonth:
            guard let interval = calendar.dateInterval(of: .month, for: reference) else { return nil }
            return LauncherFileDateRange(start: interval.start, end: interval.end)
        case .lastMonth:
            guard let thisMonth = calendar.dateInterval(of: .month, for: reference),
                  let start = calendar.date(byAdding: .month, value: -1, to: thisMonth.start) else { return nil }
            return LauncherFileDateRange(start: start, end: thisMonth.start)
        }
    }
}
