import os
import XCTest
@testable import Mysli

@MainActor
final class LauncherEmojiIndexTests: XCTestCase {
    private var tempDir: URL!
    private var historyURL: URL!
    private var clock: OSAllocatedUnfairLock<Date>!
    private var createdStores: [LauncherFrecencyStore] = []

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mysli-launcher-emoji-\(UUID().uuidString)", isDirectory: true)
        historyURL = tempDir.appendingPathComponent("launcher-history.json", isDirectory: false)
        clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_700_000_000))
        createdStores = []
    }

    override func tearDown() {
        for store in createdStores {
            store.flush()
        }
        createdStores = []
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        historyURL = nil
        clock = nil
        super.tearDown()
    }

    private func makeStore() -> LauncherFrecencyStore {
        let clock = self.clock!
        let store = LauncherFrecencyStore(fileURL: historyURL, now: { clock.withLock { $0 } })
        createdStores.append(store)
        return store
    }

    // MARK: - Bundled Dataset Contract

    func testBundledDatasetLoadsValidSchemaAndEntries() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "launcher-emoji-data", withExtension: "json"))
        let data = try Data(contentsOf: url)
        let jsonObject = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(jsonObject["v"] as? Int, LauncherEmojiIndex.schemaVersion)

        let index = LauncherEmojiIndex(bundle: .main)
        let entries = index.entries
        XCTAssertGreaterThan(entries.count, 1_500)

        var seenGlyphs: Set<String> = []
        seenGlyphs.reserveCapacity(entries.count)
        for entry in entries {
            XCTAssertFalse(entry.baseGlyph.isEmpty)
            XCTAssertFalse(entry.name.isEmpty)
            XCTAssertNotEqual(entry.category, .all)
            XCTAssertTrue(seenGlyphs.insert(entry.baseGlyph).inserted, "Duplicate glyph \(entry.baseGlyph)")
            if let variants = entry.skinToneVariants {
                XCTAssertEqual(variants.count, 5, "Expected 5 skin tone variants for \(entry.baseGlyph)")
            }
        }

        // Curated symbols exist and lead the Symbols category.
        let requiredSymbols = ["⌘", "→", "€", "—", "±", "✓", "π"]
        for glyph in requiredSymbols {
            let entry = try XCTUnwrap(index.entry(forID: LauncherEmojiEntry.makeID(for: glyph)), "Missing symbol \(glyph)")
            XCTAssertTrue(entry.isSymbol)
            XCTAssertEqual(entry.category, .symbols)
            XCTAssertFalse(entry.supportsSkinTone)
        }

        let symbolSections = index.sections(query: "", category: .symbols, frecencyStore: nil)
        XCTAssertEqual(symbolSections.count, 1)
        XCTAssertTrue(symbolSections[0].entries.first?.isSymbol == true)
        XCTAssertEqual(symbolSections[0].entries.first?.baseGlyph, "⌘")

        // Common emoji exist with expected skin-tone support.
        for glyph in ["🔥", "👍", "🎉", "🚀"] {
            XCTAssertNotNil(index.entry(forID: LauncherEmojiEntry.makeID(for: glyph)), "Missing emoji \(glyph)")
        }

        for tonedGlyph in ["👍", "👋", "✌️", "🧑‍💻"] {
            let entry = try XCTUnwrap(index.entry(forID: LauncherEmojiEntry.makeID(for: tonedGlyph)))
            XCTAssertTrue(entry.supportsSkinTone, "Expected skin tones for \(tonedGlyph)")
            XCTAssertEqual(Set(entry.skinToneVariants ?? []).count, 5)
        }

        for nonTonedGlyph in ["🔥", "⌘"] {
            let entry = try XCTUnwrap(index.entry(forID: LauncherEmojiEntry.makeID(for: nonTonedGlyph)))
            XCTAssertFalse(entry.supportsSkinTone)
            XCTAssertNil(entry.skinToneVariants)
        }
    }

    // MARK: - Skin Tone & Unicode Description

    func testEntryGlyphAndUnicodeDescriptionAcrossSkinTones() {
        let thumbsUp = LauncherEmojiEntry(
            baseGlyph: "👍",
            name: "Thumbs Up",
            keywords: ["+1"],
            category: .people,
            skinToneVariants: ["👍🏻", "👍🏼", "👍🏽", "👍🏾", "👍🏿"]
        )
        let fire = LauncherEmojiEntry(
            baseGlyph: "🔥",
            name: "Fire",
            keywords: ["lit"],
            category: .travel
        )
        let command = LauncherEmojiEntry(
            baseGlyph: "⌘",
            name: "Command Key",
            keywords: ["cmd"],
            category: .symbols,
            isSymbol: true
        )

        let expectedGlyphs: [(LauncherEmojiSkinTone, String)] = [
            (.default, "👍"),
            (.light, "👍🏻"),
            (.mediumLight, "👍🏼"),
            (.medium, "👍🏽"),
            (.mediumDark, "👍🏾"),
            (.dark, "👍🏿"),
        ]
        for (tone, expected) in expectedGlyphs {
            XCTAssertEqual(thumbsUp.glyph(for: tone), expected)
            XCTAssertEqual(fire.glyph(for: tone), "🔥")
        }

        XCTAssertEqual(fire.unicodeDescription(for: .default), "U+1F525")
        XCTAssertEqual(command.unicodeDescription(for: .dark), "U+2318")
        XCTAssertEqual(thumbsUp.unicodeDescription(for: .default), "U+1F44D")
        XCTAssertEqual(thumbsUp.unicodeDescription(for: .medium), "U+1F44D U+1F3FD")
    }

    // MARK: - Search, Folding, Multi-Word, Category Filtering

    func testBundledSearchRanksCommonQueriesAndMultiWordPhrases() {
        let index = LauncherEmojiIndex(bundle: .main)

        let fireResults = index.sections(query: "fire", category: .all, frecencyStore: nil)
        XCTAssertEqual(fireResults.first?.entries.first?.baseGlyph, "🔥")

        let thumbsUpResults = index.sections(query: "thumbs up", category: .all, frecencyStore: nil)
        XCTAssertEqual(thumbsUpResults.first?.entries.first?.baseGlyph, "👍")

        let plusOneResults = index.sections(query: "+1", category: .all, frecencyStore: nil)
        XCTAssertEqual(plusOneResults.first?.entries.first?.baseGlyph, "👍")

        let commandKeyResults = index.sections(query: "command key", category: .all, frecencyStore: nil)
        XCTAssertEqual(commandKeyResults.first?.entries.first?.baseGlyph, "⌘")

        let crossFieldResults = index.sections(query: "macos shortcut", category: .all, frecencyStore: nil)
        XCTAssertTrue(crossFieldResults.first?.entries.contains(where: { $0.baseGlyph == "⌘" }) == true)

        let directGlyphResults = index.sections(query: "🚀", category: .all, frecencyStore: nil)
        XCTAssertEqual(directGlyphResults.first?.entries.first?.baseGlyph, "🚀")

        let noHits = index.sections(query: "zzzznotanemoji999", category: .all, frecencyStore: nil)
        XCTAssertTrue(noHits.isEmpty)
    }

    func testDiacriticAndFinnishFoldingMatchesInBothDirections() {
        let entries = [
            LauncherEmojiEntry(baseGlyph: "☕️", name: "Café", keywords: ["kahvi", "lämmin"], category: .food),
            LauncherEmojiEntry(baseGlyph: "🐻", name: "Bear", keywords: ["karhu", "metsä", "yö"], category: .nature),
        ]
        let index = LauncherEmojiIndex(entries: entries)

        XCTAssertEqual(index.sections(query: "cafe", category: .all, frecencyStore: nil).first?.entries.first?.baseGlyph, "☕️")
        XCTAssertEqual(index.sections(query: "CAFÉ", category: .all, frecencyStore: nil).first?.entries.first?.baseGlyph, "☕️")
        XCTAssertEqual(index.sections(query: "lammin", category: .all, frecencyStore: nil).first?.entries.first?.baseGlyph, "☕️")
        XCTAssertEqual(index.sections(query: "metsa", category: .all, frecencyStore: nil).first?.entries.first?.baseGlyph, "🐻")
        XCTAssertEqual(index.sections(query: "yo", category: .all, frecencyStore: nil).first?.entries.first?.baseGlyph, "🐻")
    }

    func testCategoryFilteringScopesBrowseAndSearch() {
        let entries = [
            LauncherEmojiEntry(baseGlyph: "⭐", name: "Star", keywords: ["favorite"], category: .travel),
            LauncherEmojiEntry(baseGlyph: "★", name: "Black Star", keywords: ["star", "favorite"], category: .symbols, isSymbol: true),
            LauncherEmojiEntry(baseGlyph: "😀", name: "Grinning Face", keywords: ["smile"], category: .smileys),
        ]
        let index = LauncherEmojiIndex(entries: entries)

        let symbolsBrowse = index.sections(query: "", category: .symbols, frecencyStore: nil)
        XCTAssertEqual(symbolsBrowse.map(\.id), ["symbols"])
        XCTAssertEqual(symbolsBrowse[0].entries.map(\.baseGlyph), ["★"])

        let allSearch = index.sections(query: "star", category: .all, frecencyStore: nil)
        XCTAssertEqual(Set(allSearch[0].entries.map(\.baseGlyph)), ["⭐", "★"])

        let symbolsSearch = index.sections(query: "star", category: .symbols, frecencyStore: nil)
        XCTAssertEqual(symbolsSearch[0].entries.map(\.baseGlyph), ["★"])
    }

    // MARK: - Frecency Top 10 & Short-Prefix Learning

    func testFrequentAndRecentSectionOrdersAndCapsToTopTen() {
        let glyphs = ["😀", "🔥", "👍", "🎉", "🚀", "✨", "❤️", "✅", "⌘", "→", "💡", "🎯"]
        let entries = glyphs.enumerated().map { idx, glyph in
            LauncherEmojiEntry(baseGlyph: glyph, name: "Item \(idx)", keywords: ["common"], category: .smileys)
        }
        let index = LauncherEmojiIndex(entries: entries)
        let store = makeStore()

        // Record picks across all 12 items plus an unknown ID; give 🚀 3 picks and ⌘ 2 picks.
        for (idx, glyph) in glyphs.enumerated() {
            clock.withLock { $0 = $0.addingTimeInterval(60) }
            store.recordPick(itemID: LauncherEmojiEntry.makeID(for: glyph), kind: .emoji, rawQuery: "")
            if glyph == "⌘" {
                store.recordPick(itemID: LauncherEmojiEntry.makeID(for: glyph), kind: .emoji, rawQuery: "")
            }
            if glyph == "🚀" {
                store.recordPick(itemID: LauncherEmojiEntry.makeID(for: glyph), kind: .emoji, rawQuery: "")
                store.recordPick(itemID: LauncherEmojiEntry.makeID(for: glyph), kind: .emoji, rawQuery: "")
            }
            if idx == 0 {
                store.recordPick(itemID: "emoji.unknown-missing", kind: .emoji, rawQuery: "")
            }
        }

        let sections = index.sections(query: "", category: .all, frecencyStore: store, frequentLimit: 10)
        XCTAssertEqual(sections.first?.id, "frequent")
        XCTAssertEqual(sections.first?.title, "Frequent & Recent")
        XCTAssertEqual(sections.first?.isFrequent, true)
        XCTAssertEqual(sections.first?.entries.count, 10)
        XCTAssertEqual(sections.first?.entries.prefix(2).map(\.baseGlyph), ["🚀", "⌘"])

        // Category-filtered browse omits the Frequent & Recent section.
        let smileysOnly = index.sections(query: "", category: .smileys, frecencyStore: store, frequentLimit: 10)
        XCTAssertEqual(smileysOnly.map(\.isFrequent), [false])
    }

    func testShortPrefixLearningBoostsPickedEmoji() {
        let entries = [
            LauncherEmojiEntry(baseGlyph: "🔥", name: "Fire", keywords: ["flame"], category: .travel),
            LauncherEmojiEntry(baseGlyph: "🐟", name: "Fish", keywords: ["sea"], category: .nature),
        ]
        let index = LauncherEmojiIndex(entries: entries)
        let store = makeStore()

        // Before learning, "fi" ties on score and dataset order puts 🔥 first.
        let before = index.sections(query: "fi", category: .all, frecencyStore: store)
        XCTAssertEqual(before[0].entries.map(\.baseGlyph), ["🔥", "🐟"])

        // Pick 🐟 for short prefix "fi".
        store.recordPick(itemID: LauncherEmojiEntry.makeID(for: "🐟"), kind: .emoji, rawQuery: "fi")

        let after = index.sections(query: "fi", category: .all, frecencyStore: store)
        XCTAssertEqual(after[0].entries.map(\.baseGlyph), ["🐟", "🔥"])
    }

    // MARK: - Malformed & Unsupported Data Handling

    func testMalformedAndUnsupportedSchemaFailGracefully() {
        let malformed = LauncherEmojiIndex(data: Data("{not valid json".utf8))
        XCTAssertTrue(malformed.entries.isEmpty)
        XCTAssertTrue(malformed.sections(query: "fire", category: .all, frecencyStore: nil).isEmpty)

        let unsupportedVersion = LauncherEmojiIndex(
            data: Data(#"{"v":99,"e":[{"g":"🔥","n":"Fire","k":[],"c":"travel"}]}"#.utf8)
        )
        XCTAssertTrue(unsupportedVersion.entries.isEmpty)

        // Sanitizes duplicates, unknown categories, empty fields, and incomplete skin-tone arrays.
        let mixedPayload = Data(#"""
        {
          "v": 1,
          "e": [
            {"g": "👍", "n": "Thumbs Up", "k": ["+1"], "c": "people", "t": ["👍🏻", "👍🏼"]},
            {"g": "👍", "n": "Duplicate Thumbs", "k": [], "c": "people"},
            {"g": "", "n": "Empty Glyph", "k": [], "c": "people"},
            {"g": "🔥", "n": "", "k": [], "c": "travel"},
            {"g": "🚀", "n": "Bad Cat", "k": [], "c": "all"}
          ]
        }
        """#.utf8)
        let sanitized = LauncherEmojiIndex(data: mixedPayload)
        XCTAssertEqual(sanitized.entries.count, 1)
        XCTAssertEqual(sanitized.entries[0].baseGlyph, "👍")
        XCTAssertFalse(sanitized.entries[0].supportsSkinTone)
        XCTAssertNil(sanitized.entries[0].skinToneVariants)
    }
}
