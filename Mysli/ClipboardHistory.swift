import Foundation

/// Pure, side-effect-free model of the recorded clipboard history. Newest
/// item first. No AppKit, no pasteboard access — the controller adapts this
/// to the real `NSPasteboard`.
struct ClipboardHistory {
    static let maxItems = 100

    /// Total byte budget summed across all stored items (images and text).
    static let maxImageBytes = 100_000_000

    /// A single item's payload must not exceed this to be accepted at all.
    /// Must stay below `maxImageBytes`: `add` assumes a single accepted item can never
    /// alone exceed the byte budget, so evicting one oldest item at a time is always
    /// enough to fall back under it.
    static let maxItemBytes = 50_000_000

    private let maxImageBytes: Int
    private let maxItemBytes: Int

    private(set) var items: [ClipboardItem] = []

    init(maxImageBytes: Int = Self.maxImageBytes, maxItemBytes: Int = Self.maxItemBytes) {
        assert(maxItemBytes < maxImageBytes,
               "a single accepted item must never alone exceed the image byte budget")
        self.maxImageBytes = maxImageBytes
        self.maxItemBytes = maxItemBytes
    }

    /// Inserts at the front. When an item's hash already matches one
    /// already in the history, the existing entry is *replaced* by the new
    /// item — not merely moved to the front. Because `contentHash` is
    /// derived only from the plain-text (or PNG) bytes, re-copying the same
    /// text under a different set of rich flavors (say, plain the second
    /// time after rich the first) discards the stored RTF/HTML data in
    /// favor of whatever the new copy carries, and `copiedAt` updates to
    /// the new copy's date. Empty or whitespace-only text is skipped.
    /// An item whose `byteCost` exceeds `maxItemBytes`
    /// is refused outright and the history is left unchanged. After
    /// inserting, the oldest item is evicted if the count now exceeds the
    /// item cap. While the total byte budget is still exceeded, the oldest
    /// images are evicted, one at a time, and then the oldest text. The new
    /// item itself always stays. Returns whether the history took the item.
    @discardableResult
    mutating func add(_ item: ClipboardItem) -> Bool {
        if case .text(let plain, _, _) = item.kind,
           plain.rangeOfCharacter(from: .whitespacesAndNewlines.inverted) == nil {
            return false
        }
        guard item.byteCost <= maxItemBytes else { return false }

        if let existingIndex = items.firstIndex(where: { $0.contentHash == item.contentHash }) {
            items.remove(at: existingIndex)
        }
        items.insert(item, at: 0)

        if items.count > Self.maxItems {
            items.removeLast()
        }

        while totalBytes > maxImageBytes, items.count > 1 {
            // Newest first. The item at 0 is the new copy, and it fits the budget alone.
            let older = items.indices.dropFirst()
            items.remove(at: older.last(where: { items[$0].isImage }) ?? items.count - 1)
        }
        return true
    }

    mutating func remove(hash: String) {
        guard let index = items.firstIndex(where: { $0.contentHash == hash }) else { return }
        items.remove(at: index)
    }

    mutating func clear() {
        items.removeAll()
    }

    /// Empty query returns everything; otherwise a case-insensitive
    /// substring match against each item's `previewLabel`.
    func filtered(query: String) -> [ClipboardItem] {
        guard !query.isEmpty else { return items }
        return items.filter { $0.previewLabel.range(of: query, options: .caseInsensitive) != nil }
    }

    private var totalBytes: Int {
        items.reduce(0) { $0 + $1.byteCost }
    }
}
