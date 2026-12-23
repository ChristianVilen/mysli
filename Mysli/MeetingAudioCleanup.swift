import Foundation

/// The space that the recorded audio of the meetings folder takes, and the meetings that can give theirs up.
struct MeetingAudioUsage: Equatable, Sendable {
    struct Meeting: Equatable, Sendable {
        let folder: MeetingFolder
        let bytes: Int64
    }

    /// The resolved folder that was counted. A cleanup moves nothing outside it.
    let root: URL
    /// The audio of every meeting, also of those that keep it.
    let totalBytes: Int64
    let cleanable: [Meeting]

    var cleanableBytes: Int64 { cleanable.reduce(0) { $0 + $1.bytes } }

    /// Only reads, and never takes a folder lock, because that creates a file. Nil when the folder cannot be read
    /// or the task is cancelled.
    static func count(in root: URL) -> MeetingAudioUsage? {
        guard let meetings = try? MeetingFolder.list(in: root) else { return nil }
        var total: Int64 = 0
        var cleanable: [Meeting] = []
        for (folder, _) in meetings {
            guard !Task.isCancelled else { return nil }
            let tracks = MeetingAudioCleanup.tracks(of: folder)
            guard !tracks.isEmpty else { continue }
            total += tracks.bytes
            if MeetingAudioCleanup.canGiveUpAudio(folder) { cleanable.append(Meeting(folder: folder, bytes: tracks.bytes)) }
        }
        return MeetingAudioUsage(root: MeetingFolder.resolved(root), totalBytes: total, cleanable: cleanable)
    }

    func without(_ isExcluded: (MeetingFolder) -> Bool) -> MeetingAudioUsage {
        MeetingAudioUsage(root: root, totalBytes: totalBytes, cleanable: cleanable.filter { !isExcluded($0.folder) })
    }
}

struct MeetingAudioCleanupResult: Equatable, Sendable {
    var moved = 0
    var movedBytes: Int64 = 0
    /// These changed after the count, or are in use.
    var skipped = 0
    /// At least one track stayed, because the folder could not be locked or macOS did not move the track.
    var failed = 0

    mutating func add(_ outcome: MeetingAudioCleanup.Outcome) {
        switch outcome {
        case .moved(let bytes):
            moved += 1
            movedBytes += bytes
        case .skipped: skipped += 1
        case .failed: failed += 1
        }
    }
}

/// Moves the audio of one finished meeting to the Trash, and nothing else of it. `MeetingNotesController`
/// decides when, because it owns the jobs.
enum MeetingAudioCleanup {
    enum Outcome: Equatable {
        case moved(bytes: Int64)
        case skipped
        case failed
    }

    static func move(_ meeting: MeetingFolder, in root: URL, trashItem: MeetingTrash.Mover) -> Outcome {
        guard meeting.isDirectly(in: root), fileInfo(meeting.url, type: S_IFDIR) != nil else { return .skipped }
        let lock: FileLock
        do {
            lock = try meeting.lock()
        } catch MeetingLockError.held {
            return .skipped
        } catch {
            Log.meeting.error("Could not lock a meeting to move its audio: \(ErrorTag(error))")
            return .failed
        }
        defer { lock.release() }
        let tracks = tracks(of: meeting)
        guard !tracks.isEmpty, canGiveUpAudio(meeting) else { return .skipped }
        do {
            for track in tracks { try move(track, trashItem: trashItem) }
        } catch {
            Log.meeting.error("Could not move the audio of a meeting to the Trash: \(ErrorTag(error))")
            return .failed
        }
        return .moved(bytes: tracks.bytes)
    }

    /// Gives the track its name for the Trash first. `moveItem` never writes over an existing item. A failed
    /// move gives the old name back. If that fails too, the next count finds the track with the new name.
    private static func move(_ track: Track, trashItem: MeetingTrash.Mover) throws {
        guard track.url != track.urlForTrash else { return try trashItem(track.url) }
        try FileManager.default.moveItem(at: track.url, to: track.urlForTrash)
        do {
            try trashItem(track.urlForTrash)
        } catch {
            try? FileManager.default.moveItem(at: track.urlForTrash, to: track.url)
            throw error
        }
    }

    /// The meeting is done, and its transcript has speech. Without that, the audio is the only record of it.
    /// A transcript in a format that Mysli does not know counts as one without speech.
    static func canGiveUpAudio(_ meeting: MeetingFolder) -> Bool {
        guard meeting.stage() == .done, let transcript = try? meeting.read(.transcript) else { return false }
        // `isNewline` also splits at CRLF, which is one `Character` that is not equal to "\n".
        return transcript.split(whereSeparator: \.isNewline).contains { line in
            Transcript.spokenLine(line)?.text.contains { !$0.isWhitespace } == true
        }
    }

    struct Track {
        let url: URL
        /// Starts with the name of the meeting folder, so that the user can find the file in the Trash and drag
        /// it back. macOS turns Put Back off for all but the first of files that go to the Trash in a fast
        /// series. Seen in the test VM on 2026-12-23.
        let urlForTrash: URL
        let bytes: Int64
    }

    /// The recorded tracks that are regular files with their audio on this Mac. A link is not a track, because
    /// its audio is in another place. A file with a size but no blocks has its audio only in the cloud, so a
    /// move frees nothing and can take the only copy. A track can already have its name for the Trash, after a
    /// crash during a cleanup or after the user puts it back.
    static func tracks(of meeting: MeetingFolder) -> [Track] {
        MeetingTrack.allCases.flatMap { track in
            let original = meeting.audioURL(track)
            let folder = original.deletingLastPathComponent()
            let urlForTrash = folder.appendingPathComponent("\(meeting.name) \(track.fileName)")
            guard fileInfo(folder, type: S_IFDIR) != nil else { return [Track]() }
            // This order frees the name for the original when both files exist.
            return [urlForTrash, original].compactMap { url in
                guard let info = fileInfo(url, type: S_IFREG), info.st_blocks > 0 || info.st_size == 0 else { return nil }
                // `st_blocks` counts blocks of 512 bytes, whatever the block size of the volume.
                return Track(url: url, urlForTrash: urlForTrash, bytes: Int64(info.st_blocks) * 512)
            }
        }
    }

    /// `lstat`, so that a link never has the type of its target.
    private static func fileInfo(_ url: URL, type: mode_t) -> stat? {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == type else { return nil }
        return info
    }
}

extension [MeetingAudioCleanup.Track] {
    var bytes: Int64 { reduce(0) { $0 + $1.bytes } }
}
