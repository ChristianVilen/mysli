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

    func testEveryMessageFitsInThePill() {
        let panel = DictationPanel(screenFrame: { NSRect(x: 0, y: 0, width: 1200, height: 800) },
                                   reduceTransparency: { true }, reduceMotion: { true })
        defer { panel.close() }
        let microphone = "Someone’s AirPods Pro"
        for state in DictationProblem.allCases.map(DictationPresentation.error)
            + notPastedStates.map(\.state)
            + [.stillWorking, .noSpeech(microphone: microphone), .noSpeech(microphone: microphone, canSwitchMicrophone: true)] {
            panel.show(state)
            panel.contentView?.layoutSubtreeIfNeeded()
            for field in descendants(panel.contentView!).compactMap({ $0 as? NSTextField }) where !field.isHiddenOrHasHiddenAncestor {
                XCTAssertGreaterThanOrEqual(field.frame.width + 0.5, field.intrinsicContentSize.width, field.stringValue)
            }
        }
    }

    func testTheFirstSoundDoesNotMoveThePill() {
        var reads = 0
        let panel = DictationPanel(screenFrame: { reads += 1; return NSRect(x: 0, y: 0, width: 1200, height: 800) },
                                   reduceTransparency: { true }, reduceMotion: { true })
        defer { panel.close() }
        panel.show(.startingMicrophone)
        panel.show(.listening(level: 0.1, warning: false, microphone: nil))
        XCTAssertEqual(reads, 1)
    }

    func testPanelNeverTakesFocusAndPlacesWithinChosenScreen() {
        let panel = DictationPanel(screenFrame: { NSRect(x: 900, y: 40, width: 1200, height: 800) },
                                   reduceTransparency: { true }, reduceMotion: { true })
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
                                   reduceTransparency: { true }, reduceMotion: { true })
        defer { panel.close() }
        var symbols: Set<String> = []
        for notice in [DictationPresentation.unpolished, .notPasted(.failed, inHistory: true), .noSpeech(microphone: nil)] {
            panel.show(notice)
            symbols.insert(panel.stateSymbol)
            XCTAssertEqual(visibleText(panel).filter { !$0.isEmpty }.count, 1, "\(notice)")
        }
        XCTAssertEqual(symbols.count, 3)
        panel.show(.notPasted(.failed, inHistory: true))
        let noticeWidth = panel.frame.width
        panel.show(.transcribing)
        panel.layoutIfNeeded()
        XCTAssertLessThan(panel.frame.width, noticeWidth, "the hidden message keeps the pill wide")
    }

    func testListeningAndNoSpeechShowAndSpeakTheMicrophoneInUse() {
        let panel = DictationPanel(screenFrame: { NSRect(x: 0, y: 0, width: 1200, height: 800) },
                                   reduceTransparency: { true })
        defer { panel.close() }
        for (state, isWritten) in [(DictationPresentation.listening(level: 0.2, warning: false, microphone: "Desk Mic"), true),
                                   (.listening(level: 0.2, warning: true, microphone: "Desk Mic"), false),
                                   (.noSpeech(microphone: "Desk Mic"), true)] {
            panel.show(state)
            XCTAssertEqual(visibleText(panel).contains { $0.contains("Desk Mic") }, isWritten, "\(state)")
            XCTAssertTrue(descendants(panel.contentView!).contains {
                !($0 is NSTextField) && $0.accessibilityLabel()?.contains("Desk Mic") == true
            }, "\(state)")
        }
        panel.show(.listening(level: 0.2, warning: false, microphone: nil))
        XCTAssertTrue(visibleText(panel).isEmpty)
    }

    func testSwitchableNoSpeechAcceptsClicksWithoutTakingFocusAndOpensMicrophoneMenu() {
        let jabra = MicrophoneDevice(uid: "jabra", name: "Jabra Headset")
        let builtIn = TestMicrophones.builtIn
        let devices = MicrophoneDevices(all: [builtIn, jabra], systemDefault: jabra)
        var pickUID: String? = builtIn.uid
        var menuOpens = 0
        var menuCloses = 0
        var selected: [MicrophoneDevice?] = []

        let panel = DictationPanel(screenFrame: { NSRect(x: 0, y: 0, width: 1200, height: 800) },
                                   reduceTransparency: { true }, reduceMotion: { true },
                                   presentMenu: { menu, _ in
                                       guard let uid = pickUID,
                                             let index = menu.items.firstIndex(where: {
                                                 MicrophoneOption(menuItem: $0)?.device?.uid == uid
                                             }) else { return }
                                       menu.performActionForItem(at: index)
                                   })
        defer { panel.close() }
        panel.microphoneMenuItems = { target, action in
            MicrophoneOption.menuItems(selected: nil, devices: devices, target: target, action: action)
        }
        panel.onMicrophoneMenuWillOpen = { menuOpens += 1 }
        panel.onMicrophoneMenuDidClose = { menuCloses += 1 }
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

        panel.switchButton.sendAction(panel.switchButton.action, to: panel.switchButton.target)
        XCTAssertEqual(menuOpens, 1)
        XCTAssertEqual(selected, [builtIn])
        XCTAssertEqual(menuCloses, 1)

        pickUID = nil
        panel.switchButton.sendAction(panel.switchButton.action, to: panel.switchButton.target)
        XCTAssertEqual(menuOpens, 2)
        XCTAssertEqual(selected.count, 1)
        XCTAssertEqual(menuCloses, 2)

        panel.show(.microphoneSwitched("MacBook Pro Microphone"))
        XCTAssertTrue(panel.ignoresMouseEvents)
        XCTAssertTrue(panel.switchButton.isHidden)
        XCTAssertTrue(visibleText(panel).contains { $0.contains("MacBook Pro Microphone") })

        panel.show(.transcribing)
        panel.layoutIfNeeded()
        XCTAssertLessThan(panel.frame.width, wideWidth)
    }

    func testAuroraRimReactsToMicrophoneLevelAndHonorsReduceMotion() {
        var reduced = false
        let panel = DictationPanel(screenFrame: { NSRect(x: 0, y: 0, width: 1200, height: 800) },
                                   reduceTransparency: { true }, reduceMotion: { reduced })
        defer { panel.close() }

        panel.show(.listening(level: 0.1, warning: false, microphone: nil))
        XCTAssertEqual(panel.auroraRim.mode, .aurora(level: 0.1, warning: false))
        XCTAssertTrue(panel.auroraRim.isRotating)
        let quietOpacity = panel.auroraRim.rimOpacity
        let quietWidth = panel.auroraRim.rimLineWidth

        panel.show(.listening(level: 0.9, warning: false, microphone: nil))
        XCTAssertGreaterThan(panel.auroraRim.rimOpacity, quietOpacity)
        XCTAssertGreaterThan(panel.auroraRim.rimLineWidth, quietWidth)
        XCTAssertTrue(panel.auroraRim.isRotating)

        reduced = true
        panel.show(.listening(level: 0.9, warning: true, microphone: nil))
        XCTAssertEqual(panel.auroraRim.mode, .aurora(level: 0.9, warning: true))
        XCTAssertFalse(panel.auroraRim.isRotating)

        panel.show(.unpolished)
        XCTAssertEqual(panel.auroraRim.mode, .hidden)
        XCTAssertFalse(panel.auroraRim.isRotating)
    }

    func testWaveformBarsInterpolateWithSpringAndRespectReduceMotion() {
        let quiet = DictationWaveformView.barHeights(for: 0.0, phase: 0, barCount: 9, minHeight: 4.5, maxHeight: 20)
        let conversational = DictationWaveformView.barHeights(for: 0.15, phase: 0, barCount: 9, minHeight: 4.5, maxHeight: 20)
        let loud = DictationWaveformView.barHeights(for: 0.9, phase: 0, barCount: 9, minHeight: 4.5, maxHeight: 20)
        XCTAssertEqual(quiet.count, 9)
        XCTAssertGreaterThan(conversational[4] - quiet[4], 4.5, "normal speech should visibly lift the center bar")
        XCTAssertGreaterThan(loud[4], conversational[4])
        XCTAssertGreaterThan(loud[4], loud[0])
        XCTAssertEqual(loud[0], loud[8], accuracy: 0.001)

        var reduced = false
        let panel = DictationPanel(screenFrame: { NSRect(x: 0, y: 0, width: 1200, height: 800) },
                                   reduceTransparency: { true }, reduceMotion: { reduced })
        defer { panel.close() }
        panel.show(.listening(level: 0.7, warning: false, microphone: nil))
        XCTAssertTrue(panel.meter.usesSpringAnimation)
        XCTAssertEqual(panel.meter.doubleValue, 0.7, accuracy: 0.001)

        reduced = true
        panel.show(.listening(level: 0.7, warning: false, microphone: nil))
        XCTAssertFalse(panel.meter.usesSpringAnimation)
    }

    func testPolishingShimmerAndPastedCheckmarkHonorReduceMotion() {
        var reduced = false
        let panel = DictationPanel(screenFrame: { NSRect(x: 0, y: 0, width: 1200, height: 800) },
                                   reduceTransparency: { true }, reduceMotion: { reduced })
        defer { panel.close() }

        panel.show(.polishing)
        panel.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(panel.shimmer.isShimmering)
        XCTAssertEqual(panel.auroraRim.mode, .hidden)
        XCTAssertTrue(panel.ignoresMouseEvents)

        reduced = true
        panel.show(.polishing)
        XCTAssertFalse(panel.shimmer.isShimmering)

        reduced = false
        panel.show(.pasted)
        XCTAssertFalse(panel.shimmer.isShimmering)
        XCTAssertFalse(panel.checkmark.isHidden)
        XCTAssertTrue(panel.checkmark.hasDrawAnimation)
        XCTAssertEqual(panel.auroraRim.mode, .pasted)
        XCTAssertTrue(visibleText(panel).contains("Pasted"))
        XCTAssertTrue(panel.ignoresMouseEvents)
        XCTAssertFalse(panel.canBecomeKey)

        reduced = true
        panel.show(.pasted)
        XCTAssertFalse(panel.checkmark.isHidden)
        XCTAssertFalse(panel.checkmark.hasDrawAnimation)
    }

    func testCancelDismissesWithShrinkAndFadeAndAllowsImmediateReShow() {
        let panel = DictationPanel(screenFrame: { NSRect(x: 0, y: 0, width: 1200, height: 800) },
                                   reduceTransparency: { true }, reduceMotion: { false })
        defer { panel.close() }

        panel.show(.listening(level: 0.4, warning: false, microphone: nil))
        XCTAssertTrue(panel.isVisible)
        XCTAssertFalse(panel.isDismissing)

        panel.show(.idle)
        XCTAssertTrue(panel.isDismissing)
        XCTAssertTrue(panel.lastDismissWasCancel)
        XCTAssertEqual(panel.auroraRim.mode, .hidden)
        XCTAssertTrue(panel.ignoresMouseEvents)

        // Pressing dictation again mid-dismiss cancels the fade and restores the pill immediately.
        panel.show(.listening(level: 0.5, warning: false, microphone: nil))
        XCTAssertFalse(panel.isDismissing)
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(panel.auroraRim.mode, .aurora(level: 0.5, warning: false))

        // Disabled always hides immediately without lingering.
        panel.show(.disabled)
        XCTAssertFalse(panel.isDismissing)
        XCTAssertFalse(panel.isVisible)
    }

    func testALevelUpdateKeepsTheEntrance() throws {
        let panel = DictationPanel(screenFrame: { NSRect(x: 0, y: 0, width: 1200, height: 800) },
                                   reduceTransparency: { true }, reduceMotion: { false })
        defer { panel.close() }
        panel.show(.listening(level: 0.1, warning: false, microphone: nil))
        let startAlpha = panel.alphaValue
        let layer = try XCTUnwrap(panel.contentView?.layer)
        let entrance = try XCTUnwrap(layer.animationKeys())

        panel.show(.listening(level: 0.6, warning: false, microphone: nil))

        XCTAssertEqual(panel.alphaValue, startAlpha)
        XCTAssertEqual(layer.animationKeys(), entrance)
        XCTAssertEqual(panel.meter.doubleValue, 0.6, accuracy: 0.001)
    }

    func testALevelUpdateDoesNotRestartTheWidthMorph() {
        var morphs: [NSRect] = []
        // This runner leaves the window as it is, so the window stays in the middle of a morph.
        let panel = DictationPanel(screenFrame: { NSRect(x: 0, y: 0, width: 1200, height: 800) },
                                   reduceTransparency: { true }, reduceMotion: { false },
                                   runMorph: { _, target in morphs.append(target) })
        defer { panel.close() }
        panel.show(.listening(level: 0.1, warning: false, microphone: nil))
        panel.show(.listening(level: 0.1, warning: false, microphone: "MacBook Pro Microphone"))
        XCTAssertEqual(morphs.count, 1)

        panel.show(.listening(level: 0.4, warning: false, microphone: "MacBook Pro Microphone"))
        panel.show(.listening(level: 0.7, warning: false, microphone: "MacBook Pro Microphone"))

        XCTAssertEqual(morphs.count, 1)
    }

    func testANewLabelMorphsThePillOnceToAWiderFrame() throws {
        var morphs: [NSRect] = []
        let panel = DictationPanel(screenFrame: { NSRect(x: 0, y: 0, width: 1200, height: 800) },
                                   reduceTransparency: { true }, reduceMotion: { false },
                                   runMorph: { _, target in morphs.append(target) })
        defer { panel.close() }
        panel.show(.listening(level: 0.1, warning: false, microphone: nil))
        let shown = panel.frame

        panel.show(.listening(level: 0.1, warning: false, microphone: "MacBook Pro Microphone"))

        XCTAssertEqual(morphs.count, 1)
        let target = try XCTUnwrap(morphs.first)
        XCTAssertGreaterThan(target.width, shown.width)
        XCTAssertEqual(target.midX, shown.midX)
    }

    func testAHiddenMicrophoneLabelDoesNotPushANarrowPillSideways() {
        let panel = DictationPanel(screenFrame: { NSRect(x: 0, y: 0, width: 1200, height: 800) },
                                   reduceTransparency: { true }, reduceMotion: { true })
        defer { panel.close() }
        for state in [DictationPresentation.transcribing, .pasted] {
            panel.show(.listening(level: 0.4, warning: false, microphone: "MacBook Pro Microphone"))
            panel.layoutIfNeeded()
            panel.show(state)
            let shown = panel.frame
            panel.layoutIfNeeded()
            XCTAssertEqual(panel.frame, shown, "\(state)")
            XCTAssertEqual(panel.frame.midX, 600, accuracy: 0.5, "\(state)")
        }
    }

    func testShowingThePillDuringADismissContinuesFromTheAlphaOnScreen() {
        let panel = DictationPanel(screenFrame: { NSRect(x: 0, y: 0, width: 1200, height: 800) },
                                   reduceTransparency: { true }, reduceMotion: { false })
        defer { panel.close() }
        panel.show(.listening(level: 0.4, warning: false, microphone: nil))
        panel.show(.idle)
        XCTAssertTrue(panel.isDismissing)
        // No time passes in a test, so this stands for a dismiss that is half done.
        panel.alphaValue = 0.5

        panel.show(.listening(level: 0.4, warning: false, microphone: nil))

        XCTAssertGreaterThanOrEqual(panel.alphaValue, 0.5)
        XCTAssertFalse(panel.isDismissing)
    }

    func testDisplayOptionsNotificationUpdatesMotionWithoutRetriggeringDismiss() {
        var reduced = false
        let panel = DictationPanel(screenFrame: { NSRect(x: 0, y: 0, width: 1200, height: 800) },
                                   reduceTransparency: { true }, reduceMotion: { reduced })
        defer { panel.close() }

        panel.show(.listening(level: 0.5, warning: false, microphone: nil))
        XCTAssertTrue(panel.auroraRim.isRotating)

        reduced = true
        NSWorkspace.shared.notificationCenter.post(
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: NSWorkspace.shared
        )
        XCTAssertFalse(panel.auroraRim.isRotating)
        XCTAssertFalse(panel.meter.usesSpringAnimation)
        XCTAssertTrue(panel.isVisible)
    }

    func testTheBarsStayAndWaveInADifferentWayWhileTranscribingAndPolishing() throws {
        let panel = DictationPanel(screenFrame: { NSRect(x: 0, y: 0, width: 1200, height: 800) },
                                   reduceTransparency: { true }, reduceMotion: { false })
        defer { panel.close() }
        panel.show(.listening(level: 0.4, warning: false, microphone: nil))
        XCTAssertFalse(panel.meter.isWaving)

        panel.show(.transcribing)
        XCTAssertTrue(panel.meter.isShown)
        XCTAssertTrue(panel.meter.isWaving)
        let transcribing = waveStarts(panel)
        XCTAssertEqual(transcribing, transcribing.sorted(), "the wave goes from left to right")

        panel.show(.transcribing)
        XCTAssertEqual(waveStarts(panel), transcribing, "the same state starts the wave again")

        panel.show(.polishing)
        XCTAssertTrue(panel.meter.isShown)
        let polishing = waveStarts(panel)
        XCTAssertEqual(polishing.count, transcribing.count)
        let first = try XCTUnwrap(polishing.min())
        XCTAssertEqual(polishing.firstIndex(of: first), polishing.count / 2, "the wave goes out from the centre")
        XCTAssertGreaterThan(try XCTUnwrap(polishing.last), first)
    }

    func testReduceMotionShowsStillBarsAndStopsAWaveThatRuns() {
        var reduced = true
        let panel = DictationPanel(screenFrame: { NSRect(x: 0, y: 0, width: 1200, height: 800) },
                                   reduceTransparency: { true }, reduceMotion: { reduced })
        defer { panel.close() }
        func postDisplayOptions() {
            NSWorkspace.shared.notificationCenter.post(
                name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: NSWorkspace.shared)
        }
        panel.show(.listening(level: 0, warning: false, microphone: nil))
        let silent = panel.meter.barHeights
        for state in [DictationPresentation.transcribing, .polishing] {
            panel.show(state)
            XCTAssertTrue(panel.meter.isShown, "\(state)")
            XCTAssertFalse(panel.meter.isWaving, "\(state)")
            XCTAssertNotEqual(panel.meter.barHeights, silent, "\(state) looks like a silent microphone")
        }

        reduced = false
        postDisplayOptions()
        XCTAssertTrue(panel.meter.isWaving)

        reduced = true
        postDisplayOptions()
        XCTAssertFalse(panel.meter.isWaving)
    }

    func testAHideStopsEveryRepeatingAnimationAndAReShowStartsTheWaveAgain() {
        let panel = DictationPanel(screenFrame: { NSRect(x: 0, y: 0, width: 1200, height: 800) },
                                   reduceTransparency: { true }, reduceMotion: { false })
        defer { panel.close() }
        func assertNothingRepeats(line: UInt = #line) {
            XCTAssertFalse(panel.meter.isWaving, line: line)
            XCTAssertFalse(panel.auroraRim.isRotating, line: line)
            XCTAssertFalse(panel.shimmer.isShimmering, line: line)
        }
        panel.show(.listening(level: 0.4, warning: false, microphone: nil))
        XCTAssertTrue(panel.auroraRim.isRotating)
        panel.show(.idle)
        assertNothingRepeats()

        panel.show(.polishing)
        panel.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(panel.meter.isWaving)
        XCTAssertTrue(panel.shimmer.isShimmering)
        panel.show(.idle)
        XCTAssertTrue(panel.isDismissing)
        assertNothingRepeats()

        panel.show(.polishing)
        XCTAssertTrue(panel.meter.isWaving)

        panel.show(.disabled)
        assertNothingRepeats()
    }

    func testPastedGathersTheBarsIntoTheCheckmark() throws {
        var reduced = false
        let panel = DictationPanel(screenFrame: { NSRect(x: 0, y: 0, width: 1200, height: 800) },
                                   reduceTransparency: { true }, reduceMotion: { reduced })
        defer { panel.close() }
        panel.show(.polishing)
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.show(.pasted)
        let checkmarkCenter = panel.meter.convert(NSPoint(x: panel.checkmark.bounds.midX, y: 0), from: panel.checkmark).x
        for x in barPositions(panel) { XCTAssertEqual(x, checkmarkCenter, accuracy: 0.5) }
        XCTAssertFalse(panel.meter.isShown)
        XCTAssertFalse(panel.meter.isWaving)
        XCTAssertTrue(panel.checkmark.hasDrawAnimation)

        reduced = true
        panel.show(.polishing)
        let resting = barPositions(panel)
        panel.show(.pasted)
        XCTAssertEqual(barPositions(panel), resting)
        XCTAssertTrue(panel.meter.isHidden)
        XCTAssertFalse(panel.checkmark.isHidden)
        XCTAssertFalse(panel.checkmark.hasDrawAnimation)
    }

    func testListeningDuringTheGatheringBringsTheBarsBack() {
        let panel = DictationPanel(screenFrame: { NSRect(x: 0, y: 0, width: 1200, height: 800) },
                                   reduceTransparency: { true }, reduceMotion: { false })
        defer { panel.close() }
        panel.show(.polishing)
        panel.contentView?.layoutSubtreeIfNeeded()
        let resting = barPositions(panel)
        panel.show(.pasted)
        XCTAssertNotEqual(barPositions(panel), resting)

        panel.show(.listening(level: 0.4, warning: false, microphone: nil))
        XCTAssertEqual(barPositions(panel), resting)
        XCTAssertTrue(panel.meter.isShown)
        XCTAssertFalse(panel.checkmark.isShown)
    }

    private var notPastedStates: [(name: String, state: DictationPresentation)] {
        DictationPasteBlock.allCases.flatMap { block in
            [("not-pasted-\(block)-history", .notPasted(block, inHistory: true)),
             ("not-pasted-\(block)-home", .notPasted(block, inHistory: false))]
        }
    }

    private func waveStarts(_ panel: DictationPanel) -> [CFTimeInterval] {
        (panel.meter.layer?.sublayers ?? []).compactMap { $0.animation(forKey: DictationWaveformView.waveKey)?.beginTime }
    }

    private func barPositions(_ panel: DictationPanel) -> [CGFloat] {
        (panel.meter.layer?.sublayers ?? []).map(\.position.x)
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
                                       reduceTransparency: { solid },
                                       // An animated width change is not finished when the picture is made.
                                       reduceMotion: { true })
            defer { panel.close() }
            for (name, state) in [("listen", DictationPresentation.listening(level: 0.6, warning: false, microphone: "MacBook Pro Microphone")),
                                  ("limit", .listening(level: 0.8, warning: true, microphone: "MacBook Pro Microphone")),
                                  ("transcribing", .transcribing), ("progress", .polishing), ("pasted", .pasted), ("fallback", .unpolished),
                                  ("quiet", .noSpeech(microphone: "MacBook Pro Microphone")),
                                  ("quiet-switch", .noSpeech(microphone: "MacBook Pro Microphone", canSwitchMicrophone: true)),
                                  ("starting", .startingMicrophone), ("busy", .stillWorking)]
                + DictationProblem.allCases.map({ ("error-\($0)", .error($0)) })
                + notPastedStates {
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
