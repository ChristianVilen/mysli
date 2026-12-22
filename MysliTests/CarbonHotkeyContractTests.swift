import Carbon.HIToolbox
import XCTest
@testable import Mysli

// Run with: just test-contract
// Or directly: TEST_RUNNER_MYSLI_CONTRACT_TESTS=1 xcodebuild -project Mysli.xcodeproj -scheme Mysli -only-testing:MysliTests/CarbonHotkeyContractTests test
//
// Runs the same CarbonHotkeyAPI contract against FakeHotkeySystem and real macOS Carbon APIs
// using an unused key combination (Control+Option+Shift+Command+F19).
// Needs no permission prompts and never changes macOS Keyboard Settings.
@MainActor
final class CarbonHotkeyContractTests: XCTestCase {
    // Control+Option+Shift+Command+F19: unused by macOS and Mysli.
    private static let probeCombination = KeyCombination(
        keyCode: UInt32(kVK_F19),
        modifiers: UInt32(controlKey | optionKey | shiftKey | cmdKey)
    )

    override func setUpWithError() throws {
        try super.setUpWithError()
        guard ProcessInfo.processInfo.environment["MYSLI_CONTRACT_TESTS"] == "1" else {
            throw XCTSkip("Opt-in macOS contract test. Run with `just test-contract`.")
        }
    }

    func testFakeHotkeySystemMatchesContract() {
        let fake = FakeHotkeySystem()
        assertCarbonHotkeyAPIContract(fake.api, label: "FakeHotkeySystem")
    }

    func testRealCarbonHotkeyAPIMatchesContract() {
        assertCarbonHotkeyAPIContract(CarbonHotkeyAPI(), label: "CarbonHotkeyAPI")
    }

    // MARK: - Shared contract (runs identically on FakeHotkeySystem and real Carbon)

    private func assertCarbonHotkeyAPIContract(_ api: CarbonHotkeyAPI,
                                               label: String,
                                               file: StaticString = #filePath,
                                               line: UInt = #line) {
        // 1. copySystemHotkeys returns noErr and a retained CFArray of dictionaries.
        var rawArray: Unmanaged<CFArray>?
        let copyStatus = api.copySystemHotkeys(&rawArray)
        XCTAssertEqual(copyStatus, noErr, "\(label): copySystemHotkeys must succeed", file: file, line: line)
        let array = rawArray?.takeRetainedValue()
        XCTAssertNotNil(array, "\(label): copySystemHotkeys must populate the CFArray", file: file, line: line)
        if let entries = array as? [Any], !entries.isEmpty {
            XCTAssertTrue(entries.allSatisfy { $0 is [String: Any] },
                          "\(label): every symbolic hotkey entry must be a dictionary", file: file, line: line)
        }

        // 2. installHandler and removeHandler pair cleanly.
        var handlerRef: EventHandlerRef?
        let eventTypes = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                        eventKind: UInt32(kEventHotKeyPressed))]
        var contextToken: UInt8 = 0
        let installStatus = withUnsafeMutablePointer(to: &contextToken) { pointer in
            api.installHandler({ _, _, _ in noErr }, eventTypes, pointer, &handlerRef)
        }
        XCTAssertEqual(installStatus, noErr, "\(label): installHandler must succeed", file: file, line: line)
        XCTAssertNotNil(handlerRef, "\(label): installHandler must return a handler ref", file: file, line: line)
        defer {
            if let handlerRef {
                XCTAssertEqual(api.removeHandler(handlerRef), noErr,
                               "\(label): removeHandler must succeed", file: file, line: line)
            }
        }

        // 3. Registering an unused combination returns noErr and a non-nil ref.
        let id = EventHotKeyID(signature: OSType(0x4D534C54), id: 901) // 'MSLT'
        var hotKeyRef: EventHotKeyRef?
        let registerStatus = api.register(.openLauncher, Self.probeCombination, id, &hotKeyRef)
        XCTAssertEqual(registerStatus, noErr, "\(label): register must succeed for an unused combination",
                       file: file, line: line)
        XCTAssertNotNil(hotKeyRef, "\(label): register must return a hotkey ref", file: file, line: line)

        // 4. Duplicate exclusive registration of the same combination while held fails with eventHotKeyExistsErr,
        // even under a different logical shortcut ID (macOS Carbon keys exclusively on the key combination).
        var duplicateRef: EventHotKeyRef?
        let duplicateID = EventHotKeyID(signature: OSType(0x4D534C54), id: 902)
        let duplicateStatus = api.register(.captureArea, Self.probeCombination, duplicateID, &duplicateRef)
        defer {
            if let duplicateRef { _ = api.unregister(duplicateRef) }
        }
        XCTAssertEqual(duplicateStatus, OSStatus(eventHotKeyExistsErr),
                       "\(label): duplicate exclusive registration must fail with eventHotKeyExistsErr",
                       file: file, line: line)
        XCTAssertNil(duplicateRef, "\(label): failed duplicate registration must not return a ref",
                     file: file, line: line)

        // 5. Unregistering releases the combination so re-registration succeeds immediately.
        if let ref = hotKeyRef {
            XCTAssertEqual(api.unregister(ref), noErr, "\(label): unregister must succeed", file: file, line: line)
            hotKeyRef = nil
        }

        var reregisteredRef: EventHotKeyRef?
        let reregisterStatus = api.register(.openLauncher, Self.probeCombination, id, &reregisteredRef)
        defer {
            if let reregisteredRef {
                XCTAssertEqual(api.unregister(reregisteredRef), noErr,
                               "\(label): cleanup unregister must succeed", file: file, line: line)
            }
        }
        XCTAssertEqual(reregisterStatus, noErr, "\(label): re-registering after unregister must succeed",
                       file: file, line: line)
        XCTAssertNotNil(reregisteredRef, "\(label): re-registering must return a ref", file: file, line: line)
    }
}
