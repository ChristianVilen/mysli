import XCTest
@testable import Mysli

final class LauncherFuzzyTests: XCTestCase {

    // MARK: - Unicode Folding & UTF-16 Mapping

    func testFinnishDiacriticsFoldToASCII() {
        let folded = LauncherTextFolding.fold("Ääkköset Åbo Öljy")
        XCTAssertEqual(String(decoding: folded.bytes, as: UTF8.self), "aakkoset abo oljy")
    }

    func testNFDAndNFCEquivalence() {
        let nfc = "Ääkköset"
        let nfd = nfc.decomposedStringWithCanonicalMapping
        XCTAssertNotEqual(nfc.utf16.count, nfd.utf16.count, "Sanity: NFD has separate combining scalars")

        let foldedNFC = LauncherTextFolding.fold(nfc)
        let foldedNFD = LauncherTextFolding.fold(nfd)

        XCTAssertEqual(foldedNFC.bytes, foldedNFD.bytes)
        XCTAssertEqual(foldedNFC.bitmask, foldedNFD.bitmask)
        XCTAssertEqual(foldedNFC.wordBoundaries, foldedNFD.wordBoundaries)

        let queryNFC = LauncherFuzzyQuery("äkkö")
        let queryNFD = LauncherFuzzyQuery("a\u{0308}kko\u{0308}")
        let queryASCII = LauncherFuzzyQuery("akko")
        XCTAssertEqual(queryNFC.bytes, queryNFD.bytes)
        XCTAssertEqual(queryNFC.bytes, queryASCII.bytes)

        let matchNFC = LauncherFuzzyMatcher.match(query: queryASCII, candidate: foldedNFC)
        let matchNFD = LauncherFuzzyMatcher.match(query: queryNFC, candidate: foldedNFD)
        XCTAssertNotNil(matchNFC)
        XCTAssertNotNil(matchNFD)
        XCTAssertEqual(matchNFC?.score, matchNFD?.score)
    }

    func testUTF16HighlightRangesOnNFCAccentedText() {
        let original = "Käyttöjärjestelmä"
        let candidate = FoldedText(original)
        let match = LauncherFuzzyMatcher.match(query: LauncherFuzzyQuery("kaytto"), candidate: candidate)
        XCTAssertNotNil(match)
        XCTAssertEqual(match?.matchedUTF16Ranges, [NSRange(location: 0, length: 6)])
        if let range = match?.matchedUTF16Ranges.first {
            XCTAssertEqual((original as NSString).substring(with: range), "Käyttö")
        }
    }

    func testUTF16HighlightRangesOnNFDTextCoverCombiningMarks() {
        let nfd = "A\u{0308}a\u{0308}ni" // "Ä" (2 UTF-16) + "ä" (2 UTF-16) + "n" (1) + "i" (1) = 6 UTF-16 units
        let candidate = FoldedText(nfd)

        let firstCharMatch = LauncherFuzzyMatcher.match(query: LauncherFuzzyQuery("a"), candidate: candidate)
        XCTAssertEqual(firstCharMatch?.matchedUTF16Ranges, [NSRange(location: 0, length: 2)])
        if let range = firstCharMatch?.matchedUTF16Ranges.first {
            XCTAssertEqual((nfd as NSString).substring(with: range), "A\u{0308}")
        }

        let twoCharMatch = LauncherFuzzyMatcher.match(query: LauncherFuzzyQuery("aa"), candidate: candidate)
        XCTAssertEqual(twoCharMatch?.matchedUTF16Ranges, [NSRange(location: 0, length: 4)])
        if let range = twoCharMatch?.matchedUTF16Ranges.first {
            XCTAssertEqual((nfd as NSString).substring(with: range), "A\u{0308}a\u{0308}")
        }

        let suffixMatch = LauncherFuzzyMatcher.match(query: LauncherFuzzyQuery("ni"), candidate: candidate)
        XCTAssertEqual(suffixMatch?.matchedUTF16Ranges, [NSRange(location: 4, length: 2)])
        if let range = suffixMatch?.matchedUTF16Ranges.first {
            XCTAssertEqual((nfd as NSString).substring(with: range), "ni")
        }
    }

    func testUTF16HighlightRangesAcrossSurrogatePairEmoji() {
        let original = "Käyttö 🚀 App"
        // K(0) ä(1) y(2) t(3) t(4) ö(5) ' '(6) 🚀(7..8) ' '(9) A(10) p(11) p(12)
        let candidate = FoldedText(original)

        let appMatch = LauncherFuzzyMatcher.match(query: LauncherFuzzyQuery("kapp"), candidate: candidate)
        XCTAssertEqual(
            appMatch?.matchedUTF16Ranges,
            [NSRange(location: 0, length: 1), NSRange(location: 10, length: 3)]
        )
        if let ranges = appMatch?.matchedUTF16Ranges {
            let ns = original as NSString
            XCTAssertEqual(ns.substring(with: ranges[0]), "K")
            XCTAssertEqual(ns.substring(with: ranges[1]), "App")
        }

        let emojiMatch = LauncherFuzzyMatcher.match(query: LauncherFuzzyQuery("🚀"), candidate: candidate)
        XCTAssertEqual(emojiMatch?.matchedUTF16Ranges, [NSRange(location: 7, length: 2)])
        if let range = emojiMatch?.matchedUTF16Ranges.first {
            XCTAssertEqual((original as NSString).substring(with: range), "🚀")
        }
    }

    func testMultiByteUTF8CharactersDoNotSplitAcrossNeighbors() {
        // 😀 is F0 9F 98 80; 😃 is F0 9F 98 83. Matching 😃 must highlight 😃 only, never bytes from 😀.
        let original = "😀 😃"
        let candidate = FoldedText(original)
        let match = LauncherFuzzyMatcher.match(query: LauncherFuzzyQuery("😃"), candidate: candidate)
        XCTAssertEqual(match?.matchedUTF16Ranges, [NSRange(location: 3, length: 2)])
        if let range = match?.matchedUTF16Ranges.first {
            XCTAssertEqual((original as NSString).substring(with: range), "😃")
        }

        // Non-present emoji sharing the first 3 UTF-8 bytes must not match.
        let missing = LauncherFuzzyMatcher.match(query: LauncherFuzzyQuery("😄"), candidate: candidate)
        XCTAssertNil(missing)
    }

    func testWordBoundariesDetectStartSeparatorsAndCamelCase() {
        let sep = FoldedText("foo-bar_baz/qux.txt")
        // Indices: f(0) o(1) o(2) -(3) b(4) a(5) r(6) _(7) b(8) a(9) z(10) /(11) q(12) u(13) x(14) .(15) t(16) x(17) t(18)
        let expectedSepIndices: Set<Int> = [0, 4, 8, 12, 16]
        for i in 0..<sep.bytes.count {
            XCTAssertEqual(sep.wordBoundaries[i], expectedSepIndices.contains(i), "Boundary mismatch at \(i)")
        }

        let camel = FoldedText("XMLParserApp")
        // X(0) M(1) L(2) P(3) a(4) r(5) s(6) e(7) r(8) A(9) p(10) p(11)
        let expectedCamelIndices: Set<Int> = [0, 3, 9]
        for i in 0..<camel.bytes.count {
            XCTAssertEqual(camel.wordBoundaries[i], expectedCamelIndices.contains(i), "Camel boundary mismatch at \(i)")
        }

        let unicodeCamel = FoldedText("ÄäniAsetus")
        // Ä(0) ä(1) n(2) i(3) A(4) s(5)...
        XCTAssertTrue(unicodeCamel.wordBoundaries[0])
        XCTAssertFalse(unicodeCamel.wordBoundaries[1])
        XCTAssertTrue(unicodeCamel.wordBoundaries[4])
    }

    func testLeadingStandaloneCombiningMarkPreservesStartOfStringBoundary() {
        let input = "\u{0308}abc"
        let folded = FoldedText(input)

        XCTAssertEqual(String(decoding: folded.bytes, as: UTF8.self), "abc")
        XCTAssertEqual(
            folded.boundaryKinds,
            [
                LauncherTextFolding.BoundaryKind.startOfString,
                LauncherTextFolding.BoundaryKind.none,
                LauncherTextFolding.BoundaryKind.none,
            ]
        )
        XCTAssertEqual(folded.wordBoundaries, [true, false, false])
        XCTAssertEqual(folded.originalUTF16Indices, [1, 2, 3])
        XCTAssertEqual(folded.originalUTF16EndIndices, [2, 3, 4])
        XCTAssertEqual(LauncherTextFolding.foldedString(input), "abc")
        XCTAssertEqual(LauncherTextFolding.foldedString("\u{0308}Ääkköset"), "aakkoset")

        let match = LauncherFuzzyMatcher.match(query: LauncherFuzzyQuery("a"), candidate: folded)
        let plainMatch = LauncherFuzzyMatcher.match(query: LauncherFuzzyQuery("a"), candidate: FoldedText("abc"))
        XCTAssertEqual(match?.score, plainMatch?.score)
        XCTAssertEqual(match?.matchedUTF16Ranges, [NSRange(location: 1, length: 1)])
    }

    // MARK: - Ranking & Alignment

    func testExactBeatsPrefixBeatsWordBoundary() {
        let query = LauncherFuzzyQuery("mail")
        let exact = LauncherFuzzyMatcher.match(query: query, candidate: FoldedText("Mail"))
        let prefix = LauncherFuzzyMatcher.match(query: query, candidate: FoldedText("MailMate"))
        let wordBoundary = LauncherFuzzyMatcher.match(query: query, candidate: FoldedText("Apple Mail"))

        XCTAssertNotNil(exact)
        XCTAssertNotNil(prefix)
        XCTAssertNotNil(wordBoundary)
        XCTAssertGreaterThan(exact!.score, prefix!.score)
        XCTAssertGreaterThan(prefix!.score, wordBoundary!.score)
    }

    func testPrefixBeatsAcronymWordBoundaries() {
        let query = LauncherFuzzyQuery("saf")
        let safari = LauncherFuzzyMatcher.match(query: query, candidate: FoldedText("Safari"))
        let searchAndFind = LauncherFuzzyMatcher.match(query: query, candidate: FoldedText("Search And Find"))

        XCTAssertNotNil(safari)
        XCTAssertNotNil(searchAndFind)
        XCTAssertGreaterThan(safari!.score, searchAndFind!.score)
        XCTAssertEqual(safari?.matchedUTF16Ranges, [NSRange(location: 0, length: 3)])
    }

    func testWordBoundaryInitialsBeatMidWordConsecutive() {
        let query = LauncherFuzzyQuery("ss")
        let systemSettings = LauncherFuzzyMatcher.match(query: query, candidate: FoldedText("System Settings"))
        let messages = LauncherFuzzyMatcher.match(query: query, candidate: FoldedText("Messages"))

        XCTAssertNotNil(systemSettings)
        XCTAssertNotNil(messages)
        XCTAssertGreaterThan(systemSettings!.score, messages!.score)
        XCTAssertEqual(
            systemSettings?.matchedUTF16Ranges,
            [NSRange(location: 0, length: 1), NSRange(location: 7, length: 1)]
        )
    }

    func testCamelCaseBeatsMidWordMatch() {
        let query = LauncherFuzzyQuery("am")
        let camel = LauncherFuzzyMatcher.match(query: query, candidate: FoldedText("ActivityMonitor"))
        let midWord = LauncherFuzzyMatcher.match(query: query, candidate: FoldedText("TeamChat"))

        XCTAssertNotNil(camel)
        XCTAssertNotNil(midWord)
        XCTAssertGreaterThan(camel!.score, midWord!.score)
        XCTAssertEqual(
            camel?.matchedUTF16Ranges,
            [NSRange(location: 0, length: 1), NSRange(location: 8, length: 1)]
        )
    }

    func testContiguousRunBeatsScatteredCharacters() {
        let query = LauncherFuzzyQuery("bar")
        let contiguous = LauncherFuzzyMatcher.match(query: query, candidate: FoldedText("foobar"))
        let scattered = LauncherFuzzyMatcher.match(query: query, candidate: FoldedText("fbxaxr"))

        XCTAssertNotNil(contiguous)
        XCTAssertNotNil(scattered)
        XCTAssertGreaterThan(contiguous!.score, scattered!.score)
        XCTAssertEqual(contiguous?.matchedUTF16Ranges, [NSRange(location: 3, length: 3)])
    }

    func testShorterCandidateWinsTieBreaker() {
        let query = LauncherFuzzyQuery("term")
        let short = LauncherFuzzyMatcher.match(query: query, candidate: FoldedText("Terminal"))
        let long = LauncherFuzzyMatcher.match(query: query, candidate: FoldedText("Terminal Utilities"))

        XCTAssertNotNil(short)
        XCTAssertNotNil(long)
        XCTAssertGreaterThan(short!.score, long!.score)
    }

    func testOptimalAlignmentPrefersContiguousWordOverGreedyEarlierChar() {
        let query = LauncherFuzzyQuery("abc")
        let candidate = FoldedText("a_abc")
        let match = LauncherFuzzyMatcher.match(query: query, candidate: candidate)

        XCTAssertEqual(match?.matchedUTF16Ranges, [NSRange(location: 2, length: 3)])
    }

    // MARK: - Rejection, Empty Query, Long Queries, Parity

    func testNonMatchesReturnNil() {
        let safari = FoldedText("Safari")
        XCTAssertNil(LauncherFuzzyMatcher.match(query: LauncherFuzzyQuery("safaris"), candidate: safari))
        XCTAssertNil(LauncherFuzzyMatcher.match(query: LauncherFuzzyQuery("xyz"), candidate: safari))
        XCTAssertNil(LauncherFuzzyMatcher.match(query: LauncherFuzzyQuery("iras"), candidate: safari))
        XCTAssertNil(LauncherFuzzyMatcher.scoreOnly(query: LauncherFuzzyQuery("xyz"), candidate: safari))
    }

    func testEmptyQueryMatchesWithEmptyRanges() {
        let empty = LauncherFuzzyQuery("")
        let candidate = FoldedText("Safari")
        let match = LauncherFuzzyMatcher.match(query: empty, candidate: candidate)
        XCTAssertEqual(match, LauncherFuzzyMatch(score: 0, matchedUTF16Ranges: []))
        XCTAssertEqual(LauncherFuzzyMatcher.scoreOnly(query: empty, candidate: candidate), 0)
    }

    func testQueriesLongerThan64BytesAndWideWindowsNeverTrap() {
        // 80-byte query exceeding the 64-byte InlineArray stack cap.
        let longQueryText = String(repeating: "abcd", count: 20) // 80 bytes
        let candidateText = "zz_" + longQueryText + "_tail"
        let query = LauncherFuzzyQuery(longQueryText)
        let candidate = FoldedText(candidateText)

        let match = LauncherFuzzyMatcher.match(query: query, candidate: candidate)
        let scoreOnly = LauncherFuzzyMatcher.scoreOnly(query: query, candidate: candidate)

        XCTAssertNotNil(match)
        XCTAssertEqual(match?.score, scoreOnly)
        XCTAssertEqual(match?.matchedUTF16Ranges, [NSRange(location: 3, length: 80)])

        // Non-matching 80-byte query.
        let missingQuery = LauncherFuzzyQuery(longQueryText + "!")
        XCTAssertNil(LauncherFuzzyMatcher.match(query: missingQuery, candidate: candidate))
        XCTAssertNil(LauncherFuzzyMatcher.scoreOnly(query: missingQuery, candidate: candidate))

        // Short query spanning a >256-byte window inside a long candidate (exercises heap backtrack fallback).
        let wideCandidateText = "alpha_" + String(repeating: "x", count: 300) + "_omega"
        let wideQuery = LauncherFuzzyQuery("ao")
        let wideCandidate = FoldedText(wideCandidateText)
        let wideMatch = LauncherFuzzyMatcher.match(query: wideQuery, candidate: wideCandidate)
        let wideScore = LauncherFuzzyMatcher.scoreOnly(query: wideQuery, candidate: wideCandidate)

        XCTAssertNotNil(wideMatch)
        XCTAssertEqual(wideMatch?.score, wideScore)
        XCTAssertEqual(
            wideMatch?.matchedUTF16Ranges,
            [NSRange(location: 0, length: 1), NSRange(location: 307, length: 1)]
        )
    }

    func testExactStackCapBoundariesMatchAndAgreeWithScoreOnly() {
        // Exact query stack cap: 64 bytes (non-prefix so DP stack path runs)
        let query64Text = String(repeating: "abcd", count: 16) // 64 bytes
        XCTAssertEqual(query64Text.utf8.count, 64)
        let candidateFor64 = FoldedText("zz_" + query64Text + "_tail")
        let query64 = LauncherFuzzyQuery(query64Text)
        let match64 = LauncherFuzzyMatcher.match(query: query64, candidate: candidateFor64)
        XCTAssertNotNil(match64)
        XCTAssertEqual(match64?.score, LauncherFuzzyMatcher.scoreOnly(query: query64, candidate: candidateFor64))
        XCTAssertEqual(match64?.matchedUTF16Ranges, [NSRange(location: 3, length: 64)])

        // Exact window stack cap: 256 bytes ("p" + 254 "x" + "q", offset inside candidate)
        let window256Candidate = FoldedText("zz_p" + String(repeating: "x", count: 254) + "q_yy")
        let pqQuery = LauncherFuzzyQuery("pq")
        let match256 = LauncherFuzzyMatcher.match(query: pqQuery, candidate: window256Candidate)
        XCTAssertNotNil(match256)
        XCTAssertEqual(match256?.score, LauncherFuzzyMatcher.scoreOnly(query: pqQuery, candidate: window256Candidate))
        XCTAssertEqual(
            match256?.matchedUTF16Ranges,
            [NSRange(location: 3, length: 1), NSRange(location: 258, length: 1)]
        )

        // Exact simultaneous cap: query.count == 64 and window.count == 256
        let bothCapCandidate = FoldedText(
            "zz_" + String(query64Text.prefix(32)) + String(repeating: "x", count: 192) + String(query64Text.suffix(32)) + "_yy"
        )
        let bothMatch = LauncherFuzzyMatcher.match(query: query64, candidate: bothCapCandidate)
        XCTAssertNotNil(bothMatch)
        XCTAssertEqual(bothMatch?.score, LauncherFuzzyMatcher.scoreOnly(query: query64, candidate: bothCapCandidate))
        XCTAssertEqual(
            bothMatch?.matchedUTF16Ranges,
            [NSRange(location: 3, length: 32), NSRange(location: 227, length: 32)]
        )

        // One byte past each cap (query == 65, window == 257) exercises heap fallback cleanly
        let query65 = LauncherFuzzyQuery(query64Text + "z")
        let candidateFor65 = FoldedText("yy_" + query64Text + "z_end")
        let match65 = LauncherFuzzyMatcher.match(query: query65, candidate: candidateFor65)
        XCTAssertEqual(match65?.score, LauncherFuzzyMatcher.scoreOnly(query: query65, candidate: candidateFor65))
        XCTAssertEqual(match65?.matchedUTF16Ranges, [NSRange(location: 3, length: 65)])

        let window257Candidate = FoldedText("zz_p" + String(repeating: "x", count: 255) + "q_yy")
        let match257 = LauncherFuzzyMatcher.match(query: pqQuery, candidate: window257Candidate)
        XCTAssertEqual(match257?.score, LauncherFuzzyMatcher.scoreOnly(query: pqQuery, candidate: window257Candidate))
        XCTAssertEqual(
            match257?.matchedUTF16Ranges,
            [NSRange(location: 3, length: 1), NSRange(location: 259, length: 1)]
        )
    }

    func testMatchAndScoreOnlyAlwaysAgree() {
        let candidates = [
            "Safari",
            "System Settings",
            "ActivityMonitor",
            "Käyttöjärjestelmä",
            "A\u{0308}a\u{0308}ni",
            "foobar",
            "a_abc",
            "Visual Studio Code",
            "😀 😃 🚀"
        ].map(FoldedText.init)

        let queries = [
            "", "s", "saf", "ss", "am", "kay", "aa", "bar", "abc", "vsc", "🚀", "😃", "zzz"
        ].map(LauncherFuzzyQuery.init)

        for query in queries {
            for candidate in candidates {
                let full = LauncherFuzzyMatcher.match(query: query, candidate: candidate)
                let fast = LauncherFuzzyMatcher.scoreOnly(query: query, candidate: candidate)
                XCTAssertEqual(full?.score, fast, "Score mismatch for candidate \(candidate.original)")
            }
        }
    }
}
