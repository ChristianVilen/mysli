import Foundation

/// Pre-folded fuzzy query with a 64-bit ASCII presence bitmask for fast prefiltering.
struct LauncherFuzzyQuery: Equatable, Sendable {
    struct Tokenized: Equatable, Sendable {
        let fullQuery: LauncherFuzzyQuery
        let tokenQueries: [LauncherFuzzyQuery]
        let requiredMask: UInt64
    }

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

    /// Splits a trimmed query into a whitespace-normalized full query, per-word token queries (when `2...maxTokens`),
    /// and the combined ASCII bitmask required for a candidate to match.
    static func tokenized(_ trimmedText: String, maxTokens: Int = 6) -> Tokenized {
        let rawTokens = trimmedText.split(whereSeparator: \.isWhitespace)
        let normalized = rawTokens.count <= 1 ? trimmedText : rawTokens.joined(separator: " ")
        let fullQuery = LauncherFuzzyQuery(normalized)
        let tokenQueries: [LauncherFuzzyQuery] = if rawTokens.count >= 2 && rawTokens.count <= maxTokens {
            rawTokens.map { LauncherFuzzyQuery(String($0)) }.filter { !$0.isEmpty }
        } else {
            []
        }
        let requiredMask: UInt64 = if tokenQueries.count >= 2 {
            tokenQueries.reduce(UInt64(0)) { $0 | $1.bitmask }
        } else {
            fullQuery.bitmask
        }
        return Tokenized(fullQuery: fullQuery, tokenQueries: tokenQueries, requiredMask: requiredMask)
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
            let start = candidate.originalUTF16Indices[0]
            let end = candidate.originalUTF16EndIndices[querySpan.count - 1]
            let ranges = [NSRange(location: start, length: max(0, end - start))]
            return LauncherFuzzyMatch(score: Int(score), matchedUTF16Ranges: ranges)
        }

        guard let window = findMatchWindow(query: querySpan, candidate: candidateSpan) else {
            return nil
        }

        if querySpan.count <= stackQueryCap && window.count <= stackWindowCap {
            var mRow = InlineArray<64, Int32>(repeating: negInf)
            var dRow = InlineArray<64, Int32>(repeating: negInf)
            var mSpan = mRow.mutableSpan
            var dSpan = dRow.mutableSpan
            var trace = StackBitTrace()
            guard let result = runDP(
                query: querySpan,
                candidate: candidateSpan,
                boundaries: boundarySpan,
                window: window,
                mRow: &mSpan,
                dRow: &dSpan,
                trace: &trace
            ) else {
                return nil
            }
            var matchedIndices = InlineArray<64, Int>(repeating: 0)
            var indicesSpan = matchedIndices.mutableSpan
            backtrack(
                trace: trace,
                windowStart: window.start,
                queryCount: querySpan.count,
                endOffset: result.endOffset,
                into: &indicesSpan
            )
            let ranges = mergeUTF16Ranges(
                candidate: candidate,
                matchedByteIndices: matchedIndices.span.extracting(0..<querySpan.count)
            )
            return LauncherFuzzyMatch(score: Int(result.score), matchedUTF16Ranges: ranges)
        }

        var mRow = [Int32](repeating: negInf, count: querySpan.count)
        var dRow = [Int32](repeating: negInf, count: querySpan.count)
        var mSpan = mRow.mutableSpan
        var dSpan = dRow.mutableSpan
        var trace = HeapByteTrace(windowCount: window.count, queryCount: querySpan.count)
        guard let result = runDP(
            query: querySpan,
            candidate: candidateSpan,
            boundaries: boundarySpan,
            window: window,
            mRow: &mSpan,
            dRow: &dSpan,
            trace: &trace
        ) else {
            return nil
        }
        var matchedIndices = [Int](repeating: 0, count: querySpan.count)
        var indicesSpan = matchedIndices.mutableSpan
        backtrack(
            trace: trace,
            windowStart: window.start,
            queryCount: querySpan.count,
            endOffset: result.endOffset,
            into: &indicesSpan
        )
        let ranges = mergeUTF16Ranges(candidate: candidate, matchedByteIndices: matchedIndices.span)
        return LauncherFuzzyMatch(score: Int(result.score), matchedUTF16Ranges: ranges)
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

        var noTrace = NoTrace()
        if querySpan.count <= stackQueryCap {
            var mRow = InlineArray<64, Int32>(repeating: negInf)
            var dRow = InlineArray<64, Int32>(repeating: negInf)
            var mSpan = mRow.mutableSpan
            var dSpan = dRow.mutableSpan
            return runDP(
                query: querySpan,
                candidate: candidateSpan,
                boundaries: boundarySpan,
                window: window,
                mRow: &mSpan,
                dRow: &dSpan,
                trace: &noTrace
            ).map { Int($0.score) }
        }

        var mRow = [Int32](repeating: negInf, count: querySpan.count)
        var dRow = [Int32](repeating: negInf, count: querySpan.count)
        var mSpan = mRow.mutableSpan
        var dSpan = dRow.mutableSpan
        return runDP(
            query: querySpan,
            candidate: candidateSpan,
            boundaries: boundarySpan,
            window: window,
            mRow: &mSpan,
            dRow: &dSpan,
            trace: &noTrace
        ).map { Int($0.score) }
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

    // MARK: - Unified DP Kernel & Backtrack Traces

    private protocol DPTrace {
        mutating func beginColumn(_ offset: Int)
        mutating func recordDiag(row i: Int)
        mutating func recordMatchWinsD(row i: Int)
        mutating func endColumn(_ offset: Int)
        func cameFromDiag(offset: Int, row i: Int) -> Bool
        func matchWonD(offset: Int, row i: Int) -> Bool
    }

    private struct NoTrace: DPTrace {
        @inline(__always) mutating func beginColumn(_ offset: Int) {}
        @inline(__always) mutating func recordDiag(row i: Int) {}
        @inline(__always) mutating func recordMatchWinsD(row i: Int) {}
        @inline(__always) mutating func endColumn(_ offset: Int) {}
        @inline(__always) func cameFromDiag(offset: Int, row i: Int) -> Bool { false }
        @inline(__always) func matchWonD(offset: Int, row i: Int) -> Bool { false }
    }

    private struct StackBitTrace: DPTrace {
        private var diagBits = InlineArray<256, UInt64>(repeating: 0)
        private var matchWinsDBits = InlineArray<256, UInt64>(repeating: 0)
        private var colDiag: UInt64 = 0
        private var colMatchWinsD: UInt64 = 0

        @inline(__always) mutating func beginColumn(_ offset: Int) {
            colDiag = 0
            colMatchWinsD = 0
        }

        @inline(__always) mutating func recordDiag(row i: Int) {
            colDiag |= UInt64(1) << UInt64(i)
        }

        @inline(__always) mutating func recordMatchWinsD(row i: Int) {
            colMatchWinsD |= UInt64(1) << UInt64(i)
        }

        @inline(__always) mutating func endColumn(_ offset: Int) {
            diagBits[offset] = colDiag
            matchWinsDBits[offset] = colMatchWinsD
        }

        @inline(__always) func cameFromDiag(offset: Int, row i: Int) -> Bool {
            (diagBits[offset] & (UInt64(1) << UInt64(i))) != 0
        }

        @inline(__always) func matchWonD(offset: Int, row i: Int) -> Bool {
            (matchWinsDBits[offset] & (UInt64(1) << UInt64(i))) != 0
        }
    }

    private struct HeapByteTrace: DPTrace {
        private static let diagFlag: UInt8 = 1 << 0
        private static let matchWinsDFlag: UInt8 = 1 << 1

        private let rowStride: Int
        private var flags: [UInt8]
        private var rowBase = 0

        init(windowCount: Int, queryCount: Int) {
            self.rowStride = queryCount
            self.flags = [UInt8](repeating: 0, count: windowCount * queryCount)
        }

        @inline(__always) mutating func beginColumn(_ offset: Int) {
            rowBase = offset * rowStride
        }

        @inline(__always) mutating func recordDiag(row i: Int) {
            flags[rowBase + i] |= Self.diagFlag
        }

        @inline(__always) mutating func recordMatchWinsD(row i: Int) {
            flags[rowBase + i] |= Self.matchWinsDFlag
        }

        @inline(__always) mutating func endColumn(_ offset: Int) {}

        @inline(__always) func cameFromDiag(offset: Int, row i: Int) -> Bool {
            (flags[offset * rowStride + i] & Self.diagFlag) != 0
        }

        @inline(__always) func matchWonD(offset: Int, row i: Int) -> Bool {
            (flags[offset * rowStride + i] & Self.matchWinsDFlag) != 0
        }
    }

    private struct DPResult {
        let score: Int32
        let endOffset: Int
    }

    @inline(__always)
    private static func runDP<T: DPTrace>(
        query: Span<UInt8>,
        candidate: Span<UInt8>,
        boundaries: Span<UInt8>,
        window: MatchWindow,
        mRow: inout MutableSpan<Int32>,
        dRow: inout MutableSpan<Int32>,
        trace: inout T
    ) -> DPResult? {
        let m = query.count
        let n = candidate.count
        let w = window.count

        var bestFinal: Int32 = negInf
        var bestEndOffset = -1

        for offset in 0..<w {
            let j = window.start + offset
            let cByte = candidate[j]
            let bBonus = boundaryBonus(for: boundaries[j])
            let maxI = min(offset, m - 1)
            let remaining = w - 1 - offset
            let minI = max(0, m - 1 - remaining)

            trace.beginColumn(offset)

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
                            trace.recordDiag(row: i)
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
                            trace.recordDiag(row: i)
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
                    trace.recordMatchWinsD(row: i)
                } else {
                    newD = decayedPrevD
                }

                mRow[i] = newM
                dRow[i] = newD

                if i == m - 1 && newM != negInf && newM > bestFinal {
                    bestFinal = newM
                    bestEndOffset = offset
                }
                i -= 1
            }

            trace.endColumn(offset)
        }

        guard bestFinal != negInf, bestEndOffset >= 0 else { return nil }
        return DPResult(
            score: bestFinal - lengthPenalty(candidateLength: n, queryLength: m),
            endOffset: bestEndOffset
        )
    }

    @inline(__always)
    private static func backtrack<T: DPTrace>(
        trace: T,
        windowStart: Int,
        queryCount m: Int,
        endOffset: Int,
        into matchedByteIndices: inout MutableSpan<Int>
    ) {
        var bi = m - 1
        var bo = endOffset
        while true {
            matchedByteIndices[bi] = windowStart + bo
            if bi == 0 { break }
            let fromDiag = trace.cameFromDiag(offset: bo, row: bi)
            bi -= 1
            bo -= 1
            if !fromDiag {
                while bo > 0 && !trace.matchWonD(offset: bo, row: bi) {
                    bo -= 1
                }
            }
        }
    }

    // MARK: - UTF-16 range merging

    private static func mergeUTF16Ranges(
        candidate: FoldedText,
        matchedByteIndices: Span<Int>
    ) -> [NSRange] {
        let count = matchedByteIndices.count
        guard count > 0 else { return [] }
        var ranges: [NSRange] = []
        ranges.reserveCapacity(min(count, 16))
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
}
