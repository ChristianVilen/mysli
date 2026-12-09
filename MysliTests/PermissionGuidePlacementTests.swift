import XCTest
@testable import Mysli

final class PermissionGuidePlacementTests: XCTestCase {
    private let visible = CGRect(x: 0, y: 0, width: 1440, height: 875)
    private let panel = CGSize(width: 280, height: 360)

    func testThePanelGoesRightOfTheSettingsWindowWhenItFits() {
        let settings = CGRect(x: 300, y: 200, width: 700, height: 600)

        let frame = PermissionGuidePlacement.frame(settings: settings, panel: panel, visible: visible, offset: .zero)

        XCTAssertEqual(frame, CGRect(x: 1012, y: 440, width: 280, height: 360))
    }

    func testThePanelGoesLeftOfTheSettingsWindowWhenItFitsOnlyThere() {
        let settings = CGRect(x: 700, y: 200, width: 700, height: 600)

        let frame = PermissionGuidePlacement.frame(settings: settings, panel: panel, visible: visible, offset: .zero)

        XCTAssertEqual(frame, CGRect(x: 408, y: 440, width: 280, height: 360))
    }

    func testThePanelGoesToTheTopRightCornerWhenItFitsOnNeitherSide() {
        let settings = CGRect(x: 100, y: 200, width: 1240, height: 600)

        let frame = PermissionGuidePlacement.frame(settings: settings, panel: panel, visible: visible, offset: .zero)

        XCTAssertEqual(frame, CGRect(x: 1148, y: 503, width: 280, height: 360))
    }

    func testBesideTheSettingsWindowThePanelMovesUpOrDownToStayInsideTheVisibleArea() {
        let low = CGRect(x: 300, y: 20, width: 700, height: 300)
        let high = CGRect(x: 300, y: 600, width: 700, height: 400)

        XCTAssertEqual(PermissionGuidePlacement.frame(settings: low, panel: panel, visible: visible, offset: .zero),
                       CGRect(x: 1012, y: 0, width: 280, height: 360))
        XCTAssertEqual(PermissionGuidePlacement.frame(settings: high, panel: panel, visible: visible, offset: .zero),
                       CGRect(x: 1012, y: 515, width: 280, height: 360))
    }

    func testWithoutASettingsWindowThePanelGoesToTheTopRightCorner() {
        let frame = PermissionGuidePlacement.frame(settings: nil, panel: panel, visible: visible, offset: .zero)

        XCTAssertEqual(frame, CGRect(x: 1148, y: 503, width: 280, height: 360))
    }

    func testAMoveByHandShiftsThePanelFromItsDefaultPlace() {
        let settings = CGRect(x: 300, y: 200, width: 700, height: 600)

        let frame = PermissionGuidePlacement.frame(settings: settings, panel: panel, visible: visible,
                                                   offset: CGVector(dx: -40, dy: 30))

        XCTAssertEqual(frame, CGRect(x: 972, y: 470, width: 280, height: 360))
    }

    func testAPanelMovedByHandStaysInsideTheVisibleArea() {
        let settings = CGRect(x: 300, y: 200, width: 700, height: 600)

        XCTAssertEqual(PermissionGuidePlacement.frame(settings: settings, panel: panel, visible: visible,
                                                      offset: CGVector(dx: 1000, dy: -1000)),
                       CGRect(x: 1160, y: 0, width: 280, height: 360))
        XCTAssertEqual(PermissionGuidePlacement.frame(settings: settings, panel: panel, visible: visible,
                                                      offset: CGVector(dx: -2000, dy: 2000)),
                       CGRect(x: 0, y: 515, width: 280, height: 360))
    }

    func testAMoveAddsToTheOffsetOfTheEarlierMoves() {
        let settings = CGRect(x: 300, y: 200, width: 700, height: 600)
        var move = PermissionGuideMove()
        move.began()
        move.moved(by: CGSize(width: -40, height: 30))
        move.ended(settings: settings, panel: panel, visible: visible)

        move.began()
        move.moved(by: CGSize(width: -10, height: 5))

        XCTAssertEqual(move.offset, CGVector(dx: -50, dy: 35))
    }

    func testWhenAMoveEndsTheOffsetKeepsOnlyThePartThatTheVisibleAreaLetThrough() {
        let settings = CGRect(x: 300, y: 200, width: 700, height: 600)
        var move = PermissionGuideMove()
        move.began()
        move.moved(by: CGSize(width: 1000, height: -1000))

        move.ended(settings: settings, panel: panel, visible: visible)

        XCTAssertEqual(move.offset, CGVector(dx: 148, dy: -440))
    }
}
