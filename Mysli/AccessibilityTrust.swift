import ApplicationServices

/// How far the user lets Mysli control other apps. Every reader of this permission uses `current()`.
enum AccessibilityTrust: CaseIterable, Sendable {
    case off
    /// macOS 27.3 can allow Mysli in only some apps. macOS then drops the key events that Mysli posts, and
    /// other apps refuse its Accessibility calls, so this counts as missing.
    case someApps
    case wholeMac

    /// Read it at each use, because the user can change it at any time.
    static func current() -> Self { AccessibilityTrustReader.system.read() }
}

struct AccessibilityTrustReader {
    static let system = Self()

    /// Nil when macOS cannot allow only some apps.
    private let wholeMacOptions: CFDictionary?
    private let isTrusted: () -> Bool
    private let isTrustedWithOptions: (CFDictionary) -> Bool

    init(osVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
         constant: (String) -> CFString? = Self.systemConstant,
         isTrusted: @escaping () -> Bool = { AXIsProcessTrusted() },
         isTrustedWithOptions: @escaping (CFDictionary) -> Bool = { AXIsProcessTrustedWithOptions($0) }) {
        self.isTrusted = isTrusted
        self.isTrustedWithOptions = isTrustedWithOptions
        if osVersion.hasProtectionOverrideList,
           let key = constant("kAXTrustedCheckOptionTargetBundleIdentifier"),
           let allApps = constant("kAXTrustedCheckTargetAllApplications") {
            // Never add kAXTrustedCheckOptionPrompt, because it shows a macOS prompt.
            wholeMacOptions = [key: allApps] as CFDictionary
        } else {
            wholeMacOptions = nil
        }
    }

    func read() -> AccessibilityTrust {
        guard let wholeMacOptions else { return isTrusted() ? .wholeMac : .off }
        if isTrustedWithOptions(wholeMacOptions) { return .wholeMac }
        // From macOS 27.3 this is also true for an app that is allowed in only some apps.
        return isTrusted() ? .someApps : .off
    }

    /// Finds a constant by its name while Mysli runs, because the macOS 26 SDK of the release and CI builds
    /// does not have the constants of macOS 27.3.
    static func systemConstant(_ name: String) -> CFString? {
        let allLoadedLibraries = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT, which Swift does not import
        return dlsym(allLoadedLibraries, name)?.assumingMemoryBound(to: CFString?.self).pointee
    }
}

extension OperatingSystemVersion {
    /// macOS 27.3 moved ordinary apps from the Accessibility list to the list System & App Protection Override,
    /// where the user allows an app for only some apps or for the whole Mac.
    var hasProtectionOverrideList: Bool { (majorVersion, minorVersion) >= (27, 3) }
}
