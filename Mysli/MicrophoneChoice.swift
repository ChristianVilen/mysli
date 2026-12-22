import Foundation

struct MicrophoneDevice: Equatable, Sendable {
    /// The CoreAudio device UID, which stays the same when the device is plugged in again.
    let uid: String
    let name: String
}

struct MicrophoneDevices: Equatable, Sendable {
    var all: [MicrophoneDevice]
    var systemDefault: MicrophoneDevice?

    /// True when at least one connected input device differs from the active microphone.
    func hasAlternative(to active: MicrophoneDevice?) -> Bool {
        if let active { return all.contains { $0.uid != active.uid } }
        return !all.isEmpty
    }
}

@MainActor
protocol MicrophoneListing {
    func inputDevices() -> MicrophoneDevices
}

/// A fixed list that never reads CoreAudio, for previews and the isolated Settings preview.
/// Contract checked against real `CoreAudioMicrophones` in `CoreAudioMicrophonesContractTests` (real run).
struct FixedMicrophones: MicrophoneListing {
    var devices = MicrophoneDevices(all: [], systemDefault: nil)
    func inputDevices() -> MicrophoneDevices { devices }
}

/// The microphone that a meeting or a dictation uses.
struct MicrophoneChoice: Equatable {
    /// Nil when the Mac has no input device.
    let device: MicrophoneDevice?
    /// The saved microphone is not connected. The system default stands in, and the choice stays saved.
    let selectionMissing: Bool
    /// The device to open, only for a connected choice. Nil is the system default: macOS then picks the
    /// device by itself, so that path stays the same as before the choice existed.
    let deviceUID: String?

    init(selected: MicrophoneDevice?, devices: MicrophoneDevices) {
        if let selected, let connected = devices.all.first(where: { $0.uid == selected.uid }) {
            device = connected
            selectionMissing = false
            deviceUID = connected.uid
        } else {
            device = devices.systemDefault
            selectionMissing = selected != nil
            deviceUID = nil
        }
    }
}

/// One choice of the menu bar and of Settings.
struct MicrophoneOption: Equatable {
    let title: String
    /// What choosing this option saves. Nil is System Default.
    let device: MicrophoneDevice?
    let isSelected: Bool
    let isAvailable: Bool

    /// System Default first, then the connected devices, then a saved choice that is not connected.
    static func list(selected: MicrophoneDevice?, devices: MicrophoneDevices) -> [MicrophoneOption] {
        let systemDefault = MicrophoneOption(
            title: devices.systemDefault.map { "System Default (\($0.name))" } ?? "System Default",
            device: nil, isSelected: selected == nil, isAvailable: true)
        let connected = devices.all.map {
            MicrophoneOption(title: $0.name, device: $0, isSelected: $0.uid == selected?.uid, isAvailable: true)
        }
        guard let selected, MicrophoneChoice(selected: selected, devices: devices).selectionMissing else {
            return [systemDefault] + connected
        }
        // A choice saved before Mysli saved names has no name.
        let name = selected.name.isEmpty ? "Selected microphone" : selected.name
        let missing = MicrophoneOption(title: "\(name) (not connected)", device: selected,
                                       isSelected: true, isAvailable: false)
        return [systemDefault] + connected + [missing]
    }
}
