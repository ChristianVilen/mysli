import Foundation

/// How far each new transcript row has faded in. It keeps no text.
struct TranscriptRowFades {
    private static let duration: CFTimeInterval = 0.24
    /// The time that each fading row has shown, by its place in the transcript.
    private var shownFor: [Int: CFTimeInterval] = [:]

    var isEmpty: Bool { shownFor.isEmpty }
    var rows: [Int] { shownFor.keys.sorted() }

    func opacity(of row: Int) -> Double {
        guard let time = shownFor[row] else { return 1 }
        return 1 - pow(1 - min(time / Self.duration, 1), 3)
    }

    mutating func advance(by time: CFTimeInterval) {
        shownFor = shownFor.compactMapValues { $0 + time < Self.duration ? $0 + time : nil }
    }

    /// Moves to `new`. A row that was there before keeps its opacity, and any other row starts clear.
    ///
    /// The start of a draft can move with each result, and the final text can have another start and another place, so a
    /// row without an exact match takes the place of a row of its track that is gone.
    mutating func rowsChanged(from old: [LiveRow], to new: [LiveRow]) {
        let same = zip(old, new).prefix { $0 == $1 }.count
        var next = shownFor.filter { $0.key < same }
        var open = Array(same..<old.count)
        var unmatched: [Int] = []
        var rewrittenTracks: [MeetingTrack?] = []
        for row in same..<new.count {
            if let match = open.firstIndex(where: { old[$0].at == new[row].at && old[$0].track == new[row].track }) {
                let before = open.remove(at: match)
                next[row] = shownFor[before]
                if old[before].content != new[row].content { rewrittenTracks.append(new[row].track) }
            } else {
                unmatched.append(row)
            }
        }
        for row in unmatched {
            let track = new[row].track
            if track != nil, let match = open.firstIndex(where: { old[$0].track == track }) {
                next[row] = shownFor[open.remove(at: match)]
            } else if track == nil || !rewrittenTracks.contains(track) {
                // After a rewrite, a new row can be the second part of a phrase that was on screen, so it does not fade.
                next[row] = 0
            }
        }
        shownFor = next
    }

    mutating func removeAll() { shownFor = [:] }
}

private extension LiveRow {
    /// Nil for a pause.
    var track: MeetingTrack? {
        guard case .speech(let speaker, _, _) = content else { return nil }
        return speaker.track
    }
}
