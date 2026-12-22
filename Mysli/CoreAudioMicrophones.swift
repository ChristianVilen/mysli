import CoreAudio

/// Reads the input devices from CoreAudio at each call.
struct CoreAudioMicrophones: MicrophoneListing {
    func inputDevices() -> MicrophoneDevices {
        let all = CoreAudioInput.deviceIDs().filter(CoreAudioInput.hasInput).compactMap(CoreAudioInput.device)
            // AVAudioEngine makes this private aggregate in Mysli's own process. It is not a microphone to choose.
            .filter { !$0.uid.hasPrefix("CADefaultDeviceAggregate") }
        let systemDefault = CoreAudioInput.defaultInputID().flatMap(CoreAudioInput.device)
        return MicrophoneDevices(all: all, systemDefault: systemDefault)
    }
}

enum CoreAudioInput {
    private static let system = AudioObjectID(kAudioObjectSystemObject)

    static func deviceID(uid: String) -> AudioDeviceID? {
        var address = property(kAudioHardwarePropertyTranslateUIDToDevice)
        var qualifier = uid as CFString
        var id = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = withUnsafeMutablePointer(to: &qualifier) { qualifier in
            AudioObjectGetPropertyData(system, &address, UInt32(MemoryLayout<CFString>.size), qualifier, &size, &id)
        }
        return status == noErr && id != kAudioObjectUnknown ? id : nil
    }

    fileprivate static func deviceIDs() -> [AudioDeviceID] {
        var address = property(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return Array(ids.prefix(Int(size) / MemoryLayout<AudioDeviceID>.size))
    }

    fileprivate static func defaultInputID() -> AudioDeviceID? {
        var address = property(kAudioHardwarePropertyDefaultInputDevice)
        var id = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &id) == noErr, id != kAudioObjectUnknown else { return nil }
        return id
    }

    /// Runs `action` on `queue` after each change of the default input device, until the app quits.
    static func onDefaultInputChange(queue: DispatchQueue, _ action: @escaping @Sendable () -> Void) {
        var address = property(kAudioHardwarePropertyDefaultInputDevice)
        AudioObjectAddPropertyListenerBlock(system, &address, queue) { _, _ in action() }
    }

    /// Runs `action` on `queue` after an audio device is connected or removed, until the app quits.
    static func onDevicesChange(queue: DispatchQueue, _ action: @escaping @Sendable () -> Void) {
        var address = property(kAudioHardwarePropertyDevices)
        AudioObjectAddPropertyListenerBlock(system, &address, queue) { _, _ in action() }
    }

    static func defaultInputFormat() -> (transport: String, channels: Int, sampleRate: Int)? {
        guard let id = defaultInputID() else { return nil }
        var address = property(kAudioDevicePropertyNominalSampleRate)
        var rate = Float64(0)
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &rate) == noErr else { return nil }
        return (transport(of: id), inputChannels(of: id), Int(rate))
    }

    private static func transport(of id: AudioDeviceID) -> String {
        var address = property(kAudioDevicePropertyTransportType)
        var type: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &type) == noErr else { return "unknown" }
        return switch type {
        case kAudioDeviceTransportTypeBuiltIn: "built-in"
        case kAudioDeviceTransportTypeUSB: "USB"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: "Bluetooth"
        case kAudioDeviceTransportTypeContinuityCaptureWired, kAudioDeviceTransportTypeContinuityCaptureWireless: "iPhone"
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort: "display"
        case kAudioDeviceTransportTypeThunderbolt: "Thunderbolt"
        case kAudioDeviceTransportTypeAirPlay: "AirPlay"
        case kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeAutoAggregate: "aggregate"
        case kAudioDeviceTransportTypeVirtual: "virtual"
        default: "other"
        }
    }

    fileprivate static func hasInput(_ id: AudioDeviceID) -> Bool { inputChannels(of: id) > 0 }

    private static func inputChannels(of id: AudioDeviceID) -> Int {
        var address = property(kAudioDevicePropertyStreamConfiguration, scope: kAudioDevicePropertyScopeInput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr else { return 0 }
        return UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
            .reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    fileprivate static func device(_ id: AudioDeviceID) -> MicrophoneDevice? {
        guard let uid = string(id, kAudioDevicePropertyDeviceUID), let name = string(id, kAudioObjectPropertyName) else { return nil }
        return MicrophoneDevice(uid: uid, name: name)
    }

    private static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = property(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(id, &address, 0, nil, &size, $0) }
        guard status == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    private static func property(_ selector: AudioObjectPropertySelector,
                                scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }
}
