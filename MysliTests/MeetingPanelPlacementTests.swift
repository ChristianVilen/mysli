import XCTest
@testable import Mysli

final class MeetingPanelPlacementTests: XCTestCase {
    private let primary = ScreenGeometry(frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
                                         visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 875))
    private let right = ScreenGeometry(frame: CGRect(x: 1440, y: 0, width: 1920, height: 1080),
                                       visibleFrame: CGRect(x: 1440, y: 0, width: 1920, height: 1055))
    private let pill = CGSize(width: 232, height: 42)

    func testWithNoSavedCornerThePillSits16PointsInFromTheTopRightOfThePrimaryScreen() {
        let corner = MeetingPanelPlacement.pillTopRight(saved: nil, pillSize: pill, screens: [primary, right])

        XCTAssertEqual(corner, CGPoint(x: 1424, y: 859))
    }

    func testASavedCornerOnAScreenStaysWhereItIs() {
        let corner = MeetingPanelPlacement.pillTopRight(saved: CGPoint(x: 2000, y: 600), pillSize: pill,
                                                        screens: [primary, right])

        XCTAssertEqual(corner, CGPoint(x: 2000, y: 600))
    }

    func testASavedCornerPartlyOffScreenMovesSoTheWholePillIsOnThatScreen() {
        let corner = MeetingPanelPlacement.pillTopRight(saved: CGPoint(x: 3400, y: 1100), pillSize: pill,
                                                        screens: [primary, right])

        XCTAssertEqual(corner, CGPoint(x: 3360, y: 1055))
    }

    func testASavedCornerPastTheLeftEdgeMovesRightUntilThePillFits() {
        let corner = MeetingPanelPlacement.pillTopRight(saved: CGPoint(x: 100, y: 20), pillSize: pill,
                                                        screens: [primary])

        XCTAssertEqual(corner, CGPoint(x: 232, y: 42))
    }

    func testASavedCornerOnARemovedScreenFallsBackToTheDefault() {
        let corner = MeetingPanelPlacement.pillTopRight(saved: CGPoint(x: 3000, y: 500), pillSize: pill,
                                                        screens: [primary])

        XCTAssertEqual(corner, CGPoint(x: 1424, y: 859))
    }

    func testWithNoScreensThereIsNoCorner() {
        XCTAssertNil(MeetingPanelPlacement.pillTopRight(saved: nil, pillSize: pill, screens: []))
    }

    func testAClosedDrawerGivesThePillAlone() {
        let placed = MeetingPanelPlacement.frame(pillTopRight: CGPoint(x: 1424, y: 859), pillSize: pill,
                                                 drawerHeight: nil, gap: 8, screens: [primary])

        XCTAssertEqual(placed.frame, CGRect(x: 1192, y: 817, width: 232, height: 42))
        XCTAssertFalse(placed.drawerAbove)
    }

    func testTheDrawerOpensBelowThePill() {
        let placed = MeetingPanelPlacement.frame(pillTopRight: CGPoint(x: 1424, y: 859),
                                                 pillSize: CGSize(width: 380, height: 42),
                                                 drawerHeight: 280, gap: 0, screens: [primary])

        XCTAssertEqual(placed.frame, CGRect(x: 1044, y: 537, width: 380, height: 322))
        XCTAssertFalse(placed.drawerAbove)
    }

    func testTheDrawerOpensAboveThePillWhenItWouldNotFitBelow() {
        let placed = MeetingPanelPlacement.frame(pillTopRight: CGPoint(x: 1424, y: 300),
                                                 pillSize: CGSize(width: 380, height: 42),
                                                 drawerHeight: 280, gap: 0, screens: [primary])

        XCTAssertEqual(placed.frame, CGRect(x: 1044, y: 258, width: 380, height: 322))
        XCTAssertTrue(placed.drawerAbove)
    }

    func testTheWindowAlsoHoldsTheGapOnTheSideOfTheDrawer() {
        func place(top: CGFloat) -> (frame: CGRect, drawerAbove: Bool) {
            MeetingPanelPlacement.frame(pillTopRight: CGPoint(x: 1424, y: top), pillSize: CGSize(width: 380, height: 42),
                                        drawerHeight: 280, gap: 8, screens: [primary])
        }

        XCTAssertEqual(place(top: 859).frame, CGRect(x: 1044, y: 529, width: 380, height: 330))
        XCTAssertEqual(place(top: 300).frame, CGRect(x: 1044, y: 258, width: 380, height: 330))
    }

    func testADrawerThatFitsBelowOnlyWithoutItsGapOpensAbove() {
        func isAbove(gap: CGFloat) -> Bool {
            MeetingPanelPlacement.frame(pillTopRight: CGPoint(x: 1424, y: 42 + 284), pillSize: CGSize(width: 380, height: 42),
                                        drawerHeight: 280, gap: gap, screens: [primary]).drawerAbove
        }

        XCTAssertFalse(isAbove(gap: 0))
        XCTAssertTrue(isAbove(gap: 8))
    }

    func testTheDropStartsInsideThePillAndRestsWithTheWholeGap() {
        for (extent, start, openness) in [(0, -36, 0), (70, -14, 0.5), (140, 8, 1), (288, 8, 1)] as [(CGFloat, CGFloat, CGFloat)] {
            let drop = MeetingPanelPlacement.drop(extent: extent, gap: 8)
            XCTAssertEqual(drop.start, start, "extent \(extent)")
            XCTAssertEqual(drop.openness, openness, "extent \(extent)")
        }
    }

    func testADrawerWithoutAGapAlwaysStartsAtThePill() {
        for extent in [0, 70, 280] as [CGFloat] {
            let drop = MeetingPanelPlacement.drop(extent: extent, gap: 0)
            XCTAssertEqual(drop.start, 0, "extent \(extent)")
            XCTAssertEqual(drop.openness, 1, "extent \(extent)")
        }
    }

    func testTheDrawerOpensBelowWhenItFitsOnTheScreenThePillIsOn() {
        let lower = ScreenGeometry(frame: CGRect(x: 1440, y: -500, width: 1920, height: 1080),
                                   visibleFrame: CGRect(x: 1440, y: -500, width: 1920, height: 1055))

        let placed = MeetingPanelPlacement.frame(pillTopRight: CGPoint(x: 3000, y: 200),
                                                 pillSize: CGSize(width: 380, height: 42),
                                                 drawerHeight: 280, gap: 0, screens: [primary, lower])

        XCTAssertFalse(placed.drawerAbove)
        XCTAssertEqual(placed.frame.minY, -122)
    }

    func testAFittedNotesFrameStaysOnItsScreenAndMovesThePillCornerWithIt() {
        let fitted = MeetingPanelPlacement.fitted(CGRect(x: 1000, y: -100, width: 460, height: 542),
                                                  pillTopRight: CGPoint(x: 1460, y: 442), drawerAbove: false,
                                                  screens: [primary])

        XCTAssertEqual(fitted.frame, CGRect(x: 980, y: 0, width: 460, height: 542))
        XCTAssertEqual(fitted.pillTopRight, CGPoint(x: 1440, y: 542))
    }

    func testAFittedFrameWithThePillAtTheBottomKeepsTheCornerAtThePill() {
        let fitted = MeetingPanelPlacement.fitted(CGRect(x: 100, y: 800, width: 460, height: 542),
                                                  pillTopRight: CGPoint(x: 560, y: 842), drawerAbove: true,
                                                  screens: [primary])

        XCTAssertEqual(fitted.frame, CGRect(x: 100, y: 333, width: 460, height: 542))
        XCTAssertEqual(fitted.pillTopRight, CGPoint(x: 560, y: 375))
    }

    func testAFittedFrameTallerThanTheScreenShrinksToItsVisibleFrame() {
        let fitted = MeetingPanelPlacement.fitted(CGRect(x: 900, y: -200, width: 460, height: 1200),
                                                  pillTopRight: CGPoint(x: 1360, y: 1000), drawerAbove: false,
                                                  screens: [primary])

        XCTAssertEqual(fitted.frame, CGRect(x: 900, y: 0, width: 460, height: 875))
        XCTAssertEqual(fitted.pillTopRight, CGPoint(x: 1360, y: 875))
    }
}

final class TranscriptFollowTests: XCTestCase {
    func testFollowingStopsWhenTheLastRowLeavesViewAndStartsAgainWhenItIsBack() {
        var follow = TranscriptFollow()

        follow.scrolled(lastRowVisible: false)
        XCTAssertFalse(follow.isFollowing)
        XCTAssertEqual(follow.returnToLiveTitle, "Return to live")

        follow.scrolled(lastRowVisible: true)
        XCTAssertTrue(follow.isFollowing)
        XCTAssertNil(follow.returnToLiveTitle)
    }

    func testRowsAddedWhileNotFollowingAreCounted() {
        var follow = TranscriptFollow()
        follow.scrolled(lastRowVisible: false)

        follow.rowsChanged(from: 5, to: 7)
        follow.rowsChanged(from: 7, to: 8)

        XCTAssertEqual(follow.unseenRows, 3)
        XCTAssertEqual(follow.returnToLiveTitle, "Return to live · 3 new")
    }

    func testRowsAddedWhileFollowingAndRowsRemovedAreNotCounted() {
        var follow = TranscriptFollow()
        follow.rowsChanged(from: 5, to: 7)
        follow.scrolled(lastRowVisible: false)

        follow.rowsChanged(from: 7, to: 6)

        XCTAssertEqual(follow.unseenRows, 0)
    }

    func testReturnToLiveResetsTheCount() {
        var follow = TranscriptFollow()
        follow.scrolled(lastRowVisible: false)
        follow.rowsChanged(from: 1, to: 4)

        follow.returnToLive()

        XCTAssertTrue(follow.isFollowing)
        XCTAssertEqual(follow.unseenRows, 0)
        XCTAssertNil(follow.returnToLiveTitle)
    }

    func testScrollingBackToTheLastRowAlsoClearsTheCount() {
        var follow = TranscriptFollow()
        follow.scrolled(lastRowVisible: false)
        follow.rowsChanged(from: 1, to: 4)

        follow.scrolled(lastRowVisible: true)
        follow.scrolled(lastRowVisible: false)

        XCTAssertEqual(follow.returnToLiveTitle, "Return to live")
    }
}
