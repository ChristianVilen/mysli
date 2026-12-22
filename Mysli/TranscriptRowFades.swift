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
    mutating func rowsChanged(from old: [LiveRow], to new: [LiveRow]) {
        var next: [Int: CFTimeInterval] = [:]
        for (row, before) in Self.rowsBefore(new, in: old) {
            switch before {
            case .row(let index): next[row] = shownFor[index]
            case .partOfRow: break
            case .none: next[row] = 0
            }
        }
        shownFor = next
    }

    mutating func removeAll() { shownFor = [:] }

    private enum Before {
        case row(Int)
        /// Its words were on screen, but as a part of another row.
        case partOfRow
        case none
    }

    /// Finds each new row in the old ones. The start of a draft can move with each result, and the final text can have
    /// another start and another place, so a row without an exact match takes the place of a row of its track that is gone.
    private static func rowsBefore(_ new: [LiveRow], in old: [LiveRow]) -> [(row: Int, before: Before)] {
        let same = zip(old, new).prefix { $0 == $1 }.count
        var found = (0..<same).map { (row: $0, before: Before.row($0)) }
        var open = Array(same..<old.count)
        var unmatched: [Int] = []
        for row in same..<new.count {
            if let match = open.firstIndex(where: { old[$0].at == new[row].at && old[$0].track == new[row].track }) {
                found.append((row, .row(open.remove(at: match))))
            } else {
                unmatched.append(row)
            }
        }
        for row in unmatched {
            guard let track = new[row].track else {
                found.append((row, .none))
                continue
            }
            if let match = open.firstIndex(where: { old[$0].track == track }) {
                found.append((row, .row(open.remove(at: match))))
            } else {
                let start = words(new[row]).prefix(3).joined(separator: " ")
                let wasThere = old.dropFirst(same).contains {
                    $0.track == track && " \(words($0).joined(separator: " ")) ".contains(" \(start) ")
                }
                found.append((row, wasThere ? .partOfRow : .none))
            }
        }
        return found
    }

    private static func words(_ row: LiveRow) -> [String] {
        guard case .speech(_, let text, _) = row.content else { return [] }
        return text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }
}

private extension LiveRow {
    /// Nil for a pause.
    var track: MeetingTrack? {
        guard case .speech(let speaker, _, _) = content else { return nil }
        return speaker.track
    }
}
