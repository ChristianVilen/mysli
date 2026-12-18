import Foundation

/// A suspect validated by `WordQuestions.select`, unless loaded from a hand-edited `review.json`.
struct WordQuestion: Codable, Equatable, Sendable {
    /// As the quote writes it, so typing it back means "correct as heard".
    let heard: String
    let suggestion: String?
    let kind: WordKind
    let quote: String
    let reason: String?
    /// "Them at 00:12:31". Nil when no transcript line has the whole quote.
    let place: String?

    var key: String { Self.key(of: heard) }

    /// The tokens of the heard text, as the list compares forms, so "Convio", "convio", and
    /// "Convio," are one word. The review files store the heard text, not this key, so a file from
    /// any version gets the same keys. A heard text without a token, which only a hand-written
    /// `review.json` can have, keeps its folded text.
    static func key(of heard: String) -> String {
        Phrase(heard)?.tokens.joined(separator: " ") ?? Phrase.fold(heard)
    }

    fileprivate init(_ suspect: SuspectWord, heard: String, place: String?) {
        self.heard = heard
        suggestion = suspect.suggestion
        kind = suspect.kind
        quote = suspect.quote
        reason = suspect.reason
        self.place = place
    }
}

enum WordQuestions {
    static let limit = 15
    static let limitWithoutRightForm = 5
    static let maximumTokens = 4

    /// Keeps a suspect when its heard text has at most `maximumTokens` tokens and is whole tokens of
    /// its quote, the quote is in `transcript` (both folded with `Phrase.fold`), the list does not
    /// know the heard text, and no suspect kept before it has the same `WordQuestion.key`. Then the
    /// suspects whose suggestion is a right form of the list come first, then people, then the
    /// rest, each in the given order. The first `limit` stay, and at most `limitWithoutRightForm` of
    /// them have a suggestion that is not a right form. A question's heard text is the first match
    /// in its quote, with one space for each run of whitespace: the quote's spelling and case,
    /// without the punctuation that the CLI may have kept around the word.
    static func select(_ suspects: [SuspectWord], in transcript: String, knownWords: KnownWordsList) -> [WordQuestion] {
        let spokenLines = foldedSpokenLines(in: transcript)
        let rightForms = Set(knownWords.words.compactMap { Phrase($0.right)?.tokens })
        var keys: Set<String> = []
        func group(_ suspect: SuspectWord) -> Int {
            if let suggestion = suspect.suggestion.flatMap(Phrase.init), rightForms.contains(suggestion.tokens) { return 0 }
            return suspect.kind == .person ? 1 : 2
        }
        let kept = suspects.compactMap { suspect -> (suspect: SuspectWord, heard: String, group: Int)? in
            let foldedQuote = Phrase.fold(suspect.quote)
            guard !foldedQuote.isEmpty,
                  let heard = Phrase(suspect.heard), heard.tokens.count <= maximumTokens,
                  let match = PhraseMatcher([heard]).matches(in: suspect.quote).first,
                  spokenLines.contains(where: { $0.contains(foldedQuote) }),
                  !knownWords.knows(suspect.heard),
                  keys.insert(WordQuestion.key(of: suspect.heard)).inserted
            else { return nil }
            return (suspect, suspect.quote[match.range].split(whereSeparator: \.isWhitespace).joined(separator: " "),
                    group(suspect))
        }
        let sorted = kept.enumerated()
            .sorted { ($0.element.group, $0.offset) < ($1.element.group, $1.offset) }
            .map(\.element)
        let withRightForm = sorted.filter { $0.group == 0 }
        let others = sorted.filter { $0.group != 0 }.prefix(limitWithoutRightForm)
        return (withRightForm + others).prefix(limit)
            .map { WordQuestion($0.suspect, heard: $0.heard, place: Transcript.place(of: $0.suspect.quote, in: transcript)) }
    }

    private static func foldedSpokenLines(in transcript: String) -> [String] {
        var spoken: [String] = []
        var hasSpokenHeaders = false
        var isContinuingSpoken = false
        for rawLine in transcript.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                isContinuingSpoken = false
                continue
            }
            if let parsed = Transcript.spokenLine(trimmed[...]) {
                hasSpokenHeaders = true
                isContinuingSpoken = true
                spoken.append(Phrase.fold(String(parsed.text)))
            } else if isContinuingSpoken, !spoken.isEmpty {
                let extra = Phrase.fold(trimmed)
                if !extra.isEmpty {
                    spoken[spoken.count - 1] = spoken[spoken.count - 1].isEmpty
                        ? extra
                        : spoken[spoken.count - 1] + " " + extra
                }
            }
        }
        return hasSpokenHeaders ? spoken : [Phrase.fold(transcript)]
    }
}

/// One meeting's questions from `review.json` with the skips from `review-skipped.json`. It is read
/// from disk each time and never stored.
struct WordReview: Equatable, Sendable {
    let meeting: MeetingFolder
    /// Never empty: a meeting without questions has no review.
    let questions: [WordQuestion]
    /// By `WordQuestion.key`: the questions that the user skipped in this meeting.
    let skipped: Set<String>
    /// By `WordQuestion.key`: the questions whose heard form the list knows now. The list did not
    /// know it when Mysli asked, so it learned it since: from an answer in any meeting, or by hand.
    let known: Set<String>
    /// By `WordQuestion.key`: the known questions whose heard form the list replaces, because a line
    /// has it with ✓. "Correct as heard" and a line without ✓ close a question but change no
    /// transcript text.
    let replaced: Set<String>

    var openQuestions: [WordQuestion] { questions.filter { !skipped.contains($0.key) && !known.contains($0.key) } }
    var isFinished: Bool { openQuestions.isEmpty }
    /// The list learned a word of this meeting since Mysli asked, in any form, so Update Notes can
    /// change its notes: the summary gets the list, also "correct as heard" and lines without ✓.
    var hasLearnedWords: Bool { !known.isEmpty }
    /// The list replaces a word of this meeting, so Update Notes can change its transcript, not only
    /// its summary.
    var hasReplacedWords: Bool { !replaced.isEmpty }

    /// Done meetings with questions, oldest first.
    static func all(in root: URL, knownWords: KnownWordsList) -> [WordReview] {
        MeetingFolder.all(in: root)
            .compactMap { meeting, stage in stage == .done ? meeting.wordReview(knownWords: knownWords) : nil }
    }

    /// The number that the notes notification shows. `MeetingListing` adds it up for Check Words.
    static func openQuestionCount(of meeting: MeetingFolder, knownWords: KnownWordsList) -> Int {
        meeting.wordReview(knownWords: knownWords)?.openQuestions.count ?? 0
    }

    /// `needsUpdateNotes` only for `meeting`, because it is too slow for every meeting.
    static func scan(in root: URL, knownWords: KnownWordsList, checking meeting: MeetingFolder?) -> WordReviewScan {
        WordReviewScan(reviews: all(in: root, knownWords: knownWords), meeting: meeting,
                       needsUpdateNotes: meeting?.needsUpdateNotes(knownWords: knownWords) ?? false)
    }

    /// The app's runner. Measured in Release with 500 meetings, 220 of them with questions: one
    /// scan takes about 40 ms, and the check of a 2-hour meeting about 0.2 s, so it runs off the main actor.
    @MainActor
    static func backgroundRunner(_ root: URL, _ knownWords: KnownWordsList, _ meeting: MeetingFolder?,
                                 _ deliver: @escaping @MainActor (WordReviewScan) -> Void) {
        Task { deliver(await offMainActor { scan(in: root, knownWords: knownWords, checking: meeting) }) }
    }
}

extension [WordReview] {
    var unfinished: [WordReview] { filter { !$0.isFinished } }
}

/// The reviews of every done meeting, and whether one meeting needs Update Notes.
struct WordReviewScan: Sendable {
    let reviews: [WordReview]
    /// The meeting that `needsUpdateNotes` is about. Nil when the scan checked none.
    let meeting: MeetingFolder?
    let needsUpdateNotes: Bool
}

/// Reads `WordReview.scan` and calls `deliver` with it on the main actor, now or later.
typealias WordReviewScanRunner = @MainActor (_ root: URL, _ knownWords: KnownWordsList, _ meeting: MeetingFolder?,
                                             _ deliver: @escaping @MainActor (WordReviewScan) -> Void) -> Void

extension MeetingFolder {
    /// Nil when the meeting has no questions, or `review.json` cannot be read. A skip file that
    /// cannot be read counts as no skips, and a skip without its question is left out. What
    /// `knownWords` knows is read here and never written, so a list line removed later opens its
    /// questions again, also in the meeting that answered them.
    func wordReview(knownWords: KnownWordsList) -> WordReview? {
        guard let data = try? Data(contentsOf: url(for: .questions)),
              let questions = try? JSONDecoder().decode(StoredQuestions.self, from: data).questions,
              !questions.isEmpty
        else { return nil }
        return WordReview(meeting: self, questions: questions,
                          skipped: Set(questions.map(\.key)).intersection(storedSkips().map(WordQuestion.key(of:))),
                          known: Set(questions.filter { knownWords.knows($0.heard) }.map(\.key)),
                          replaced: Set(questions.filter { knownWords.replaces($0.heard) }.map(\.key)))
    }

    /// The meeting is done, the list replaces a word of it, and Update Notes would apply other
    /// corrections than the known-words note of `transcript.md` lists. So it turns false when Update
    /// Notes ran with this list, and a hand edit of the transcript text does not keep it true. The
    /// saved text is not corrected again: a right form that holds its heard form, as in
    /// "Acme → Acme Corp", would match again. It corrects the whole heard copy, about 0.2 s for a
    /// 2-hour meeting, so never call it on the main actor. It writes nothing: without the heard copy
    /// it reads `transcript.md` as `heardTranscript()` would, and a heard copy that it cannot read
    /// gives false.
    func needsUpdateNotes(knownWords: KnownWordsList) -> Bool {
        guard stage() == .done, wordReview(knownWords: knownWords)?.hasReplacedWords == true,
              let saved = try? read(.transcript)
        else { return false }
        let heard: String
        do {
            heard = try read(.heardTranscript)
        } catch CocoaError.fileReadNoSuchFile {
            heard = Transcript.withoutCorrectionNote(saved)
        } catch {
            return false
        }
        return Transcript.correctionNote(Transcript.corrected(heard, by: knownWords.corrector).markdown)
            != Transcript.correctionNote(saved)
    }

    /// For the summarize step only, before `summary.md`. Without questions it removes `review.json`,
    /// so a run never leaves the questions of an earlier run.
    func saveQuestions(_ questions: [WordQuestion]) throws {
        guard !questions.isEmpty else {
            let file = url(for: .questions)
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
            return
        }
        try write(Self.json(StoredQuestions(questions: questions)), to: .questions)
    }

    /// For the review window only, after `summary.md`. Keeps the earlier skips that read, and writes
    /// nothing for a question that is already skipped.
    func saveSkip(_ question: WordQuestion) throws {
        let skipped = storedSkips()
        guard !skipped.contains(where: { WordQuestion.key(of: $0) == question.key }) else { return }
        try write(Self.json(StoredSkips(skipped: skipped + [question.heard])), to: .skipped)
    }

    private func storedSkips() -> [String] {
        guard let data = try? Data(contentsOf: url(for: .skipped)) else { return [] }
        return (try? JSONDecoder().decode(StoredSkips.self, from: data).skipped) ?? []
    }

    private static func json(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self) + "\n"
    }
}

private struct StoredQuestions: Codable {
    let questions: [WordQuestion]
}

/// {"skipped": ["QX"]}: the heard texts of the skipped questions.
private struct StoredSkips: Codable {
    let skipped: [String]
}
