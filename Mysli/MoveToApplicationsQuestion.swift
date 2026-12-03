import Foundation

/// Decides at launch whether Mysli asks to move itself to the Applications folder.
struct MoveToApplicationsQuestion {
    var bundle: URL
    var isTranslocated: Bool
    var homeFolder: URL
    var updaterIsOn: Bool
    var dontAskAgain: Bool

    var shouldAsk: Bool {
        guard updaterIsOn, !dontAskAgain else { return false }
        // A translocated app runs from a temporary copy, also when its original is in /Applications.
        if isTranslocated { return true }
        let folders = [URL(fileURLWithPath: "/Applications", isDirectory: true),
                       homeFolder.appendingPathComponent("Applications", isDirectory: true)]
        return !folders.contains { bundle.isInside($0) }
    }
}

private extension URL {
    /// Compares path components and not text, so /Applications Old is not inside /Applications.
    func isInside(_ folder: URL) -> Bool {
        let folder = folder.pathComponents
        let path = pathComponents
        return path.count > folder.count && Array(path.prefix(folder.count)) == folder
    }
}
