import Cocoa

/// The text of one menu row about a meeting. Every row that names a meeting gets its text here, so that a long
/// title never stretches the menu and a hidden title is nowhere in the row.
struct MeetingMenuText: Equatable {
    /// In points, for the whole row. With the default shortcuts, a row with more than about 248 points makes the
    /// menu wider than the Keep Awake row does (measured with `NSMenu.size` on macOS 27.3). macOS 26 adds 22 points
    /// more around the text, and its Keep Awake row is 5 points narrower (measured in the tests on GitHub).
    private static let widthLimit: CGFloat = if #available(macOS 27, *) { 245 } else { 218 }

    let shown: String
    /// The whole title, for the tooltip. Nil when the row names no meeting.
    let fullTitle: String?
    /// For VoiceOver. Nil when it says what the row shows.
    let spoken: String?

    /// Without a title, or with a hidden one, the row says only `neutral`.
    init(title: String?, isHidden: Bool, neutral: String, naming: (_ title: String) -> String) {
        guard let title, !isHidden else {
            shown = neutral
            fullTitle = nil
            spoken = nil
            return
        }
        // The digits of a running time have different widths. Without one width for all, the cut would move each second.
        let wordsAround = String(naming("").map { $0.isNumber ? "4" : $0 })
        shown = naming(Self.cut(title, toWidth: Self.widthLimit - Self.line(wordsAround).width))
        fullTitle = title
        spoken = naming(title)
    }

    private static func cut(_ title: String, toWidth width: CGFloat) -> String {
        let whole = line(title)
        guard whole.width > width else { return title }
        let room = max(0, width - line("…").width)
        let fitting = CTTypesetterSuggestClusterBreak(CTTypesetterCreateWithAttributedString(whole.text), 0, room)
        let end = title.utf16.index(title.startIndex, offsetBy: fitting)
        // The break can be inside a character that has more than one code point.
        let lastWhole = title.indices.last { $0 <= end } ?? title.startIndex
        return title[..<lastWhole] + "…"
    }

    private static func line(_ string: String) -> (text: NSAttributedString, width: CGFloat) {
        let text = NSAttributedString(string: string, attributes: [.font: NSFont.menuFont(ofSize: 0)])
        return (text, text.size().width)
    }

    @MainActor
    func show(in item: NSMenuItem) {
        item.title = shown
        item.toolTip = fullTitle
        item.setAccessibilityLabel(spoken)
    }
}

/// The calendar meeting that the idle menu offers to record, or says is later today.
struct NextMeeting: Equatable {
    private static let recordLead: TimeInterval = 60 * 60

    let occurrence: CalendarOccurrence
    /// The meeting runs now or starts within an hour.
    let canRecord: Bool
    /// "in 12 min" for a meeting to record, or the clock time of a later one.
    private let when: String

    init?(in upcoming: [CalendarOccurrence], now: Date, calendar: Calendar, locale: Locale) {
        let coming = upcoming.filter { $0.end > now }
        func distance(_ occurrence: CalendarOccurrence) -> TimeInterval { abs(occurrence.start.timeIntervalSince(now)) }
        if let near = coming.filter({ $0.start <= now.addingTimeInterval(Self.recordLead) })
            .min(by: { distance($0) < distance($1) }) {
            occurrence = near
            canRecord = true
            when = Self.relativeTime(to: near.start, now: now)
        } else if let later = coming.filter({ calendar.isDate($0.start, inSameDayAs: now) })
            .min(by: { $0.start < $1.start }) {
            occurrence = later
            canRecord = false
            when = later.start.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: locale,
                                                          calendar: calendar, timeZone: calendar.timeZone))
        } else {
            return nil
        }
    }

    func text(hidesTitle: Bool) -> MeetingMenuText {
        canRecord
            ? MeetingMenuText(title: occurrence.displayTitle, isHidden: hidesTitle,
                              neutral: "Record Next Meeting · \(when)") { "Record \($0) · \(when)" }
            : MeetingMenuText(title: occurrence.displayTitle, isHidden: hidesTitle,
                              neutral: "Next meeting at \(when)") { "Next: \($0) at \(when)" }
    }

    private static func relativeTime(to start: Date, now: Date) -> String {
        let seconds = start.timeIntervalSince(now)
        guard abs(seconds) >= 60 else { return "now" }
        return seconds > 0
            ? "in \(duration(minutes: Int((seconds / 60).rounded(.up))))"
            : "started \(duration(minutes: Int(-seconds / 60))) ago"
    }

    private static func duration(minutes: Int) -> String {
        let (hours, rest) = minutes.quotientAndRemainder(dividingBy: 60)
        if hours == 0 { return "\(rest) min" }
        return rest == 0 ? "\(hours) h" : "\(hours) h \(rest) min"
    }
}
