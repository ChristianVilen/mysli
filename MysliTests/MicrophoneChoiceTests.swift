import XCTest
@testable import Mysli

final class MicrophoneChoiceTests: XCTestCase {
    private let builtIn = MicrophoneDevice(uid: "built-in", name: "MacBook Pro Microphone")
    private let desk = MicrophoneDevice(uid: "desk", name: "Desk Mic")
    private let usb = MicrophoneDevice(uid: "usb", name: "USB Mic")

    func testSavedMicrophoneIsUsedOnlyWhileConnectedAndTheSystemDefaultStandsIn() {
        let devices = MicrophoneDevices(all: [builtIn, desk], systemDefault: builtIn)
        let selected = MicrophoneChoice(selected: desk, devices: devices)
        XCTAssertEqual(selected.device, desk)
        XCTAssertFalse(selected.selectionMissing)
        XCTAssertEqual(selected.deviceUID, "desk")
        let unplugged = MicrophoneChoice(selected: usb, devices: devices)
        XCTAssertEqual(unplugged.device, builtIn)
        XCTAssertTrue(unplugged.selectionMissing)
        XCTAssertNil(unplugged.deviceUID)
        let unset = MicrophoneChoice(selected: nil, devices: devices)
        XCTAssertEqual(unset.device, builtIn)
        XCTAssertFalse(unset.selectionMissing)
        XCTAssertNil(unset.deviceUID)
        let noInput = MicrophoneChoice(selected: nil, devices: MicrophoneDevices(all: [], systemDefault: nil))
        XCTAssertNil(noInput.device)
        XCTAssertFalse(noInput.selectionMissing)
        XCTAssertNil(noInput.deviceUID)
    }

    func testOptionsMarkTheChoiceShowLiveNamesAndKeepAnUnpluggedChoiceUnderItsSavedName() {
        let devices = MicrophoneDevices(all: [builtIn, desk], systemDefault: builtIn)
        func states(_ selected: MicrophoneDevice?) -> [String] {
            MicrophoneOption.list(selected: selected, devices: devices).map {
                "\($0.device?.uid ?? "default") \($0.isSelected ? "on" : "off")\($0.isAvailable ? "" : " unavailable")"
            }
        }
        XCTAssertEqual(states(nil), ["default on", "built-in off", "desk off"])
        XCTAssertEqual(states(MicrophoneDevice(uid: "desk", name: "Old Desk Name")), ["default off", "built-in off", "desk on"])
        XCTAssertEqual(MicrophoneOption.list(selected: MicrophoneDevice(uid: "desk", name: "Old Desk Name"),
                                                      devices: devices).last?.title, "Desk Mic")
        XCTAssertEqual(states(usb), ["default off", "built-in off", "desk off", "usb on unavailable"])
        let unplugged = MicrophoneOption.list(selected: usb, devices: devices).last
        XCTAssertEqual(unplugged?.device, usb)
        XCTAssertEqual(unplugged?.title.hasPrefix("USB Mic"), true)
    }

    func testHasAlternativeRequiresAnotherConnectedInputDevice() {
        XCTAssertFalse(MicrophoneDevices(all: [], systemDefault: nil).hasAlternative(to: nil))
        XCTAssertFalse(MicrophoneDevices(all: [builtIn], systemDefault: builtIn).hasAlternative(to: builtIn))
        XCTAssertTrue(MicrophoneDevices(all: [builtIn, desk], systemDefault: desk).hasAlternative(to: desk))
        XCTAssertTrue(MicrophoneDevices(all: [builtIn], systemDefault: nil).hasAlternative(to: nil))
        XCTAssertTrue(MicrophoneDevices(all: [builtIn], systemDefault: builtIn).hasAlternative(to: usb))
    }
}
