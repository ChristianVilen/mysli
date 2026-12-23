import XCTest
@testable import Mysli

/// Which rows the open menu shows. The menu has the real sections in the order of the app.
@MainActor
final class StatusMenuRowsTests: MeetingNotesTestCase {
    private var tools = Set(MysliTool.allCases)
    private var microphones: TestMicrophones!
    private var selectedMicrophone: MicrophoneDevice?
    private var statusMenu: StatusMenu!
    private let footer = ["Open Mysli", "Settings…", "Help", "Quit Mysli"]
    private let secrets = ["Release planning", "Daily sync", "Budget review"]

    override func tearDown() {
        statusMenu?.menuDidClose(statusMenu.menu)
        super.tearDown()
    }

    /// Opens the menu, or opens it again after a close.
    private func open() {
        if let statusMenu {
            statusMenu.menuDidClose(statusMenu.menu)
        } else {
            menu.removeAllItems()
            microphones = microphones ?? TestMicrophones()
            let keepAwake = KeepAwakeController(wakeManager: WakeManager(preventer: FakeSleepPreventer()),
                                                keepDisplayAwake: true, notifier: FakeNotifier())
            let isOn: (MysliTool) -> Bool = { [unowned self] in tools.contains($0) }
            statusMenu = StatusMenu(sections: [
                EnabledMenuSection(sut, isEnabled: { isOn(.meetings) }),
                ToolsMenuSection(isOn: isOn, combinations: { HotkeyShortcut.defaultCombinations }, start: { _ in }),
                EnabledMenuSection(MicrophoneMenuSection(microphones: microphones,
                                                         selected: { [unowned self] in selectedMicrophone },
                                                         choose: { [unowned self] in selectedMicrophone = $0 }),
                                   isEnabled: { isOn(.meetings) || isOn(.dictation) }),
                EnabledMenuSection(keepAwake, isEnabled: { isOn(.keepAwake) })
            ])
        }
        statusMenu.menuWillOpen(statusMenu.menu)
    }

    private var rows: [String] {
        statusMenu.menu.items.filter { !$0.isHidden }.map { item in
            item.isSeparatorItem ? "-" : item.view.map { "<\(type(of: $0))>" } ?? item.title
        }
    }

    private var firstGroup: [String] { Array(rows.prefix { $0 != "-" }) }

    private func row(_ title: String) throws -> NSMenuItem {
        try XCTUnwrap(statusMenu.menu.items.first { $0.title == title }, "\(rows)")
    }

    private var recentNotes: NSMenu { get throws { try XCTUnwrap(row("Recent Meeting Notes").submenu) } }

    private func click(_ item: NSMenuItem) throws {
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
    }

    private func meeting(_ title: String, startsIn minutes: Double, lasts: Double = 60) -> CalendarOccurrence {
        let start = clock.addingTimeInterval(minutes * 60)
        return CalendarOccurrence(id: .init(calendar: "work", item: title, originalOccurrence: nil), title: title,
                                  start: start, end: start.addingTimeInterval(lasts * 60))
    }

    @discardableResult
    private func doneMeeting(_ title: String, at date: Date) throws -> MeetingFolder {
        let meeting = try MeetingFolder.create(in: root, startingAt: date)
        try meeting.saveMetadata(title: title, seriesID: nil)
        try meeting.write("**[00:00:01] Them:** Hello", to: .transcript)
        try meeting.write("# \(title)", to: .summary)
        return meeting
    }

    /// Every text that the menu can show or that VoiceOver can read, also in the submenus.
    private func texts(in menu: NSMenu) -> [String] {
        [menu.title] + menu.items.flatMap { item in
            [item.title, item.toolTip, item.subtitle, item.attributedTitle?.string,
             item.accessibilityLabel(), item.accessibilityTitle(), item.accessibilityHelp()].compactMap { $0 }
                + (item.submenu.map(texts) ?? [])
        }
    }

    private func assertNoTitleShows(_ situation: String, line: UInt = #line) {
        let leaks = texts(in: statusMenu.menu).filter { text in secrets.contains { text.contains($0) } }
        XCTAssertEqual(leaks, [], situation, line: line)
    }

    // MARK: - Groups

    func testTheIdleMenuWithEveryToolOn() throws {
        upcoming = [meeting("Release planning", startsIn: 12)]
        try doneMeeting("Daily sync", at: localDate(2026, 10, 23, 9, 0))
        open()
        XCTAssertEqual(rows, ["Record Release planning · in 12 min", "Start Recording Meeting",
                              "Latest Notes", "Daily sync", "Recent Meeting Notes", "Meetings…", "-",
                              "Capture Area", "Capture Full Screen", "Clipboard History", "-",
                              "Microphone", "-", "<KeepAwakePanelView>", "-"] + footer)
        XCTAssertTrue(try row("Latest Notes").isSectionHeader)
    }

    func testAGroupShowsOnlyWithItsToolAndNoSeparatorIsLeftOver() {
        tools = []
        open()
        XCTAssertEqual(rows, footer)

        tools = [.screenshots]
        open()
        XCTAssertEqual(rows, ["Capture Area", "Capture Full Screen", "-"] + footer)

        tools = [.launcher, .keepAwake, .windows]
        open()
        XCTAssertEqual(rows, ["<KeepAwakePanelView>", "-"] + footer)

        tools = [.dictation, .clipboard]
        open()
        XCTAssertEqual(rows, ["Clipboard History", "-", "Microphone", "-"] + footer)
    }

    func testASeparatorFollowsItsGroupWhileTheMenuIsOpen() {
        let changing = ChangingSection()
        let menu = StatusMenu(sections: [changing])
        statusMenu = menu
        menu.menuWillOpen(menu.menu)
        XCTAssertEqual(rows, ["Changing", "-"] + footer)
        changing.item.isHidden = true
        XCTAssertEqual(rows, footer)
        changing.item.isHidden = false
        XCTAssertEqual(rows, ["Changing", "-"] + footer)
        menu.updateHotkeyHealth(HotkeyHealth(issues: [.init(shortcut: .tileLeft, failure: .releaseFailed(-50))]))
        changing.item.isHidden = true
        XCTAssertEqual(rows.filter { $0 == "-" }.count, 1, "\(rows)")
    }

    // MARK: - The next meeting

    func testTheNextMeetingRowNamesTheMeetingThatStartsClosestToNow() {
        let cases: [(name: String, upcoming: [CalendarOccurrence], row: String?)] = [
            ("rounded up", [meeting("A", startsIn: 11.2)], "Record A · in 12 min"),
            ("exactly one minute", [meeting("A", startsIn: 1)], "Record A · in 1 min"),
            ("less than a minute before", [meeting("A", startsIn: 0.9)], "Record A · now"),
            ("less than a minute after", [meeting("A", startsIn: -0.9)], "Record A · now"),
            ("rounded down", [meeting("A", startsIn: -4.9)], "Record A · started 4 min ago"),
            ("an hour before", [meeting("A", startsIn: 60)], "Record A · in 1 h"),
            ("more than an hour after", [meeting("A", startsIn: -65, lasts: 90)], "Record A · started 1 h 5 min ago"),
            ("more than an hour before", [meeting("A", startsIn: 61)], "Next: A at 15:03"),
            ("the closest start", [meeting("A", startsIn: -50), meeting("B", startsIn: 10)], "Record B · in 10 min"),
            ("the first of two equals", [meeting("A", startsIn: -10), meeting("B", startsIn: 10)], "Record A · started 10 min ago"),
            ("one that ended", [meeting("A", startsIn: -30, lasts: 30), meeting("B", startsIn: 120)], "Next: B at 16:02"),
            ("tomorrow", [meeting("A", startsIn: 10 * 60)], nil),
            ("nothing", [], nil)
        ]
        for (name, upcoming, row) in cases {
            self.upcoming = upcoming
            open()
            XCTAssertEqual(firstGroup.first, row ?? "Start Recording Meeting", name)
        }
    }

    func testTheNextMeetingRowFollowsTheClockAndRecordsItsMeeting() throws {
        let next = meeting("Release planning", startsIn: 61)
        upcoming = [next]
        open()
        XCTAssertFalse(try row("Next: Release planning at 15:03").isEnabled)
        clock += 60
        statusMenu.menu.update()
        statusMenu.tick()
        let record = try row("Record Release planning · in 1 h")
        statusMenu.menu.update()
        XCTAssertTrue(record.isEnabled)
        try click(record)
        XCTAssertEqual(recordedOccurrences, [next])
    }

    func testALongTitleNeverWidensTheMenuAndIsWholeForTheTooltipAndVoiceOver() throws {
        for (hour, title) in [String(repeating: "A", count: 120), String(repeating: "🇫🇮", count: 60)].enumerated() {
            upcoming = [meeting(title, startsIn: -14)]
            try doneMeeting(title, at: localDate(2026, 10, 23, 9 + hour, 0))
            open()
            let keepAwake = try XCTUnwrap(statusMenu.menu.items.compactMap { $0.view as? KeepAwakePanelView }.first)
            XCTAssertEqual(statusMenu.menu.size.width, keepAwake.fittingSize.width)
            XCTAssertLessThanOrEqual(try recentNotes.size.width, keepAwake.fittingSize.width)
            let latest = try XCTUnwrap(statusMenu.menu.item(at: statusMenu.menu.index(of: row("Latest Notes")) + 1))
            for (item, before, after) in [(try row(firstGroup[0]), "Record ", "… · started 14 min ago"),
                                          (latest, "", "…"), (try recentNotes.items[0], "", "…")] {
                XCTAssertTrue(item.title.hasPrefix(before) && item.title.hasSuffix(after), item.title)
                let shown = item.title.dropFirst(before.count).dropLast(after.count)
                XCTAssertTrue(!shown.isEmpty && title.hasPrefix(shown), "whole characters: \(item.title)")
                XCTAssertEqual(item.toolTip, title)
                XCTAssertTrue(item.accessibilityLabel()?.contains(title) == true)
            }
        }
    }

    // MARK: - Notes

    func testTheLatestNotesAreTheNewestFinishedMeetingAlsoWhenFiveNewerOnesAreNot() throws {
        try doneMeeting("Budget review", at: localDate(2026, 10, 20, 9, 0))
        let automaticTitle = "Meeting on 2026-10-21 at 09:00"
        let latest = try doneMeeting(automaticTitle, at: localDate(2026, 10, 21, 9, 0))
        for hour in 8...13 { try leftoverMeeting(at: localDate(2026, 10, 22, hour, 0), transcript: true) }
        open()
        try click(try row(automaticTitle))
        XCTAssertEqual(viewedMeetings, [latest])
    }

    func testWithoutAFinishedMeetingRecentNotesOnlyOpensTheFolder() throws {
        open()
        XCTAssertEqual(firstGroup, ["Start Recording Meeting", "Recent Meeting Notes", "Meetings…"])
        XCTAssertEqual(try recentNotes.items.map(\.title), ["Open Meetings Folder"])
        try click(try recentNotes.items[0])
        XCTAssertEqual(opened, [root])
    }

    func testTheRecordingMenu() async throws {
        try doneMeeting("Daily sync", at: localDate(2026, 10, 23, 9, 0))
        upcoming = [meeting("Budget review", startsIn: 5)]
        _ = await recorder.startRecording(title: "Release planning")
        open()
        XCTAssertEqual(firstGroup, ["● Recording · 0:00 · Release planning", "<RecordingAudioMeterView>", "Pause Recording",
                                    "Stop Recording Meeting", "Write Meeting Notes…", "Hide Meeting Controls",
                                    "Restore Default Position", "Latest Notes", "Daily sync",
                                    "Recent Meeting Notes", "Meetings…"])
        let recent = try recentNotes.items.map { $0.isSeparatorItem ? "-" : $0.title }
        XCTAssertEqual(recent, ["Release planning", "Daily sync", "-", "Open Meetings Folder"])
    }

    // MARK: - Microphone

    func testTheMicrophoneRowShowsWithAChoiceOrWithAMissingMicrophone() throws {
        microphones = TestMicrophones()
        open()
        XCTAssertTrue(rows.contains("Microphone"))
        XCTAssertEqual(microphones.reads, 1, "one read for each opening")
        let submenu = try XCTUnwrap(row("Microphone").submenu)
        submenu.performActionForItem(at: try XCTUnwrap(submenu.items.firstIndex {
            MicrophoneOption(menuItem: $0)?.device == TestMicrophones.desk
        }))
        XCTAssertEqual(selectedMicrophone, TestMicrophones.desk)

        microphones.devices.all = [TestMicrophones.builtIn]
        open()
        XCTAssertTrue(rows.contains("Microphone"), "the saved one is not connected")
        let missing = try XCTUnwrap(submenu.items.first { $0.state == .on })
        XCTAssertEqual(MicrophoneOption(menuItem: missing)?.device, TestMicrophones.desk)
        XCTAssertFalse(missing.isEnabled)

        selectedMicrophone = TestMicrophones.builtIn
        open()
        XCTAssertFalse(rows.contains("Microphone"), "nothing to choose")
        selectedMicrophone = nil
        open()
        XCTAssertFalse(rows.contains("Microphone"), "nothing to choose")
    }

    // MARK: - Screen sharing

    func testNoTitleShowsInTheIdleMenuWhileTheScreenIsShared() throws {
        let latest = try doneMeeting("Daily sync", at: localDate(2026, 10, 23, 9, 0))
        let next = meeting("Release planning", startsIn: 12)
        upcoming = [next]
        open()
        XCTAssertEqual(texts(in: statusMenu.menu).filter { $0.contains("Daily sync") }.isEmpty, false)

        screenShared = true
        open()
        assertNoTitleShows("opened again after an opening with titles")
        statusMenu.tick()
        assertNoTitleShows("after a tick")
        XCTAssertEqual(firstGroup, ["Record Next Meeting · in 12 min", "Start Recording Meeting", "Latest Notes",
                                    "Latest Notes · summary ready", "Recent Meeting Notes", "Meetings…"])
        XCTAssertEqual(try recentNotes.items.map { $0.isSeparatorItem ? "-" : $0.title },
                       ["Titles hidden while screen sharing", "-", "Open Meetings Folder"])
        try click(try row("Record Next Meeting · in 12 min"))
        try click(try row("Latest Notes · summary ready"))
        XCTAssertEqual(recordedOccurrences, [next])
        XCTAssertEqual(viewedMeetings, [latest])

        upcoming = [meeting("Budget review", startsIn: 61)]
        open()
        assertNoTitleShows("a later meeting")
        XCTAssertEqual(firstGroup.first, "Next meeting at 15:03")

        screenShared = false
        open()
        XCTAssertEqual(firstGroup.first, "Next: Budget review at 15:03")
        XCTAssertEqual(try recentNotes.items.first?.title, "Daily sync")
    }

    func testNoTitleShowsWhileTheScreenIsSharedAndAMeetingRecords() async throws {
        screenShared = true
        try doneMeeting("Daily sync", at: localDate(2026, 10, 23, 9, 0))
        _ = await recorder.startRecording(title: "Release planning")
        open()
        assertNoTitleShows("recording")
        XCTAssertEqual(firstGroup.first, "● Recording · 0:00")
        recorder.pause()
        assertNoTitleShows("a change of the recorder while the menu is open")
        recorder.stopRecording()
        assertNoTitleShows("the recording ended while the menu is open")
    }

    func testNoTitleShowsInTheProgressWhileTheScreenIsShared() async throws {
        screenShared = true
        transcriber = SuspendedTranscriber()
        sut = makeController()
        let folder = try leftoverMeeting(at: localDate(2026, 10, 22, 9, 0))
        try folder.saveMetadata(title: "Budget review", seriesID: nil)
        open()
        sut.resumeUnfinished()
        await waitUntil { [unowned self] in rows.contains("Transcribing") }
        XCTAssertTrue(rows.contains("Transcribing"), "\(rows)")
        assertNoTitleShows("progress that starts while the menu is open")
    }

    func testAListingThatArrivesWhileTheMenuIsOpenShowsNoTitle() throws {
        screenShared = true
        var deliveries: [@MainActor (MeetingListing) -> Void] = []
        listMeetings = { _, deliver in deliveries.append(deliver) }
        sut = makeController()
        let done = try doneMeeting("Daily sync", at: localDate(2026, 10, 23, 9, 0))
        open()
        try XCTUnwrap(deliveries.last)(MeetingListing(newest: [done], latestDone: done))
        XCTAssertTrue(rows.contains("Latest Notes · summary ready"), "\(rows)")
        assertNoTitleShows("a late listing")
    }

    func testEachOpeningAsksOneTimeWhetherTheScreenIsShared() {
        open()
        statusMenu.tick()
        XCTAssertEqual(screenShareQuestions, 1)
        open()
        XCTAssertEqual(screenShareQuestions, 2)
    }
}

@MainActor
private final class ChangingSection: MenuSection {
    let item = NSMenuItem(title: "Changing", action: nil, keyEquivalent: "")
    func buildMenuSection(into menu: NSMenu) { menu.addItem(item) }
    func menuWillOpen() {}
    func menuTick() {}
}
