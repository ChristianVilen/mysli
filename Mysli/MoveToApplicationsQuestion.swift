import Foundation

struct MoveToApplicationsQuestion {
    var bundle: URL
    var homeFolder: URL
    var updaterIsOn: Bool
    var dontAskAgain: Bool

    var shouldAsk: Bool { updatesCanFail && !dontAskAgain }

    /// True outside the Applications folders, also after Don't ask again.
    var updatesCanFail: Bool {
        guard updaterIsOn else { return false }
        let folders = [URL(fileURLWithPath: "/Applications", isDirectory: true),
                       homeFolder.appendingPathComponent("Applications", isDirectory: true)]
        return !folders.contains { bundle.isInside($0) }
    }
}

private extension URL {
    func isInside(_ folder: URL) -> Bool {
        let folder = folder.pathComponents
        let path = pathComponents
        return path.count > folder.count && Array(path.prefix(folder.count)) == folder
    }
}
