import Cocoa

/// At launch, offers to move Mysli to /Applications when `MoveToApplicationsQuestion` says so.
@MainActor
final class MoveToApplications {
    /// Only the user writes it: the check box together with Don't Move.
    private static let dontAskAgainKey = "dontAskToMoveToApplications"
    private static let destination = URL(fileURLWithPath: "/Applications/Mysli.app", isDirectory: true)

    private let defaults: UserDefaults
    private let activation: OrdinaryWindowActivation
    private let fileManager = FileManager.default

    init(defaults: UserDefaults = .standard, activation: OrdinaryWindowActivation = .shared) {
        self.defaults = defaults
        self.activation = activation
    }

    /// True when Mysli moved and must quit now, so that the copy in /Applications can start.
    func askToMove(updaterIsOn: Bool) -> Bool {
        let running = Bundle.main.bundleURL
        let original = Translocation.originalURL(of: running)
        let question = MoveToApplicationsQuestion(bundle: running, isTranslocated: original != nil,
                                                  homeFolder: fileManager.homeDirectoryForCurrentUser,
                                                  updaterIsOn: updaterIsOn,
                                                  dontAskAgain: defaults.bool(forKey: Self.dontAskAgainKey))
        guard question.shouldAsk else { return false }
        activation.open(self)
        defer { activation.close(self) }
        guard userChoosesMove() else { return false }
        do {
            try move(original ?? running)
            Log.app.notice("Mysli moved to the Applications folder and starts again from there")
            return true
        } catch {
            let code = (error as NSError).code
            Log.app.error("Could not move Mysli to the Applications folder (code \(code)): \(error.localizedDescription)")
            showFailure(error)
            return false
        }
    }

    private func userChoosesMove() -> Bool {
        let alert = NSAlert()
        alert.messageText = "Move Mysli to the Applications folder?"
        alert.addButton(withTitle: "Move")
        alert.addButton(withTitle: "Don't Move")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Don't ask again"
        if alert.runModal() == .alertFirstButtonReturn { return true }
        if alert.suppressionButton?.state == .on {
            defaults.set(true, forKey: Self.dontAskAgainKey)
        }
        return false
    }

    private func showFailure(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "Could not move Mysli to the Applications folder"
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private func move(_ source: URL) throws {
        let destination = Self.destination
        let isAlreadyThere = isSameItem(source, destination)
        if isAlreadyThere {
            try removeQuarantine(from: destination)
        } else {
            try refuseWhileAnotherMysliRuns()
            // A staging folder on the same volume, so that a failed copy never replaces the old one.
            let staging = try fileManager.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                              appropriateFor: destination, create: true)
            defer { try? fileManager.removeItem(at: staging) }
            let staged = staging.appendingPathComponent(destination.lastPathComponent, isDirectory: true)
            try fileManager.copyItem(at: source, to: staged)
            try removeQuarantine(from: staged)
            try replace(destination, with: staged)
        }
        try startAfterThisProcessEnds(destination)
        guard !isAlreadyThere else { return }
        do {
            try fileManager.trashItem(at: source, resultingItemURL: nil)
        } catch {
            // Expected on the read-only disk image.
            Log.app.notice("The old copy of Mysli stays where it is: \(error.localizedDescription)")
        }
    }

    /// Compares the files, not the paths, so a different spelling of /Applications/Mysli.app
    /// never sends the source itself to the Trash.
    private func isSameItem(_ first: URL, _ second: URL) -> Bool {
        let key: Set<URLResourceKey> = [.fileResourceIdentifierKey]
        guard let firstID = try? first.resourceValues(forKeys: key).fileResourceIdentifier,
              let secondID = try? second.resourceValues(forKeys: key).fileResourceIdentifier else { return false }
        return firstID.isEqual(secondID)
    }

    /// The other Mysli would keep the shortcuts, and could run from the copy that goes to the Trash.
    private func refuseWhileAnotherMysliRuns() throws {
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
        if !others.isEmpty { throw MoveError.anotherMysliRuns }
    }

    /// The old copy comes back from the Trash when the new copy cannot take its place.
    private func replace(_ destination: URL, with staged: URL) throws {
        var trashed: NSURL?
        if fileManager.fileExists(atPath: destination.path) {
            try fileManager.trashItem(at: destination, resultingItemURL: &trashed)
        }
        do {
            try fileManager.moveItem(at: staged, to: destination)
        } catch {
            if let trashed { try? fileManager.moveItem(at: trashed as URL, to: destination) }
            throw error
        }
    }

    /// Without this, macOS translocates the copy again at its first launch. The running app
    /// already passed Gatekeeper, and the copy keeps its Developer ID signature.
    private func removeQuarantine(from app: URL) throws {
        var items = [app]
        if let contents = fileManager.enumerator(at: app, includingPropertiesForKeys: nil) {
            for case let item as URL in contents { items.append(item) }
        }
        for item in items {
            guard removexattr(item.path, "com.apple.quarantine", XATTR_NOFOLLOW) == 0 || errno == ENOATTR else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EPERM)
            }
        }
    }

    /// The copy starts only after this process ends, so that two Mysli processes never hold the
    /// shortcuts at the same time. The subshell outlives this process; `$1` is its PID and `$2` the app.
    private func startAfterThisProcessEnds(_ app: URL) throws {
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = ["-c", #"(while /bin/kill -0 "$1" 2>/dev/null; do /bin/sleep 0.2; done; /usr/bin/open "$2") &"#,
                            "sh", String(ProcessInfo.processInfo.processIdentifier), app.path]
        helper.standardInput = FileHandle.nullDevice
        helper.standardOutput = FileHandle.nullDevice
        helper.standardError = FileHandle.nullDevice
        try helper.run()
    }
}

private enum MoveError: LocalizedError {
    case anotherMysliRuns

    var errorDescription: String? {
        "Another Mysli is open. Quit it, and then open this Mysli again to move it."
    }
}

/// These Security functions are not in the public headers. The open-source LetsMove project
/// loads them the same way.
private enum Translocation {
    private typealias IsTranslocatedURL = @convention(c) (
        CFURL, UnsafeMutablePointer<Bool>, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> DarwinBoolean
    private typealias CreateOriginalPathForURL = @convention(c) (
        CFURL, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> Unmanaged<CFURL>?

    /// Nil when the app is not translocated, and also when the functions are missing.
    static func originalURL(of bundle: URL) -> URL? {
        guard let security = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY) else { return nil }
        defer { dlclose(security) }
        guard let isTranslocatedSymbol = dlsym(security, "SecTranslocateIsTranslocatedURL"),
              let originalSymbol = dlsym(security, "SecTranslocateCreateOriginalPathForURL") else { return nil }
        let isTranslocatedURL = unsafeBitCast(isTranslocatedSymbol, to: IsTranslocatedURL.self)
        let createOriginalPath = unsafeBitCast(originalSymbol, to: CreateOriginalPathForURL.self)
        var isTranslocated = false
        guard isTranslocatedURL(bundle as CFURL, &isTranslocated, nil).boolValue, isTranslocated,
              let original = createOriginalPath(bundle as CFURL, nil) else { return nil }
        return original.takeRetainedValue() as URL
    }
}
