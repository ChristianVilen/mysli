import IOKit.pwr_mgt
import XCTest
@testable import Mysli

// Run with: just test-contract
// Or directly: TEST_RUNNER_MYSLI_CONTRACT_TESTS=1 xcodebuild -project Mysli.xcodeproj -scheme Mysli -only-testing:MysliTests/SleepPreventingContractTests test
//
// Runs the same SleepPreventing contract against FakeSleepPreventer and real IOKitSleepPreventer.
// Needs no permission prompts and releases every power assertion before returning.
@MainActor
final class SleepPreventingContractTests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        guard ProcessInfo.processInfo.environment["MYSLI_CONTRACT_TESTS"] == "1" else {
            throw XCTSkip("Opt-in macOS contract test. Run with `just test-contract`.")
        }
    }

    func testFakeSleepPreventerMatchesContract() {
        assertSleepPreventingContract({ FakeSleepPreventer() }, label: "FakeSleepPreventer")
    }

    func testRealIOKitSleepPreventerMatchesContract() {
        assertSleepPreventingContract({ IOKitSleepPreventer() }, label: "IOKitSleepPreventer")
    }

    func testRealIOKitSleepPreventerRegistersExpectedAssertionTypesAndReleasesOnEndAndDeinit() {
        let systemReason = "mysli-contract-system-\(UUID().uuidString)"
        let displayReason = "mysli-contract-display-\(UUID().uuidString)"
        let deinitReason = "mysli-contract-deinit-\(UUID().uuidString)"

        let preventer = IOKitSleepPreventer()
        defer { preventer.end() }

        XCTAssertTrue(preventer.begin(reason: systemReason, keepDisplayAwake: false))
        XCTAssertTrue(processHoldsAssertion(type: kIOPMAssertionTypePreventUserIdleSystemSleep, reason: systemReason),
                      "IOKit must hold PreventUserIdleSystemSleep while keepDisplayAwake is false")
        preventer.end()
        XCTAssertFalse(processHoldsAssertion(type: kIOPMAssertionTypePreventUserIdleSystemSleep, reason: systemReason),
                       "IOKit must release PreventUserIdleSystemSleep after end()")

        XCTAssertTrue(preventer.begin(reason: displayReason, keepDisplayAwake: true))
        XCTAssertTrue(processHoldsAssertion(type: kIOPMAssertionTypePreventUserIdleDisplaySleep, reason: displayReason),
                      "IOKit must hold PreventUserIdleDisplaySleep while keepDisplayAwake is true")
        preventer.end()
        XCTAssertFalse(processHoldsAssertion(type: kIOPMAssertionTypePreventUserIdleDisplaySleep, reason: displayReason),
                       "IOKit must release PreventUserIdleDisplaySleep after end()")

        do {
            let scoped = IOKitSleepPreventer()
            XCTAssertTrue(scoped.begin(reason: deinitReason, keepDisplayAwake: false))
            XCTAssertTrue(processHoldsAssertion(type: kIOPMAssertionTypePreventUserIdleSystemSleep, reason: deinitReason))
        }
        XCTAssertFalse(processHoldsAssertion(type: kIOPMAssertionTypePreventUserIdleSystemSleep, reason: deinitReason),
                       "deinit must release a held IOKit power assertion")
    }

    // MARK: - Shared contract (runs identically on FakeSleepPreventer and IOKitSleepPreventer)

    private func assertSleepPreventingContract(_ make: () -> any SleepPreventing,
                                               label: String,
                                               file: StaticString = #filePath,
                                               line: UInt = #line) {
        let preventer = make()
        defer { preventer.end() }

        XCTAssertFalse(preventer.isPreventing, "\(label): starts inactive", file: file, line: line)
        preventer.end()
        XCTAssertFalse(preventer.isPreventing, "\(label): end() before begin() is a no-op", file: file, line: line)

        XCTAssertTrue(preventer.begin(reason: "mysli-contract-system", keepDisplayAwake: false),
                      "\(label): begin(keepDisplayAwake: false) succeeds", file: file, line: line)
        XCTAssertTrue(preventer.isPreventing, "\(label): active after begin()", file: file, line: line)

        XCTAssertTrue(preventer.begin(reason: "mysli-contract-repeat", keepDisplayAwake: true),
                      "\(label): repeated begin() while active is idempotent", file: file, line: line)
        XCTAssertTrue(preventer.isPreventing, "\(label): stays active on repeated begin()", file: file, line: line)

        preventer.end()
        XCTAssertFalse(preventer.isPreventing, "\(label): inactive after end()", file: file, line: line)
        preventer.end()
        XCTAssertFalse(preventer.isPreventing, "\(label): repeated end() is idempotent", file: file, line: line)

        XCTAssertTrue(preventer.begin(reason: "mysli-contract-display", keepDisplayAwake: true),
                      "\(label): begin(keepDisplayAwake: true) succeeds after end()", file: file, line: line)
        XCTAssertTrue(preventer.isPreventing, "\(label): active after second begin()", file: file, line: line)
        preventer.end()
        XCTAssertFalse(preventer.isPreventing, "\(label): inactive after final end()", file: file, line: line)
    }

    private func processHoldsAssertion(type: String, reason: String) -> Bool {
        var raw: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&raw) == kIOReturnSuccess,
              let byProcess = raw?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else {
            return false
        }
        let pid = NSNumber(value: ProcessInfo.processInfo.processIdentifier)
        guard let assertions = byProcess[pid] else { return false }
        return assertions.contains { entry in
            (entry[kIOPMAssertionTypeKey as String] as? String) == type
                && (entry[kIOPMAssertionNameKey as String] as? String) == reason
        }
    }
}
