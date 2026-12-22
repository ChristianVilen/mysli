import AppKit
import XCTest
@testable import Mysli

@MainActor
final class LayoutIntegrityTests: XCTestCase {
    func testMeetingTranscriptDrawerHeaderNeverTruncatesInAutomaticOrFixedMode() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let defaults = UserDefaults(suiteName: "layout-integrity-\(UUID().uuidString)")!
        let settings = Settings(defaults: defaults)
        settings.meetingLanguage = .automatic
        let capture = FakeMeetingAudioCapture()
        let autoLive = StubAutomaticLiveTranscriber()
        let recorder = MeetingRecorder(
            permissions: PermissionsManager(accessibilityTrust: { .wholeMac }, hasScreenCaptureAccess: { true },
                                            microphoneAccess: { .granted }),
            root: { root }, language: { settings.meetingLanguage }, capture: capture,
            liveTranscriber: FakeLiveTranscriber(), automaticLiveTranscriber: autoLive,
            notifier: FakeNotifier(), sleepPreventer: FakeSleepPreventer())
        let panel = MeetingControlsPanel(recorder: recorder, settings: settings,
                                         screens: StubScreens(),
                                         displayOptions: { (reduceMotion: true, reduceTransparency: false) })
        panel.bindRecorder()

        await recorder.toggleRecording()
        autoLive.send(.started)
        autoLive.send(.result(LiveResult(track: .microphone, start: 1, end: 2,
                                         phrases: [TranscriptSegment(start: 1, end: 2, text: "Hello", languageCode: "fi")],
                                         isFinal: true, finalizedThrough: 2)))
        panel.openTranscript()
        panel.contentView?.layoutSubtreeIfNeeded()

        assertNoTruncatedButtons(in: try XCTUnwrap(panel.contentView))
        recorder.shutDown()
        panel.orderOut(nil)
    }

    func testDictationPanelNeverTruncatesActionButtonsAndDisablesWindowShadow() throws {
        let panel = DictationPanel(
            screenFrame: { NSRect(x: 0, y: 0, width: 1440, height: 875) },
            reduceTransparency: { false },
            reduceMotion: { true }
        )
        // WindowServer traces CIGaussianBlur alpha into a dark outline if hasShadow is true.
        XCTAssertFalse(panel.hasShadow)

        for state in [
            DictationPresentation.listening(level: 0.4, warning: false, microphone: "MacBook Pro Microphone"),
            DictationPresentation.noSpeech(microphone: "MacBook Pro Microphone", canSwitchMicrophone: true),
            DictationPresentation.pasted,
        ] {
            panel.show(state)
            panel.contentView?.layoutSubtreeIfNeeded()
            assertNoTruncatedButtons(in: try XCTUnwrap(panel.contentView))
        }
        panel.orderOut(nil)
    }

    private func assertNoTruncatedButtons(in root: NSView, file: StaticString = #filePath, line: UInt = #line) {
        for view in visibleDescendants(of: root) {
            if let button = view as? NSButton, !button.title.isEmpty {
                let needed = ceil(button.fittingSize.width)
                let actual = ceil(button.bounds.width)
                XCTAssertGreaterThanOrEqual(
                    actual + 1, needed,
                    "Button '\(button.title)' (\(button.accessibilityLabel() ?? "")) is truncated: width=\(actual), needed=\(needed)",
                    file: file, line: line
                )
            }
        }
    }

    private func visibleDescendants(of view: NSView) -> [NSView] {
        guard !view.isHidden else { return [] }
        return [view] + view.subviews.flatMap { visibleDescendants(of: $0) }
    }
}

private struct StubScreens: Screens {
    var all: [ScreenGeometry] {
        [ScreenGeometry(frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
                        visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 875))]
    }
    var mainIndex: Int? { 0 }
}

private final class StubAutomaticLiveTranscriber: AutomaticLiveTranscribing {
    private var continuation: AsyncStream<LiveUpdate>.Continuation?

    func updates(audio: [MeetingTrack: AsyncStream<WrittenAudio>],
                 languageOverride: @escaping @Sendable () -> String?) -> AsyncStream<LiveUpdate> {
        let (stream, continuation) = AsyncStream.makeStream(of: LiveUpdate.self)
        self.continuation = continuation
        return stream
    }

    func send(_ update: LiveUpdate) {
        continuation?.yield(update)
    }
}
