import ApplicationServices
import XCTest
@testable import Mysli

// Run with: just test-contract
// Or directly: TEST_RUNNER_MYSLI_CONTRACT_TESTS=1 xcodebuild -project Mysli.xcodeproj -scheme Mysli -only-testing:MysliTests/AccessibilityTrustContractTests test
//
// Asks real macOS about the permission of the test host. It never passes the prompt option, so macOS shows
// nothing, and it passes with and without the permission.
final class AccessibilityTrustContractTests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        guard ProcessInfo.processInfo.environment["MYSLI_CONTRACT_TESTS"] == "1" else {
            throw XCTSkip("Opt-in macOS contract test. Run with `just test-contract`.")
        }
    }

    func testMacOSHasBothConstantsFromVersion27_3() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.operatingSystemVersion.hasProtectionOverrideList, "Needs macOS 27.3.")
        XCTAssertNotNil(AccessibilityTrustReader.systemConstant("kAXTrustedCheckOptionTargetBundleIdentifier"))
        XCTAssertNotNil(AccessibilityTrustReader.systemConstant("kAXTrustedCheckTargetAllApplications"))
        XCTAssertNil(AccessibilityTrustReader.systemConstant("kAXNoSuchConstant"))
    }

    func testTheWholeMacAndOnlySomeAppsBothHaveThePlainAnswerYes() {
        XCTAssertEqual(AccessibilityTrust.current() != .off, AXIsProcessTrusted())
    }
}
