import XCTest
import AppKit
@testable import Mysli

@MainActor
final class DictationPanelTests: XCTestCase {
    func testNewListeningDuringNoticeMovesToFocusedScreenWithoutReadingOnLevelUpdates() {
        var screen = NSRect(x: 0, y: 0, width: 1200, height: 800)
        var reads = 0
        let panel = DictationPanel(screenFrame: { reads += 1; return screen },
                                   reduceTransparency: { true }, reduceMotion: { true })
        defer { panel.close() }
        panel.show(.listening(level: 0.1, warning: false, microphone: nil))
        panel.show(.unpolished)
        screen = NSRect(x: 1200, y: 40, width: 1000, height: 800)
        panel.show(.listening(level: 0.2, warning: false, microphone: nil))
        XCTAssertEqual(panel.frame.midX, 1700)
        XCTAssertEqual(panel.frame.minY, 64)
        panel.show(.listening(level: 0.8, warning: true, microphone: nil))
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(panel.frame.midX, 1700)
    }

    func testPanelNeverTakesFocusAndPlacesWithinChosenScreen() {
        let panel = DictationPanel(screenFrame: { NSRect(x: 900, y: 40, width: 1200, height: 800) },
                                   reduceTransparency: { true })
        defer { panel.close() }
        panel.show(.listening(level: 0.6, warning: false, microphone: nil))
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)
        XCTAssertTrue(panel.ignoresMouseEvents)
        XCTAssertEqual(panel.frame.midX, 1500)
        XCTAssertGreaterThan(panel.frame.minY, 40)
        XCTAssertEqual(panel.meter.doubleValue, 0.6, accuracy: 0.001)
        XCTAssertTrue(panel.isVisible)
        panel.show(.idle)
        XCTAssertFalse(panel.isVisible)
    }

    func testNoticesDifferByShapeAndEachShowsAMessage() {
        let panel = DictationPanel(screenFrame: { NSRect(x: 0, y: 0, width: 1200, height: 800) },
                                   reduceTransparency: { true })
        defer { panel.close() }
        var symbols: Set<String> = []
        for notice in [DictationPresentation.unpolished, .error, .noSpeech(microphone: nil)] {
            panel.show(notice)
            symbols.insert(panel.stateSymbol)
            XCTAssertEqual(visibleText(panel).filter { !$0.isEmpty }.count, 1, "\(notice)")
        }
        XCTAssertEqual(symbols.count, 3)
        let noticeWidth = panel.frame.width
        panel.show(.transcribing)
        panel.layoutIfNeeded()
        XCTAssertLessThan(panel.frame.width, noticeWidth, "the hidden message keeps the pill wide")
    }

    func testListeningAndNoSpeechShowAndSpeakTheMicrophoneInUse() {
        let panel = DictationPanel(screenFrame: { NSRect(x: 0, y: 0, width: 1200, height: 800) },
                                   reduceTransparency: { true })
        defer { panel.close() }
        for state in [DictationPresentation.listening(level: 0.2, warning: false, microphone: "Desk Mic"),
                      .listening(level: 0.2, warning: true, microphone: "Desk Mic"), .noSpeech(microphone: "Desk Mic")] {
            panel.show(state)
            XCTAssertTrue(visibleText(panel).contains { $0.contains("Desk Mic") }, "\(state)")
            XCTAssertTrue(descendants(panel.contentView!).contains {
                !($0 is NSTextField) && $0.accessibilityLabel()?.contains("Desk Mic") == true
            }, "\(state)")
        }
        panel.show(.listening(level: 0.2, warning: false, microphone: nil))
        XCTAssertTrue(visibleText(panel).isEmpty)
    }

    func testSwitchableNoSpeechAcceptsClicksWithoutTakingFocusAndOpensMicrophoneMenu() {
        let jabra = DictationInputDevice(uid: "jabra", name: "Jabra Headset")
        let builtIn = DictationTestMicrophones.builtIn
        let devices = DictationInputDevices(all: [builtIn, jabra], systemDefault: jabra)
        var pickUID: String? = builtIn.uid
        var menuOpens = 0
        var menuCloses: [Bool] = []
        var selected: [DictationMicrophoneOption] = []

        let panel = DictationPanel(screenFrame: { NSRect(x: 0, y: 0, width: 1200, height: 800) },
                                   reduceTransparency: { true }, reduceMotion: { true },
                                   presentMenu: { menu, _ in
                                       guard let uid = pickUID,
                                             let index = menu.items.firstIndex(where: {
                                                 DictationMicrophoneOption(menuItem: $0)?.device?.uid == uid
                                             }) else { return }
                                       menu.performActionForItem(at: index)
                                   })
        defer { panel.close() }
        panel.microphoneMenuItems = {
            DictationMicrophoneOption.menuItems(selected: nil, devices: devices)
        }
        panel.onMicrophoneMenuWillOpen = { menuOpens += 1 }
        panel.onMicrophoneMenuDidClose = { menuCloses.append($0) }
        panel.onSelectMicrophone = { selected.append($0) }

        panel.show(.noSpeech(microphone: "Jabra Headset", canSwitchMicrophone: false))
        XCTAssertTrue(panel.ignoresMouseEvents)
        XCTAssertTrue(panel.switchButton.isHidden)

        panel.show(.noSpeech(microphone: "Jabra Headset", canSwitchMicrophone: true))
        XCTAssertFalse(panel.ignoresMouseEvents)
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)
        XCTAssertFalse(panel.switchButton.isHidden)
        let wideWidth = panel.frame.width

        panel.switchButton.performClick(nil)
        XCTAssertEqual(menuOpens, 1)
        XCTAssertEqual(selected.map(\.device), [builtIn])
        XCTAssertEqual(menuCloses, [true])

        pickUID = nil
        panel.switchButton.performClick(nil)
        XCTAssertEqual(menuOpens, 2)
        XCTAssertEqual(selected.count, 1)
        XCTAssertEqual(menuCloses, [true, false])

        panel.show(.microphoneSwitched("MacBook Pro Microphone"))
        XCTAssertTrue(panel.ignoresMouseEvents)
        XCTAssertTrue(panel.switchButton.isHidden)
        XCTAssertTrue(visibleText(panel).contains { $0.contains("MacBook Pro Microphone") })

        panel.show(.transcribing)
        panel.layoutIfNeeded()
        XCTAssertLessThan(panel.frame.width, wideWidth)
    }

    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

    private func visibleText(_ panel: DictationPanel) -> [String] {
        descendants(panel.contentView!).compactMap { $0 as? NSTextField }.filter { !$0.isHiddenOrHasHiddenAncestor }.map(\.stringValue)
    }

    // Opt-in native renders use only synthetic state. Set TEST_RUNNER_MYSLI_DICTATION_SNAPSHOTS for xcodebuild.
    func testWritesPictures() throws {
        guard let path = ProcessInfo.processInfo.environment["MYSLI_DICTATION_SNAPSHOTS"] else {
            throw XCTSkip("Set MYSLI_DICTATION_SNAPSHOTS to write native renders.")
        }
        let folder = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for solid in [false, true] {
            let panel = DictationPanel(screenFrame: { NSRect(x: 0, y: 0, width: 1200, height: 800) },
                                       reduceTransparency: { solid })
            defer { panel.close() }
            for (name, state) in [("listen", DictationPresentation.listening(level: 0.6, warning: false, microphone: "MacBook Pro Microphone")),
                                  ("limit", .listening(level: 0.8, warning: true, microphone: "MacBook Pro Microphone")),
                                  ("progress", .polishing), ("fallback", .unpolished),
                                  ("quiet", .noSpeech(microphone: "MacBook Pro Microphone")), ("error", .error)] {
                panel.show(state)
                for (theme, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                    panel.appearance = NSAppearance(named: appearance)
                    panel.show(state)
                    let view = try XCTUnwrap(panel.contentView)
                    view.layoutSubtreeIfNeeded()
                    let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                    view.cacheDisplay(in: view.bounds, to: bitmap)
                    let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    try data.write(to: folder.appendingPathComponent("\(name)-\(theme)-\(solid ? "solid" : "glass").png"))
                }
            }
        }
    }
}
