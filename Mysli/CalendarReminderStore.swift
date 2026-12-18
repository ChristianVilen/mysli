import Foundation

final class CalendarReminderStore {
    private struct Receipt: Codable, Equatable {
        let id: CalendarOccurrence.ID
        let end: Date
    }

    static let legacyKey = "calendarRecordingReminderReceipts"
    private static let maxReceipts = 2_048
    private static let maxBytes = 2_000_000
    private static let retentionSeconds: TimeInterval = 7 * 86_400

    static var defaultFileURL: URL {
        URL.applicationSupportDirectory
            .appendingPathComponent(Bundle.main.appName, isDirectory: true)
            .appendingPathComponent("calendar-reminder-receipts.json")
    }

    private let fileURL: URL
    private let legacyDefaults: UserDefaults?
    private var cached: [Receipt]?

    init(fileURL: URL = CalendarReminderStore.defaultFileURL, legacyDefaults: UserDefaults? = nil) {
        self.fileURL = fileURL
        self.legacyDefaults = legacyDefaults
    }

    convenience init(defaults: UserDefaults, fileURL: URL = CalendarReminderStore.defaultFileURL) {
        self.init(fileURL: fileURL, legacyDefaults: defaults)
    }

    func consumed(at now: Date) -> Set<CalendarOccurrence.ID> {
        Set(activeReceipts(from: storedReceipts(), at: now).map(\.id))
    }

    func consume(_ occurrences: [CalendarOccurrence], at now: Date) {
        guard !occurrences.isEmpty else { return }
        let existing = storedReceipts()
        var ends: [CalendarOccurrence.ID: Date] = [:]
        for receipt in activeReceipts(from: existing, at: now) {
            ends[receipt.id] = receipt.end
        }
        for occurrence in occurrences {
            ends[occurrence.id] = occurrence.end
        }
        var values = ends.map { Receipt(id: $0.key, end: $0.value) }
        values.sort { left, right in
            if left.end == right.end { return left.id < right.id }
            return left.end > right.end
        }
        let pruned = Array(values.prefix(Self.maxReceipts))
        let fileExists = FileManager.default.fileExists(atPath: fileURL.path)
        if fileExists && pruned == existing { return }
        if !fileExists && pruned.isEmpty { return }
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(pruned)
            try data.write(to: fileURL, options: .atomic)
            cached = pruned
        } catch {
            Log.meeting.error("Could not save calendar reminder receipts (code \((error as NSError).code)): \(error.localizedDescription)")
        }
    }

    private func storedReceipts() -> [Receipt] {
        if let cached { return cached }
        let loaded: [Receipt]
        if FileManager.default.fileExists(atPath: fileURL.path) {
            if let data = try? Data(contentsOf: fileURL), data.count <= Self.maxBytes,
               let values = try? JSONDecoder().decode([Receipt].self, from: data) {
                loaded = values
            } else {
                loaded = []
            }
        } else if let data = legacyDefaults?.data(forKey: Self.legacyKey), data.count <= Self.maxBytes,
                  let values = try? JSONDecoder().decode([Receipt].self, from: data) {
            loaded = values
        } else {
            loaded = []
        }
        cached = loaded
        return loaded
    }

    private func activeReceipts(from receipts: [Receipt], at now: Date) -> [Receipt] {
        receipts.filter { $0.end.addingTimeInterval(Self.retentionSeconds) > now }
    }
}
