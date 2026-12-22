import CoreAudio
import XCTest
@testable import Mysli

// Run with: just test-contract
// Or directly: TEST_RUNNER_MYSLI_CONTRACT_TESTS=1 xcodebuild -project Mysli.xcodeproj -scheme Mysli -only-testing:MysliTests/CoreAudioMicrophonesContractTests test
//
// Runs the same DictationMicrophoneListing contract against both the test fakes and the real
// macOS CoreAudio implementation. Needs no permission prompts and never changes macOS settings
// or the default audio device.
@MainActor
final class CoreAudioMicrophonesContractTests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        guard ProcessInfo.processInfo.environment["MYSLI_CONTRACT_TESTS"] == "1" else {
            throw XCTSkip("Opt-in macOS contract test. Run with `just test-contract`.")
        }
    }

    func testFakeMicrophonesMatchContract() throws {
        let testFake = DictationTestMicrophones()
        assertListingContract(testFake, label: "DictationTestMicrophones")

        let fixedPopulated = FixedMicrophones(devices: DictationInputDevices(
            all: [DictationTestMicrophones.builtIn, DictationTestMicrophones.desk],
            systemDefault: DictationTestMicrophones.builtIn))
        assertListingContract(fixedPopulated, label: "FixedMicrophones (populated)")

        let fixedEmpty = FixedMicrophones(devices: DictationInputDevices(all: [], systemDefault: nil))
        assertListingContract(fixedEmpty, label: "FixedMicrophones (empty)")
    }

    func testRealCoreAudioMicrophonesMatchContract() throws {
        let real = CoreAudioMicrophones()
        let devices = assertListingContract(real, label: "CoreAudioMicrophones")

        for device in devices.all {
            XCTAssertNotNil(CoreAudioInput.deviceID(uid: device.uid),
                            "CoreAudioInput.deviceID(uid:) must resolve every listed device")
        }
        XCTAssertNil(CoreAudioInput.deviceID(uid: "mysli-nonexistent-\(UUID().uuidString)"),
                     "Unknown UID must resolve to nil")

        if let systemDefault = devices.systemDefault {
            XCTAssertNotNil(CoreAudioInput.deviceID(uid: systemDefault.uid),
                            "CoreAudioInput.deviceID(uid:) must resolve the system default input")
            let format = try XCTUnwrap(CoreAudioInput.defaultInputFormat(),
                                       "Default input device must report a nominal sample rate and channel count")
            XCTAssertFalse(format.transport.isEmpty)
            XCTAssertGreaterThan(format.channels, 0)
            XCTAssertGreaterThan(format.sampleRate, 0)
        }
    }

    func testRealCoreAudioFiltersPrivateCADefaultDeviceAggregateWithoutChangingSystemDefault() throws {
        let real = CoreAudioMicrophones()
        let before = real.inputDevices()
        let subdeviceUID = before.systemDefault?.uid ?? before.all.first?.uid

        let privateUID = "CADefaultDeviceAggregate-mysli-contract-\(UUID().uuidString)"
        var description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Mysli Contract Private Aggregate",
            kAudioAggregateDeviceUIDKey: privateUID,
            kAudioAggregateDeviceIsPrivateKey: 1,
        ]
        if let subdeviceUID {
            description[kAudioAggregateDeviceSubDeviceListKey] = [
                [kAudioSubDeviceUIDKey: subdeviceUID]
            ]
        }

        var aggregateID = AudioObjectID(kAudioObjectUnknown)
        let createStatus = AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregateID)
        XCTAssertEqual(createStatus, noErr, "Failed to create process-private aggregate device")
        XCTAssertNotEqual(aggregateID, AudioObjectID(kAudioObjectUnknown))
        defer {
            if aggregateID != AudioObjectID(kAudioObjectUnknown) {
                let destroyStatus = AudioHardwareDestroyAggregateDevice(aggregateID)
                XCTAssertEqual(destroyStatus, noErr, "Failed to destroy process-private aggregate device")
            }
        }

        // CoreAudio registers the private aggregate in this process, so UID lookup sees it.
        XCTAssertEqual(CoreAudioInput.deviceID(uid: privateUID), aggregateID,
                       "Private aggregate must be visible to CoreAudio in this process")

        // CoreAudioMicrophones must hide CADefaultDeviceAggregate devices from user choices.
        let during = real.inputDevices()
        XCTAssertFalse(during.all.contains(where: { $0.uid == privateUID }),
                       "CoreAudioMicrophones leaked a CADefaultDeviceAggregate device")
        XCTAssertEqual(during.systemDefault, before.systemDefault,
                       "Creating a process-private aggregate must not alter the system default input")
        assertListingContract(real, label: "CoreAudioMicrophones (with private aggregate)")
    }

    // MARK: - Shared contract (runs identically on fakes and real CoreAudio)

    @discardableResult
    private func assertListingContract(_ listing: any DictationMicrophoneListing,
                                       label: String,
                                       file: StaticString = #filePath,
                                       line: UInt = #line) -> DictationInputDevices {
        let first = listing.inputDevices()
        let second = listing.inputDevices()
        XCTAssertEqual(first, second, "\(label): repeated reads must be stable", file: file, line: line)

        var seenUIDs: Set<String> = []
        for device in first.all {
            XCTAssertFalse(device.uid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                           "\(label): device UID must not be empty", file: file, line: line)
            XCTAssertFalse(device.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                           "\(label): device name must not be empty", file: file, line: line)
            XCTAssertTrue(seenUIDs.insert(device.uid).inserted,
                          "\(label): duplicate device UID found", file: file, line: line)
            XCTAssertFalse(device.uid.hasPrefix("CADefaultDeviceAggregate"),
                           "\(label): internal AVAudioEngine aggregate leaked into inputDevices()",
                           file: file, line: line)
        }

        if let systemDefault = first.systemDefault {
            XCTAssertFalse(systemDefault.uid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                           "\(label): systemDefault UID must not be empty", file: file, line: line)
            XCTAssertFalse(systemDefault.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                           "\(label): systemDefault name must not be empty", file: file, line: line)
            XCTAssertFalse(systemDefault.uid.hasPrefix("CADefaultDeviceAggregate"),
                           "\(label): systemDefault must not be an internal AVAudioEngine aggregate",
                           file: file, line: line)
            XCTAssertTrue(first.all.contains(systemDefault),
                          "\(label): systemDefault must appear in all with matching UID and name",
                          file: file, line: line)
        }

        return first
    }
}
