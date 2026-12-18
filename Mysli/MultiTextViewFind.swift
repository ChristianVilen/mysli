import AppKit

/// Maps separate `NSTextView` instances into one contiguous character space for `NSTextFinder`.
struct MultiTextViewFindIndex<Section: Hashable>: Equatable {
    struct Segment: Equatable {
        let section: Section
        let range: NSRange
        let text: String
    }

    let segments: [Segment]
    let totalLength: Int

    init(sections: [(section: Section, text: String)]) {
        var segments: [Segment] = []
        var offset = 0
        for item in sections {
            let length = (item.text as NSString).length
            guard length > 0 else { continue }
            segments.append(Segment(section: item.section, range: NSRange(location: offset, length: length), text: item.text))
            offset += length
        }
        self.segments = segments
        self.totalLength = offset
    }

    func segment(at characterIndex: Int) -> Segment? {
        segments.first { NSLocationInRange(characterIndex, $0.range) }
    }

    func localRange(for range: NSRange) -> (section: Section, range: NSRange)? {
        guard let segment = segment(at: range.location) else { return nil }
        let localLocation = range.location - segment.range.location
        let maxLength = segment.range.length - localLocation
        let localLength = min(range.length, max(0, maxLength))
        return (segment.section, NSRange(location: localLocation, length: localLength))
    }

    func globalRange(for section: Section, localRange: NSRange) -> NSRange? {
        guard let segment = segments.first(where: { $0.section == section }) else { return nil }
        let clampedLocation = min(max(0, localRange.location), segment.range.length)
        let clampedLength = min(max(0, localRange.length), segment.range.length - clampedLocation)
        return NSRange(location: segment.range.location + clampedLocation, length: clampedLength)
    }
}

/// Bridges `NSTextFinder` across multiple `NSTextView` instances inside one scroll view.
/// Tracks the active find selection independently of `window.firstResponder`, because the find bar's
/// search field holds first responder while the user steps through matches.
/// AppKit calls `NSTextFinderClient` only on the main thread, but the SDK does not mark the protocol
/// `@MainActor`, so the conformance is `@preconcurrency`.
@MainActor
final class MultiTextViewFinderClient: NSObject, @preconcurrency NSTextFinderClient {
    private struct Binding {
        let fallbackView: () -> NSView
        let index: () -> MultiTextViewFindIndex<AnyHashable>
        let textView: (AnyHashable) -> NSTextView?
        let focused: () -> (section: AnyHashable, range: NSRange)?
        let visible: () -> Set<AnyHashable>
        let prepareReveal: (AnyHashable) -> Void
        let scrollToMatch: (AnyHashable, NSRange) -> Void
    }

    private var binding: Binding?
    private var activeSelection: (section: AnyHashable, range: NSRange)?

    var isSelectable: Bool { true }
    var isEditable: Bool { false }
    var allowsMultipleSelection: Bool { false }

    func bind<Section: Hashable>(
        fallbackView: @escaping () -> NSView,
        index: @escaping () -> MultiTextViewFindIndex<Section>,
        textView: @escaping (Section) -> NSTextView?,
        focused: @escaping () -> (section: Section, range: NSRange)?,
        visible: @escaping () -> Set<Section>,
        prepareReveal: @escaping (Section) -> Void = { _ in },
        scrollToMatch: @escaping (Section, NSRange) -> Void
    ) {
        // NSTextFinder asks for the index many times per search. Reuse the erased copy while the
        // typed index is unchanged.
        var lastTyped: MultiTextViewFindIndex<Section>?
        var lastErased = MultiTextViewFindIndex<AnyHashable>(sections: [])
        binding = Binding(
            fallbackView: fallbackView,
            index: {
                let typed = index()
                if typed != lastTyped {
                    lastTyped = typed
                    lastErased = MultiTextViewFindIndex(sections: typed.segments.map { (AnyHashable($0.section), $0.text) })
                }
                return lastErased
            },
            textView: { key in (key.base as? Section).flatMap(textView) },
            focused: { focused().map { (AnyHashable($0.section), $0.range) } },
            visible: { Set(visible().map(AnyHashable.init)) },
            prepareReveal: { key in if let section = key.base as? Section { prepareReveal(section) } },
            scrollToMatch: { key, range in if let section = key.base as? Section { scrollToMatch(section, range) } }
        )
    }

    func resetSelectionFromFocusedView() {
        activeSelection = binding?.focused()
    }

    func clearSelection() {
        activeSelection = nil
    }

    func stringLength() -> Int {
        binding?.index().totalLength ?? 0
    }

    func string(at characterIndex: Int, effectiveRange outRange: NSRangePointer,
                endsWithSearchBoundary outFlag: UnsafeMutablePointer<ObjCBool>) -> String {
        outFlag.pointee = true
        guard let segment = binding?.index().segment(at: characterIndex) else {
            outRange.pointee = NSRange(location: characterIndex, length: 0)
            return ""
        }
        outRange.pointee = segment.range
        return segment.text
    }

    var firstSelectedRange: NSRange {
        guard let binding else { return NSRange(location: 0, length: 0) }
        let index = binding.index()
        if let active = activeSelection,
           let range = index.globalRange(for: active.section, localRange: active.range) {
            return range
        }
        if let focused = binding.focused(),
           let range = index.globalRange(for: focused.section, localRange: focused.range) {
            return range
        }
        return NSRange(location: 0, length: 0)
    }

    var selectedRanges: [NSValue] {
        get { [NSValue(range: firstSelectedRange)] }
        set {
            guard let binding, let range = newValue.first?.rangeValue,
                  let local = binding.index().localRange(for: range) else { return }
            binding.prepareReveal(local.section)
            guard let textView = binding.textView(local.section) else { return }
            if let previous = activeSelection, previous.section != local.section,
               let previousView = binding.textView(previous.section) {
                previousView.setSelectedRange(NSRange(location: 0, length: 0))
            }
            activeSelection = local
            textView.setSelectedRange(local.range)
        }
    }

    func scrollRangeToVisible(_ range: NSRange) {
        guard let binding, let local = binding.index().localRange(for: range) else { return }
        binding.scrollToMatch(local.section, local.range)
    }

    var visibleCharacterRanges: [NSValue] {
        guard let binding else { return [] }
        let visible = binding.visible()
        return binding.index().segments
            .filter { visible.contains($0.section) }
            .map { NSValue(range: $0.range) }
    }

    func contentView(at index: Int, effectiveCharacterRange outRange: NSRangePointer) -> NSView {
        guard let binding, let segment = binding.index().segment(at: index),
              let textView = binding.textView(segment.section) else {
            outRange.pointee = NSRange(location: index, length: 0)
            return binding?.fallbackView() ?? NSView()
        }
        outRange.pointee = segment.range
        return textView
    }

    func rects(forCharacterRange range: NSRange) -> [NSValue]? {
        guard let binding, let local = binding.index().localRange(for: range),
              let textView = binding.textView(local.section),
              !textView.isHidden, !textView.frame.isEmpty,
              let layoutManager = textView.layoutManager, let textContainer = textView.textContainer else { return nil }
        layoutManager.ensureLayout(for: textContainer)
        let glyphRange = layoutManager.glyphRange(forCharacterRange: local.range, actualCharacterRange: nil)
        var rect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
        rect.origin.x += textView.textContainerOrigin.x
        rect.origin.y += textView.textContainerOrigin.y
        return [NSValue(rect: rect)]
    }
}
