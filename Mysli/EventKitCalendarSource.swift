import EventKit

struct CalendarEventFields: Sendable {
    var calendar: String
    var item: String
    var originalOccurrence: Date?
    var recurring = false
    var external: String?
    var source: String
    var title: String
    var start: Date
    var end: Date
    var allDay = false
    var cancelled = false
    var declined = false
    var free = false
    var videoLink = false

    var occurrence: CalendarOccurrence {
        // EKCalendarItem.calendarItemExternalIdentifier stays the same across all occurrences of a
        // recurring series (and passes through to calendarItemIdentifier for local calendars).
        let seriesID: String? = recurring ? external.flatMap { $0.isEmpty ? nil : $0 } : nil
        return CalendarOccurrence(id: .init(calendar: calendar, item: item,
                                            originalOccurrence: recurring ? originalOccurrence : nil),
                                  title: title, start: start, end: end, allDay: allDay,
                                  cancelled: cancelled, declined: declined, free: free,
                                  videoLink: videoLink, seriesID: seriesID)
    }

    init(calendar: String, item: String, originalOccurrence: Date? = nil, recurring: Bool = false,
         external: String? = nil, source: String, title: String, start: Date, end: Date) {
        self.calendar = calendar
        self.item = item
        self.originalOccurrence = originalOccurrence
        self.recurring = recurring
        self.external = external
        self.source = source
        self.title = title
        self.start = start
        self.end = end
    }

    init?(_ event: EKEvent) {
        guard let calendar = event.calendar, let start = event.startDate, let end = event.endDate else { return nil }
        self.init(calendar: calendar.calendarIdentifier, item: event.calendarItemIdentifier,
                  originalOccurrence: event.occurrenceDate,
                  recurring: event.hasRecurrenceRules || event.isDetached,
                  external: event.calendarItemExternalIdentifier, source: calendar.source.sourceIdentifier,
                  title: event.title ?? "", start: start, end: end)
        allDay = event.isAllDay
        cancelled = event.status == .canceled
        declined = event.attendees?.contains { $0.isCurrentUser && $0.participantStatus == .declined } ?? false
        free = event.availability == .free
        videoLink = VideoMeetingLink.found(in: [event.notes, event.location, event.url?.absoluteString])
    }
}

/// Answers only "is there a Teams, Google Meet, or Zoom meeting link". The event text is never kept.
enum VideoMeetingLink {
    // A slash can arrive as %2F when a mail filter wraps the link in its own URL.
    private static let pattern = [
        #"teams\.(microsoft|live)\.(com|us)(/|%2F)(l(/|%2F)meetup-join|meet)(/|%2F)"#,
        #"meet\.google\.com(/|%2F)[a-z]"#,
        #"zoom(gov)?\.(us|com)(/|%2F)(j|my|w|s)(/|%2F)"#
    ].joined(separator: "|")

    static func found(in texts: [String?]) -> Bool {
        texts.contains { $0?.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil }
    }
}

/// Runs EventKit store queries on one serial actor off the main actor.
actor EventKitStoreReader {
    private let requestAccessOverride: (@Sendable () async throws -> Bool)?
    private let eventsOverride: (@Sendable (Date, Date) throws -> [CalendarEventFields])?
    private let itemOverride: (@Sendable (String) -> CalendarEventFields?)?
    private var store: EKEventStore?

    init() {
        requestAccessOverride = nil
        eventsOverride = nil
        itemOverride = nil
    }

    init(requestAccess: @escaping @Sendable () async throws -> Bool = { true },
         events: @escaping @Sendable (Date, Date) throws -> [CalendarEventFields],
         item: @escaping @Sendable (String) -> CalendarEventFields?) {
        requestAccessOverride = requestAccess
        eventsOverride = events
        itemOverride = item
    }

    private func eventStore() -> EKEventStore {
        if let store { return store }
        let created = EKEventStore()
        store = created
        return created
    }

    func requestAccess() async throws -> Bool {
        if let requestAccessOverride { return try await requestAccessOverride() }
        let store = eventStore()
        return try await withCheckedThrowingContinuation { continuation in
            store.requestFullAccessToEvents { granted, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: granted)
                }
            }
        }
    }

    func events(from: Date, to: Date) throws -> [CalendarEventFields] {
        if let eventsOverride { return try eventsOverride(from, to) }
        let store = eventStore()
        let predicate = store.predicateForEvents(withStart: from, end: to, calendars: nil)
        return store.events(matching: predicate).compactMap(CalendarEventFields.init)
    }

    func item(_ identifier: String) -> CalendarEventFields? {
        if let itemOverride { return itemOverride(identifier) }
        return (eventStore().calendarItem(withIdentifier: identifier) as? EKEvent).flatMap(CalendarEventFields.init)
    }
}

@MainActor
final class EventKitCalendarSource: CalendarEventSource {
    struct Calls {
        var authorization: () -> EKAuthorizationStatus
        var requestAccess: () async throws -> Bool
        var events: (Date, Date) async throws -> [CalendarEventFields]
        var item: (String) async -> CalendarEventFields?
    }
    private let calls: Calls
    private struct Alias: Hashable {
        let source: String
        let external: String
        let original: Date?
    }
    private var aliases: [Alias: CalendarOccurrence.ID] = [:]
    private var ambiguous: Set<Alias> = []
    private var observed: [CalendarOccurrence.ID: CalendarEventFields] = [:]
    enum ReadFailure: Error { case accessRequired }
    init(calls: Calls) { self.calls = calls }

    convenience init() {
        self.init(reader: EventKitStoreReader(),
                  authorization: { EKEventStore.authorizationStatus(for: .event) })
    }

    convenience init(reader: EventKitStoreReader,
                     authorization: @escaping () -> EKAuthorizationStatus = { EKEventStore.authorizationStatus(for: .event) }) {
        self.init(calls: Calls(
            authorization: authorization,
            requestAccess: { try await reader.requestAccess() },
            events: { from, to in try await reader.events(from: from, to: to) },
            item: { id in await reader.item(id) }
        ))
    }

    var authorization: CalendarAccess {
        switch calls.authorization() {
        case .notDetermined: .notDetermined
        case .fullAccess: .full
        default: .denied
        }
    }
    func requestAccess() async -> Bool {
        if authorization == .full { return true }
        guard authorization == .notDetermined else { return false }
        return (try? await calls.requestAccess()) == true && authorization == .full
    }
    func occurrences(from: Date, to: Date) async throws -> [CalendarOccurrence] {
        guard authorization == .full else { throw ReadFailure.accessRequired }
        return await normalize(try await calls.events(from, to))
    }
    func occurrence(id: CalendarOccurrence.ID) async throws -> CalendarOccurrence? {
        guard authorization == .full else { throw ReadFailure.accessRequired }
        let previous = observed[id]
        if id.originalOccurrence == nil, let item = await calls.item(previous?.item ?? id.item),
           item.occurrence.id == (previous?.occurrence.id ?? id) {
            return (await normalize([item], establishAliases: false)).first { $0.id == id }
        }
        let dates = [previous?.start, id.originalOccurrence].compactMap { $0 }
        guard !dates.isEmpty else { return nil }
        var fields: [CalendarOccurrence.ID: CalendarEventFields] = [:]
        for date in Set(dates) {
            for event in try await calls.events(date.addingTimeInterval(-86_400), date.addingTimeInterval(86_400)) {
                fields[event.occurrence.id] = event
            }
        }
        return (await normalize(Array(fields.values), establishAliases: false)).first { $0.id == id }
    }

    private func normalize(_ events: [CalendarEventFields], establishAliases: Bool = true) async -> [CalendarOccurrence] {
        if observed.count > 4096 { observed.removeAll(); aliases.removeAll() }
        let groups = Dictionary(grouping: events, by: alias)
        for (key, values) in groups where values.count > 1 {
            if let key { reject(key) }
        }
        var normalized: [CalendarOccurrence] = []
        normalized.reserveCapacity(events.count)
        for event in events {
            guard !event.calendar.isEmpty, !event.item.isEmpty,
                  !event.recurring || event.originalOccurrence != nil else { continue }
            let raw = event.occurrence
            var id = raw.id
            if let key = alias(event), !ambiguous.contains(key), groups[key]?.count == 1 {
                if let canonical = aliases[key], let old = observed[canonical] {
                    let previousItem = old.occurrence.id
                    if previousItem != raw.id {
                        let stillPresent = await calls.item(old.item)
                        if ambiguous.contains(key) {
                            // Another read rejected this alias while awaiting item lookup.
                        } else if let stillPresent, stillPresent.calendar == old.calendar && stillPresent.item == old.item {
                            reject(key)
                        } else {
                            id = canonical
                        }
                    } else {
                        id = canonical
                    }
                } else if establishAliases {
                    aliases[key] = raw.id
                }
            }
            observed[id] = event
            normalized.append(CalendarOccurrence(id: id, title: raw.title, start: raw.start, end: raw.end,
                                                 allDay: raw.allDay, cancelled: raw.cancelled, declined: raw.declined,
                                                 free: raw.free, videoLink: raw.videoLink, seriesID: raw.seriesID))
        }
        return normalized
    }

    private func reject(_ key: Alias) {
        ambiguous.insert(key)
        aliases.removeValue(forKey: key)
    }

    private func alias(_ event: CalendarEventFields) -> Alias? {
        guard let external = event.external, !external.isEmpty else { return nil }
        return Alias(source: event.source, external: external, original: event.occurrence.id.originalOccurrence)
    }
}
