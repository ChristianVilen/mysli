import Foundation
import os

/// Launcher item categories tracked by frecency and subject to short-prefix privacy rules.
enum LauncherFrecencyKind: String, Codable, CaseIterable, Sendable {
    case app
    case systemSetting
    case mysliAction
    case emoji
    case meeting
    case file

    /// Short-prefix learning is enabled only for non-sensitive kinds — never meetings or files.
    var allowsShortPrefixLearning: Bool {
        switch self {
        case .app, .systemSetting, .mysliAction, .emoji:
            return true
        case .meeting, .file:
            return false
        }
    }
}

/// Persistent frecency and short-prefix usage store for Launcher ranking and Top-N suggestions.
///
/// Writes only when `recordPick(itemID:kind:rawQuery:)` is explicitly called (never on init or read)
/// and stores compact JSON atomically at `~/Library/Application Support/<Bundle.appName>/launcher-history.json`.
final class LauncherFrecencyStore: @unchecked Sendable {
    static let fileName = "launcher-history.json"
    static let maxEntriesPerPrefix = 5
    static let halfLifeSeconds: TimeInterval = 14 * 24 * 60 * 60

    private static let schemaVersion = 1
    private static let maxFileBytes = 2 * 1024 * 1024
    private static let maxStoredItems = 2_000
    private static let maxStoredPrefixes = 1_000
    private static let itemBoostWeight: Double = 10.0
    private static let prefixBoostWeight: Double = 20.0
    private static let log = Log(category: "launcher")

    private struct ItemRecord: Codable, Equatable, Sendable {
        var kind: LauncherFrecencyKind
        var score: Double
        var lastUsedAt: Date
    }

    private struct PrefixEntry: Codable, Equatable, Sendable {
        var itemID: String
        var score: Double
        var lastUsedAt: Date
    }

    private struct StoredHistory: Codable, Equatable, Sendable {
        var version: Int = LauncherFrecencyStore.schemaVersion
        var items: [String: ItemRecord] = [:]
        var prefixes: [String: [PrefixEntry]] = [:]
    }

    let fileURL: URL
    private let now: @Sendable () -> Date
    private let stateLock: OSAllocatedUnfairLock<StoredHistory>
    private let ioLock = NSLock()

    static func defaultFileURL(appName: String = Bundle.main.appName) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        return base
            .appendingPathComponent(appName, isDirectory: true)
            .appendingPathComponent(fileName, isDirectory: false)
    }

    init(
        fileURL: URL = LauncherFrecencyStore.defaultFileURL(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.fileURL = fileURL
        self.now = now
        let loaded = Self.loadHistory(from: fileURL)
        self.stateLock = OSAllocatedUnfairLock(initialState: loaded)
    }

    /// Records a user pick for `itemID` and atomically persists updated history to disk.
    ///
    /// Short-prefix learning updates only when `kind.allowsShortPrefixLearning` is true and
    /// the folded trimmed `rawQuery` has 1...3 characters.
    func recordPick(itemID: String, kind: LauncherFrecencyKind, rawQuery: String) {
        guard !itemID.isEmpty else { return }
        let timestamp = now()
        let prefixKey = kind.allowsShortPrefixLearning ? Self.shortPrefixKey(for: rawQuery) : nil

        ioLock.lock()
        defer { ioLock.unlock() }

        let snapshot: StoredHistory = stateLock.withLock { state in
            let previousScore = state.items[itemID].map {
                Self.decayedScore($0.score, from: $0.lastUsedAt, to: timestamp)
            } ?? 0
            state.items[itemID] = ItemRecord(
                kind: kind,
                score: previousScore + 1.0,
                lastUsedAt: timestamp
            )
            Self.pruneItemsIfNeeded(&state.items, at: timestamp)

            if let prefixKey {
                var entries = (state.prefixes[prefixKey] ?? []).map { entry in
                    PrefixEntry(
                        itemID: entry.itemID,
                        score: Self.decayedScore(entry.score, from: entry.lastUsedAt, to: timestamp),
                        lastUsedAt: entry.lastUsedAt
                    )
                }
                if let existingIndex = entries.firstIndex(where: { $0.itemID == itemID }) {
                    entries[existingIndex].score += 1.0
                    entries[existingIndex].lastUsedAt = timestamp
                } else {
                    // When the bounded bucket is full, displace the weakest entry so newly
                    // picked items can enter and accumulate rather than being starved forever.
                    if entries.count >= Self.maxEntriesPerPrefix {
                        entries.sort { lhs, rhs in
                            if lhs.score != rhs.score { return lhs.score > rhs.score }
                            if lhs.lastUsedAt != rhs.lastUsedAt { return lhs.lastUsedAt > rhs.lastUsedAt }
                            return lhs.itemID < rhs.itemID
                        }
                        entries.removeSubrange((Self.maxEntriesPerPrefix - 1)...)
                    }
                    entries.append(PrefixEntry(itemID: itemID, score: 1.0, lastUsedAt: timestamp))
                }
                entries.sort { lhs, rhs in
                    if lhs.score != rhs.score { return lhs.score > rhs.score }
                    if lhs.lastUsedAt != rhs.lastUsedAt { return lhs.lastUsedAt > rhs.lastUsedAt }
                    return lhs.itemID < rhs.itemID
                }
                if entries.count > Self.maxEntriesPerPrefix {
                    entries.removeSubrange(Self.maxEntriesPerPrefix...)
                }
                state.prefixes[prefixKey] = entries
                Self.prunePrefixesIfNeeded(&state.prefixes, at: timestamp)
            }

            return state
        }

        Self.saveHistory(snapshot, to: fileURL)
    }

    /// Returns the combined decayed item frecency boost and (for 1...3 folded chars) short-prefix boost.
    func frecencyBoost(for itemID: String, query: String) -> Double {
        let timestamp = now()
        let prefixKey = Self.shortPrefixKey(for: query)

        return stateLock.withLock { state in
            var boost = 0.0
            let record = state.items[itemID]
            if let record {
                let decayed = Self.decayedScore(record.score, from: record.lastUsedAt, to: timestamp)
                if decayed > 0 {
                    boost += log2(1.0 + decayed) * Self.itemBoostWeight
                }
            }

            let allowsPrefix = record?.kind.allowsShortPrefixLearning ?? true
            if allowsPrefix,
               let prefixKey,
               let entries = state.prefixes[prefixKey],
               let entry = entries.first(where: { $0.itemID == itemID })
            {
                let decayed = Self.decayedScore(entry.score, from: entry.lastUsedAt, to: timestamp)
                if decayed > 0 {
                    boost += log2(1.0 + decayed) * Self.prefixBoostWeight
                }
            }
            return boost
        }
    }

    /// Returns up to `limit` item IDs of `kind`, ordered by descending decayed frecency score.
    func topItemIDs(for kind: LauncherFrecencyKind, limit: Int) -> [String] {
        guard limit > 0 else { return [] }
        let timestamp = now()

        return stateLock.withLock { state in
            var candidates: [(id: String, score: Double, lastUsedAt: Date)] = []
            candidates.reserveCapacity(min(state.items.count, limit * 2))
            for (id, record) in state.items where record.kind == kind {
                let decayed = Self.decayedScore(record.score, from: record.lastUsedAt, to: timestamp)
                guard decayed > 0 else { continue }
                candidates.append((id: id, score: decayed, lastUsedAt: record.lastUsedAt))
            }
            candidates.sort { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                if lhs.lastUsedAt != rhs.lastUsedAt { return lhs.lastUsedAt > rhs.lastUsedAt }
                return lhs.id < rhs.id
            }
            if candidates.count > limit {
                candidates.removeSubrange(limit...)
            }
            return candidates.map(\.id)
        }
    }

    /// Clears all in-memory history and removes the JSON file from disk.
    func clear() {
        ioLock.lock()
        defer { ioLock.unlock() }

        stateLock.withLock { state in
            state = StoredHistory()
        }

        do {
            try FileManager.default.removeItem(at: fileURL)
        } catch CocoaError.fileNoSuchFile, POSIXError.ENOENT {
            // Already absent.
        } catch {
            Self.log.error("Could not remove launcher history: \(ErrorTag(error))")
        }
    }

    // MARK: - Helpers

    /// Folds `rawQuery` into a 1...3 character canonical prefix key, or `nil` if empty or longer than 3 chars.
    static func shortPrefixKey(for rawQuery: String) -> String? {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let folded = LauncherTextFolding.foldedString(trimmed)
        guard (1...3).contains(folded.count) else { return nil }
        return folded
    }

    private static func decayedScore(_ score: Double, from lastUsedAt: Date, to now: Date) -> Double {
        guard score.isFinite, score > 0 else { return 0 }
        let elapsed = max(0, now.timeIntervalSince(lastUsedAt))
        guard elapsed > 0 else { return score }
        return score * pow(0.5, elapsed / halfLifeSeconds)
    }

    private static func pruneItemsIfNeeded(_ items: inout [String: ItemRecord], at timestamp: Date) {
        guard items.count > maxStoredItems else { return }
        let ranked = items.map { (key: $0.key, score: decayedScore($0.value.score, from: $0.value.lastUsedAt, to: timestamp)) }
            .sorted { $0.score < $1.score }
        let toRemove = items.count - maxStoredItems
        for entry in ranked.prefix(toRemove) {
            items.removeValue(forKey: entry.key)
        }
    }

    private static func prunePrefixesIfNeeded(_ prefixes: inout [String: [PrefixEntry]], at timestamp: Date) {
        guard prefixes.count > maxStoredPrefixes else { return }
        let ranked = prefixes.map { key, entries in
            let best = entries.map { decayedScore($0.score, from: $0.lastUsedAt, to: timestamp) }.max() ?? 0
            return (key: key, score: best)
        }.sorted { $0.score < $1.score }
        let toRemove = prefixes.count - maxStoredPrefixes
        for entry in ranked.prefix(toRemove) {
            prefixes.removeValue(forKey: entry.key)
        }
    }

    // MARK: - Persistence

    private static func loadHistory(from url: URL) -> StoredHistory {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile, POSIXError.ENOENT {
            return StoredHistory()
        } catch {
            log.error("Could not open launcher history: \(ErrorTag(error))")
            return StoredHistory()
        }
        defer { try? handle.close() }

        do {
            guard let data = try handle.read(upToCount: maxFileBytes + 1), data.count <= maxFileBytes else {
                log.error("Launcher history exceeded size limit")
                return StoredHistory()
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .secondsSince1970
            let decoded = try decoder.decode(StoredHistory.self, from: data)
            guard decoded.version == schemaVersion else {
                log.notice("Ignoring launcher history with unsupported version \(decoded.version)")
                return StoredHistory()
            }
            return sanitize(decoded)
        } catch {
            log.error("Could not decode launcher history: \(ErrorTag(error))")
            return StoredHistory()
        }
    }

    private static func sanitize(_ raw: StoredHistory) -> StoredHistory {
        var clean = StoredHistory()
        for (id, record) in raw.items where !id.isEmpty && record.score.isFinite && record.score > 0 {
            clean.items[id] = record
        }
        for (prefix, entries) in raw.prefixes {
            guard let canonical = shortPrefixKey(for: prefix), canonical == prefix else { continue }
            let filtered = entries.filter { entry in
                guard !entry.itemID.isEmpty, entry.score.isFinite, entry.score > 0 else { return false }
                if let item = clean.items[entry.itemID], !item.kind.allowsShortPrefixLearning {
                    return false
                }
                return true
            }
            if !filtered.isEmpty {
                clean.prefixes[prefix] = Array(filtered.prefix(maxEntriesPerPrefix))
            }
        }
        return clean
    }

    private static func saveHistory(_ history: StoredHistory, to url: URL) {
        do {
            let parent = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            encoder.dateEncodingStrategy = .secondsSince1970
            let data = try encoder.encode(history)
            try data.write(to: url, options: .atomic)
        } catch {
            log.error("Could not save launcher history: \(ErrorTag(error))")
        }
    }
}
