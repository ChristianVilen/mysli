import Foundation

struct DictationInputDevice: Equatable, Sendable {
    /// The CoreAudio device UID, which stays the same when the device is plugged in again.
    let uid: String
    let name: String
}

struct DictationInputDevices: Equatable, Sendable {
    var all: [DictationInputDevice]
    var systemDefault: DictationInputDevice?

    /// True when at least one connected input device differs from the active microphone.
    func hasAlternative(to active: DictationInputDevice?) -> Bool {
        if let active { return all.contains { $0.uid != active.uid } }
        return !all.isEmpty
    }
}

@MainActor
protocol DictationMicrophoneListing {
    func inputDevices() -> DictationInputDevices
}

/// A fixed list that never reads CoreAudio, for previews and the isolated Settings preview.
/// Contract checked against real `CoreAudioMicrophones` in `CoreAudioMicrophonesContractTests` (real run).
struct FixedMicrophones: DictationMicrophoneListing {
    var devices = DictationInputDevices(all: [], systemDefault: nil)
    func inputDevices() -> DictationInputDevices { devices }
}

/// The microphone that one dictation uses.
struct DictationMicrophoneChoice: Equatable {
    /// Nil when the Mac has no input device.
    let device: DictationInputDevice?
    /// The saved microphone is not connected. The system default stands in, and the choice stays saved.
    let selectionMissing: Bool
    /// The device that the audio engine must open, only for a connected choice. With nil the engine opens
    /// the macOS default by itself, so that path stays the same as before the choice existed.
    let engineDeviceUID: String?

    init(selected: DictationInputDevice?, devices: DictationInputDevices) {
        if let selected, let connected = devices.all.first(where: { $0.uid == selected.uid }) {
            device = connected
            selectionMissing = false
            engineDeviceUID = connected.uid
        } else {
            device = devices.systemDefault
            selectionMissing = selected != nil
            engineDeviceUID = nil
        }
    }
}

/// One choice of the menu bar and of Settings.
struct DictationMicrophoneOption: Equatable {
    let title: String
    /// What choosing this option saves. Nil is System Default.
    let device: DictationInputDevice?
    let isSelected: Bool
    let isAvailable: Bool

    /// System Default first, then the connected devices, then a saved choice that is not connected.
    static func list(selected: DictationInputDevice?, devices: DictationInputDevices) -> [DictationMicrophoneOption] {
        let systemDefault = DictationMicrophoneOption(
            title: devices.systemDefault.map { "System Default (\($0.name))" } ?? "System Default",
            device: nil, isSelected: selected == nil, isAvailable: true)
        let connected = devices.all.map {
            DictationMicrophoneOption(title: $0.name, device: $0, isSelected: $0.uid == selected?.uid, isAvailable: true)
        }
        guard let selected, DictationMicrophoneChoice(selected: selected, devices: devices).selectionMissing else {
            return [systemDefault] + connected
        }
        // A choice saved before Mysli saved names has no name.
        let name = selected.name.isEmpty ? "Selected microphone" : selected.name
        let missing = DictationMicrophoneOption(title: "\(name) (not connected)", device: selected,
                                                isSelected: true, isAvailable: false)
        return [systemDefault] + connected + [missing]
    }
}
