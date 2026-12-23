import AppKit
import XCTest
@testable import Mysli

/// The meeting audio row on the Meetings page.
@MainActor
final class SettingsMeetingAudioTests: XCTestCase {
    private var defaults: UserDefaults!
    private var sut: SettingsWindowController!
    private var counts: [@MainActor (MeetingAudioUsage?) -> Void] = []
    private var endedQuestions = 0

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: "SettingsMeetingAudioTests")!
        let settings = Settings(defaults: defaults, loginItem: FakeLoginItem())
        settings.meetingsFolder = URL(fileURLWithPath: "/Users/example/Meetings")
        sut = SettingsWindowController(
            settings: settings, apiKeys: APIKeys(store: InMemoryAPIKeyStore(), check: { _, _ in }),
            meetingAudio: MeetingAudioServices(
                count: { [unowned self] deliver in
                    counts.append(deliver)
                    return nil
                },
                cleanUp: { _ in nil },
                ask: { [unowned self] _, _, _ in { [unowned self] in endedQuestions += 1 } }),
            chooseFolder: { _, _, completion in completion(URL(fileURLWithPath: "/Users/example/Notes")) },
            present: { _ in }, activation: .fake())
    }

    override func tearDown() {
        sut.close()
        sut = nil
        defaults.removePersistentDomain(forName: "SettingsMeetingAudioTests")
        super.tearDown()
    }

    private func fire(_ control: NSControl) {
        _ = control.sendAction(control.action, to: control.target)
    }

    private func deliverCount() {
        let root = URL(fileURLWithPath: "/Users/example/Meetings")
        counts.last?(MeetingAudioUsage(root: root, totalBytes: 2, cleanable: [
            .init(folder: MeetingFolder(url: root.appendingPathComponent("Sync")), bytes: 1)
        ]))
    }

    func testOnlyTheMeetingsPageCountsWhenItOpensBecomesKeyAndChangesFolder() {
        sut.show(.meetings)
        XCTAssertEqual(counts.count, 1)

        sut.show(.general)
        sut.hostedDidBecomeKey()
        XCTAssertEqual(counts.count, 1, "another page")

        sut.show(.meetings)
        XCTAssertEqual(counts.count, 2)
        sut.hostedDidBecomeKey()
        XCTAssertEqual(counts.count, 3)
        fire(sut.chooseMeetingsFolder)
        XCTAssertEqual(counts.count, 4)
    }

    func testTheQuestionEndsWithTheOtherSheets() {
        sut.show(.meetings)
        deliverCount()
        fire(sut.meetingAudioRow.button)

        sut.dismissActiveSheets()

        XCTAssertEqual(endedQuestions, 1)
    }

    func testTheSearchGivesTheFocusToTheButtonWhenTheCountTurnsItOn() {
        sut.sidebar.searchField.stringValue = "clean up recordings"
        fire(sut.sidebar.searchField)
        fire(sut.sidebar.tableView)
        XCTAssertTrue(sut.window?.firstResponder === sut.chooseMeetingsFolder, "the button is still off")

        deliverCount()

        XCTAssertTrue(sut.window?.firstResponder === sut.meetingAudioRow.button)
    }
}
