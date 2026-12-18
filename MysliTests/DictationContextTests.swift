import XCTest
@testable import Mysli

final class DictationContextTests: XCTestCase {
    @MainActor
    func testContextComesFromTheKeyReleaseAndPreparationReadsNothingNew() async {
        let ax = ContextAX()
        let editor = ContextNode()
        editor.selection = CFRange(location: 6, length: 0)
        editor.text = "before"
        ax.node = editor
        var app = DictationFrontApp(pid: 1, name: "Editor")
        var appReads = 0
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let context = DictationContext(knownWords: KnownWordsFile(url: { url }), nearbyText: { true },
            frontApp: { appReads += 1; return app }, accessibility: ax)
        let target = await context.target(in: context.frontApp())
        app = .init(pid: 2, name: "Chat")
        let chat = ContextNode()
        chat.selection = CFRange(location: 11, length: 0)
        chat.text = "in the chat"
        ax.node = chat
        guard case .polish(let request)? = await context.prepareText("please send this", for: target) else {
            return XCTFail("Expected prose to need polish")
        }
        XCTAssertEqual(request.appName, "Editor")
        XCTAssertEqual(request.precedingText, "before")
        guard case .final(let command)? = await context.prepareText("git push", for: target) else {
            return XCTFail("Expected final local text")
        }
        XCTAssertEqual(command.value, "git push")
        XCTAssertEqual(appReads, 1)
        XCTAssertEqual(ax.focusReads, [1])
    }

    func testAFieldIsTheSameByItsElementOrByItsWindowRoleAndFrame() {
        let frame = CGRect(x: 10, y: 20, width: 300, height: 40)
        let field = DictationField(element: 1, window: 10, role: "AXTextArea", frame: frame)
        XCTAssertTrue(field.isSame(as: DictationField(element: 1, window: 11, role: "AXGroup", frame: .zero)))
        XCTAssertTrue(field.isSame(as: DictationField(element: 2, window: 10, role: "AXTextArea", frame: frame)))
        XCTAssertFalse(field.isSame(as: DictationField(element: 2, window: 10, role: "AXTextArea",
                                                       frame: frame.offsetBy(dx: 0, dy: 40))))
        XCTAssertFalse(field.isSame(as: DictationField(element: 2, window: 11, role: "AXTextArea", frame: frame)))
        XCTAssertFalse(field.isSame(as: DictationField(element: 2, window: 10, role: "AXTextField", frame: frame)))
    }

    func testNativeProtectionQueryUsesPublicAttributeAndRequiresBoolean() {
        let cases: [(CFTypeRef?, Bool?)] = [(kCFBooleanFalse, false), (kCFBooleanTrue, true), ("false" as CFString, nil), (nil, nil)]
        for (value, expected) in cases {
            let node = DictationAXNode(attribute: { name in
                name == "AXContainsProtectedContent" ? value : nil
            })
            XCTAssertEqual(node.protected, expected)
        }
    }

    func testRangeReadUsesSelectionStartAndRejectsUnsafeFields() {
        let node = ContextNode()
        node.selection = CFRange(location: 700, length: 20)
        node.text = String(repeating: "a", count: 500)
        XCTAssertEqual(DictationContext.precedingText(in: node), String(repeating: "a", count: 499))
        XCTAssertEqual(node.ranges.map(\.location), [200])
        XCTAssertEqual(node.ranges.map(\.length), [500])

        // Standard NSTextView/NSTextField and Electron editors omit subrole and AXContainsProtectedContent.
        node.subrole = nil
        node.protected = nil
        node.ranges = []
        XCTAssertEqual(DictationContext.precedingText(in: node), String(repeating: "a", count: 499))
        XCTAssertEqual(node.ranges.count, 1)

        node.protected = true
        node.ranges = []
        node.selectionReads = 0
        XCTAssertNil(DictationContext.precedingText(in: node))
        XCTAssertTrue(node.ranges.isEmpty)
        XCTAssertEqual(node.selectionReads, 0)

        for protection in [false, nil] as [Bool?] {
            node.protected = protection
            node.subrole = "AXSecureTextField"
            node.ranges = []
            node.selectionReads = 0
            XCTAssertNil(DictationContext.precedingText(in: node))
            XCTAssertTrue(node.ranges.isEmpty)
            XCTAssertEqual(node.selectionReads, 0)
        }
    }

    func testMalformedRangesAndUnicode() {
        let node = ContextNode()
        for range in [CFRange(location: -1, length: 0), CFRange(location: 2, length: -1),
                      CFRange(location: Int.max, length: 1)] {
            node.selection = range
            XCTAssertNil(DictationContext.precedingText(in: node))
        }
        XCTAssertTrue(node.ranges.isEmpty)
        node.selection = CFRange(location: 5, length: 0)
        node.text = "a😀éz"
        XCTAssertEqual(DictationContext.precedingText(in: node), "a😀éz")
        node.text = "too long"
        XCTAssertNil(DictationContext.precedingText(in: node))
        node.selection = CFRange(location: 502, length: 0)
        node.text = "\u{FFFD}" + String(repeating: "a", count: 499)
        XCTAssertNil(DictationContext.precedingText(in: node))
        node.text = "\u{301}" + String(repeating: "a", count: 499)
        XCTAssertEqual(DictationContext.precedingText(in: node), String(repeating: "a", count: 499))
    }

    @MainActor
    func testPreparationReadsCurrentWordsAndPreservesCommandData() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("words.md")
        try "- kestrell → **Kestrel** ✓ (2026-11-10 private note)\n## Correct as heard\n- Mysli (secret)\n- Kestrel\n".write(to: url, atomically: true, encoding: .utf8)
        let context = DictationContext(knownWords: KnownWordsFile(url: { url }), nearbyText: { false },
                                       accessibility: ContextAX())
        let target = DictationTarget(app: .init(pid: 123, name: "Editor"), field: nil, precedingText: nil)
        let prepared = await context.prepareText("git checkout kestrell", for: target)
        guard case .final(let command)? = prepared else { return XCTFail("Expected a final command") }
        XCTAssertEqual(command.value, "git checkout kestrell")
        let prose = await context.prepareText("please send kestrell", for: target)
        guard case .polish(let first)? = prose else { return XCTFail("Expected prose to need polish") }
        XCTAssertEqual(first.localText.value, "Please send Kestrel.")
        XCTAssertEqual(first.correctSpellings, ["Kestrel", "Mysli"])
        XCTAssertEqual(first.appName, "Editor")
        XCTAssertNil(first.precedingText)
        try "## Correct as heard\n- Updated\n".write(to: url, atomically: true, encoding: .utf8)
        guard case .polish(let second)? = await context.prepareText("please send this", for: target) else {
            return XCTFail("Expected prose to need polish")
        }
        XCTAssertEqual(second.correctSpellings, ["Updated"])
        XCTAssertEqual(second.localText.value, "Please send this.")
        let empty = await context.prepareText("um.", for: target)
        XCTAssertNil(empty)
    }

    @MainActor
    func testMissingGrantAndReadFailureKeepTheAppWithoutAField() async {
        let ax = ContextAX()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let context = DictationContext(knownWords: KnownWordsFile(url: { url }),
                                      nearbyText: { true }, frontApp: { .init(pid: 123, name: "Editor") }, accessibility: ax)
        ax.trusted = false
        let denied = await context.target(in: context.frontApp())
        XCTAssertEqual(denied.app?.name, "Editor")
        XCTAssertNil(denied.field)
        XCTAssertNil(denied.precedingText)
        let deniedField = await context.focusedField(pid: 123)
        XCTAssertNil(deniedField)
        XCTAssertEqual(ax.focusReads, [])
        ax.trusted = true
        let failed = await context.target(in: context.frontApp())
        XCTAssertEqual(failed.app?.name, "Editor")
        XCTAssertNil(failed.field)
        XCTAssertNil(failed.precedingText)
        XCTAssertEqual(ax.focusReads, [123])
    }

    @MainActor
    func testTheFieldIsAlwaysReadButNearbyTextOnlyWhileTheUserSharesIt() async {
        let ax = ContextAX()
        let node = ContextNode()
        node.selection = CFRange(location: 6, length: 8)
        node.text = "before"
        ax.node = node
        let app = DictationFrontApp(pid: 1, name: "Editor")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let on = DictationContext(knownWords: KnownWordsFile(url: { url }), nearbyText: { true },
                                  frontApp: { app }, accessibility: ax)
        let shared = await on.target(in: app)
        XCTAssertNotNil(shared.field)
        XCTAssertEqual(shared.precedingText, "before")
        XCTAssertEqual(node.ranges.map(\.length), [6])
        node.ranges = []
        let off = DictationContext(knownWords: KnownWordsFile(url: { url }), nearbyText: { false },
                                   frontApp: { app }, accessibility: ax)
        let unshared = await off.target(in: app)
        XCTAssertNotNil(unshared.field)
        XCTAssertNil(unshared.precedingText)
        XCTAssertTrue(node.ranges.isEmpty)
        XCTAssertEqual(ax.focusReads, [1, 1])
    }

    func testLocalOnlySkipsPolishAndNearbyTextAndNonEnglishSkipsSpokenFormatting() async {
        let ax = ContextAX()
        let node = ContextNode()
        node.selection = CFRange(location: 6, length: 0)
        node.text = "before"
        ax.node = node
        let app = DictationFrontApp(pid: 1, name: "Editor")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let localOnly = DictationContext(knownWords: KnownWordsFile(url: { url }), nearbyText: { true },
                                         polishTool: { .localOnly }, frontApp: { app }, accessibility: ax)
        let target = await localOnly.target(in: app)
        XCTAssertNil(target.precedingText)
        XCTAssertTrue(node.ranges.isEmpty)

        let prepared = await localOnly.prepareText("hello comma world", languageCode: "en", for: target)
        if case .final(let text) = prepared {
            XCTAssertEqual(text.value, "Hello, world.")
        } else { XCTFail("Expected final text for Local only") }

        let finnish = await localOnly.prepareText("moi comma maailma", languageCode: "fi", for: target)
        if case .final(let text) = finnish {
            XCTAssertEqual(text.value, "Moi comma maailma.")
        } else { XCTFail("Expected final text without English spoken formatting") }
    }
}

private final class ContextNode: DictationContextNode {
    var role: String? = "AXTextArea"
    var subrole: String? = "AXUnknown"
    var protected: Bool? = false
    var selectionReads = 0
    var selectionValue: CFRange? = CFRange(location: 0, length: 0)
    var selection: CFRange? {
        get { selectionReads += 1; return selectionValue }
        set { selectionValue = newValue }
    }
    var text: String? = ""
    var ranges: [CFRange] = []
    func string(for range: CFRange) -> String? { ranges.append(range); return text }
}

private final class ContextAX: DictationContextAccessibility {
    var trusted = true
    var focusReads: [Int32] = []
    var node: ContextNode?
    func focus(pid: Int32) -> (field: DictationField?, node: any DictationContextNode)? {
        focusReads.append(pid)
        return node.map { (DictationField(element: ObjectIdentifier($0), window: 0, role: "AXTextArea", frame: .zero), $0) }
    }
}
