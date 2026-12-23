import XCTest

@MainActor
extension XCTestCase {
    /// Closing the last window makes the app `.accessory`, so the release of Command goes to the next app.
    /// `typeKey` alone waits 5 s for this app to confirm that release. The release at the end of
    /// `perform(withKeyModifiers:)` waits for nothing. `typeKey` still needs `.command`: with no flags
    /// it releases Command before the W.
    func closeLastWindowWithCommandW(in app: XCUIApplication) {
        XCUIElement.perform(withKeyModifiers: .command) {
            app.typeKey("w", modifierFlags: .command)
        }
    }

    /// `waitForExistence` waits 1 s before its first check, even for an element that is already there.
    func waitForElement(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        waitUntil(timeout: timeout) { element.exists }
    }

    func waitUntil(timeout: TimeInterval, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        return condition()
    }
}
