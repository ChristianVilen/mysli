import Foundation

/// What the meeting rows of the menu show from the meetings folder. One pass over the folder gives all
/// of it, and the stage of each meeting comes from its files at that pass.
struct MeetingListing: Equatable, Sendable {
    static let newestLimit = 5

    /// Newest first, at most `newestLimit`.
    var newest: [MeetingFolder] = []
    /// The newest meeting that is done, also when it is not in `newest`.
    var latestDone: MeetingFolder?
    var failedCount = 0
    /// The open questions of every done meeting: the number that Check Words shows.
    var openQuestionCount = 0
}

extension MeetingListing {
    /// Reads the review files of the done meetings only.
    init(in root: URL, knownWords: KnownWordsList) {
        let meetings = MeetingFolder.all(in: root)
        newest = meetings.suffix(Self.newestLimit).reversed().map(\.0)
        for (meeting, stage) in meetings {
            switch stage {
            case .failed: failedCount += 1
            case .done:
                latestDone = meeting
                openQuestionCount += WordReview.openQuestionCount(of: meeting, knownWords: knownWords)
            case .pending: break
            }
        }
    }

    /// The app's runner. It reads the known-words list on the main actor at each listing, as every
    /// other reader of the list does, and reads the meetings folder off the main actor.
    static func backgroundRunner(knownWords: @escaping @MainActor () -> KnownWordsList) -> MeetingListingRunner {
        { root, deliver in
            let list = knownWords()
            Task { deliver(await offMainActor { MeetingListing(in: root, knownWords: list) }) }
        }
    }
}

/// Lists `root` and calls `deliver` with the result on the main actor, now or later.
typealias MeetingListingRunner = @MainActor (_ root: URL, _ deliver: @escaping @MainActor (MeetingListing) -> Void) -> Void
