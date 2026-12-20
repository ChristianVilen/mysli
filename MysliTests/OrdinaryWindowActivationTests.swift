import XCTest
@testable import Mysli

@MainActor
final class OrdinaryWindowActivationTests: XCTestCase {
    private var policies: [NSApplication.ActivationPolicy] = []
    private var activations = 0
    private var sut: OrdinaryWindowActivation!

    override func setUp() {
        super.setUp()
        sut = .fake(setPolicy: { [unowned self] in policies.append($0) }, activateApp: { [unowned self] in activations += 1 })
    }

    func testTheAppStaysRegularUntilTheLastWindowClosesInEitherOrder() {
        for firstCloses in [true, false] {
            policies = []
            let first = NSWindow()
            let second = NSWindow()
            XCTAssertFalse(sut.hasOpenWindows)
            sut.open(first)
            XCTAssertTrue(sut.hasOpenWindows)
            sut.open(second)
            sut.close(firstCloses ? first : second)
            XCTAssertTrue(sut.hasOpenWindows)
            XCTAssertEqual(policies, [.regular])
            sut.close(firstCloses ? second : first)
            XCTAssertFalse(sut.hasOpenWindows)
            XCTAssertEqual(policies, [.regular, .accessory])
        }
    }

    func testEveryOpenBringsTheAppForwardButSetsThePolicyOnce() {
        let window = NSWindow()
        sut.open(window)
        sut.open(window)
        XCTAssertEqual(activations, 2)
        XCTAssertEqual(policies, [.regular])
        sut.close(window)
        XCTAssertEqual(policies, [.regular, .accessory])
    }

    func testTheFirstWindowActivatesTheAppOnlyAfterThePolicyChangeHasTakenEffect() {
        var nextTurn: [() -> Void] = []
        sut = OrdinaryWindowActivation(setPolicy: { [unowned self] in policies.append($0) },
                                       activateApp: { [unowned self] in activations += 1 },
                                       nextTurn: { nextTurn.append($0) })
        let window = NSWindow()
        sut.open(window)
        XCTAssertEqual(policies, [.regular])
        XCTAssertEqual(activations, 0)
        nextTurn.forEach { $0() }
        XCTAssertEqual(activations, 1)

        sut.open(window)
        XCTAssertEqual(activations, 2, "An app that is already regular activates at once")
    }

    func testClosingAWindowThatIsNotOpenChangesNothing() {
        let open = NSWindow()
        sut.close(open)
        XCTAssertFalse(sut.hasOpenWindows)
        sut.open(open)
        sut.close(NSWindow())
        XCTAssertTrue(sut.hasOpenWindows)
        XCTAssertEqual(policies, [.regular])
        sut.close(open)
        sut.close(open)
        XCTAssertFalse(sut.hasOpenWindows)
        XCTAssertEqual(policies, [.regular, .accessory])
    }
}
