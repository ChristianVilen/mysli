import Foundation

/// Pre-folded fuzzy query with a 64-bit ASCII presence bitmask for fast prefiltering.
struct LauncherFuzzyQuery: Equatable, Sendable {
    let bytes: [UInt8]
    let bitmask: UInt64

    var count: Int { bytes.count }
    var isEmpty: Bool { bytes.isEmpty }

    init(_ rawQuery: String) {
        self.init(folded: LauncherTextFolding.fold(rawQuery))
    }

    init(folded: FoldedText) {
        self.bytes = folded.bytes
        self.bitmask = folded.bitmask
    }
}

/// Fuzzy match score and merged UTF-16 highlight ranges in the candidate's original string.
struct LauncherFuzzyMatch: Equatable, Sendable {
    let score: Int
    let matchedUTF16Ranges: [NSRange]
}

/// Pure Swift 6.2 zero-allocation hot-path fuzzy matcher using `Span<UInt8>` and `InlineArray`.
enum LauncherFuzzyMatcher {
    private static let stackQueryCap = 64
    private static let stackWindowCap = 256
    private static let negInf: Int32 = Int32.min / 4

    // Scoring weights (tuned for launcher ranking: exact > prefix > word boundary > camelCase > contiguous > scattered).
    private static let baseMatch: Int32 = 16
    private static let exactMatchBonus: Int32 = 32
    private static let prefixMatchBonus: Int32 = 16
    private static let startOfStringBonus: Int32 = 36
    private static let wordBoundaryBonus: Int32 = 28
    private static let camelCaseBonus: Int32 = 24
    private static let consecutiveBonus: Int32 = 20
    private static let gapStartPenalty: Int32 = 3
    private static let gapExtensionPenalty: Int32 = 1
    private static let maxLeadingGapPenalty: Int32 = 12

    /// Matches `query` against `candidate`, returning score and merged UTF-16 highlight ranges, or `nil`.
    static func match(query: LauncherFuzzyQuery, candidate: FoldedText) -> LauncherFuzzyMatch? {
        if query.isEmpty {
            return LauncherFuzzyMatch(score: 0, matchedUTF16Ranges: [])
        }
        guard query.bytes.count <= candidate.bytes.count else { return nil }
        guard (candidate.bitmask & query.bitmask) == query.bitmask else { return nil }

        let querySpan = query.bytes.span
        let candidateSpan = candidate.bytes.span
        let boundarySpan = candidate.boundaryKinds.span

        if isExactPrefix(query: querySpan, candidate: candidateSpan) {
            let score = prefixScore(query: querySpan, candidate: candidateSpan, boundaries: boundarySpan)
            let ranges = mergeUTF16Ranges(
                candidate: candidate,
                prefixByteCount: querySpan.count
            )
            return LauncherFuzzyMatch(score: Int(score), matchedUTF16Ranges: ranges)
        }

        guard let window = findMatchWindow(query: querySpan, candidate: candidateSpan) else {
            return nil
        }

        if querySpan.count <= stackQueryCap && window.count <= stackWindowCap {
            return matchStack(
                query: querySpan,
                candidate: candidateSpan,
                boundaries: boundarySpan,
                window: window,
                foldedCandidate: candidate
            )
        }

        return matchHeapFallback(
            query: querySpan,
            candidate: candidateSpan,
            boundaries: boundarySpan,
            window: window,
            foldedCandidate: candidate
        )
    }

    /// Computes only the fuzzy match score without allocating highlight ranges.
    static func scoreOnly(query: LauncherFuzzyQuery, candidate: FoldedText) -> Int? {
        if query.isEmpty {
            return 0
        }
        guard query.bytes.count <= candidate.bytes.count else { return nil }
        guard (candidate.bitmask & query.bitmask) == query.bitmask else { return nil }

        let querySpan = query.bytes.span
        let candidateSpan = candidate.bytes.span
        let boundarySpan = candidate.boundaryKinds.span

        if isExactPrefix(query: querySpan, candidate: candidateSpan) {
            return Int(prefixScore(query: querySpan, candidate: candidateSpan, boundaries: boundarySpan))
        }

        guard let window = findMatchWindow(query: querySpan, candidate: candidateSpan) else {
            return nil
        }

        if querySpan.count <= stackQueryCap {
            return scoreStack(
                query: querySpan,
                candidate: candidateSpan,
                boundaries: boundarySpan,
                window: window
            )
        }

        return scoreHeapFallback(
            query: querySpan,
            candidate: candidateSpan,
            boundaries: boundarySpan,
            window: window
        )
    }

    // MARK: - Scoring helpers

    @inline(__always)
    private static func isContinuationByte(_ byte: UInt8) -> Bool {
        (byte & 0xC0) == 0x80
    }

    @inline(__always)
    private static func boundaryBonus(for kind: UInt8) -> Int32 {
        switch kind {
        case LauncherTextFolding.BoundaryKind.startOfString:
            return startOfStringBonus
        case LauncherTextFolding.BoundaryKind.afterSeparator:
            return wordBoundaryBonus
        case LauncherTextFolding.BoundaryKind.camelCase:
            return camelCaseBonus
        default:
            return 0
        }
    }

    @inline(__always)
    private static func lengthPenalty(candidateLength: Int, queryLength: Int) -> Int32 {
        let extra = max(0, candidateLength - queryLength)
        if extra <= 40 {
            return Int32(extra)
        }
        return Int32(40 + (extra - 40) / 4)
    }

    @inline(__always)
    private static func isExactPrefix(query: Span<UInt8>, candidate: Span<UInt8>) -> Bool {
        let m = query.count
        guard m <= candidate.count else { return false }
        for i in 0..<m {
            if query[i] != candidate[i] {
                return false
            }
        }
        // Avoid matching only part of a multi-byte UTF-8 sequence in candidate.
        if m < candidate.count && isContinuationByte(candidate[m]) {
            return false
        }
        return true
    }

    private static func prefixScore(
        query: Span<UInt8>,
        candidate: Span<UInt8>,
        boundaries: Span<UInt8>
    ) -> Int32 {
        let m = query.count
        let n = candidate.count
        var score: Int32 = 0
        for i in 0..<m {
            if isContinuationByte(query[i]) {
                continue
            }
            if i == 0 {
                score += baseMatch + boundaryBonus(for: boundaries[0])
            } else {
                let b = boundaryBonus(for: boundaries[i])
                score += baseMatch + max(consecutiveBonus, b)
            }
        }
        score += prefixMatchBonus
        if m == n {
            score += exactMatchBonus
        }
        score -= lengthPenalty(candidateLength: n, queryLength: m)
        return score
    }

    // MARK: - Subsequence window pre-scan

    private struct MatchWindow {
        let start: Int
        let end: Int // inclusive
        var count: Int { end - start + 1 }
    }

    /// Returns the number of UTF-8 bytes in the scalar starting at `index` (clamped to span bounds).
    @inline(__always)
    private static func utf8ScalarLength(in span: Span<UInt8>, at index: Int) -> Int {
        let b = span[index]
        if b < 0x80 { return 1 }
        var len = 1
        while index + len < span.count && isContinuationByte(span[index + len]) {
            len += 1
        }
        return len
    }

    /// Verifies `query` is a valid UTF-8-aligned subsequence of `candidate` and tightens the DP window.
    private static func findMatchWindow(query: Span<UInt8>, candidate: Span<UInt8>) -> MatchWindow? {
        let m = query.count
        let n = candidate.count

        // Forward scan: locate earliest start of query[0] and verify full subsequence.
        var qi = 0
        var cj = 0
        var firstMatch = -1

        while qi < m && cj < n {
            let seqLen = utf8ScalarLength(in: query, at: qi)
            if cj + seqLen > n {
                return nil
            }
            var matched = true
            for k in 0..<seqLen {
                if query[qi + k] != candidate[cj + k] {
                    matched = false
                    break
                }
            }
            if matched {
                if firstMatch == -1 {
                    firstMatch = cj
                }
                qi += seqLen
                cj += seqLen
            } else {
                cj += 1
            }
        }
        guard qi == m, firstMatch >= 0 else { return nil }

        // Backward scan from end of candidate to tighten the upper bound of the active window.
        let lastScalarLen: Int = {
            var k = m - 1
            while k > 0 && isContinuationByte(query[k]) {
                k -= 1
            }
            return m - k
        }()
        let lastScalarStart = m - lastScalarLen
        var lastMatch = n - 1
        var j = n - lastScalarLen
        while j >= firstMatch {
            var ok = true
            for k in 0..<lastScalarLen {
                if query[lastScalarStart + k] != candidate[j + k] {
                    ok = false
                    break
                }
            }
            if ok {
                lastMatch = j + lastScalarLen - 1
                break
            }
            j -= 1
        }

        return MatchWindow(start: firstMatch, end: lastMatch)
    }

    // MARK: - Zero-allocation stack DP (query <= 64 bytes)

    private static func scoreStack(
        query: Span<UInt8>,
        candidate: Span<UInt8>,
        boundaries: Span<UInt8>,
        window: MatchWindow
    ) -> Int? {
        let m = query.count
        let n = candidate.count
        let w = window.count

        var mRow = InlineArray<64, Int32>(repeating: negInf)
        var dRow = InlineArray<64, Int32>(repeating: negInf)
        var bestFinal: Int32 = negInf

        for offset in 0..<w {
            let j = window.start + offset
            let cByte = candidate[j]
            let bBonus = boundaryBonus(for: boundaries[j])
            let maxI = min(offset, m - 1)
            let remaining = w - 1 - offset
            let minI = max(0, m - 1 - remaining)

            var i = maxI
            while i >= minI {
                let qByte = query[i]
                var newM = negInf
                if qByte == cByte {
                    if i == 0 {
                        let leadingGap = Int32(min(j, Int(maxLeadingGapPenalty)))
                        newM = baseMatch + bBonus - leadingGap
                    } else if isContinuationByte(qByte) {
                        let prevM = mRow[i - 1]
                        if prevM != negInf {
                            newM = prevM
                        }
                    } else {
                        let prevM = mRow[i - 1]
                        let prevD = dRow[i - 1]
                        let diagScore = (prevM == negInf)
                            ? negInf
                            : prevM + baseMatch + max(consecutiveBonus, bBonus)
                        let gapScore = (prevD == negInf)
                            ? negInf
                            : prevD + baseMatch + bBonus - gapStartPenalty
                        newM = max(diagScore, gapScore)
                    }
                }

                let prevD = dRow[i]
                let decayedPrevD = (prevD == negInf) ? negInf : prevD - gapExtensionPenalty
                let newD = (newM != negInf && newM >= decayedPrevD) ? newM : decayedPrevD

                mRow[i] = newM
                dRow[i] = newD

                if i == m - 1 && newM != negInf && newM > bestFinal {
                    bestFinal = newM
                }
                i -= 1
            }
        }

        guard bestFinal != negInf else { return nil }
        return Int(bestFinal - lengthPenalty(candidateLength: n, queryLength: m))
    }

    private static func matchStack(
        query: Span<UInt8>,
        candidate: Span<UInt8>,
        boundaries: Span<UInt8>,
        window: MatchWindow,
        foldedCandidate: FoldedText
    ) -> LauncherFuzzyMatch? {
        let m = query.count
        let n = candidate.count
        let w = window.count

        var mRow = InlineArray<64, Int32>(repeating: negInf)
        var dRow = InlineArray<64, Int32>(repeating: negInf)
        var diagBits = InlineArray<256, UInt64>(repeating: 0)
        var matchWinsDBits = InlineArray<256, UInt64>(repeating: 0)

        var bestFinal: Int32 = negInf
        var bestEndOffset = -1

        for offset in 0..<w {
            let j = window.start + offset
            let cByte = candidate[j]
            let bBonus = boundaryBonus(for: boundaries[j])
            let maxI = min(offset, m - 1)
            let remaining = w - 1 - offset
            let minI = max(0, m - 1 - remaining)

            var colDiag: UInt64 = 0
            var colMatchWinsD: UInt64 = 0

            var i = maxI
            while i >= minI {
                let qByte = query[i]
                var newM = negInf
                var fromDiag = false
                if qByte == cByte {
                    if i == 0 {
                        let leadingGap = Int32(min(j, Int(maxLeadingGapPenalty)))
                        newM = baseMatch + bBonus - leadingGap
                    } else if isContinuationByte(qByte) {
                        let prevM = mRow[i - 1]
                        if prevM != negInf {
                            newM = prevM
                            fromDiag = true
                        }
                    } else {
                        let prevM = mRow[i - 1]
                        let prevD = dRow[i - 1]
                        let diagScore = (prevM == negInf)
                            ? negInf
                            : prevM + baseMatch + max(consecutiveBonus, bBonus)
                        let gapScore = (prevD == negInf)
                            ? negInf
                            : prevD + baseMatch + bBonus - gapStartPenalty
                        if diagScore != negInf && diagScore >= gapScore {
                            newM = diagScore
                            fromDiag = true
                        } else if gapScore != negInf {
                            newM = gapScore
                        }
                    }
                }

                let prevD = dRow[i]
                let decayedPrevD = (prevD == negInf) ? negInf : prevD - gapExtensionPenalty
                let newD: Int32
                if newM != negInf && newM >= decayedPrevD {
                    newD = newM
                    colMatchWinsD |= UInt64(1) << UInt64(i)
                } else {
                    newD = decayedPrevD
                }

                if fromDiag {
                    colDiag |= UInt64(1) << UInt64(i)
                }

                mRow[i] = newM
                dRow[i] = newD

                if i == m - 1 && newM != negInf && newM > bestFinal {
                    bestFinal = newM
                    bestEndOffset = offset
                }
                i -= 1
            }

            diagBits[offset] = colDiag
            matchWinsDBits[offset] = colMatchWinsD
        }

        guard bestFinal != negInf, bestEndOffset >= 0 else { return nil }

        // Backtrack matched byte indices into a stack InlineArray.
        var matchedByteIndices = InlineArray<64, Int>(repeating: 0)
        var bi = m - 1
        var bo = bestEndOffset
        while true {
            matchedByteIndices[bi] = window.start + bo
            if bi == 0 { break }
            let bit = UInt64(1) << UInt64(bi)
            let fromDiag = (diagBits[bo] & bit) != 0
            bi -= 1
            bo -= 1
            if !fromDiag {
                let prevBit = UInt64(1) << UInt64(bi)
                while bo > 0 && (matchWinsDBits[bo] & prevBit) == 0 {
                    bo -= 1
                }
            }
        }

        let ranges = mergeUTF16Ranges(
            candidate: foldedCandidate,
            matchedByteIndices: matchedByteIndices,
            count: m
        )
        let finalScore = Int(bestFinal - lengthPenalty(candidateLength: n, queryLength: m))
        return LauncherFuzzyMatch(score: finalScore, matchedUTF16Ranges: ranges)
    }

    // MARK: - Heap fallback (queries > 64 bytes or backtrack windows > 256 bytes)

    private static func scoreHeapFallback(
        query: Span<UInt8>,
        candidate: Span<UInt8>,
        boundaries: Span<UInt8>,
        window: MatchWindow
    ) -> Int? {
        let m = query.count
        let n = candidate.count
        let w = window.count

        var mRow = [Int32](repeating: negInf, count: m)
        var dRow = [Int32](repeating: negInf, count: m)
        var bestFinal: Int32 = negInf

        for offset in 0..<w {
            let j = window.start + offset
            let cByte = candidate[j]
            let bBonus = boundaryBonus(for: boundaries[j])
            let maxI = min(offset, m - 1)
            let remaining = w - 1 - offset
            let minI = max(0, m - 1 - remaining)

            var i = maxI
            while i >= minI {
                let qByte = query[i]
                var newM = negInf
                if qByte == cByte {
                    if i == 0 {
                        let leadingGap = Int32(min(j, Int(maxLeadingGapPenalty)))
                        newM = baseMatch + bBonus - leadingGap
                    } else if isContinuationByte(qByte) {
                        let prevM = mRow[i - 1]
                        if prevM != negInf {
                            newM = prevM
                        }
                    } else {
                        let prevM = mRow[i - 1]
                        let prevD = dRow[i - 1]
                        let diagScore = (prevM == negInf)
                            ? negInf
                            : prevM + baseMatch + max(consecutiveBonus, bBonus)
                        let gapScore = (prevD == negInf)
                            ? negInf
                            : prevD + baseMatch + bBonus - gapStartPenalty
                        newM = max(diagScore, gapScore)
                    }
                }

                let prevD = dRow[i]
                let decayedPrevD = (prevD == negInf) ? negInf : prevD - gapExtensionPenalty
                let newD = (newM != negInf && newM >= decayedPrevD) ? newM : decayedPrevD

                mRow[i] = newM
                dRow[i] = newD

                if i == m - 1 && newM != negInf && newM > bestFinal {
                    bestFinal = newM
                }
                i -= 1
            }
        }

        guard bestFinal != negInf else { return nil }
        return Int(bestFinal - lengthPenalty(candidateLength: n, queryLength: m))
    }

    private static func matchHeapFallback(
        query: Span<UInt8>,
        candidate: Span<UInt8>,
        boundaries: Span<UInt8>,
        window: MatchWindow,
        foldedCandidate: FoldedText
    ) -> LauncherFuzzyMatch? {
        let m = query.count
        let n = candidate.count
        let w = window.count

        // Bit 0: M[i, offset] came from diag; Bit 1: D[i, offset] came from M[i, offset].
        let diagFlag: UInt8 = 1 << 0
        let matchWinsDFlag: UInt8 = 1 << 1

        var mRow = [Int32](repeating: negInf, count: m)
        var dRow = [Int32](repeating: negInf, count: m)
        var trace = [UInt8](repeating: 0, count: w * m)

        var bestFinal: Int32 = negInf
        var bestEndOffset = -1

        for offset in 0..<w {
            let j = window.start + offset
            let cByte = candidate[j]
            let bBonus = boundaryBonus(for: boundaries[j])
            let maxI = min(offset, m - 1)
            let remaining = w - 1 - offset
            let minI = max(0, m - 1 - remaining)
            let rowBase = offset * m

            var i = maxI
            while i >= minI {
                let qByte = query[i]
                var newM = negInf
                var flags: UInt8 = 0
                if qByte == cByte {
                    if i == 0 {
                        let leadingGap = Int32(min(j, Int(maxLeadingGapPenalty)))
                        newM = baseMatch + bBonus - leadingGap
                    } else if isContinuationByte(qByte) {
                        let prevM = mRow[i - 1]
                        if prevM != negInf {
                            newM = prevM
                            flags |= diagFlag
                        }
                    } else {
                        let prevM = mRow[i - 1]
                        let prevD = dRow[i - 1]
                        let diagScore = (prevM == negInf)
                            ? negInf
                            : prevM + baseMatch + max(consecutiveBonus, bBonus)
                        let gapScore = (prevD == negInf)
                            ? negInf
                            : prevD + baseMatch + bBonus - gapStartPenalty
                        if diagScore != negInf && diagScore >= gapScore {
                            newM = diagScore
                            flags |= diagFlag
                        } else if gapScore != negInf {
                            newM = gapScore
                        }
                    }
                }

                let prevD = dRow[i]
                let decayedPrevD = (prevD == negInf) ? negInf : prevD - gapExtensionPenalty
                let newD: Int32
                if newM != negInf && newM >= decayedPrevD {
                    newD = newM
                    flags |= matchWinsDFlag
                } else {
                    newD = decayedPrevD
                }

                trace[rowBase + i] = flags
                mRow[i] = newM
                dRow[i] = newD

                if i == m - 1 && newM != negInf && newM > bestFinal {
                    bestFinal = newM
                    bestEndOffset = offset
                }
                i -= 1
            }
        }

        guard bestFinal != negInf, bestEndOffset >= 0 else { return nil }

        var matchedByteIndices = [Int](repeating: 0, count: m)
        var bi = m - 1
        var bo = bestEndOffset
        while true {
            matchedByteIndices[bi] = window.start + bo
            if bi == 0 { break }
            let fromDiag = (trace[bo * m + bi] & diagFlag) != 0
            bi -= 1
            bo -= 1
            if !fromDiag {
                while bo > 0 && (trace[bo * m + bi] & matchWinsDFlag) == 0 {
                    bo -= 1
                }
            }
        }

        let ranges = mergeUTF16Ranges(candidate: foldedCandidate, matchedByteIndices: matchedByteIndices)
        let finalScore = Int(bestFinal - lengthPenalty(candidateLength: n, queryLength: m))
        return LauncherFuzzyMatch(score: finalScore, matchedUTF16Ranges: ranges)
    }

    // MARK: - UTF-16 range merging

    private static func mergeUTF16Ranges(
        candidate: FoldedText,
        prefixByteCount: Int
    ) -> [NSRange] {
        guard prefixByteCount > 0 else { return [] }
        let start = candidate.originalUTF16Indices[0]
        let end = candidate.originalUTF16EndIndices[prefixByteCount - 1]
        return [NSRange(location: start, length: max(0, end - start))]
    }

    private static func mergeUTF16Ranges(
        candidate: FoldedText,
        matchedByteIndices: InlineArray<64, Int>,
        count: Int
    ) -> [NSRange] {
        guard count > 0 else { return [] }
        var ranges: [NSRange] = []
        ranges.reserveCapacity(min(count, 8))
        let starts = candidate.originalUTF16Indices
        let ends = candidate.originalUTF16EndIndices

        for idx in 0..<count {
            let byteIndex = matchedByteIndices[idx]
            let s = starts[byteIndex]
            let e = ends[byteIndex]
            if let lastIndex = ranges.indices.last {
                let lastEnd = ranges[lastIndex].location + ranges[lastIndex].length
                if s <= lastEnd {
                    ranges[lastIndex].length = max(lastEnd, e) - ranges[lastIndex].location
                    continue
                }
            }
            ranges.append(NSRange(location: s, length: max(0, e - s)))
        }
        return ranges
    }

    private static func mergeUTF16Ranges(
        candidate: FoldedText,
        matchedByteIndices: [Int]
    ) -> [NSRange] {
        guard !matchedByteIndices.isEmpty else { return [] }
        var ranges: [NSRange] = []
        ranges.reserveCapacity(min(matchedByteIndices.count, 16))
        let starts = candidate.originalUTF16Indices
        let ends = candidate.originalUTF16EndIndices

        for byteIndex in matchedByteIndices {
            let s = starts[byteIndex]
            let e = ends[byteIndex]
            if let lastIndex = ranges.indices.last {
                let lastEnd = ranges[lastIndex].location + ranges[lastIndex].length
                if s <= lastEnd {
                    ranges[lastIndex].length = max(lastEnd, e) - ranges[lastIndex].location
                    continue
                }
            }
            ranges.append(NSRange(location: s, length: max(0, e - s)))
        }
        return ranges
    }
}
