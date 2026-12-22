import Foundation

/// Never writes on init, launch, or read. Only writes atomically on save, clear, or consume;
/// drafts whose `eventEnd + expirationInterval <= now` are ignored on read and pruned on write.
@MainActor
final class MeetingPrepNotesStore {
    static let fileName = "meeting-prep.json"
    static let expirationInterval: TimeInterval = 7 * 86_400
    static let maxDraftBytes = 32_768
    private static let schemaVersion = 1
    private static let maxDrafts = 256
    private static let maxBytes = 2_000_000

    static var defaultFileURL: URL {
        URL.applicationSupportDirectory
            .appendingPathComponent(Bundle.main.appName, isDirectory: true)
            .appendingPathComponent(fileName)
    }

    private struct Draft: Codable, Equatable, Sendable {
        let id: CalendarOccurrence.ID
        let text: String
        let eventEnd: Date
        let updatedAt: Date
    }

    private struct StoredDocument: Codable, Equatable, Sendable {
        var version: Int = MeetingPrepNotesStore.schemaVersion
        var drafts: [Draft]
    }

    let url: URL
    private let now: () -> Date
    private var loaded = false
    /// The file holds something that this version cannot read, so the next write moves it aside first.
    private var fileIsUnreadable = false
    private var drafts: [CalendarOccurrence.ID: Draft] = [:]

    init(url: URL = MeetingPrepNotesStore.defaultFileURL,
         now: @escaping () -> Date = Date.init) {
        self.url = url
        self.now = now
    }

    func notes(for id: CalendarOccurrence.ID) -> String {
        let currentNow = now()
        loadIfNeeded()
        guard let draft = drafts[id], Self.isActive(draft, at: currentNow) else {
            return ""
        }
        return draft.text
    }

    func hasNotes(for id: CalendarOccurrence.ID) -> Bool {
        !notes(for: id).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Empty or whitespace-only `text` removes the stored draft for `event`.
    func save(_ text: String, for event: CalendarOccurrence) {
        let stripped = text.replacingOccurrences(of: "\0", with: "")
        let isEmpty = stripped.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let currentNow = now()

        loadIfNeeded()
        let hadEntry = drafts[event.id] != nil
        let beforePruneCount = drafts.count
        pruneExpired(at: currentNow)
        let prunedAny = drafts.count != beforePruneCount

        if isEmpty {
            drafts.removeValue(forKey: event.id)
            guard hadEntry || prunedAny else { return }
        } else {
            let bounded = KnowledgeBaseContextProvider.truncateUTF8(stripped, maxBytes: Self.maxDraftBytes)
            drafts[event.id] = Draft(
                id: event.id,
                text: bounded,
                eventEnd: event.end,
                updatedAt: currentNow
            )
        }
        evictOverflow()
        persist()
    }

    /// Removes the draft for `id` if present. Does not touch disk when `id` has no stored draft.
    func clearNotes(for id: CalendarOccurrence.ID) {
        loadIfNeeded()
        guard drafts.removeValue(forKey: id) != nil else { return }
        pruneExpired(at: now())
        persist()
    }

    /// Returns the trimmed non-empty draft for `id` if present and active, removing it from the store.
    /// Does not touch disk when `id` has no stored draft.
    func consumeNotes(for id: CalendarOccurrence.ID) -> String? {
        let currentNow = now()
        loadIfNeeded()
        guard let removed = drafts.removeValue(forKey: id) else {
            return nil
        }
        pruneExpired(at: currentNow)
        persist()
        guard Self.isActive(removed, at: currentNow) else {
            return nil
        }
        let trimmed = removed.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func isActive(_ draft: Draft, at now: Date) -> Bool {
        draft.eventEnd.addingTimeInterval(expirationInterval) > now
    }

    private func pruneExpired(at now: Date) {
        drafts = drafts.filter { Self.isActive($0.value, at: now) }
    }

    private func evictOverflow() {
        guard drafts.count > Self.maxDrafts else { return }
        let kept = sortedDrafts().prefix(Self.maxDrafts)
        drafts = Dictionary(uniqueKeysWithValues: kept.map { ($0.id, $0) })
    }

    private func sortedDrafts() -> [Draft] {
        drafts.values.sorted { lhs, rhs in
            if lhs.eventEnd != rhs.eventEnd { return lhs.eventEnd > rhs.eventEnd }
            return lhs.id < rhs.id
        }
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        let outcome = RegularTextFile.read(url, maxBytes: Self.maxBytes)
        guard outcome != .missing else { return }
        guard case .loaded(let raw) = outcome,
              let document = try? JSONDecoder().decode(StoredDocument.self, from: Data(raw.utf8)),
              document.version == Self.schemaVersion else {
            fileIsUnreadable = true
            Log.meeting.error("Could not read the meeting prep notes file.")
            return
        }
        var map: [CalendarOccurrence.ID: Draft] = [:]
        map.reserveCapacity(document.drafts.count)
        for draft in document.drafts {
            map[draft.id] = draft
        }
        drafts = map
    }

    private func persist() {
        let fileExists = FileManager.default.fileExists(atPath: url.path)
        if !fileExists && drafts.isEmpty { return }

        let sorted = sortedDrafts()
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try moveUnreadableFileAside()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(StoredDocument(version: Self.schemaVersion, drafts: sorted))
            try data.write(to: url, options: .atomic)
        } catch {
            Log.meeting.error("Could not save meeting prep notes: \(ErrorTag(error), privacy: .public)")
        }
    }

    private func moveUnreadableFileAside() throws {
        guard fileIsUnreadable else { return }
        if FileManager.default.fileExists(atPath: url.path) {
            let name = "\(url.deletingPathExtension().lastPathComponent)-unreadable-\(UUID().uuidString).json"
            try FileManager.default.moveItem(at: url, to: url.deletingLastPathComponent().appendingPathComponent(name))
        }
        fileIsUnreadable = false
    }
}
