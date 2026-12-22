import XCTest
@testable import Mysli

@MainActor
final class CalendarAutoRecordTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!
    private var storageDirectory: URL!
    private var receiptsURL: URL!
    private var settings: Settings!
    private var source: CalendarSourceFake!
    private var notices: CalendarNoticesFake!
    private var recorder: CalendarRecorderFake!
    private var driver: CalendarDriverFake!
    private let notifier = FakeNotifier()
    private var sut: CalendarReminderController!
    private var utc: Calendar!
    private var time: Date!

    override func setUpWithError() throws {
        suite = "CalendarAutoRecordTests.\(UUID())"
        defaults = UserDefaults(suiteName: suite)!
        storageDirectory = try makeTemporaryDirectory()
        receiptsURL = storageDirectory.appendingPathComponent("calendar-reminder-receipts.json")
        settings = Settings(defaults: defaults)
        source = CalendarSourceFake()
        notices = CalendarNoticesFake()
        recorder = CalendarRecorderFake()
        driver = CalendarDriverFake()
        utc = Calendar(identifier: .gregorian)
        utc.timeZone = .gmt
        time = utc.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 10, minute: 0))!
        sut = makeController()
    }

    override func tearDown() {
        sut.shutDown()
        defaults.removePersistentDomain(forName: suite)
    }

    private func makeController() -> CalendarReminderController {
        CalendarReminderController(
            source: source, notifications: notices, recorder: recorder,
            driver: driver, settings: settings,
            store: CalendarReminderStore(fileURL: receiptsURL, legacyDefaults: defaults),
            notifier: notifier,
            now: { self.time },
            calendar: utc
        )
    }

    private func event(_ item: String, title: String = "Planning", startOffset: TimeInterval,
                       endOffset: TimeInterval, videoLink: Bool = false, seriesID: String? = nil) -> CalendarOccurrence {
        CalendarOccurrence(
            id: .init(calendar: "cal", item: item, originalOccurrence: nil),
            title: title,
            start: time.addingTimeInterval(startOffset),
            end: time.addingTimeInterval(endOffset),
            videoLink: videoLink,
            seriesID: seriesID
        )
    }

    func testUpcomingOccurrencesFiltersIneligibleEndedAndTomorrowAndSortsByStartThenID() async {
        var allDay = event("allDay", startOffset: 600, endOffset: 3_600); allDay.allDay = true
        var cancelled = event("cancelled", startOffset: 600, endOffset: 3_600); cancelled.cancelled = true
        var declined = event("declined", startOffset: 600, endOffset: 3_600); declined.declined = true
        var free = event("free", startOffset: 600, endOffset: 3_600); free.free = true
        let ended = event("ended", startOffset: -1_800, endOffset: 0)
        let zero = event("zero", startOffset: 600, endOffset: 600)
        let inProgress = event("inProgress", title: "Standup", startOffset: -1_800, endOffset: 1_800)
        let tieB = event("b", title: "Sync B", startOffset: 3_600, endOffset: 5_400)
        let tieA = event("a", title: "Sync A", startOffset: 3_600, endOffset: 5_400)
        let lateToday = event("late", title: "Late", startOffset: 13.5 * 3_600, endOffset: 14.5 * 3_600)
        let tomorrow = event("tomorrow", title: "Tomorrow", startOffset: 14 * 3_600, endOffset: 15 * 3_600)
        source.events = [allDay, cancelled, declined, free, ended, zero, tieB, tomorrow, lateToday, tieA, inProgress]

        var upcomingNotifications = 0
        sut.onUpcomingChange = { upcomingNotifications += 1 }

        await sut.refresh()

        XCTAssertEqual(sut.calendarAccess, .full)
        XCTAssertEqual(sut.upcomingOccurrences.map(\.id.item), ["inProgress", "a", "b", "late"])
        XCTAssertEqual(upcomingNotifications, 1)
        XCTAssertEqual(driver.next, inProgress.end)
    }

    func testUpcomingReadsWithFullAccessEvenWhenRemindersOffWithoutPromptsOrNotifications() async {
        notices.authorized = false
        source.events = [event("standup", title: "Standup", startOffset: 0, endOffset: 1_800)]

        await sut.resume()

        XCTAssertEqual(sut.status, .off)
        XCTAssertEqual(sut.upcomingOccurrences.map(\.id.item), ["standup"])
        XCTAssertEqual(source.prompts, 0)
        XCTAssertEqual(notices.prompts, 0)
        XCTAssertTrue(notices.added.isEmpty)
        XCTAssertNil(defaults.object(forKey: "calendarRecordingRemindersEnabled"))

        source.authorization = .notDetermined
        await sut.refresh()
        XCTAssertTrue(sut.upcomingOccurrences.isEmpty)
        XCTAssertEqual(source.prompts, 0)

        source.authorization = .full
        settings.meetingsEnabled = false
        await sut.refresh()
        XCTAssertTrue(sut.upcomingOccurrences.isEmpty)
        XCTAssertEqual(source.prompts, 0)
    }

    func testAutoRecordSchedulesStartFiresOnceWithPrepNotesAndDoesNotRestartAfterEarlyStop() async {
        let meeting = event("design", title: "Design review", startOffset: 300, endOffset: 2_100, seriesID: "series-1")
        source.events = [meeting]
        var prepNotesByID: [CalendarOccurrence.ID: String] = [meeting.id: "Check latency"]
        sut.prepNotesForEvent = { prepNotesByID[$0] }
        sut.clearPrepNotes = { prepNotesByID.removeValue(forKey: $0) }

        await sut.resume()
        XCTAssertEqual(driver.next, meeting.end)

        var changes = 0
        sut.onUpcomingChange = { changes += 1 }
        sut.setAutoRecord(true, for: meeting.id)
        XCTAssertTrue(sut.isAutoRecordEnabled(for: meeting.id))
        XCTAssertEqual(driver.next, meeting.start)
        XCTAssertEqual(changes, 1)

        sut.setAutoRecord(false, for: meeting.id)
        XCTAssertFalse(sut.isAutoRecordEnabled(for: meeting.id))
        XCTAssertEqual(driver.next, meeting.end)

        sut.setAutoRecord(true, for: meeting.id)
        time = meeting.start
        await sut.refresh()

        XCTAssertEqual(recorder.titles, ["Design review"])
        XCTAssertEqual(recorder.seriesIDs, ["series-1"])
        XCTAssertEqual(recorder.initialNotes, ["Check latency"])
        XCTAssertEqual(recorder.controlsShown, 0, "Show Meeting Controls would put the panel on a shared screen")
        XCTAssertNil(prepNotesByID[meeting.id])
        XCTAssertFalse(sut.isAutoRecordEnabled(for: meeting.id))
        XCTAssertTrue(sut.autoRecordIDs.isEmpty)
        XCTAssertTrue(notices.added.isEmpty)

        recorder.activeSessionID = nil
        time = meeting.start.addingTimeInterval(30)
        await sut.refresh()
        XCTAssertEqual(recorder.titles.count, 1)
    }

    func testFailedStartPreservesPrepNotesAndBusyStartNeverClearsDraft() async {
        let meeting = event("fail", title: "Weekly Sync", startOffset: 300, endOffset: 900)
        source.events = [meeting]
        var prepNotesByID: [CalendarOccurrence.ID: String] = [meeting.id: "Important agenda"]
        sut.prepNotesForEvent = { prepNotesByID[$0] }
        sut.clearPrepNotes = { prepNotesByID.removeValue(forKey: $0) }

        await sut.resume()
        sut.setAutoRecord(true, for: meeting.id)
        recorder.failNextStart = true
        time = meeting.start
        await sut.refresh()

        XCTAssertEqual(prepNotesByID[meeting.id], "Important agenda",
                       "A failed recording start must not destroy saved prep notes")
        XCTAssertEqual(recorder.controlsShown, 0)

        recorder.activeSessionID = UUID()
        let busyResult = await sut.startRecording(for: meeting)
        XCTAssertNil(busyResult)
        XCTAssertEqual(prepNotesByID[meeting.id], "Important agenda")

        recorder.activeSessionID = nil
        let started = await sut.startRecording(for: meeting)
        XCTAssertNotNil(started)
        XCTAssertNil(prepNotesByID[meeting.id])
    }

    func testAutoRecordGraceBoundaryAndReminderInteraction() async {
        let lateWake = event("late", title: "Late wake", startOffset: 300, endOffset: 1_800, videoLink: true)
        let tooLate = event("past", title: "Too late", startOffset: 300, endOffset: 1_800)
        source.events = [tooLate]
        await sut.resume()
        sut.setAutoRecord(true, for: tooLate.id)
        time = tooLate.start.addingTimeInterval(121)
        await sut.refresh()
        XCTAssertTrue(recorder.titles.isEmpty)

        time = lateWake.start.addingTimeInterval(-300)
        source.events = [lateWake]
        settings.calendarReminderLeadMinutes = 1
        await sut.setEnabled(true)
        sut.setAutoRecord(true, for: lateWake.id)

        time = lateWake.start.addingTimeInterval(-60)
        await sut.refresh()
        XCTAssertEqual(notices.visible.map(\.kind), [.start(minutesUntilStart: 1)])

        time = lateWake.start.addingTimeInterval(120)
        await sut.refresh()
        XCTAssertEqual(recorder.titles, ["Late wake"])
        XCTAssertTrue(notices.visible.isEmpty, "Auto-record starting must cancel the pending start offer")

        time = lateWake.end
        await sut.refresh()
        XCTAssertEqual(notices.visible.map(\.kind), [.end])
    }

    func testNotificationsDeniedPreservesRecordingLinkAcrossRefreshesAndRunsSchedule() async {
        let meeting = event("sync", title: "Sync", startOffset: 300, endOffset: 1_800)
        source.events = [meeting]
        notices.authorized = false
        await sut.setEnabled(true)
        XCTAssertEqual(sut.status, .notificationsRequired)
        XCTAssertEqual(sut.upcomingOccurrences.map(\.id.item), ["sync"])

        let session = await sut.startRecording(for: meeting)
        XCTAssertNotNil(session)

        time = meeting.start.addingTimeInterval(60)
        await sut.refresh()
        XCTAssertEqual(sut.status, .notificationsRequired)

        notices.authorized = true
        time = meeting.end
        await sut.refresh()
        XCTAssertEqual(notices.visible.map(\.kind), [.end],
                       "Repeated ticks while notifications were denied must not wipe the active recording link")
    }

    func testAutoRecordSkipsWhenBusyCancelledOrAccessRevokedAndPrunesPastOccurrences() async {
        let busyMeeting = event("busy", startOffset: 300, endOffset: 900)
        source.events = [busyMeeting]
        await sut.resume()
        sut.setAutoRecord(true, for: busyMeeting.id)

        recorder.activeSessionID = UUID()
        time = busyMeeting.start
        await sut.refresh()
        XCTAssertTrue(recorder.titles.isEmpty)

        time = busyMeeting.end.addingTimeInterval(10)
        await sut.refresh()
        XCTAssertFalse(sut.isAutoRecordEnabled(for: busyMeeting.id))

        recorder.activeSessionID = nil
        var cancelledMeeting = event("cancelled", startOffset: 300, endOffset: 900)
        source.events = [cancelledMeeting]
        await sut.refresh()
        sut.setAutoRecord(true, for: cancelledMeeting.id)
        cancelledMeeting.cancelled = true
        source.events = [cancelledMeeting]
        time = cancelledMeeting.start
        await sut.refresh()
        XCTAssertTrue(recorder.titles.isEmpty)

        let revokedMeeting = event("revoked", startOffset: 300, endOffset: 900)
        source.events = [revokedMeeting]
        await sut.refresh()
        sut.setAutoRecord(true, for: revokedMeeting.id)
        source.authorization = .denied
        time = revokedMeeting.start
        await sut.refresh()
        XCTAssertTrue(recorder.titles.isEmpty)
        XCTAssertTrue(sut.upcomingOccurrences.isEmpty)

        sut.shutDown()
        XCTAssertTrue(sut.autoRecordIDs.isEmpty)
        XCTAssertTrue(sut.upcomingOccurrences.isEmpty)
    }

    /// A recording of `first` that runs when `second`, with auto-record on, starts.
    private func recordFirstUntilSecondStarts() async -> (first: CalendarOccurrence, second: CalendarOccurrence) {
        let first = event("first", title: "Standup", startOffset: 0, endOffset: 600)
        let second = event("second", title: "Review", startOffset: 600, endOffset: 4_200)
        source.events = [first, second]
        await sut.setEnabled(true)
        _ = await sut.startRecording(for: first)
        sut.setAutoRecord(true, for: second.id)
        time = second.start
        await sut.refresh()
        return (first, second)
    }

    func testAutoRecordWaitsForTheRunningRecordingWithOneNoticeAndStartsWhenItEnds() async {
        let second = await recordFirstUntilSecondStarts().second
        XCTAssertEqual(recorder.stops, 0)
        XCTAssertEqual(recorder.titles, ["Standup"])
        XCTAssertEqual(notifier.posted.map(\.title), ["Review"])

        time = second.start.addingTimeInterval(900)
        await sut.refresh()
        XCTAssertEqual(notifier.posted.count, 1)

        recorder.activeSessionID = nil
        await sut.refresh()
        XCTAssertEqual(recorder.titles, ["Standup", "Review"])
        XCTAssertEqual(recorder.sources.last, .autoRecord)
    }

    func testContinueRecordingKeepsOneRecordingForBothMeetings() async throws {
        let second = await recordFirstUntilSecondStarts().second
        let token = try XCTUnwrap(notices.visible.first { $0.kind == .end }?.token)
        await sut.handle(.continueRecording, token: token)
        XCTAssertFalse(sut.isAutoRecordEnabled(for: second.id))

        recorder.activeSessionID = nil
        await sut.refresh()
        XCTAssertEqual(recorder.titles, ["Standup"])
    }

    func testAnAutoRecordEventThatIsStartingIsNotAnotherMeeting() async {
        let meeting = event("own", startOffset: 0, endOffset: 600)
        source.events = [meeting]
        await sut.resume()
        sut.setAutoRecord(true, for: meeting.id)
        recorder.duringStart = { [unowned self] in await sut.refresh() }

        _ = await sut.startRecording(for: meeting)

        XCTAssertTrue(notifier.posted.isEmpty)
    }

    func testAStartWithoutAnEventLinksTheOnlyEventThatRunsNowOrSoon() async {
        let running = event("running", title: "Weekly sync", startOffset: -1_800, endOffset: 1_800, seriesID: "series-3")
        let soon = event("soon", startOffset: 300, endOffset: 900)
        let later = event("later", startOffset: 301, endOffset: 900)
        var declined = event("declined", startOffset: 0, endOffset: 900)
        declined.declined = true

        source.events = [later, declined]
        await sut.resume()
        var linked = await sut.startRecordingForRunningEvent(source: .menu)
        XCTAssertFalse(linked, "No event runs now")

        source.events = [running, soon]
        await sut.refresh()
        linked = await sut.startRecordingForRunningEvent(source: .menu)
        XCTAssertFalse(linked, "Two events could be the one")
        XCTAssertTrue(recorder.titles.isEmpty)

        source.events = [running, later, declined]
        await sut.refresh()
        linked = await sut.startRecordingForRunningEvent(source: .menu)
        XCTAssertTrue(linked)
        XCTAssertEqual(recorder.titles, ["Weekly sync"])
        XCTAssertEqual(recorder.seriesIDs, ["series-3"])
        XCTAssertEqual(recorder.sources, [.menu])
    }

    func testAStartWithoutAnEventNeverAsksForCalendarAccess() async {
        source.events = [event("running", startOffset: 0, endOffset: 600)]
        source.authorization = .notDetermined
        await sut.resume()

        let linked = await sut.startRecordingForRunningEvent(source: .menu)

        XCTAssertFalse(linked)
        XCTAssertEqual(source.prompts, 0)
    }

    func testManualAndReminderStartPassPrepNotesAndClearAutoRecord() async throws {
        let first = event("first", title: "Weekly sync", startOffset: 300, endOffset: 900, seriesID: "series-2")
        source.events = [first]
        var drafts: [CalendarOccurrence.ID: String] = [first.id: "Draft to clear"]
        sut.prepNotesForEvent = { drafts[$0] }
        sut.clearPrepNotes = { drafts.removeValue(forKey: $0) }
        await sut.setEnabled(true)
        sut.setAutoRecord(true, for: first.id)

        let session = await sut.startRecording(for: first, initialNotes: "Agenda item 1")
        XCTAssertNotNil(session)
        XCTAssertEqual(recorder.titles, ["Weekly sync"])
        XCTAssertEqual(recorder.seriesIDs, ["series-2"])
        XCTAssertEqual(recorder.initialNotes, ["Agenda item 1"])
        XCTAssertNil(drafts[first.id])
        XCTAssertFalse(sut.isAutoRecordEnabled(for: first.id))
        XCTAssertEqual(driver.next, first.end)

        time = first.end
        await sut.refresh()
        XCTAssertEqual(notices.visible.map(\.kind), [.end])

        recorder.activeSessionID = nil
        settings.calendarReminderLeadMinutes = 1
        let second = event("second", title: "1:1", startOffset: 60, endOffset: 900, videoLink: true)
        source.events = [second]
        drafts[second.id] = "Saved draft"
        sut.setAutoRecord(true, for: second.id)
        await sut.refresh()
        let token = try XCTUnwrap(notices.visible.first?.token)
        await sut.handle(.start, token: token)
        XCTAssertEqual(recorder.initialNotes, ["Agenda item 1", "Saved draft"])
        XCTAssertNil(drafts[second.id])
        XCTAssertFalse(sut.isAutoRecordEnabled(for: second.id))
    }
}
