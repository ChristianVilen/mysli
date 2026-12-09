import XCTest
@testable import Mysli

@MainActor
final class SelectionViewTests: XCTestCase {
    private var provider: MockWindowListProvider!
    private var sut: SelectionView!
    private var pointer = NSPoint.zero
    private var selected: [WindowInfo] = []
    private var cancelCount = 0

    override func setUp() {
        super.setUp()
        provider = MockWindowListProvider()
        provider.windows = [WindowInfo(windowID: 7, frame: CGRect(x: 100, y: 100, width: 300, height: 200),
                                       ownerName: "Notes", layer: 0)]
        sut = SelectionView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        sut.windowListProvider = provider
        sut.pointerLocation = { [unowned self] in pointer }
        sut.onWindowSelection = { [unowned self] in selected.append($0) }
        sut.onCancel = { [unowned self] in cancelCount += 1 }
    }

    private func press(keyCode: UInt16) {
        sut.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                           windowNumber: 0, context: nil, characters: " ",
                                           charactersIgnoringModifiers: " ", isARepeat: false, keyCode: keyCode)!)
    }

    private func click() {
        sut.mouseUp(with: NSEvent.mouseEvent(with: .leftMouseUp, location: .zero, modifierFlags: [], timestamp: 0,
                                             windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1,
                                             pressure: 0)!)
    }

    func testSpaceThenClickWithoutMovingSelectsTheWindowUnderThePointer() {
        pointer = NSPoint(x: 150, y: 150)
        press(keyCode: 49)
        click()

        XCTAssertEqual(selected.map(\.windowID), [7])
        XCTAssertEqual(cancelCount, 0)
    }

    func testSpaceThenClickOutsideEveryWindowCancels() {
        pointer = NSPoint(x: 700, y: 500)
        press(keyCode: 49)
        click()

        XCTAssertTrue(selected.isEmpty)
        XCTAssertEqual(cancelCount, 1)
    }
}
