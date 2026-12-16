import Foundation

/// Pure 2D grid state and section-aware keyboard navigation for Emoji & Symbols mode.
struct LauncherEmojiGridState: Equatable, Sendable {
    var category: LauncherEmojiCategory = .all
    private(set) var sections: [LauncherEmojiSection] = []
    private(set) var selectedIndexPath: IndexPath?

    var selectedEntry: LauncherEmojiEntry? {
        guard let indexPath = selectedIndexPath, isValid(indexPath) else { return nil }
        return sections[indexPath.section].entries[indexPath.item]
    }

    func isValid(_ indexPath: IndexPath) -> Bool {
        sections.indices.contains(indexPath.section)
            && sections[indexPath.section].entries.indices.contains(indexPath.item)
    }

    mutating func clear() {
        sections = []
        selectedIndexPath = nil
    }

    @discardableResult
    mutating func select(_ indexPath: IndexPath) -> Bool {
        guard isValid(indexPath) else { return false }
        let changed = selectedIndexPath != indexPath
        selectedIndexPath = indexPath
        return changed
    }

    mutating func reload(sections newSections: [LauncherEmojiSection], preservingSelection: Bool) {
        let previousEntryID = preservingSelection ? selectedEntry?.id : nil
        sections = newSections
        if let previousEntryID, let preserved = indexPath(forEntryID: previousEntryID) {
            selectedIndexPath = preserved
        } else {
            selectedIndexPath = firstIndexPath()
        }
    }

    @discardableResult
    mutating func moveHorizontally(delta: Int) -> Bool {
        guard !sections.isEmpty else { return false }
        guard let current = selectedIndexPath else {
            return updateSelection(firstIndexPath())
        }
        let nextItem = current.item + delta
        let count = sections[current.section].entries.count
        if (0..<count).contains(nextItem) {
            return updateSelection(IndexPath(item: nextItem, section: current.section))
        }
        if delta > 0,
           current.section + 1 < sections.count,
           !sections[current.section + 1].entries.isEmpty {
            return updateSelection(IndexPath(item: 0, section: current.section + 1))
        }
        if delta < 0, current.section > 0 {
            let prevCount = sections[current.section - 1].entries.count
            if prevCount > 0 {
                return updateSelection(IndexPath(item: prevCount - 1, section: current.section - 1))
            }
        }
        return false
    }

    @discardableResult
    mutating func moveVertically(delta: Int, columns: Int) -> Bool {
        guard !sections.isEmpty, columns > 0 else { return false }
        guard let current = selectedIndexPath else {
            return updateSelection(firstIndexPath())
        }
        let count = sections[current.section].entries.count
        let row = current.item / columns
        let col = current.item % columns
        let lastRow = max(0, (count - 1) / columns)

        if delta > 0 {
            if row < lastRow {
                return updateSelection(IndexPath(item: min((row + 1) * columns + col, count - 1), section: current.section))
            }
            if current.section + 1 < sections.count {
                let nextCount = sections[current.section + 1].entries.count
                if nextCount > 0 {
                    return updateSelection(IndexPath(item: min(col, nextCount - 1), section: current.section + 1))
                }
            }
            return false
        }

        if row > 0 {
            return updateSelection(IndexPath(item: (row - 1) * columns + col, section: current.section))
        }
        if current.section > 0 {
            let prevCount = sections[current.section - 1].entries.count
            if prevCount > 0 {
                let prevLastRow = (prevCount - 1) / columns
                return updateSelection(IndexPath(item: min(prevLastRow * columns + col, prevCount - 1), section: current.section - 1))
            }
        }
        return false
    }

    /// Returns the query text after a leading `:` mode prefix (stripping one optional space),
    /// or `nil` when `rawQuery` does not start with `:`.
    static func prefixRemainder(from rawQuery: String) -> String? {
        let strippedLeading = rawQuery.drop { $0 == " " || $0 == "\t" }
        guard strippedLeading.first == ":" else { return nil }
        var remainder = strippedLeading.dropFirst()
        if remainder.first == " " {
            remainder = remainder.dropFirst()
        }
        return String(remainder)
    }

    private func firstIndexPath() -> IndexPath? {
        for (sectionIndex, section) in sections.enumerated() where !section.entries.isEmpty {
            return IndexPath(item: 0, section: sectionIndex)
        }
        return nil
    }

    private func indexPath(forEntryID id: String) -> IndexPath? {
        for (sectionIndex, section) in sections.enumerated() {
            if let itemIndex = section.entries.firstIndex(where: { $0.id == id }) {
                return IndexPath(item: itemIndex, section: sectionIndex)
            }
        }
        return nil
    }

    private mutating func updateSelection(_ next: IndexPath?) -> Bool {
        guard next != selectedIndexPath else { return false }
        selectedIndexPath = next
        return true
    }
}
