import Foundation

/// One open action item carried over from the previous meeting in a recurring series.
struct CarriedOverActionItem: Equatable, Sendable {
    enum Status: String, Equatable, Sendable {
        case done = "Done"
        case stillOpen = "Still open"
        case notMentioned = "Not mentioned"

        var carriesForward: Bool {
            switch self {
            case .done: false
            case .stillOpen, .notMentioned: true
            }
        }
    }

    static let sectionHeading = "Previous action items"
    static let statusSeparator = " — "

    let owner: String?
    let task: String
}

/// One action item parsed from a meeting's `summary.md`.
struct MeetingActionItem: Equatable, Hashable, Sendable {
    let meeting: MeetingFolder
    let meetingTitle: String
    let meetingStart: Date?
    /// Stable content-based key within `meeting` (SHA-256 of normalized owner, task, and duplicate index).
    let key: String
    /// Plain owner name with inline markdown removed, or nil when no owner was parsed.
    let owner: String?
    /// Plain task text with inline markdown removed.
    let task: String
    /// Completion state as written in `summary.md`.
    let summaryDone: Bool
    /// Effective completion state after applying any local override from `action-items.json`.
    var isDone: Bool
}

/// Action items belonging to one meeting, in the order they appear in `summary.md`.
struct MeetingActionItemGroup: Equatable, Sendable {
    let meeting: MeetingFolder
    let title: String
    let start: Date?
    var items: [MeetingActionItem]
}

enum MeetingActionItemTimeframe: CaseIterable, Equatable, Sendable {
    case last7Days
    case last30Days
    case last90Days
    case allTime

    var title: String {
        switch self {
        case .last7Days: "Last 7 days"
        case .last30Days: "Last 30 days"
        case .last90Days: "Last 90 days"
        case .allTime: "All time"
        }
    }

    var days: Int? {
        switch self {
        case .last7Days: 7
        case .last30Days: 30
        case .last90Days: 90
        case .allTime: nil
        }
    }
}

enum MeetingActionItemOwnerFilter: Equatable, Hashable, Sendable {
    case all
    case owner(String)
    case unassigned
}

enum MeetingActionItemStatusFilter: CaseIterable, Equatable, Sendable {
    case all
    case open
    case done

    var title: String {
        switch self {
        case .all: "All items"
        case .open: "Open"
        case .done: "Completed"
        }
    }
}

struct MeetingActionItemFilter: Equatable, Sendable {
    var timeframe: MeetingActionItemTimeframe = .last30Days
    var owner: MeetingActionItemOwnerFilter = .all
    var status: MeetingActionItemStatusFilter = .all
    var query: String = ""
}

/// Lightweight per-meeting completion overrides stored in `action-items.json` beside `summary.md`.
/// Never changes `MeetingStage`, never conflicts with Update Summary, and is written only when the user toggles an item.
enum MeetingActionItemStateStore {
    static let fileName = "action-items.json"
    private static let maxBytes = 65_536

    /// Files from before `tasks` and `seen` do not have them. Their overrides match only by key.
    private struct StoredState: Codable, Equatable {
        struct Task: Codable, Equatable {
            var owner: String?
            var task: String
        }

        var version: Int = 1
        var completed: [String: Bool] = [:]
        /// The words of each key in `completed`, to find the same task in a summary that words it differently.
        var tasks: [String: Task]?
        /// Every item of the summary at the last toggle. The user saw these next to the toggled items,
        /// so none of them is a new wording of one.
        var seen: Set<String>?
    }

    static func fileURL(for meeting: MeetingFolder) -> URL {
        meeting.url.appendingPathComponent(fileName)
    }

    /// Reads local completion overrides for `meeting`. Missing or invalid files return an empty map without writing.
    /// The keys are those of the current summary, also for a task that it words a little differently.
    static func readOverrides(for meeting: MeetingFolder, log: Log = Log.meeting) -> [String: Bool] {
        let state = readState(for: meeting, log: log)
        guard state.tasks?.isEmpty == false else { return state.completed }
        return moved(state, to: currentItems(of: meeting)).completed
    }

    private static func currentItems(of meeting: MeetingFolder) -> [MeetingActionItem] {
        guard let markdown = try? meeting.read(.summary) else { return [] }
        return MeetingActionItems.parse(markdown: markdown, meeting: meeting, meetingTitle: "", meetingStart: nil)
    }

    /// Gives each override whose task is not in `items` the key of the one new item that is the same
    /// task in other words. An override without a sure match stays as it is.
    private static func moved(_ state: StoredState, to items: [MeetingActionItem]) -> StoredState {
        guard let tasks = state.tasks else { return state }
        let currentKeys = Set(items.map(\.key))
        let newItems = items.filter { state.completed[$0.key] == nil && state.seen?.contains($0.key) != true }
        var matches: [String: [String]] = [:]
        for (oldKey, old) in tasks where state.completed[oldKey] != nil && !currentKeys.contains(oldKey) {
            let same = newItems.filter {
                MeetingActionItems.isSameTask(owner: old.owner, task: old.task, as: $0)
            }
            if same.count == 1 { matches[same[0].key, default: []].append(oldKey) }
        }
        var result = state
        for item in newItems {
            guard let oldKeys = matches[item.key], oldKeys.count == 1 else { continue }
            result.completed[item.key] = result.completed.removeValue(forKey: oldKeys[0])
            result.tasks?[oldKeys[0]] = nil
            result.tasks?[item.key] = .init(owner: item.owner, task: item.task)
        }
        return result
    }

    private static func readState(for meeting: MeetingFolder, log: Log) -> StoredState {
        let url = fileURL(for: meeting)
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile, POSIXError.ENOENT {
            return StoredState()
        } catch {
            log.error("Could not open action item state: \(ErrorTag(error), privacy: .public)")
            return StoredState()
        }
        defer { try? handle.close() }
        do {
            guard let data = try handle.read(upToCount: maxBytes + 1), data.count <= maxBytes else {
                log.error("Action item state exceeded size limit")
                return StoredState()
            }
            let decoded = try JSONDecoder().decode(StoredState.self, from: data)
            guard decoded.version == 1 else { return StoredState() }
            return decoded
        } catch {
            log.error("Could not decode action item state: \(ErrorTag(error), privacy: .public)")
            return StoredState()
        }
    }

    /// Persists a user toggle for `item` atomically. Removes the override when it matches `summary.md`,
    /// and deletes the sidecar file when no overrides remain.
    @discardableResult
    static func setDone(_ done: Bool, for item: MeetingActionItem) throws -> [String: Bool] {
        let items = currentItems(of: item.meeting)
        var state = moved(readState(for: item.meeting, log: .meeting), to: items)
        var tasks = state.tasks ?? [:]
        if done == item.summaryDone {
            state.completed[item.key] = nil
            tasks[item.key] = nil
        } else {
            state.completed[item.key] = done
            tasks[item.key] = .init(owner: item.owner, task: item.task)
        }
        state.tasks = tasks
        state.seen = Set(items.map(\.key))
        let url = fileURL(for: item.meeting)
        if state.completed.isEmpty {
            do {
                try FileManager.default.removeItem(at: url)
            } catch CocoaError.fileNoSuchFile {
                // Already absent.
            }
            return [:]
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var data = try encoder.encode(state)
        if data.count > maxBytes {
            // A file over the limit is not read again, and every tick would be lost.
            data = try encoder.encode(StoredState(completed: state.completed))
        }
        try data.write(to: url, options: .atomic)
        return state.completed
    }
}

/// Strictly local parsing, aggregation, and filtering of action items across meeting summaries.
enum MeetingActionItems {
    private static let compareOptions: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]

    static func itemKey(owner: String?, task: String, occurrence: Int) -> String {
        let base = "\(normalizeForKey(owner ?? ""))\n\(normalizeForKey(task))"
        return itemKey(normalizedBase: base, occurrence: occurrence)
    }

    private static func itemKey(normalizedBase: String, occurrence: Int) -> String {
        let payload = occurrence == 0 ? normalizedBase : "\(normalizedBase)\n#\(occurrence)"
        return ContentHash.of(utf8: payload)
    }

    static let maximumSummaryBytes = 128 * 1024

    /// Words that can be added or left out without a change of the task.
    private static let fillerWords: Set<String> = ["a", "an", "the", "to", "of", "for", "on", "in", "at"]
    /// Words that make it a different task when only one of the two texts has them.
    private static let decidingWords: Set<String> = [
        "not", "no", "never", "without", "dont", "doesnt", "wont", "cant", "cannot", "shouldnt", "stop", "cancel",
        "and", "or", "also", "again", "instead", "next", "another", "one", "two", "three", "first", "second", "third",
        "nicht", "kein", "keine", "und", "inte", "ej", "och", "ei", "ala", "ja", "ne", "pas", "et", "y",
    ]

    /// Strict on purpose, because a wrong match ticks a task that nobody did: the same owner, and one
    /// text has all the words of the other plus at most half as many more. A changed word never matches.
    fileprivate static func isSameTask(owner: String?, task: String, as item: MeetingActionItem) -> Bool {
        guard normalizeForKey(owner ?? "") == normalizeForKey(item.owner ?? "") else { return false }
        let old = comparableWords(task)
        let new = comparableWords(item.task)
        let (shorter, longer) = old.stems.count <= new.stems.count ? (old.stems, new.stems) : (new.stems, old.stems)
        return old.deciding == new.deciding && shorter.count >= 3 && shorter.isSubset(of: longer)
            && longer.count * 2 <= shorter.count * 3
    }

    private static func comparableWords(_ task: String) -> (stems: Set<String>, deciding: [String]) {
        let words = normalizeForKey(task).lowercased()
            .replacing(/['’]/, with: "")
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
            .filter { !fillerWords.contains($0) }
        let deciding = words.filter { decidingWords.contains($0) || $0.contains(where: \.isNumber) }
        return (Set(words.map(stem)), deciding.sorted())
    }

    /// "Update", "updated", and "updating" give the same stem.
    private static func stem(_ word: String) -> String {
        for ending in ["ing", "ed", "es", "s", "e"] where word.hasSuffix(ending) && word.count >= ending.count + 3 {
            return String(word.dropLast(ending.count))
        }
        return word
    }

    /// Reads open action items from `meeting`'s `summary.md`: open checkboxes (with `action-items.json`
    /// overrides applied) plus "Still open" / "Not mentioned" lines in `## Previous action items`, deduplicated.
    static func openItems(in meeting: MeetingFolder) -> [CarriedOverActionItem] {
        guard case .loaded(let markdown) = RegularTextFile.read(meeting.url(for: .summary),
                                                                maxBytes: maximumSummaryBytes),
              !markdown.utf8.contains(0) else { return [] }
        let overrides = MeetingActionItemStateStore.readOverrides(for: meeting)
        let blocks = SummaryPage(markdown: markdown).blocks
        let checklistItems = parse(blocks: blocks, meeting: meeting, meetingTitle: "",
                                   meetingStart: nil, overrides: overrides)
        var seenKeys = Set(checklistItems.map { itemKey(owner: $0.owner, task: $0.task, occurrence: 0) })
        var result = checklistItems
            .filter { !$0.isDone }
            .map { CarriedOverActionItem(owner: $0.owner, task: $0.task) }
        for item in carriedStatusItems(in: blocks) {
            let key = itemKey(owner: item.owner, task: item.task, occurrence: 0)
            if seenKeys.insert(key).inserted {
                result.append(item)
            }
        }
        return result
    }

    /// Parses all checklist action items from `summary.md` markdown and applies any local overrides.
    static func parse(markdown: String, meeting: MeetingFolder, meetingTitle: String, meetingStart: Date?,
                      overrides: [String: Bool] = [:]) -> [MeetingActionItem] {
        parse(blocks: SummaryPage(markdown: markdown).blocks, meeting: meeting, meetingTitle: meetingTitle,
              meetingStart: meetingStart, overrides: overrides)
    }

    private static func parse(blocks: [SummaryPage.Block], meeting: MeetingFolder, meetingTitle: String,
                              meetingStart: Date?, overrides: [String: Bool]) -> [MeetingActionItem] {
        var occurrences: [String: Int] = [:]
        var items: [MeetingActionItem] = []
        for block in blocks {
            guard case .action(let done, let rawOwner, let rawTask) = block else { continue }
            guard let (owner, task) = cleanOwnerAndTask(owner: rawOwner, task: rawTask) else { continue }
            let signature = "\(normalizePlainText(owner ?? ""))\n\(normalizePlainText(task))"
            let occurrence = occurrences[signature, default: 0]
            occurrences[signature] = occurrence + 1
            let key = itemKey(normalizedBase: signature, occurrence: occurrence)
            let effectiveDone = overrides[key] ?? done
            items.append(MeetingActionItem(
                meeting: meeting,
                meetingTitle: meetingTitle,
                meetingStart: meetingStart,
                key: key,
                owner: owner,
                task: task,
                summaryDone: done,
                isDone: effectiveDone
            ))
        }
        return items
    }

    private static func carriedStatusItems(in blocks: [SummaryPage.Block]) -> [CarriedOverActionItem] {
        let targetHeading = CarriedOverActionItem.sectionHeading.lowercased()
        var inPreviousSection = false
        var items: [CarriedOverActionItem] = []
        for block in blocks {
            switch block {
            case .heading(let title):
                let normalized = SummaryPage.stripInlineMarkdown(title)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                inPreviousSection = normalized == targetHeading
            case .bullet(let text, level: 0) where inPreviousSection:
                if let item = parseCarriedStatusLine(text) {
                    items.append(item)
                }
            case .paragraph, .bullet, .action:
                break
            }
        }
        return items
    }

    private static func parseCarriedStatusLine(_ text: String) -> CarriedOverActionItem? {
        guard text.prefixMatch(of: /\d{1,9}[.)][ \t]+/) == nil,
              let separator = text.range(of: CarriedOverActionItem.statusSeparator, options: .backwards) else {
            return nil
        }
        let rawStatus = SummaryPage.stripInlineMarkdown(String(text[separator.upperBound...]))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let status = CarriedOverActionItem.Status(rawValue: rawStatus), status.carriesForward else {
            return nil
        }
        let body = String(text[..<separator.lowerBound]).trimmingCharacters(in: .whitespaces)
        let parsed = SummaryPage.parseOwnerAndTask(body)
        guard let (owner, task) = cleanOwnerAndTask(owner: parsed.owner, task: parsed.task) else { return nil }
        return CarriedOverActionItem(owner: owner, task: task)
    }

    private static func cleanOwnerAndTask(owner rawOwner: String?, task rawTask: String) -> (owner: String?, task: String)? {
        let cleanOwner = rawOwner.map(SummaryPage.stripInlineMarkdown)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let owner = (cleanOwner?.isEmpty == false) ? cleanOwner : nil
        let task = SummaryPage.stripInlineMarkdown(rawTask).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !task.isEmpty else { return nil }
        return (owner, task)
    }

    /// Returns `blocks` with any saved `action-items.json` completion overrides applied to `.action` blocks.
    static func applyingOverrides(_ overrides: [String: Bool], to blocks: [SummaryPage.Block]) -> [SummaryPage.Block] {
        guard !overrides.isEmpty else { return blocks }
        var occurrences: [String: Int] = [:]
        return blocks.map { block in
            guard case .action(let done, let rawOwner, let rawTask) = block else { return block }
            let cleanOwner = rawOwner.map(SummaryPage.stripInlineMarkdown)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let owner = (cleanOwner?.isEmpty == false) ? cleanOwner : nil
            let task = SummaryPage.stripInlineMarkdown(rawTask).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !task.isEmpty else { return block }
            let signature = "\(normalizePlainText(owner ?? ""))\n\(normalizePlainText(task))"
            let occurrence = occurrences[signature, default: 0]
            occurrences[signature] = occurrence + 1
            let key = itemKey(normalizedBase: signature, occurrence: occurrence)
            guard let overridden = overrides[key], overridden != done else { return block }
            return .action(done: overridden, owner: rawOwner, task: rawTask)
        }
    }

    /// Reads action items off the main actor. Returns nil if cancelled.
    @concurrent
    static func read(from rows: [MeetingLibraryRow]) async -> [MeetingActionItemGroup]? {
        var groups: [MeetingActionItemGroup] = []
        var itemCount = 0
        for row in rows where row.state == .done {
            if Task.isCancelled { return nil }
            if let group = group(for: row) {
                groups.append(group)
                itemCount += group.items.count
            }
        }
        if Task.isCancelled { return nil }
        Log.meeting.info("Loaded \(itemCount) action items from \(groups.count) meetings")
        return groups
    }

    private static func group(for row: MeetingLibraryRow) -> MeetingActionItemGroup? {
        guard let markdown = try? row.meeting.read(.summary) else { return nil }
        let overrides = MeetingActionItemStateStore.readOverrides(for: row.meeting)
        let items = parse(markdown: markdown, meeting: row.meeting, meetingTitle: row.title,
                          meetingStart: row.start, overrides: overrides)
        guard !items.isEmpty else { return nil }
        return MeetingActionItemGroup(meeting: row.meeting, title: row.title, start: row.start, items: items)
    }

    /// Distinct owners across `groups`, with "Me" first, "Unclear" last, and others sorted case-insensitively.
    static func owners(in groups: [MeetingActionItemGroup]) -> (named: [String], hasUnassigned: Bool) {
        var seen: [String: String] = [:]
        var hasUnassigned = false
        for group in groups {
            for item in group.items {
                if let owner = item.owner {
                    let key = normalizeForKey(owner)
                    if seen[key] == nil { seen[key] = owner }
                } else {
                    hasUnassigned = true
                }
            }
        }
        let sorted = seen.values.sorted { lhs, rhs in
            let lRank = ownerSortRank(lhs)
            let rRank = ownerSortRank(rhs)
            if lRank != rRank { return lRank < rRank }
            let order = lhs.localizedCaseInsensitiveCompare(rhs)
            return order == .orderedSame ? lhs < rhs : order == .orderedAscending
        }
        return (sorted, hasUnassigned)
    }

    /// Filters `groups` by timeframe, owner, completion status, and search query.
    static func filter(_ groups: [MeetingActionItemGroup], by filter: MeetingActionItemFilter,
                       now: Date, calendar: Calendar) -> [MeetingActionItemGroup] {
        let cutoff: Date? = filter.timeframe.days.flatMap { days in
            calendar.date(byAdding: .day, value: -days, to: calendar.startOfDay(for: now))
        }
        let words = filter.query.split(whereSeparator: \.isWhitespace).map(String.init)
        return groups.compactMap { group in
            if let cutoff {
                guard let start = group.start, start >= cutoff else { return nil }
            }
            let matchingItems = group.items.filter { item in
                matchesStatus(item, filter.status)
                    && matchesOwner(item, filter.owner)
                    && matchesQuery(item, words: words)
            }
            guard !matchingItems.isEmpty else { return nil }
            return MeetingActionItemGroup(meeting: group.meeting, title: group.title, start: group.start, items: matchingItems)
        }
    }

    private static func matchesStatus(_ item: MeetingActionItem, _ status: MeetingActionItemStatusFilter) -> Bool {
        switch status {
        case .all: true
        case .open: !item.isDone
        case .done: item.isDone
        }
    }

    private static func matchesOwner(_ item: MeetingActionItem, _ ownerFilter: MeetingActionItemOwnerFilter) -> Bool {
        switch ownerFilter {
        case .all:
            return true
        case .unassigned:
            return item.owner == nil
        case .owner(let wanted):
            guard let owner = item.owner else { return false }
            return normalizeForKey(owner) == normalizeForKey(wanted)
        }
    }

    private static func matchesQuery(_ item: MeetingActionItem, words: [String]) -> Bool {
        guard !words.isEmpty else { return true }
        let haystack = [item.owner ?? "", item.task, item.meetingTitle].joined(separator: " ")
        return words.allSatisfy { word in
            haystack.range(of: word, options: compareOptions) != nil
        }
    }

    private static func ownerSortRank(_ owner: String) -> Int {
        switch normalizeForKey(owner) {
        case "me": return 0
        case "unclear": return 2
        default: return 1
        }
    }

    private static func normalizeForKey(_ text: String) -> String {
        normalizePlainText(SummaryPage.stripInlineMarkdown(text))
    }

    private static func normalizePlainText(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }
}
