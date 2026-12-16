import Foundation

/// Browseable category tabs for the Launcher Emoji & Symbols picker.
enum LauncherEmojiCategory: String, CaseIterable, Codable, Sendable, Equatable, Hashable {
    case all
    case smileys
    case people
    case nature
    case food
    case travel
    case activities
    case objects
    case symbols
    case flags

    static var contentCategories: [LauncherEmojiCategory] {
        [.smileys, .people, .nature, .food, .travel, .activities, .objects, .symbols, .flags]
    }

    var pillTitle: String {
        switch self {
        case .all: "All"
        case .smileys: "Smileys"
        case .people: "People"
        case .nature: "Nature"
        case .food: "Food"
        case .travel: "Travel"
        case .activities: "Activities"
        case .objects: "Objects"
        case .symbols: "Symbols"
        case .flags: "Flags"
        }
    }

    var sectionTitle: String {
        switch self {
        case .all: "All"
        case .smileys: "Smileys & Emotion"
        case .people: "People & Body"
        case .nature: "Animals & Nature"
        case .food: "Food & Drink"
        case .travel: "Travel & Places"
        case .activities: "Activities"
        case .objects: "Objects"
        case .symbols: "Symbols"
        case .flags: "Flags"
        }
    }

    var pillGlyph: String {
        switch self {
        case .all: ""
        case .smileys: "😀"
        case .people: "👋"
        case .nature: "🌿"
        case .food: "🍕"
        case .travel: "✈️"
        case .activities: "⚽️"
        case .objects: "💡"
        case .symbols: "⌘"
        case .flags: "🏁"
        }
    }
}

/// One emoji or symbol entry in the bundled offline dataset.
struct LauncherEmojiEntry: Sendable, Equatable, Hashable, Identifiable {
    let id: String
    let baseGlyph: String
    let name: String
    let keywords: [String]
    let category: LauncherEmojiCategory
    let isSymbol: Bool
    let skinToneVariants: [String]?

    init(
        baseGlyph: String,
        name: String,
        keywords: [String],
        category: LauncherEmojiCategory,
        isSymbol: Bool = false,
        skinToneVariants: [String]? = nil
    ) {
        self.id = Self.makeID(for: baseGlyph)
        self.baseGlyph = baseGlyph
        self.name = name
        self.keywords = keywords
        self.category = category
        self.isSymbol = isSymbol
        self.skinToneVariants = skinToneVariants?.count == 5 ? skinToneVariants : nil
    }

    static func makeID(for baseGlyph: String) -> String {
        "emoji.\(baseGlyph)"
    }

    var supportsSkinTone: Bool {
        skinToneVariants?.count == 5
    }

    func glyph(for tone: LauncherEmojiSkinTone) -> String {
        guard let index = tone.variantIndex,
              let variants = skinToneVariants,
              variants.indices.contains(index) else {
            return baseGlyph
        }
        return variants[index]
    }

    func unicodeDescription(for tone: LauncherEmojiSkinTone) -> String {
        glyph(for: tone).unicodeScalars
            .map { String(format: "U+%04X", $0.value) }
            .joined(separator: " ")
    }
}

/// One visual section in the Emoji & Symbols grid.
struct LauncherEmojiSection: Sendable, Equatable {
    let id: String
    let title: String
    let isFrequent: Bool
    let entries: [LauncherEmojiEntry]
}

/// Lazy-loading offline index and fuzzy/frecency ranker for Emoji & Symbols.
@MainActor
final class LauncherEmojiIndex {
    static let schemaVersion = 1
    static let maxSearchResults = 120

    private static let exactGlyphScore = 10_000
    private static let keywordScorePenalty = 8
    private static let extraTokenPenalty = 60
    private static let maxQueryTokens = 6

    private enum Source {
        case bundle(Bundle, String)
        case data(Data)
        case entries([LauncherEmojiEntry])
    }

    private struct DatasetPayload: Decodable {
        let v: Int
        let e: [RawEntry]
    }

    private struct RawEntry: Decodable {
        let g: String
        let n: String
        let k: [String]?
        let c: String
        let s: Bool?
        let t: [String]?
    }

    private struct FoldedEntry {
        let index: Int
        let entry: LauncherEmojiEntry
        let foldedName: FoldedText
        let foldedKeywords: [FoldedText]
        let combinedBitmask: UInt64
    }

    private let source: Source
    private var loadedEntries: [LauncherEmojiEntry]?
    private var entriesByID: [String: LauncherEmojiEntry] = [:]
    private var entriesByCategory: [LauncherEmojiCategory: [LauncherEmojiEntry]] = [:]
    private var foldedEntries: [FoldedEntry]?

    init(bundle: Bundle = .main, resourceName: String = "launcher-emoji-data") {
        self.source = .bundle(bundle, resourceName)
    }

    init(data: Data) {
        self.source = .data(data)
    }

    init(entries: [LauncherEmojiEntry]) {
        self.source = .entries(entries)
    }

    var entries: [LauncherEmojiEntry] {
        ensureLoaded()
        return loadedEntries ?? []
    }

    func entry(forID id: String) -> LauncherEmojiEntry? {
        ensureLoaded()
        return entriesByID[id]
    }

    func sections(
        query: String,
        category: LauncherEmojiCategory,
        frecencyStore: LauncherFrecencyStore?,
        frequentLimit: Int = 10
    ) -> [LauncherEmojiSection] {
        ensureLoaded()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmed.isEmpty {
            return browseSections(category: category, frecencyStore: frecencyStore, frequentLimit: frequentLimit)
        }
        return searchSections(trimmedQuery: trimmed, category: category, frecencyStore: frecencyStore)
    }

    // MARK: - Browse & Search

    private func browseSections(
        category: LauncherEmojiCategory,
        frecencyStore: LauncherFrecencyStore?,
        frequentLimit: Int
    ) -> [LauncherEmojiSection] {
        var result: [LauncherEmojiSection] = []

        if category == .all {
            if let frecencyStore, frequentLimit > 0 {
                let frequentEntries = frecencyStore
                    .topItemIDs(for: .emoji, limit: frequentLimit)
                    .compactMap { entriesByID[$0] }
                if !frequentEntries.isEmpty {
                    result.append(LauncherEmojiSection(
                        id: "frequent",
                        title: "Frequent & Recent",
                        isFrequent: true,
                        entries: frequentEntries
                    ))
                }
            }
            for contentCategory in LauncherEmojiCategory.contentCategories {
                if let group = entriesByCategory[contentCategory], !group.isEmpty {
                    result.append(LauncherEmojiSection(
                        id: contentCategory.rawValue,
                        title: contentCategory.sectionTitle,
                        isFrequent: false,
                        entries: group
                    ))
                }
            }
        } else if let group = entriesByCategory[category], !group.isEmpty {
            result.append(LauncherEmojiSection(
                id: category.rawValue,
                title: category.sectionTitle,
                isFrequent: false,
                entries: group
            ))
        }

        return result
    }

    private func searchSections(
        trimmedQuery: String,
        category: LauncherEmojiCategory,
        frecencyStore: LauncherFrecencyStore?
    ) -> [LauncherEmojiSection] {
        let indexed = ensureFolded()
        guard !indexed.isEmpty else { return [] }

        let fullQuery = LauncherFuzzyQuery(trimmedQuery)
        let rawTokens = trimmedQuery.split(whereSeparator: \.isWhitespace)
        let tokenQueries: [LauncherFuzzyQuery]
        if rawTokens.count >= 2 && rawTokens.count <= Self.maxQueryTokens {
            tokenQueries = rawTokens.map { LauncherFuzzyQuery(String($0)) }.filter { !$0.isEmpty }
        } else {
            tokenQueries = []
        }

        let requiredMask: UInt64 = if tokenQueries.count >= 2 {
            tokenQueries.reduce(UInt64(0)) { $0 | $1.bitmask }
        } else {
            fullQuery.bitmask
        }

        let boostLookup = frecencyStore?.boostLookup(for: trimmedQuery)

        var matches: [(entry: LauncherEmojiEntry, score: Double, datasetIndex: Int)] = []
        matches.reserveCapacity(min(indexed.count, Self.maxSearchResults))

        for candidate in indexed {
            if category != .all && candidate.entry.category != category {
                continue
            }

            let baseScore: Int?
            if trimmedQuery == candidate.entry.baseGlyph {
                baseScore = Self.exactGlyphScore
            } else if !fullQuery.isEmpty, (candidate.combinedBitmask & requiredMask) == requiredMask {
                baseScore = score(candidate: candidate, fullQuery: fullQuery, tokenQueries: tokenQueries)
            } else {
                baseScore = nil
            }

            guard let baseScore else { continue }
            let boost = boostLookup?.boost(for: candidate.entry.id) ?? 0
            matches.append((candidate.entry, Double(baseScore) + boost, candidate.index))
        }

        guard !matches.isEmpty else { return [] }

        matches.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.datasetIndex < rhs.datasetIndex
        }

        let capped = matches.prefix(Self.maxSearchResults).map(\.entry)
        return [LauncherEmojiSection(id: "results", title: "Results", isFrequent: false, entries: Array(capped))]
    }

    private func score(
        candidate: FoldedEntry,
        fullQuery: LauncherFuzzyQuery,
        tokenQueries: [LauncherFuzzyQuery]
    ) -> Int? {
        var best = bestFieldScore(for: fullQuery, in: candidate)

        if tokenQueries.count >= 2 {
            var tokenTotal = 0
            var allMatched = true
            for token in tokenQueries {
                guard let tokenScore = bestFieldScore(for: token, in: candidate) else {
                    allMatched = false
                    break
                }
                tokenTotal += tokenScore
            }
            if allMatched {
                let multiScore = tokenTotal - (Self.extraTokenPenalty * (tokenQueries.count - 1))
                if best.map({ multiScore > $0 }) ?? true {
                    best = multiScore
                }
            }
        }

        return best
    }

    private func bestFieldScore(for query: LauncherFuzzyQuery, in candidate: FoldedEntry) -> Int? {
        var best = LauncherFuzzyMatcher.scoreOnly(query: query, candidate: candidate.foldedName)
        for keyword in candidate.foldedKeywords {
            if let keywordScore = LauncherFuzzyMatcher.scoreOnly(query: query, candidate: keyword) {
                let adjusted = keywordScore - Self.keywordScorePenalty
                if best.map({ adjusted > $0 }) ?? true {
                    best = adjusted
                }
            }
        }
        return best
    }

    // MARK: - Lazy Loading & Pre-Folding

    private func ensureLoaded() {
        guard loadedEntries == nil else { return }
        let entries: [LauncherEmojiEntry]
        switch source {
        case .bundle(let bundle, let resourceName):
            guard let url = bundle.url(forResource: resourceName, withExtension: "json") else {
                Log.launcher.error("Could not locate bundled emoji dataset")
                entries = []
                break
            }
            do {
                let data = try Data(contentsOf: url)
                entries = Self.decodeEntries(from: data)
            } catch {
                Log.launcher.error("Could not read bundled emoji dataset: \(ErrorTag(error))")
                entries = []
            }
        case .data(let data):
            entries = Self.decodeEntries(from: data)
        case .entries(let injected):
            entries = Self.deduplicate(injected)
        }

        var byID: [String: LauncherEmojiEntry] = [:]
        byID.reserveCapacity(entries.count)
        var byCategory: [LauncherEmojiCategory: [LauncherEmojiEntry]] = [:]
        for entry in entries {
            byID[entry.id] = entry
            byCategory[entry.category, default: []].append(entry)
        }
        loadedEntries = entries
        entriesByID = byID
        entriesByCategory = byCategory
    }

    private func ensureFolded() -> [FoldedEntry] {
        if let foldedEntries { return foldedEntries }
        ensureLoaded()
        let entries = loadedEntries ?? []
        var built: [FoldedEntry] = []
        built.reserveCapacity(entries.count)
        for (index, entry) in entries.enumerated() {
            let foldedName = LauncherTextFolding.fold(entry.name)
            var mask = foldedName.bitmask
            var foldedKeywords: [FoldedText] = []
            foldedKeywords.reserveCapacity(entry.keywords.count)
            for keyword in entry.keywords {
                let folded = LauncherTextFolding.fold(keyword)
                mask |= folded.bitmask
                foldedKeywords.append(folded)
            }
            built.append(FoldedEntry(
                index: index,
                entry: entry,
                foldedName: foldedName,
                foldedKeywords: foldedKeywords,
                combinedBitmask: mask
            ))
        }
        foldedEntries = built
        return built
    }

    private static func decodeEntries(from data: Data) -> [LauncherEmojiEntry] {
        guard !data.isEmpty else { return [] }
        do {
            let payload = try JSONDecoder().decode(DatasetPayload.self, from: data)
            guard payload.v == schemaVersion else {
                Log.launcher.notice("Ignoring emoji dataset with unsupported schema version \(payload.v)")
                return []
            }
            var seenGlyphs: Set<String> = []
            seenGlyphs.reserveCapacity(payload.e.count)
            var entries: [LauncherEmojiEntry] = []
            entries.reserveCapacity(payload.e.count)
            for raw in payload.e {
                guard !raw.g.isEmpty,
                      !raw.n.isEmpty,
                      let category = LauncherEmojiCategory(rawValue: raw.c),
                      category != .all,
                      seenGlyphs.insert(raw.g).inserted else {
                    continue
                }
                let tones: [String]?
                if let rawTones = raw.t, rawTones.count == 5, rawTones.allSatisfy({ !$0.isEmpty }) {
                    tones = rawTones
                } else {
                    tones = nil
                }
                entries.append(LauncherEmojiEntry(
                    baseGlyph: raw.g,
                    name: raw.n,
                    keywords: raw.k ?? [],
                    category: category,
                    isSymbol: raw.s ?? false,
                    skinToneVariants: tones
                ))
            }
            return entries
        } catch {
            Log.launcher.error("Could not decode emoji dataset: \(ErrorTag(error))")
            return []
        }
    }

    private static func deduplicate(_ entries: [LauncherEmojiEntry]) -> [LauncherEmojiEntry] {
        var seen: Set<String> = []
        seen.reserveCapacity(entries.count)
        return entries.filter { !$0.baseGlyph.isEmpty && !$0.name.isEmpty && $0.category != .all && seen.insert($0.baseGlyph).inserted }
    }
}
