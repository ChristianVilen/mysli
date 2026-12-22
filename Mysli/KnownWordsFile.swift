import Foundation

enum KnownWordsFileError: LocalizedError, Equatable {
    case busy
    /// The bytes are not UTF-8. Mysli leaves the file unchanged.
    case notText(path: String)
    /// The folder, the lock, the read, or the write failed. `reason` has no final period.
    case couldNotWrite(path: String, reason: String)
    /// The list would not read the new line, for example because it is after a "---" block or a
    /// code block that is never closed. Mysli leaves the file unchanged.
    case notReadBack(path: String)

    var errorDescription: String? {
        let name = Bundle.main.appName
        switch self {
        case .busy: return "Another \(name) is saving to the known-words list. Try again."
        case .notText(let path): return "\(name) cannot read \(path) as text, so it did not change it."
        case .notReadBack(let path):
            return "\(name) did not change \(path), because it could not read the new line back. Check that the “---” block at the top and every code block (```) in the list are closed."
        case .couldNotWrite(let path, let reason): return "\(name) could not save to \(path): \(reason)."
        }
    }
}

/// The known-words list on disk. It reads the file at each use and keeps no copy, because the user
/// and the user's own tools edit the file at any time.
struct KnownWordsFile {
    /// Not next to the list, so Mysli puts no file in the folder of the user's own list.
    static var defaultLockURL: URL {
        URL.applicationSupportDirectory.appendingPathComponent("\(Bundle.main.appName)/known-words.lock")
    }

    private let url: () -> URL
    private let lockURL: URL
    private let now: () -> Date

    /// `url` is read at each use, as `Settings.meetingsFolder` is.
    init(url: @escaping () -> URL, lockURL: URL = KnownWordsFile.defaultLockURL, now: @escaping () -> Date = { Date() }) {
        self.url = url
        self.lockURL = lockURL
        self.now = now
    }

    /// A missing file is an empty list. A file that cannot be read or is not UTF-8 is logged and
    /// read as empty, so a problem with the list never stops a summary.
    func read() -> KnownWordsList {
        (try? load()) ?? .empty
    }

    /// As `read()`, but throws for a file that cannot be read or is not UTF-8. For Update Notes, which
    /// would undo every correction of the transcript with an empty list.
    func load() throws -> KnownWordsList {
        let url = url()
        let markdown: String?
        do {
            markdown = try Self.text(at: url)
        } catch {
            Log.meeting.error("Could not read the known-words list \(url.path): \(ErrorTag(error))")
            throw error
        }
        guard let markdown else {
            Log.meeting.error("The known-words list \(url.path) is not UTF-8 text, so Mysli does not use it.")
            throw KnownWordsFileError.notText(path: url.path)
        }
        return KnownWordsList(markdown: markdown)
    }

    /// Inserts the line for `addition`, creating the folder and the file when they are missing, and
    /// writes nothing when the list already says it or would not read the new line back. Under the
    /// lock it reads the file again and writes the whole file atomically to the path with symlinks
    /// resolved, so a link stays a link. The lock stops only another Mysli: an edit by a text editor
    /// is lost only when it lands between the read and the rename. On a throw the file is unchanged.
    func add(_ addition: KnownWordAddition) throws {
        try add([addition])
    }

    /// Inserts every new line in `additions` under one lock and one atomic write.
    /// If any line fails read-back or writing fails, the file on disk stays unchanged.
    func add(_ additions: [KnownWordAddition]) throws {
        guard !additions.isEmpty else { return }
        let listed = url()
        do {
            try FileManager.default.createDirectory(at: lockURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let lock = try FileLock.acquire(at: lockURL)
            defer { lock.release() }
            try insert(additions, into: listed)
        } catch FileLockError.held {
            throw KnownWordsFileError.busy
        } catch let error as KnownWordsFileError {
            throw error
        } catch FileLockError.failed(let reason) {
            throw KnownWordsFileError.couldNotWrite(path: listed.path, reason: reason)
        } catch {
            let reason = error.localizedDescription
            throw KnownWordsFileError.couldNotWrite(path: listed.path, reason: reason.hasSuffix(".") ? String(reason.dropLast()) : reason)
        }
    }

    private func insert(_ additions: [KnownWordAddition], into listed: URL) throws {
        let target = listed.resolvingSymlinksInPath()
        guard var text = try Self.text(at: target) else { throw KnownWordsFileError.notText(path: listed.path) }
        let date = now()
        var inserted: [KnownWordAddition] = []
        for addition in additions {
            if let updated = KnownWordsList(markdown: text).adding(addition, on: date) {
                text = updated
                inserted.append(addition)
            }
        }
        guard !inserted.isEmpty else { return }
        // Without this, an answer would land in an unclosed block, and each later answer would add
        // another "Added from word review" heading.
        let verified = KnownWordsList(markdown: text)
        guard inserted.allSatisfy({ verified.says($0) }) else { throw KnownWordsFileError.notReadBack(path: listed.path) }
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: target, options: .atomic)
    }

    /// "" for a file that does not exist, and nil for bytes that are not UTF-8. The text keeps
    /// every byte, also a byte order mark, so writing it back changes nothing.
    private static func text(at url: URL) throws -> String? {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return ""
        }
        return String(validating: data, as: UTF8.self)
    }
}
