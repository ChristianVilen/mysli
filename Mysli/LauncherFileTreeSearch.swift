import Foundation

extension LauncherFileTree {
    private struct RankedNode {
        let index: Int32
        let score: Int
        let ranges: [NSRange]
        let modTime: Int64
        let rawLen: UInt16
        let matchedAllTokensInName: Bool

        func ranksBefore(_ other: RankedNode) -> Bool {
            if score != other.score { return score > other.score }
            if modTime != other.modTime { return modTime > other.modTime }
            if rawLen != other.rawLen { return rawLen < other.rawLen }
            return index < other.index
        }
    }

    private struct ExtensionMatcher {
        let patterns: [[UInt8]]
        let maxLen: Int

        init(_ extensions: Set<String>) {
            self.patterns = extensions.map { Array($0.lowercased().utf8) }
            self.maxLen = patterns.map(\.count).max() ?? 0
        }

        @inline(__always)
        func matches(rawArena: Span<UInt8>, start: Int, len: Int) -> Bool {
            guard maxLen > 0, len >= 2 else { return false }
            let end = start + len
            let minDot = max(start + 1, end - maxLen - 1)
            var dot = end - 1
            while dot >= minDot {
                if rawArena[dot] == 0x2E { break }
                dot -= 1
            }
            guard dot >= minDot, rawArena[dot] == 0x2E else { return false }
            let extStart = dot + 1
            let extLen = end - extStart
            guard extLen > 0, extLen <= maxLen else { return false }
            for pattern in patterns where pattern.count == extLen {
                var matched = true
                for j in 0..<extLen {
                    let raw = rawArena[extStart + j]
                    let lowered = (raw >= 0x41 && raw <= 0x5A) ? (raw &+ 32) : raw
                    if lowered != pattern[j] {
                        matched = false
                        break
                    }
                }
                if matched { return true }
            }
            return false
        }
    }

    private struct NodeFilter {
        let extensionMatcher: ExtensionMatcher?
        let matchFolders: Bool
        let hasKindFilter: Bool
        let dateStartSec: Int64?
        let dateEndSec: Int64?

        init(_ parsed: LauncherParsedFileQuery) {
            let matcher: ExtensionMatcher? = if let exts = parsed.kind?.extensions, !exts.isEmpty {
                ExtensionMatcher(exts)
            } else {
                nil
            }
            self.extensionMatcher = matcher
            self.matchFolders = parsed.kind?.matchFolders ?? false
            self.hasKindFilter = self.matchFolders || matcher != nil
            // Integer modTime m satisfies start <= m < end iff ceil(start) <= m < ceil(end).
            self.dateStartSec = parsed.modifiedRange.map { Int64(ceil($0.start.timeIntervalSince1970)) }
            self.dateEndSec = parsed.modifiedRange.map { Int64(ceil($0.end.timeIntervalSince1970)) }
        }

        @inline(__always)
        func matches(_ n: TreeNode, rawArena: Span<UInt8>) -> Bool {
            if let dateStartSec, let dateEndSec {
                guard n.hasModTime, n.modTime >= dateStartSec, n.modTime < dateEndSec else { return false }
            }
            if hasKindFilter {
                let folderOK = matchFolders && n.isDirectory && !n.isPackage
                // Packages (.pages, .numbers, .key, .rtfd) are directories on disk but match document extensions.
                let extOK = (!n.isDirectory || n.isPackage)
                    && (extensionMatcher?.matches(rawArena: rawArena, start: Int(n.rawOffset), len: Int(n.rawLen)) ?? false)
                guard folderOK || extOK else { return false }
            }
            return true
        }
    }

    private static let structuredOverlapBonus = 30

    func search(query: LauncherFileSearchQuery, limit: Int, homePaths: [String], nowSeconds: Int64) -> [LauncherFileMatch] {
        guard limit > 0, liveCount > 0 else { return [] }
        let literal = searchLiteralRanked(query: query.raw, limit: limit, homePaths: homePaths, nowSeconds: nowSeconds)
        let ranked: [RankedNode]
        if let parsed = query.parsed {
            let structured = searchStructuredRanked(parsed: parsed, limit: limit, nowSeconds: nowSeconds)
            ranked = mergeRanked(literal: literal, structured: structured, hasKeywords: !parsed.keywords.isEmpty, limit: limit)
        } else {
            ranked = literal
        }
        return ranked.map {
            LauncherFileMatch(file: metadata(for: $0.index, homePaths: homePaths), score: $0.score, matchedUTF16Ranges: $0.ranges)
        }
    }

    func recentFiles(frecencyPaths: [String], limit: Int, roots: [LauncherFileRoot], excluded: LauncherFileExclusionRules, homePaths: [String]) -> [LauncherFileMetadata] {
        guard limit > 0, liveCount > 0 else { return [] }
        var results: [LauncherFileMetadata] = [], seen: Set<Int32> = []
        for rawPath in frecencyPaths where results.count < limit {
            let expanded = (rawPath as NSString).expandingTildeInPath
            guard !excluded.isExcluded(expanded), let canonical = roots.lazy.compactMap({ $0.remap(expanded) }).first,
                  !excluded.isExcluded(canonical), let idx = lookupNode(atCanonicalPath: canonical), seen.insert(idx).inserted else { continue }
            results.append(metadata(for: idx, homePaths: homePaths))
        }
        guard results.count < limit else { return results }
        return results + collectTop(cap: limit - results.count) { idx, n in (!n.isDirectory && n.hasModTime && !seen.contains(idx)) ? 0 : nil }.map { metadata(for: $0.0, homePaths: homePaths) }
    }

    private func searchLiteralRanked(query rawQuery: String, limit: Int, homePaths: [String], nowSeconds: Int64) -> [RankedNode] {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, limit > 0, liveCount > 0 else { return [] }

        if trimmed.contains("/") || !trimmed.contains(where: \.isWhitespace) {
            return searchPathOrSingleToken(trimmed, limit: limit, homePaths: homePaths, nowSeconds: nowSeconds)
        }
        return searchTokenizedRanked(
            text: trimmed,
            limit: limit,
            nowSeconds: nowSeconds,
            allowAncestorOnly: false,
            filter: nil
        )
    }

    private func searchPathOrSingleToken(_ trimmed: String, limit: Int, homePaths: [String], nowSeconds: Int64) -> [RankedNode] {
        let cap = max(limit * 6, 300), arena = foldedArena.span
        let stripped = Self.stripHomePrefix(trimmed, homePaths: homePaths)
        guard !stripped.isEmpty else { return [] }
        let hasSlash = stripped.contains("/"), endsWithSlash = hasSlash && stripped.hasSuffix("/")
        let segments = (hasSlash ? stripped.split(separator: "/").map(String.init) : [stripped]).map(LauncherFuzzyQuery.init).filter { !$0.isEmpty }
        guard !segments.isEmpty else { return [] }
        let leafQuery: LauncherFuzzyQuery? = endsWithSlash ? nil : segments.last
        let parentQueries = endsWithSlash ? segments : Array(segments.dropLast()), parentMask = parentQueries.reduce(UInt64(0)) { $0 | $1.bitmask }
        let shortlist = collectTop(cap: cap) { idx, n in
            var coarse = 0
            if let leafQuery {
                guard Int(n.foldedLen) >= leafQuery.count, (n.bitmask & leafQuery.bitmask) == leafQuery.bitmask,
                      let lc = Self.coarseScore(query: leafQuery.bytes.span, arena: arena, start: Int(n.foldedOffset), len: Int(n.foldedLen)) else { return nil }
                coarse = lc
            }
            if parentMask != 0 {
                guard (ancestorBitmask(of: idx) & parentMask) == parentMask else { return nil }
                if leafQuery == nil, let lastParent = parentQueries.last {
                    guard let parentCoarse = ancestorCoarseScore(of: idx, query: lastParent, arena: arena) else { return nil }
                    coarse = parentCoarse
                }
            }
            return coarse
        }
        return refineRanked(shortlist, limit: limit, nowSeconds: nowSeconds) { idx in
            var parentScore = 0
            if !parentQueries.isEmpty {
                let pIdx = nodes[Int(idx)].parentIndex
                guard pIdx >= 0, !nodes[Int(pIdx)].isRoot else { return nil }
                let foldedParent = LauncherTextFolding.fold(path(of: pIdx, includeRoot: false))
                for pq in parentQueries {
                    guard let s = LauncherFuzzyMatcher.scoreOnly(query: pq, candidate: foldedParent) else { return nil }
                    parentScore += s / 2
                }
            }
            guard let leafQuery else { return (parentScore, [], false) }
            return LauncherFuzzyMatcher.match(query: leafQuery, candidate: LauncherTextFolding.fold(rawName(of: idx))).map {
                ($0.score + parentScore, $0.matchedUTF16Ranges, parentQueries.isEmpty)
            }
        }
    }

    private func searchStructuredRanked(parsed: LauncherParsedFileQuery, limit: Int, nowSeconds: Int64) -> [RankedNode] {
        let filter = NodeFilter(parsed)
        if parsed.keywords.isEmpty {
            let rawSpan = rawArena.span
            let shortlist = collectTop(cap: limit) { _, n in
                filter.matches(n, rawArena: rawSpan) ? 0 : nil
            }
            return shortlist.map { item in
                RankedNode(index: item.0, score: 0, ranges: [], modTime: item.2, rawLen: nodes[Int(item.0)].rawLen, matchedAllTokensInName: false)
            }
        }
        return searchTokenizedRanked(
            text: parsed.keywords.joined(separator: " "),
            limit: limit,
            nowSeconds: nowSeconds,
            allowAncestorOnly: true,
            filter: filter
        )
    }

    private func searchTokenizedRanked(
        text: String,
        limit: Int,
        nowSeconds: Int64,
        allowAncestorOnly: Bool,
        filter: NodeFilter?
    ) -> [RankedNode] {
        let tokenized = LauncherFuzzyQuery.tokenized(text)
        let tokens = tokenized.tokenQueries.isEmpty ? [tokenized.fullQuery] : tokenized.tokenQueries
        guard !tokens.isEmpty, !tokenized.fullQuery.isEmpty else { return [] }

        let cap = max(limit * 6, 300)
        let rawSpan = rawArena.span
        let foldedSpan = foldedArena.span

        let shortlist = collectTop(cap: cap) { idx, n in
            if let filter, !filter.matches(n, rawArena: rawSpan) { return nil }
            guard ((n.bitmask | ancestorBitmask(of: idx)) & tokenized.requiredMask) == tokenized.requiredMask else { return nil }
            var bestName: Int?
            for t in tokens where Int(n.foldedLen) >= t.count && (n.bitmask & t.bitmask) == t.bitmask {
                if let s = Self.coarseScore(query: t.bytes.span, arena: foldedSpan, start: Int(n.foldedOffset), len: Int(n.foldedLen)) {
                    bestName = max(bestName ?? Int.min, s)
                }
            }
            if let bestName { return allowAncestorOnly ? bestName + 500 : bestName }
            guard allowAncestorOnly else { return nil }
            var bestAncestor: Int?
            for t in tokens {
                if let s = ancestorCoarseScore(of: idx, query: t, arena: foldedSpan) {
                    bestAncestor = max(bestAncestor ?? Int.min, s)
                }
            }
            return bestAncestor.map { $0 / 2 }
        }

        return refineRanked(shortlist, limit: limit, nowSeconds: nowSeconds) { idx in
            let foldedName = LauncherTextFolding.fold(rawName(of: idx))
            var foldedRel: FoldedText?
            var total = 0, ranges: [NSRange] = [], allInName = true
            for t in tokens {
                if let nm = LauncherFuzzyMatcher.match(query: t, candidate: foldedName) {
                    total += nm.score
                    ranges.append(contentsOf: nm.matchedUTF16Ranges)
                } else {
                    allInName = false
                    let rel = foldedRel ?? LauncherTextFolding.fold(path(of: idx, includeRoot: false))
                    foldedRel = rel
                    guard let ps = LauncherFuzzyMatcher.scoreOnly(query: t, candidate: rel) else { return nil }
                    total += ps / 2
                }
            }
            if tokens.count >= 2, let full = LauncherFuzzyMatcher.match(query: tokenized.fullQuery, candidate: foldedName) {
                total = max(total, full.score + 20)
                ranges = full.matchedUTF16Ranges
                allInName = true
            }
            return (total, Self.mergeRanges(ranges), allInName)
        }
    }

    private func mergeRanked(
        literal: [RankedNode],
        structured: [RankedNode],
        hasKeywords: Bool,
        limit: Int
    ) -> [RankedNode] {
        guard !structured.isEmpty else { return literal }
        guard !literal.isEmpty else { return structured }

        let structuredIndices = Set(structured.map(\.index))
        // For keyworded structured queries, keep path-only literal matches below structured matches
        // because summing scores over all raw query tokens would otherwise outrank a keyword match.
        let pathLiteralShift: Int
        if hasKeywords,
           let minStructuredScore = structured.map(\.score).min(),
           let maxPathLiteralScore = literal
               .filter({ !structuredIndices.contains($0.index) && !$0.matchedAllTokensInName })
               .map(\.score)
               .max(),
           maxPathLiteralScore >= minStructuredScore {
            pathLiteralShift = maxPathLiteralScore - minStructuredScore + 10
        } else {
            pathLiteralShift = 0
        }

        var byIndex: [Int32: (node: RankedNode, isLiteral: Bool)] = [:]
        byIndex.reserveCapacity(literal.count + structured.count)
        for item in literal {
            let adjusted = (!structuredIndices.contains(item.index) && !item.matchedAllTokensInName && pathLiteralShift > 0)
                ? RankedNode(
                    index: item.index,
                    score: item.score - pathLiteralShift,
                    ranges: item.ranges,
                    modTime: item.modTime,
                    rawLen: item.rawLen,
                    matchedAllTokensInName: false
                )
                : item
            byIndex[item.index] = (adjusted, true)
        }

        // Keep filter-only matches strictly below every literal match so files that matched
        // the query by name before structured parsing never get crowded out at small limits.
        let filterOnlyScore = min(0, (literal.map(\.score).min() ?? 1) - 10)
        for item in structured {
            if let existing = byIndex[item.index] {
                let mergedScore = max(existing.node.score, item.score) + Self.structuredOverlapBonus
                let mergedRanges = existing.node.ranges.isEmpty ? item.ranges : existing.node.ranges
                byIndex[item.index] = (
                    RankedNode(
                        index: item.index,
                        score: mergedScore,
                        ranges: mergedRanges,
                        modTime: item.modTime,
                        rawLen: item.rawLen,
                        matchedAllTokensInName: existing.node.matchedAllTokensInName || item.matchedAllTokensInName
                    ),
                    true
                )
            } else {
                byIndex[item.index] = (
                    RankedNode(
                        index: item.index,
                        score: hasKeywords ? item.score : filterOnlyScore,
                        ranges: item.ranges,
                        modTime: item.modTime,
                        rawLen: item.rawLen,
                        matchedAllTokensInName: item.matchedAllTokensInName
                    ),
                    false
                )
            }
        }

        let sorted = byIndex.values.sorted { lhs, rhs in
            if !hasKeywords && lhs.isLiteral != rhs.isLiteral { return lhs.isLiteral }
            return lhs.node.ranksBefore(rhs.node)
        }
        return Array(sorted.prefix(limit).map(\.node))
    }

    private func collectTop(cap: Int, score: (Int32, TreeNode) -> Int?) -> [(Int32, Int, Int64)] {
        let pruneAt = max(cap * 4, 512)
        var list: [(Int32, Int, Int64)] = []
        let order: ((Int32, Int, Int64), (Int32, Int, Int64)) -> Bool = { $0.1 != $1.1 ? $0.1 > $1.1 : ($0.2 != $1.2 ? $0.2 > $1.2 : $0.0 < $1.0) }
        for idx in nodes.indices {
            let n = nodes[idx]
            guard !n.isRoot, !n.isDeleted, let s = score(Int32(idx), n) else { continue }
            list.append((Int32(idx), s, n.hasModTime ? n.modTime : Int64.min))
            if list.count >= pruneAt { list.sort(by: order); list.removeSubrange(cap...) }
        }
        list.sort(by: order)
        if list.count > cap { list.removeSubrange(cap...) }
        return list
    }

    private func refineRanked(_ shortlist: [(Int32, Int, Int64)], limit: Int, nowSeconds: Int64, evaluate: (Int32) -> (Int, [NSRange], Bool)?) -> [RankedNode] {
        shortlist.compactMap { item -> RankedNode? in
            guard let (score, ranges, allInName) = evaluate(item.0) else { return nil }
            let n = nodes[Int(item.0)], age = n.hasModTime ? nowSeconds - n.modTime : Int64.max
            let nudge = !n.hasModTime ? 0 : (age < 0 ? 1 : (age <= 86_400 ? 3 : (age <= 604_800 ? 2 : (age <= 2_592_000 ? 1 : 0))))
            return RankedNode(index: item.0, score: score + nudge, ranges: ranges, modTime: item.2, rawLen: n.rawLen, matchedAllTokensInName: allInName)
        }.sorted { $0.ranksBefore($1) }.prefix(limit).map { $0 }
    }

    private func ancestorBitmask(of index: Int32) -> UInt64 {
        var mask: UInt64 = 0, cur = nodes[Int(index)].parentIndex
        while cur >= 0, Int(cur) < nodes.count, !nodes[Int(cur)].isRoot { mask |= nodes[Int(cur)].bitmask; cur = nodes[Int(cur)].parentIndex }
        return mask
    }

    private func ancestorCoarseScore(of index: Int32, query: LauncherFuzzyQuery, arena: Span<UInt8>) -> Int? {
        var cur = nodes[Int(index)].parentIndex
        var best: Int?
        var distance = 0
        while cur >= 0, Int(cur) < nodes.count, !nodes[Int(cur)].isRoot {
            let n = nodes[Int(cur)]
            if Int(n.foldedLen) >= query.count, (n.bitmask & query.bitmask) == query.bitmask,
               let score = Self.coarseScore(query: query.bytes.span, arena: arena, start: Int(n.foldedOffset), len: Int(n.foldedLen)) {
                best = max(best ?? Int.min, score - distance * 25)
            }
            cur = n.parentIndex
            distance += 1
        }
        return best
    }

    @inline(__always)
    private static func coarseScore(query: Span<UInt8>, arena: Span<UInt8>, start: Int, len: Int) -> Int? {
        let m = query.count
        var qi = 0, ci = 0, run = 0, maxRun = 0, boundaries = 0, lastMatch = -2, isPrefix = true
        while qi < m && ci < len {
            if arena[start + ci] == query[qi] {
                if qi != ci { isPrefix = false }
                run = (ci == lastMatch + 1) ? run + 1 : 1
                if run > maxRun { maxRun = run }
                if ci == 0 { boundaries += 1 } else { let p = arena[start + ci - 1]; if p == 0x20 || p == 0x2D || p == 0x5F || p == 0x2E { boundaries += 1 } }
                lastMatch = ci; qi += 1
            }
            ci += 1
        }
        guard qi == m else { return nil }
        return maxRun * 20 + boundaries * 15 - min(len - m, 60) + (isPrefix ? (m == len ? 1000 : 500) : 0)
    }

    private static func stripHomePrefix(_ query: String, homePaths: [String]) -> String {
        let precomposed = query.precomposedStringWithCanonicalMapping
        if precomposed == "~" { return "" }
        if precomposed.hasPrefix("~/") {
            var rest = precomposed.dropFirst(2)
            while rest.hasPrefix("/") { rest = rest.dropFirst() }
            return String(rest)
        }
        let sortedHomes = homePaths.filter { !$0.isEmpty && $0 != "/" }.sorted { $0.count > $1.count }
        for home in sortedHomes {
            if let slashRange = precomposed.range(of: home + "/", options: [.anchored, .caseInsensitive]) {
                var rest = precomposed[slashRange.upperBound...]
                while rest.hasPrefix("/") { rest = rest.dropFirst() }
                return String(rest)
            }
            if let exactRange = precomposed.range(of: home, options: [.anchored, .caseInsensitive]),
               exactRange.upperBound == precomposed.endIndex {
                return ""
            }
        }
        return query
    }

    private static func mergeRanges(_ ranges: [NSRange]) -> [NSRange] {
        guard ranges.count > 1 else { return ranges }
        let sorted = ranges.sorted { $0.location != $1.location ? $0.location < $1.location : $0.length < $1.length }
        var merged = [sorted[0]]
        for r in sorted.dropFirst() {
            let lastEnd = merged[merged.count - 1].location + merged[merged.count - 1].length
            if r.location <= lastEnd { merged[merged.count - 1].length = max(lastEnd, r.location + r.length) - merged[merged.count - 1].location } else { merged.append(r) }
        }
        return merged
    }
}
