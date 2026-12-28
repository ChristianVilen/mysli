import Foundation
import IOKit

enum MacLid {
    /// macOS cuts only the built-in microphone when the lid closes, not other devices.
    /// The UID was seen on a MacBook Pro, macOS 27.3, 2026-12-28.
    static let builtInMicrophoneUID = "BuiltInMicrophoneDevice"

    /// False on a Mac without a lid, which has no such service or key.
    static func isClosed() -> Bool {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != IO_OBJECT_NULL else { return false }
        defer { IOObjectRelease(service) }
        let state = IORegistryEntryCreateCFProperty(service, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)
        return state?.takeRetainedValue() as? Bool ?? false
    }
}
