import AppKit

/// Maps the separate note-row editors into one contiguous character space for `NSTextFinder`.
struct MeetingNotesFindIndex: Equatable {
    struct Segment: Equatable {
        let entryID: UUID
        let range: NSRange
        let text: String
    }

    let segments: [Segment]
    let totalLength: Int

    init(entries: [MeetingNoteEntry]) {
        var segments: [Segment] = []
        var offset = 0
        for entry in entries {
            let length = (entry.text as NSString).length
            guard length > 0 else { continue }
            segments.append(Segment(entryID: entry.id, range: NSRange(location: offset, length: length), text: entry.text))
            offset += length
        }
        self.segments = segments
        self.totalLength = offset
    }

    func segment(at characterIndex: Int) -> Segment? {
        segments.first { NSLocationInRange(characterIndex, $0.range) }
    }

    func localRange(for range: NSRange) -> (entryID: UUID, range: NSRange)? {
        guard let segment = segment(at: range.location) else { return nil }
        let localLocation = range.location - segment.range.location
        let maxLength = segment.range.length - localLocation
        let localLength = min(range.length, max(0, maxLength))
        return (segment.entryID, NSRange(location: localLocation, length: localLength))
    }

    func globalRange(for entryID: UUID, localRange: NSRange) -> NSRange? {
        guard let segment = segments.first(where: { $0.entryID == entryID }) else { return nil }
        let clampedLocation = min(max(0, localRange.location), segment.range.length)
        let clampedLength = min(max(0, localRange.length), segment.range.length - clampedLocation)
        return NSRange(location: segment.range.location + clampedLocation, length: clampedLength)
    }
}

/// Bridges `NSTextFinder` to `MeetingTypedNotesView`'s multi-row editors.
/// Tracks the active find selection independently of `window.firstResponder`, because the find bar's
/// search field holds first responder while the user steps through matches.
@MainActor
final class NotesTextFinderClient: NSObject, NSTextFinderClient {
    weak var owner: MeetingTypedNotesView?
    private var activeSelection: (entryID: UUID, range: NSRange)?

    var isSelectable: Bool { true }
    var isEditable: Bool { false }
    var allowsMultipleSelection: Bool { false }

    func resetSelectionFromFocusedEditor() {
        if let editor = owner?.focusedEditor() {
            activeSelection = (editor.entryID, editor.selectedRange())
        } else {
            activeSelection = nil
        }
    }

    func clearSelection() {
        activeSelection = nil
    }

    func stringLength() -> Int {
        owner?.findIndex.totalLength ?? 0
    }

    func string(at characterIndex: Int, effectiveRange outRange: NSRangePointer,
                endsWithSearchBoundary outFlag: UnsafeMutablePointer<ObjCBool>) -> String {
        outFlag.pointee = true
        guard let segment = owner?.findIndex.segment(at: characterIndex) else {
            outRange.pointee = NSRange(location: characterIndex, length: 0)
            return ""
        }
        outRange.pointee = segment.range
        return segment.text
    }

    var firstSelectedRange: NSRange {
        guard let owner else { return NSRange(location: 0, length: 0) }
        if let active = activeSelection,
           let range = owner.findIndex.globalRange(for: active.entryID, localRange: active.range) {
            return range
        }
        if let editor = owner.focusedEditor(),
           let range = owner.findIndex.globalRange(for: editor.entryID, localRange: editor.selectedRange()) {
            return range
        }
        return NSRange(location: 0, length: 0)
    }

    var selectedRanges: [NSValue] {
        get { [NSValue(range: firstSelectedRange)] }
        set {
            guard let owner, let range = newValue.first?.rangeValue,
                  let local = owner.findIndex.localRange(for: range),
                  let editor = owner.editor(for: local.entryID) else { return }
            if let previous = activeSelection, previous.entryID != local.entryID,
               let previousEditor = owner.editor(for: previous.entryID) {
                previousEditor.setSelectedRange(NSRange(location: 0, length: 0))
            }
            activeSelection = local
            editor.setSelectedRange(local.range)
        }
    }

    func scrollRangeToVisible(_ range: NSRange) {
        guard let owner, let local = owner.findIndex.localRange(for: range) else { return }
        owner.scrollToMatch(entryID: local.entryID, localRange: local.range)
    }

    var visibleCharacterRanges: [NSValue] {
        guard let owner else { return [] }
        let visibleIDs = owner.visibleEntryIDs()
        return owner.findIndex.segments
            .filter { visibleIDs.contains($0.entryID) }
            .map { NSValue(range: $0.range) }
    }

    func contentView(at index: Int, effectiveCharacterRange outRange: NSRangePointer) -> NSView {
        guard let owner, let segment = owner.findIndex.segment(at: index),
              let editor = owner.editor(for: segment.entryID) else {
            outRange.pointee = NSRange(location: index, length: 0)
            return owner ?? NSView()
        }
        outRange.pointee = segment.range
        return editor
    }

    func rects(forCharacterRange range: NSRange) -> [NSValue]? {
        guard let owner, let local = owner.findIndex.localRange(for: range),
              let editor = owner.editor(for: local.entryID),
              let layoutManager = editor.layoutManager, let textContainer = editor.textContainer else { return nil }
        layoutManager.ensureLayout(for: textContainer)
        let glyphRange = layoutManager.glyphRange(forCharacterRange: local.range, actualCharacterRange: nil)
        var rect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
        rect.origin.x += editor.textContainerOrigin.x
        rect.origin.y += editor.textContainerOrigin.y
        return [NSValue(rect: rect)]
    }
}
