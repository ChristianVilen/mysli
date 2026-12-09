import XCTest
@testable import Mysli

final class MeetingLibraryTests: XCTestCase {
    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Helsinki")!
        return calendar
    }()

    private func meeting(_ name: String) -> MeetingFolder {
        MeetingFolder(url: URL(fileURLWithPath: "/Meetings").appendingPathComponent(name, isDirectory: true))
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    private func rows(_ meetings: [(String, MeetingStage)], recording: String? = nil) -> [MeetingLibraryRow] {
        MeetingLibrary.rows(meetings.map { (meeting($0.0), $0.1) }, recording: recording.map(meeting),
                            titles: { "Title of \($0.name)" }, calendar: calendar)
    }

    // MARK: Rows

    func testTheStateComesFromTheStageButTheRecordingMeetingIsRecordingWhateverItsFilesSay() {
        let result = rows([("2026-12-08_09-00", .done), ("2026-12-08_10-00", .pending(.transcribe)),
                           ("2026-12-08_11-00", .pending(.summarize)), ("2026-12-08_12-00", .failed(.summarize)),
                           ("2026-12-08_13-00", .failed(.transcribe))],
                          recording: "2026-12-08_13-00")

        XCTAssertEqual(Dictionary(uniqueKeysWithValues: result.map { ($0.meeting.name, $0.state) }), [
            "2026-12-08_09-00": .done,
            "2026-12-08_10-00": .inProgress,
            "2026-12-08_11-00": .inProgress,
            "2026-12-08_12-00": .failed,
            "2026-12-08_13-00": .recording,
        ])
    }

    func testTheNewestMeetingComesFirst() {
        let result = rows([("2026-12-07_16-00", .done), ("2025-12-31_23-59", .done), ("2026-12-08_10-30", .done)])

        XCTAssertEqual(result.map(\.meeting.name), ["2026-12-08_10-30", "2026-12-07_16-00", "2025-12-31_23-59"])
    }

    func testOfTwoMeetingsInTheSameMinuteTheLaterCreatedOneComesFirst() {
        let result = rows([("2026-12-08_10-30", .done), ("2026-12-08_10-30-10", .done), ("2026-12-08_10-30-2", .done)])

        XCTAssertEqual(result.map(\.meeting.name), ["2026-12-08_10-30-10", "2026-12-08_10-30-2", "2026-12-08_10-30"])
    }

    func testAFolderWhoseNameIsNotADateComesAfterTheDatedOnesByName() {
        let result = rows([("Notes from Anna", .done), ("2026-12-08_10-30", .done), ("budget 10", .done),
                           ("2026-12-08_10-30 copy", .done), ("Budget 9", .done), ("2026-12-07_16-00", .done)])

        XCTAssertEqual(result.map(\.meeting.name), ["2026-12-08_10-30", "2026-12-07_16-00",
                                                    "2026-12-08_10-30 copy", "Budget 9", "budget 10", "Notes from Anna"])
    }

    func testTheLibraryListsTheMeetingFoldersWithTheirDisplayTitles() throws {
        let root = try makeTemporaryDirectory()
        let named = try MeetingFolder.create(in: root, startingAt: localDate(2026, 12, 8, 10, 30))
        try named.saveDisplayTitle("Release planning")
        try named.write("# Summary", to: .summary)
        let unnamed = try MeetingFolder.create(in: root, startingAt: localDate(2026, 12, 8, 9, 0))
        try unnamed.write("# Transcript", to: .transcript)

        let result = MeetingLibrary.load(from: root, recording: nil, calendar: .current)

        XCTAssertEqual(result, [
            MeetingLibraryRow(meeting: named, title: "Release planning", start: localDate(2026, 12, 8, 10, 30), state: .done),
            MeetingLibraryRow(meeting: unnamed, title: "Meeting on 2026-12-08 at 09:00", start: localDate(2026, 12, 8, 9, 0),
                              state: .inProgress),
        ])
    }

    // MARK: Date line

    private let locale = Locale(identifier: "en_GB")
    /// Tuesday.
    private var now: Date { date(2026, 12, 8, 15, 0) }

    private func dateText(_ start: Date?) -> String {
        MeetingLibrary.dateText(start, now: now, calendar: calendar, locale: locale)
    }

    func testTheDateLineSaysTodayOrYesterdayWithTheTime() {
        XCTAssertEqual(dateText(date(2026, 12, 8, 0, 5)), "Today, 00:05")
        XCTAssertEqual(dateText(date(2026, 12, 7, 23, 50)), "Yesterday, 23:50")
    }

    func testAnOlderDateLineHasTheWeekdayAndTheDateAndTheYearOnlyWhenItIsNotThisYear() {
        XCTAssertEqual(dateText(date(2026, 12, 6, 23, 59)), "Sun 6 Dec, 23:59")
        XCTAssertEqual(dateText(date(2026, 1, 1, 9, 0)), "Thu 1 Jan, 09:00")
        XCTAssertEqual(dateText(date(2025, 12, 5, 14, 0)), "Fri, 5 Dec 2025, 14:00")
    }

    func testAFolderWithoutADateHasAnEmptyDateLine() {
        XCTAssertEqual(dateText(nil), "")
    }

    // MARK: Filter

    private lazy var today = MeetingLibraryRow(meeting: meeting("2026-12-08_10-30"), title: "Release planning",
                                               start: date(2026, 12, 8, 10, 30), state: .done)
    private lazy var friday = MeetingLibraryRow(meeting: meeting("2026-12-04_14-00"), title: "Café with Jörg",
                                                start: date(2026, 12, 4, 14, 0), state: .failed)
    private lazy var lastYear = MeetingLibraryRow(meeting: meeting("2025-11-20_09-00"), title: "Release retro",
                                                  start: date(2025, 11, 20, 9, 0), state: .done)
    private lazy var undated = MeetingLibraryRow(meeting: meeting("Budget"), title: "Budget", start: nil, state: .inProgress)
    private var all: [MeetingLibraryRow] { [today, friday, lastYear, undated] }

    private func filter(_ text: String) -> [MeetingLibraryRow] {
        MeetingLibrary.filter(all, by: text, now: now, calendar: calendar, locale: locale)
    }

    func testAnEmptyOrBlankFilterLeavesEveryRow() {
        XCTAssertEqual(filter(""), all)
        XCTAssertEqual(filter("  \n"), all)
    }

    func testTheFilterIgnoresCaseAndAccents() {
        XCTAssertEqual(filter("CAFE jorg"), [friday])
    }

    func testTheFilterMatchesTheDateLineAndTheFolderName() {
        XCTAssertEqual(filter("today"), [today])
        XCTAssertEqual(filter("dec"), [friday])
        XCTAssertEqual(filter("2026-12"), [today, friday])
        XCTAssertEqual(filter("14:00"), [friday])
    }

    func testEveryWordMustMatchSomewhereInAnyOrderAndTheRowsKeepTheirOrder() {
        XCTAssertEqual(filter("release"), [today, lastYear])
        XCTAssertEqual(filter("planning release"), [today])
        XCTAssertEqual(filter("2025 retro"), [lastYear])
        XCTAssertEqual(filter("release budget"), [])
    }

    // MARK: Selection

    func testTheSelectedRowIsTheRowOfTheShownMeetingNotTheSameRowNumber() {
        func row(in rows: [MeetingLibraryRow]) -> Int? {
            rows.firstIndex { $0.meeting == lastYear.meeting }
        }
        XCTAssertEqual(row(in: all), 2)
        XCTAssertEqual(row(in: filter("release")), 1)
        XCTAssertNil(row(in: filter("today")), "the filter hides it")
        XCTAssertEqual(row(in: filter("")), 2, "the cleared filter shows it again")
    }
}
