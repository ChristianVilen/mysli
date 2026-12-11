import XCTest
@testable import Mysli

final class DictationMicrophoneChoiceTests: XCTestCase {
    private let builtIn = DictationInputDevice(uid: "built-in", name: "MacBook Pro Microphone")
    private let desk = DictationInputDevice(uid: "desk", name: "Desk Mic")
    private let usb = DictationInputDevice(uid: "usb", name: "USB Mic")

    func testSavedMicrophoneIsUsedOnlyWhileConnectedAndTheSystemDefaultStandsIn() {
        let devices = DictationInputDevices(all: [builtIn, desk], systemDefault: builtIn)
        let selected = DictationMicrophoneChoice(selected: desk, devices: devices)
        XCTAssertEqual(selected.device, desk)
        XCTAssertFalse(selected.selectionMissing)
        XCTAssertEqual(selected.engineDeviceUID, "desk")
        let unplugged = DictationMicrophoneChoice(selected: usb, devices: devices)
        XCTAssertEqual(unplugged.device, builtIn)
        XCTAssertTrue(unplugged.selectionMissing)
        XCTAssertNil(unplugged.engineDeviceUID)
        let unset = DictationMicrophoneChoice(selected: nil, devices: devices)
        XCTAssertEqual(unset.device, builtIn)
        XCTAssertFalse(unset.selectionMissing)
        XCTAssertNil(unset.engineDeviceUID)
        let noInput = DictationMicrophoneChoice(selected: nil, devices: DictationInputDevices(all: [], systemDefault: nil))
        XCTAssertNil(noInput.device)
        XCTAssertFalse(noInput.selectionMissing)
        XCTAssertNil(noInput.engineDeviceUID)
    }

    func testOptionsMarkTheChoiceShowLiveNamesAndKeepAnUnpluggedChoiceUnderItsSavedName() {
        let devices = DictationInputDevices(all: [builtIn, desk], systemDefault: builtIn)
        func states(_ selected: DictationInputDevice?) -> [String] {
            DictationMicrophoneOption.list(selected: selected, devices: devices).map {
                "\($0.device?.uid ?? "default") \($0.isSelected ? "on" : "off")\($0.isAvailable ? "" : " unavailable")"
            }
        }
        XCTAssertEqual(states(nil), ["default on", "built-in off", "desk off"])
        XCTAssertEqual(states(DictationInputDevice(uid: "desk", name: "Old Desk Name")), ["default off", "built-in off", "desk on"])
        XCTAssertEqual(DictationMicrophoneOption.list(selected: DictationInputDevice(uid: "desk", name: "Old Desk Name"),
                                                      devices: devices).last?.title, "Desk Mic")
        XCTAssertEqual(states(usb), ["default off", "built-in off", "desk off", "usb on unavailable"])
        let unplugged = DictationMicrophoneOption.list(selected: usb, devices: devices).last
        XCTAssertEqual(unplugged?.device, usb)
        XCTAssertEqual(unplugged?.title.hasPrefix("USB Mic"), true)
    }

    func testHasAlternativeRequiresAnotherConnectedInputDevice() {
        XCTAssertFalse(DictationInputDevices(all: [], systemDefault: nil).hasAlternative(to: nil))
        XCTAssertFalse(DictationInputDevices(all: [builtIn], systemDefault: builtIn).hasAlternative(to: builtIn))
        XCTAssertTrue(DictationInputDevices(all: [builtIn, desk], systemDefault: desk).hasAlternative(to: desk))
        XCTAssertTrue(DictationInputDevices(all: [builtIn], systemDefault: nil).hasAlternative(to: nil))
        XCTAssertTrue(DictationInputDevices(all: [builtIn], systemDefault: builtIn).hasAlternative(to: usb))
    }
}
