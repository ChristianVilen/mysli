import AppKit
import ApplicationServices
import NaturalLanguage

protocol DictationContextNode {
    var role: String? { get }
    var subrole: String? { get }
    var protected: Bool? { get }
    var selection: CFRange? { get }
    func string(for range: CFRange) -> String?
}

protocol DictationContextAccessibility {
    var trusted: Bool { get }
    /// The focused element of the app. Nil when it cannot be read within 0.1 s. The field is nil when its window,
    /// role, or frame cannot be read in that time.
    func focus(pid: Int32) -> (field: DictationField?, node: any DictationContextNode)?
}

struct DictationFrontApp {
    let pid: Int32
    let name: String

    @MainActor
    static func current() -> Self? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        return Self(pid: app.processIdentifier, name: app.localizedName ?? "")
    }
}

/// The focused element of an app, in a form that two reads can compare.
struct DictationField {
    let element: AnyHashable
    let window: AnyHashable
    let role: String
    let frame: CGRect

    /// For an AXUIElement, `==` is CFEqual. Web and Electron apps can give a new element for the same field
    /// over time, so the same window, role, and frame also count as the same field.
    func isSame(as other: Self) -> Bool {
        element == other.element || (window == other.window && role == other.role && frame == other.frame)
    }
}

/// Where a dictation goes, as it was at key release.
struct DictationTarget {
    let app: DictationFrontApp?
    /// Nil when Accessibility is off or the field could not be read. Then only the app counts.
    let field: DictationField?
    let precedingText: String?
}

protocol DictationTargeting {
    /// Makes no call to the target app, so key release can call it.
    @MainActor func frontApp() -> DictationFrontApp?
    /// Reads the focused field of the app off the main actor, and the text before the cursor while the user shares it.
    @MainActor func target(in app: DictationFrontApp?) async -> DictationTarget
    /// Reads off the main actor. Nil when Accessibility is off or the field cannot be read within 0.1 s.
    @MainActor func focusedField(pid: Int32) async -> DictationField?
}

struct DictationContext {
    private let knownWords: KnownWordsFile
    private let nearbyText: @MainActor () -> Bool
    private let polishTool: @MainActor () -> DictationPolishTool
    private let readFrontApp: @MainActor () -> DictationFrontApp?
    private let accessibility: any DictationContextAccessibility

    init(knownWords: KnownWordsFile, nearbyText: @escaping @MainActor () -> Bool,
         polishTool: @escaping @MainActor () -> DictationPolishTool = { .claudeCode },
         frontApp: @escaping @MainActor () -> DictationFrontApp? = { DictationFrontApp.current() },
         accessibility: any DictationContextAccessibility = DictationAXContext()) {
        self.knownWords = knownWords
        self.nearbyText = nearbyText
        self.polishTool = polishTool
        self.readFrontApp = frontApp
        self.accessibility = accessibility
    }

    @concurrent
    func prepareText(_ heard: String, languageCode: String? = "en", for target: DictationTarget) async -> DictationPreparation? {
        let list = knownWords.read()
        let isEnglish = languageCode?.lowercased() == "en"
        guard let prepared = DictationText.local(heard, knownWords: list, spokenFormatting: isEnglish) else { return nil }
        let local: PasteText
        switch prepared {
        case .final(let text): return .final(text)
        case .prose(let text): local = text
        }
        if await polishTool() == .localOnly { return .final(local) }
        var seen = Set<String>()
        let spellings = (list.words.map(\.right) + list.correctAsHeard.map(\.text))
            .filter { seen.insert($0).inserted }
        let preceding = Self.filteredPrecedingText(target.precedingText, for: local.value, languageCode: languageCode)
        return .polish(DictationPolishRequest(localText: local, correctSpellings: spellings,
                                             appName: target.app?.name ?? "", precedingText: preceding,
                                             isEnglish: isEnglish))
    }

    /// Drops cursor prefix context when its detected language clearly differs from the dictated text,
    /// so surrounding text in another language cannot pull the polish model into translating.
    static func filteredPrecedingText(_ preceding: String?, for localText: String, languageCode: String?) -> String? {
        guard let preceding, !preceding.isEmpty else { return nil }
        guard let prefixLanguage = confidentLanguage(of: preceding, minimumConfidence: 0.70) else { return preceding }
        let dictatedLanguage = languageCode?.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init)
            ?? confidentLanguage(of: localText, minimumConfidence: 0.70)
        guard let dictatedLanguage, !dictatedLanguage.isEmpty else { return preceding }
        return prefixLanguage == dictatedLanguage ? preceding : nil
    }

    private static func confidentLanguage(of text: String, minimumConfidence: Double) -> String? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        let hypotheses = recognizer.languageHypotheses(withMaximum: 1)
        guard let (language, confidence) = hypotheses.first,
              language != .undetermined,
              confidence >= minimumConfidence else { return nil }
        return language.rawValue.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init)
    }

    static func precedingText(in node: any DictationContextNode) -> String? {
        guard let role = node.role, ["AXTextField", "AXTextArea"].contains(role),
              let subrole = node.subrole, subrole != "AXSecureTextField",
              node.protected == false,
              let selection = node.selection,
              selection.location >= 0, selection.length >= 0,
              selection.length <= Int.max - selection.location else { return nil }
        let count = min(selection.location, 500)
        guard count > 0 else { return nil }
        let start = selection.location - count
        guard let text = node.string(for: CFRange(location: start, length: count)),
              text.utf16.count == count,
              !text.unicodeScalars.contains(where: { $0.value == 0xFFFD }) else { return nil }
        // A range can start inside a grapheme. Discard that first cluster when truncated.
        let prefix = start > 0 ? String(text.dropFirst()) : text
        return prefix.isEmpty ? nil : String(prefix.suffix(500))
    }
}

extension DictationContext: DictationTargeting {
    @MainActor func frontApp() -> DictationFrontApp? { readFrontApp() }

    @MainActor func target(in app: DictationFrontApp?) async -> DictationTarget {
        await readTarget(in: app, sharingText: polishTool() != .localOnly && nearbyText())
    }

    @MainActor func focusedField(pid: Int32) async -> DictationField? {
        await readField(pid: pid)
    }

    @concurrent
    private func readTarget(in app: DictationFrontApp?, sharingText: Bool) async -> DictationTarget {
        guard let app, accessibility.trusted, let focus = accessibility.focus(pid: app.pid) else {
            return DictationTarget(app: app, field: nil, precedingText: nil)
        }
        return DictationTarget(app: app, field: focus.field,
                               precedingText: sharingText ? Self.precedingText(in: focus.node) : nil)
    }

    @concurrent
    private func readField(pid: Int32) async -> DictationField? {
        guard accessibility.trusted else { return nil }
        return accessibility.focus(pid: pid)?.field
    }
}

private struct DictationAXContext: DictationContextAccessibility {
    var trusted: Bool { AXIsProcessTrusted() }

    func focus(pid: Int32) -> (field: DictationField?, node: any DictationContextNode)? {
        let deadline = ContinuousClock.now + .milliseconds(100)
        let app = AXUIElementCreateApplication(pid)
        guard AXUIElementSetMessagingTimeout(app, 0.1) == .success else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let element = unsafeBitCast(value, to: AXUIElement.self)
        let field = Self.field(of: element, until: deadline)
        guard AXUIElementSetMessagingTimeout(element, 0.1) == .success else { return nil }
        return (field, DictationAXNode(element: element))
    }

    /// Reads the window, role, and frame in one message, in the time that is left of the 0.1 s.
    private static func field(of element: AXUIElement, until deadline: ContinuousClock.Instant) -> DictationField? {
        let left = ContinuousClock.now.duration(to: deadline) / .seconds(1)
        guard left > 0, AXUIElementSetMessagingTimeout(element, Float(left)) == .success else { return nil }
        let names = [kAXWindowAttribute, kAXRoleAttribute, kAXPositionAttribute, kAXSizeAttribute] as CFArray
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, names, .stopOnError, &values) == .success,
              let values = values as? [AnyObject], values.count == 4,
              CFGetTypeID(values[0]) == AXUIElementGetTypeID(), let role = values[1] as? String,
              let origin = value(values[2], .cgPoint, empty: CGPoint.zero),
              let size = value(values[3], .cgSize, empty: CGSize.zero) else { return nil }
        let window = unsafeBitCast(values[0], to: AXUIElement.self)
        return DictationField(element: element, window: window, role: role, frame: CGRect(origin: origin, size: size))
    }

    private static func value<T: BitwiseCopyable>(_ object: AnyObject, _ type: AXValueType, empty: T) -> T? {
        guard CFGetTypeID(object) == AXValueGetTypeID() else { return nil }
        let axValue = unsafeBitCast(object, to: AXValue.self)
        var result = empty
        guard AXValueGetType(axValue) == type, AXValueGetValue(axValue, type, &result) else { return nil }
        return result
    }
}

struct DictationAXNode: DictationContextNode {
    private let attribute: (String) -> CFTypeRef?
    private let readString: (CFRange) -> String?

    init(attribute: @escaping (String) -> CFTypeRef?, readString: @escaping (CFRange) -> String? = { _ in nil }) {
        self.attribute = attribute
        self.readString = readString
    }

    init(element: AXUIElement) {
        self.init(attribute: { name in
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
            return value
        }, readString: { range in
            var range = range
            guard let parameter = AXValueCreate(.cfRange, &range) else { return nil }
            var value: CFTypeRef?
            guard AXUIElementCopyParameterizedAttributeValue(element, kAXStringForRangeParameterizedAttribute as CFString,
                                                             parameter, &value) == .success else { return nil }
            return value as? String
        })
    }
    var role: String? { attribute(kAXRoleAttribute) as? String }
    var subrole: String? { attribute(kAXSubroleAttribute) as? String }
    var protected: Bool? {
        guard let value = attribute(NSAccessibility.Attribute.containsProtectedContent.rawValue),
              CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
        return (value as? Bool)
    }
    var selection: CFRange? {
        guard let value = attribute(kAXSelectedTextRangeAttribute), CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        let axValue = unsafeBitCast(value, to: AXValue.self)
        guard AXValueGetType(axValue) == .cfRange else { return nil }
        var range = CFRange()
        guard AXValueGetValue(axValue, .cfRange, &range) else { return nil }
        return range
    }

    func string(for range: CFRange) -> String? {
        readString(range)
    }
}
