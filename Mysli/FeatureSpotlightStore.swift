import Foundation

/// Reads never write UserDefaults; only explicit user actions persist state.
@MainActor
final class FeatureSpotlightStore {
    enum Status: String, Codable, Equatable {
        case snoozed
        case completed
        case dismissed
    }

    struct Record: Codable, Equatable {
        var status: Status
        var remindCount: Int
        var snoozedUntil: Date?
        var updatedAt: Date
    }

    private struct Persistence: Codable, Equatable {
        var records: [String: Record] = [:]
        var lastInteractionAt: Date?
    }

    static let defaultsKey = "featureSpotlightStates"
    static let maxReminders = 2
    static let snoozeInterval: TimeInterval = 3 * 24 * 60 * 60
    static let automaticCooldown: TimeInterval = 24 * 60 * 60

    private let defaults: UserDefaults
    private let now: () -> Date
    private var suppressedInSession = false

    init(defaults: UserDefaults = .standard, now: @escaping () -> Date = Date.init) {
        self.defaults = defaults
        self.now = now
    }

    func orderedEligibleSpotlights(for context: FeatureSpotlightContext,
                                   catalog: [FeatureSpotlight] = FeatureSpotlight.all) -> [FeatureSpotlight] {
        orderedEligibleSpotlights(for: context, catalog: catalog, persistence: loadPersistence())
    }

    func hasAvailableSpotlights(for context: FeatureSpotlightContext,
                                catalog: [FeatureSpotlight] = FeatureSpotlight.all) -> Bool {
        !orderedEligibleSpotlights(for: context, catalog: catalog).isEmpty
    }

    func hasFeatureEligibleSpotlights(for context: FeatureSpotlightContext,
                                      catalog: [FeatureSpotlight] = FeatureSpotlight.all) -> Bool {
        context.onboardingFinished && catalog.contains { $0.isEligible(context) }
    }

    func nextAutomaticSpotlight(for context: FeatureSpotlightContext,
                                catalog: [FeatureSpotlight] = FeatureSpotlight.all) -> FeatureSpotlight? {
        guard !suppressedInSession else { return nil }
        let persistence = loadPersistence()
        let currentDate = now()
        if let last = persistence.lastInteractionAt,
           currentDate.timeIntervalSince(last) < Self.automaticCooldown {
            return nil
        }
        let eligible = orderedEligibleSpotlights(for: context, catalog: catalog, persistence: persistence)
        return eligible.first { spotlight in
            guard let snoozedUntil = persistence.records[spotlight.id.rawValue]?.snoozedUntil else {
                return true
            }
            return currentDate >= snoozedUntil
        }
    }

    /// Returns the next eligible uncompleted spotlight for "What's New…" (bypassing snooze and cooldown).
    /// When `fallbackToCatalog` is true, falls back to the highest-priority feature-eligible spotlight
    /// even if previously completed or dismissed, returning nil when no spotlight is feature-eligible.
    func nextManualSpotlight(for context: FeatureSpotlightContext,
                             catalog: [FeatureSpotlight] = FeatureSpotlight.all,
                             fallbackToCatalog: Bool = false) -> FeatureSpotlight? {
        guard context.onboardingFinished else { return nil }
        let persistence = loadPersistence()
        if let next = orderedEligibleSpotlights(for: context, catalog: catalog, persistence: persistence).first {
            return next
        }
        guard fallbackToCatalog else { return nil }
        return Self.sortedByPriority(catalog.filter { $0.isEligible(context) }).first
    }

    func canRemindLater(for id: FeatureSpotlightID) -> Bool {
        let count = loadPersistence().records[id.rawValue]?.remindCount ?? 0
        return count < Self.maxReminders
    }

    func record(for id: FeatureSpotlightID) -> Record? {
        loadPersistence().records[id.rawValue]
    }

    func notePresentedInSession() {
        suppressedInSession = true
    }

    func markCompleted(_ id: FeatureSpotlightID) {
        updateRecord(for: id) { priorCount, currentDate in
            Log.app.notice("Spotlight completed: \(id.rawValue, privacy: .public)")
            return Record(status: .completed, remindCount: priorCount, snoozedUntil: nil, updatedAt: currentDate)
        }
    }

    func remindLaterOrDismiss(_ id: FeatureSpotlightID) {
        updateRecord(for: id) { priorCount, currentDate in
            if priorCount < Self.maxReminders {
                Log.app.notice("Spotlight snoozed: \(id.rawValue, privacy: .public)")
                return Record(
                    status: .snoozed,
                    remindCount: priorCount + 1,
                    snoozedUntil: currentDate.addingTimeInterval(Self.snoozeInterval),
                    updatedAt: currentDate
                )
            }
            Log.app.notice("Spotlight retired: \(id.rawValue, privacy: .public)")
            return Record(status: .dismissed, remindCount: priorCount, snoozedUntil: nil, updatedAt: currentDate)
        }
    }

    func dismissPermanently(_ id: FeatureSpotlightID) {
        updateRecord(for: id) { priorCount, currentDate in
            Log.app.notice("Spotlight dismissed: \(id.rawValue, privacy: .public)")
            return Record(status: .dismissed, remindCount: priorCount, snoozedUntil: nil, updatedAt: currentDate)
        }
    }

    private func orderedEligibleSpotlights(for context: FeatureSpotlightContext,
                                           catalog: [FeatureSpotlight],
                                           persistence: Persistence) -> [FeatureSpotlight] {
        guard context.onboardingFinished else { return [] }
        let filtered = catalog.filter { spotlight in
            if let onboarded = context.onboardingFinishedVersion, spotlight.introducedVersion <= onboarded {
                return false
            }
            guard spotlight.isEligible(context) else { return false }
            if let record = persistence.records[spotlight.id.rawValue] {
                switch record.status {
                case .completed, .dismissed: return false
                case .snoozed: return true
                }
            }
            return true
        }
        return Self.sortedByPriority(filtered)
    }

    private static func sortedByPriority(_ spotlights: [FeatureSpotlight]) -> [FeatureSpotlight] {
        spotlights.enumerated().sorted { lhs, rhs in
            if lhs.element.priority != rhs.element.priority {
                return lhs.element.priority > rhs.element.priority
            }
            if lhs.element.introducedVersion != rhs.element.introducedVersion {
                return lhs.element.introducedVersion > rhs.element.introducedVersion
            }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    private func updateRecord(for id: FeatureSpotlightID, makeRecord: (Int, Date) -> Record) {
        let currentDate = now()
        var persistence = loadPersistence()
        let priorCount = persistence.records[id.rawValue]?.remindCount ?? 0
        persistence.records[id.rawValue] = makeRecord(priorCount, currentDate)
        persistence.lastInteractionAt = currentDate
        savePersistence(persistence)
        suppressedInSession = true
    }

    private func loadPersistence() -> Persistence {
        guard let data = defaults.data(forKey: Self.defaultsKey),
              let decoded = try? JSONDecoder().decode(Persistence.self, from: data) else {
            return Persistence()
        }
        return decoded
    }

    private func savePersistence(_ persistence: Persistence) {
        guard let data = try? JSONEncoder().encode(persistence) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }
}
