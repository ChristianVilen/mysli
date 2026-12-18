import Foundation

/// Suspects that Mysli finds on this Mac from the transcript and the known-words list, without the
/// summary tool.
enum SoundAlikeWords {
    static let shortestRightForm = 5
    static let largestDistance = 2

    /// A word that becomes a suspect unless it is ordinary words. The ordinary-words check needs the
    /// main actor, and the scan of a 2-hour transcript takes about 0.2 s, so the scan is separate and
    /// can run off the main actor.
    struct Candidate: Equatable, Sendable {
        let word: String
        /// The closest right form.
        let right: String
        /// The sentence of the word's first use.
        let quote: String
    }

    /// One candidate for each word of the spoken text that the list does not know and that is close
    /// to a one-token right form of the list, in transcript order.
    static func candidates(in transcript: String, knownWords: KnownWordsList) -> [Candidate] {
        let rightForms = knownWords.words.compactMap { word -> (right: String, key: [Character])? in
            guard let tokens = Phrase(word.right)?.tokens, tokens.count == 1, tokens[0].count >= shortestRightForm else { return nil }
            return (word.right, soundKey(tokens[0]))
        }
        guard !rightForms.isEmpty else { return [] }
        var seen: Set<String> = []
        var candidates: [Candidate] = []
        for line in transcript.components(separatedBy: "\n") {
            guard let text = Transcript.spokenLine(line[...])?.text else { continue }
            for token in Phrase(String(text))?.tokens ?? [] {
                let word = token.hasSuffix("'s") ? String(token.dropLast(2)) : token
                guard seen.insert(word).inserted, !knownWords.knows(word),
                      let right = closest(to: word, among: rightForms),
                      let phrase = Phrase(word)
                else { continue }
                candidates.append(Candidate(word: word, right: right, quote: sentence(containing: phrase, in: String(text))))
            }
        }
        return candidates
    }

    /// One suspect for each candidate that is not ordinary words, in the same order. When
    /// `isOrdinary` gives nil, this Mac cannot tell ordinary words, so there are no suspects.
    @MainActor
    static func suspects(among candidates: [Candidate], isOrdinary: @MainActor (String) -> Bool?) -> [SuspectWord] {
        var suspects: [SuspectWord] = []
        for candidate in candidates {
            switch isOrdinary(candidate.word) {
            case nil: return []
            case true?: continue
            case false?:
                suspects.append(SuspectWord(heard: candidate.word, suggestion: candidate.right, kind: .other,
                                            quote: candidate.quote, reason: "Sounds like \(candidate.right)"))
            }
        }
        return suspects
    }

    /// Case folded, and "c" as "k", because speech recognition often writes one for the other.
    private static func soundKey(_ token: String) -> [Character] {
        Array(token.lowercased().replacingOccurrences(of: "c", with: "k"))
    }

    /// The right form with the smallest edit distance to `word`, when that distance is at most
    /// `largestDistance` and at most a third of the right form's length. The list's order breaks a tie.
    private static func closest(to word: String, among rightForms: [(right: String, key: [Character])]) -> String? {
        let key = soundKey(word)
        var best: (right: String, distance: Int)?
        for form in rightForms where abs(form.key.count - key.count) <= largestDistance {
            let distance = editDistance(key, form.key)
            if distance <= largestDistance, 3 * distance <= form.key.count, distance < best?.distance ?? .max {
                best = (form.right, distance)
            }
        }
        return best?.right
    }

    /// Levenshtein distance: the fewest insertions, deletions, and substitutions that make `a` into `b`.
    private static func editDistance(_ a: [Character], _ b: [Character]) -> Int {
        var previous = Array(0...b.count)
        for (i, x) in a.enumerated() {
            var current = [i + 1]
            for (j, y) in b.enumerated() {
                current.append(min(previous[j + 1] + 1, current[j] + 1, previous[j] + (x == y ? 0 : 1)))
            }
            previous = current
        }
        return previous[b.count]
    }

    /// The first sentence of `text` that has `phrase` as whole tokens, or all of `text`.
    private static func sentence(containing phrase: Phrase, in text: String) -> String {
        var found: String?
        text.enumerateSubstrings(in: text.startIndex..., options: .bySentences) { sentence, _, _, stop in
            if let sentence, !PhraseMatcher([phrase]).matches(in: sentence).isEmpty {
                found = sentence
                stop = true
            }
        }
        return (found ?? text).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
