import Cocoa
import XCTest
@testable import Mysli

private final class ObserverTestScreens: Screens {
    var all: [ScreenGeometry]
    var mainIndex: Int? = 0

    init(_ all: [ScreenGeometry]) {
        self.all = all
    }
}

@MainActor
final class ScreenShareObserverTests: XCTestCase {
    private let ownPID: Int32 = 4242
    private let externalPID: Int32 = 9001
    private let primary = ScreenGeometry(
        frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
        visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 875)
    )
    private let secondary = ScreenGeometry(
        frame: CGRect(x: 1440, y: 0, width: 1920, height: 1080),
        visibleFrame: CGRect(x: 1440, y: 0, width: 1920, height: 1055)
    )

    private var screens: ObserverTestScreens!
    private var windows: [ScreenShareWindow] = []
    private var isCapturing = false
    private var isEnabled = true
    private var transitions: [Bool] = []
    private var activeTick: (() -> Void)?
    private var timerIntervals: [TimeInterval] = []
    private var timerStops = 0
    private var sut: ScreenShareObserver!

    override func setUp() {
        super.setUp()
        screens = ObserverTestScreens([primary, secondary])
        windows = []
        isCapturing = false
        isEnabled = true
        transitions = []
        activeTick = nil
        timerIntervals = []
        timerStops = 0
        sut = ScreenShareObserver(
            isRecorderBusy: { [unowned self] in isCapturing },
            isEnabled: { [unowned self] in isEnabled },
            onSharingChanged: { [unowned self] in transitions.append($0) },
            screens: screens,
            ownPID: ownPID,
            readWindows: { [unowned self] _ in windows },
            pollInterval: 1.0,
            startTimer: { [unowned self] interval, poll in
                timerIntervals.append(interval)
                activeTick = poll
                return { [unowned self] in
                    timerStops += 1
                    activeTick = nil
                }
            }
        )
    }

    override func tearDown() {
        sut.stop()
        sut = nil
        super.tearDown()
    }

    func testPositivePresenterMatchesAcrossBrowsersTeamsZoomSlackAndScreenSharing() {
        let layout = [primary, secondary]

        for browser in ["Google Chrome", "Microsoft Edge", "Brave Browser", "Arc", "Safari", "Firefox", "Vivaldi"] {
            let bar = ScreenShareWindow(
                ownerPID: externalPID,
                ownerName: browser,
                title: "meet.google.com is sharing your screen.",
                layer: 3,
                frame: CGRect(x: 520, y: 40, width: 400, height: 48)
            )
            XCTAssertTrue(ScreenShareDetector.isSharing(windows: [bar], screens: layout, ownPID: ownPID), browser)
        }

        // Teams display-sized border within 16 pt on secondary display
        let teamsBorder = ScreenShareWindow(
            ownerPID: externalPID,
            ownerName: "Microsoft Teams",
            title: "",
            layer: 25,
            frame: CGRect(x: 1444, y: 4, width: 1912, height: 1072)
        )
        XCTAssertTrue(ScreenShareDetector.isSharing(windows: [teamsBorder], screens: layout, ownPID: ownPID))

        // Teams top-edge floating presenter bar
        let teamsTopBar = ScreenShareWindow(
            ownerPID: externalPID,
            ownerName: "Microsoft Teams",
            title: "",
            layer: 8,
            frame: CGRect(x: 510, y: 836, width: 420, height: 42)
        )
        XCTAssertTrue(ScreenShareDetector.isSharing(windows: [teamsTopBar], screens: layout, ownPID: ownPID))

        // Zoom floating toolbar and Zoom display-sized border
        let zoomToolbar = ScreenShareWindow(
            ownerPID: externalPID,
            ownerName: "zoom.us",
            title: "zoom share statusbar",
            layer: 20,
            frame: CGRect(x: 500, y: 830, width: 440, height: 44)
        )
        let zoomBorder = ScreenShareWindow(
            ownerPID: externalPID,
            ownerName: "Zoom Workplace",
            title: "",
            layer: 20,
            frame: CGRect(x: 0, y: 0, width: 1440, height: 875)
        )
        XCTAssertTrue(ScreenShareDetector.isSharing(windows: [zoomToolbar], screens: layout, ownPID: ownPID))
        XCTAssertTrue(ScreenShareDetector.isSharing(windows: [zoomBorder], screens: layout, ownPID: ownPID))

        // Slack display-sized border and Slack sharing bar
        let slackBorder = ScreenShareWindow(
            ownerPID: externalPID,
            ownerName: "Slack",
            title: "",
            layer: 10,
            frame: CGRect(x: 2, y: 2, width: 1436, height: 896)
        )
        let slackTitle = ScreenShareWindow(
            ownerPID: externalPID,
            ownerName: "Slack",
            title: "Slack is sharing your screen",
            layer: 10,
            frame: CGRect(x: 520, y: 40, width: 360, height: 48)
        )
        XCTAssertTrue(ScreenShareDetector.isSharing(windows: [slackBorder], screens: layout, ownPID: ownPID))
        XCTAssertTrue(ScreenShareDetector.isSharing(windows: [slackTitle], screens: layout, ownPID: ownPID))

        // macOS Screen Sharing indicator
        let screenSharingAgent = ScreenShareWindow(
            ownerPID: externalPID,
            ownerName: "ScreensharingAgent",
            title: "",
            layer: 25,
            frame: CGRect(x: 1200, y: 850, width: 36, height: 24)
        )
        XCTAssertTrue(ScreenShareDetector.isSharing(windows: [screenSharingAgent], screens: layout, ownPID: ownPID))
    }

    func testRejectsOwnPIDLayerZeroTabOnlySharesAndCornerNotifications() {
        let layout = [primary, secondary]

        let negatives: [ScreenShareWindow] = [
            // Mysli's own PID is ignored even at layer > 0
            ScreenShareWindow(
                ownerPID: ownPID,
                ownerName: "Google Chrome",
                title: "meet.google.com is sharing your screen",
                layer: 25,
                frame: primary.frame
            ),
            // Layer-0 normal app windows never count, even if full-screen or matching text
            ScreenShareWindow(
                ownerPID: externalPID,
                ownerName: "Google Chrome",
                title: "How to fix Chrome is sharing your screen banner",
                layer: 0,
                frame: primary.frame
            ),
            ScreenShareWindow(
                ownerPID: externalPID,
                ownerName: "Microsoft Teams",
                title: "Call with Aino",
                layer: 0,
                frame: primary.frame
            ),
            // Browser tab-only and window-only shares do not match screen-share rule
            ScreenShareWindow(
                ownerPID: externalPID,
                ownerName: "Google Chrome",
                title: "meet.google.com is sharing this tab",
                layer: 8,
                frame: CGRect(x: 520, y: 40, width: 400, height: 48)
            ),
            ScreenShareWindow(
                ownerPID: externalPID,
                ownerName: "Arc",
                title: "meet.google.com is sharing a tab",
                layer: 8,
                frame: CGRect(x: 520, y: 40, width: 400, height: 48)
            ),
            // Teams corner notification toast at layer > 0
            ScreenShareWindow(
                ownerPID: externalPID,
                ownerName: "Microsoft Teams",
                title: "",
                layer: 8,
                frame: CGRect(x: 1080, y: 780, width: 340, height: 84)
            ),
        ]

        XCTAssertFalse(ScreenShareDetector.isSharing(windows: negatives, screens: layout, ownPID: ownPID))
    }

    func testTheWatchGoesOnAfterTheRecordingUntilTheShareEnds() {
        windows = [ScreenShareWindow(ownerPID: externalPID, ownerName: "zoom.us", title: "zoom share toolbar",
                                     layer: 20, frame: CGRect(x: 500, y: 830, width: 440, height: 44))]
        isCapturing = true
        sut.reconcile()
        XCTAssertEqual(transitions, [true])

        isCapturing = false
        sut.reconcile()
        activeTick?()
        XCTAssertEqual(transitions, [true])

        windows = []
        activeTick?()
        activeTick?()
        XCTAssertEqual(transitions, [true, false])
        XCTAssertEqual(timerStops, 1)
        XCTAssertNil(activeTick)
    }

    func testPollsOnlyWhileCapturingAndEnabledAndRequiresTwoConsecutiveNegativePollsToRestore() {
        let presenter = ScreenShareWindow(
            ownerPID: externalPID,
            ownerName: "zoom.us",
            title: "zoom share toolbar",
            layer: 20,
            frame: CGRect(x: 500, y: 830, width: 440, height: 44)
        )
        windows = [presenter]

        // Idle: does not start timer or emit transitions
        sut.reconcile()
        XCTAssertNil(activeTick)
        XCTAssertTrue(transitions.isEmpty)

        // Capturing, but setting disabled: does not start timer
        isCapturing = true
        isEnabled = false
        sut.reconcile()
        XCTAssertNil(activeTick)
        XCTAssertTrue(transitions.isEmpty)

        // Capturing and enabled: starts 1.0 s timer and hides immediately on first positive poll
        isEnabled = true
        sut.reconcile()
        XCTAssertEqual(timerIntervals, [1.0])
        XCTAssertNotNil(activeTick)
        XCTAssertEqual(transitions, [true])

        // Single negative poll does not restore yet (Space-switch debounce)
        windows = []
        activeTick?()
        XCTAssertEqual(transitions, [true])

        // Positive poll before the second negative resets the counter
        windows = [presenter]
        activeTick?()
        XCTAssertEqual(transitions, [true])

        // One negative still holds; second consecutive negative restores
        windows = []
        activeTick?()
        XCTAssertEqual(transitions, [true])
        activeTick?()
        XCTAssertEqual(transitions, [true, false])

        // Turning the setting off during an active share stops polling and immediately clears sharing
        windows = [presenter]
        activeTick?()
        XCTAssertEqual(transitions, [true, false, true])
        isEnabled = false
        sut.reconcile()
        XCTAssertNil(activeTick)
        XCTAssertEqual(timerStops, 1)
        XCTAssertEqual(transitions, [true, false, true, false])
    }
}
