import XCTest
@testable import Mysli

@MainActor
final class OllamaSettingsViewTests: XCTestCase {
    private static let suite = "OllamaSettingsViewTests"
    private var defaults: UserDefaults!
    private var settings: Settings!
    private var transport: FakeOllamaTransport!
    private var models: OllamaModels!

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: Self.suite)!
        defaults.removePersistentDomain(forName: Self.suite)
        settings = Settings(defaults: defaults, loginItem: FakeLoginItem())
        transport = FakeOllamaTransport(tags: #"{"models":[{"name":"llama3.1:8b"},{"name":"qwen3:4b"}]}"#)
        models = OllamaModels(transport: transport, port: { [settings] in settings!.ollamaPort })
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: Self.suite)
        super.tearDown()
    }

    private var stored: NSDictionary { (defaults.persistentDomain(forName: Self.suite) ?? [:]) as NSDictionary }

    private func fire(_ control: NSControl) {
        _ = control.sendAction(control.action, to: control.target)
    }

    private func makePage() -> AISettingsView {
        AISettingsView(settings: settings, apiKeys: APIKeys(store: InMemoryAPIKeyStore(), check: { _, _ in }),
                       shellPaths: .inert, ollamaModels: models, openURL: { _ in })
    }

    private var isLoading: Bool { if case .loading = models.state { true } else { false } }

    private func waitForList() async {
        let loaded = DictationTestGate<Void>()
        guard isLoading else { return }
        models.addObserver { [unowned self] in if !isLoading { loaded.resume(()) } }
        await loaded.value()
    }

    func testOpeningTheAIPageLoadsTheListOnceAndWritesNothing() async {
        settings.summaryTool = .ollama
        let before = stored
        let page = makePage()
        page.refresh()
        XCTAssertEqual(models.state, .idle)
        // The window calls this each time that it opens the AI page.
        page.lookForTools()
        await waitForList()
        page.refresh()

        XCTAssertEqual(transport.paths, ["/api/version", "/api/tags"])
        XCTAssertFalse(page.ollamaSection.isHiddenOrHasHiddenAncestor)
        XCTAssertEqual(stored, before)
    }

    func testWithAnotherToolThePageShowsNoOllamaAndLoadsNothing() {
        let page = makePage()
        page.lookForTools()
        XCTAssertEqual(models.state, .idle)
        XCTAssertTrue(page.ollamaSection.isHidden)
        XCTAssertFalse(page.controls.contains { $0 === page.ollamaSection.model })
    }

    func testChoosingOllamaLoadsTheListAndOnlyTheUserChoosesAModel() async {
        let page = makePage()
        page.summaryTool.selectItem(withTitle: SummaryTool.ollama.title)
        fire(page.summaryTool)
        await waitForList()

        let section = page.ollamaSection
        XCTAssertEqual(settings.summaryTool, .ollama)
        XCTAssertEqual(section.model.itemTitles, ["Choose a model", "llama3.1:8b", "qwen3:4b"])
        XCTAssertEqual(section.model.indexOfSelectedItem, 0)
        XCTAssertEqual(section.model.selectedItem?.isEnabled, false)
        XCTAssertNil(settings.ollamaModel)
        XCTAssertEqual(AISettingsView.summaryToolInWords(settings), "Ollama, no model chosen")
        XCTAssertTrue(section.status.stringValue.contains("No Ollama model is chosen"))
        XCTAssertTrue(page.summaryToolMissing.isHidden)

        var changes = 0
        page.onChange = { changes += 1 }
        section.model.selectItem(withTitle: "qwen3:4b")
        fire(section.model)
        XCTAssertEqual(changes, 1)
        XCTAssertEqual(settings.ollamaModel, "qwen3:4b")
        XCTAssertEqual(section.model.itemTitles, ["llama3.1:8b", "qwen3:4b"])
        XCTAssertEqual(AISettingsView.summaryToolInWords(settings), "Ollama with qwen3:4b")
        XCTAssertTrue(section.status.isHidden)
    }

    func testAChosenModelThatIsGoneStaysSelectedWithAWarning() async {
        settings.summaryTool = .ollama
        settings.ollamaModel = "gone:7b"
        let section = makePage().ollamaSection
        await models.refresh().value

        XCTAssertEqual(section.model.titleOfSelectedItem, "gone:7b (not installed)")
        XCTAssertEqual(section.model.selectedItem?.isEnabled, false)
        XCTAssertTrue(section.status.stringValue.contains("gone:7b is not installed"))
        XCTAssertEqual(settings.ollamaModel, "gone:7b")
    }

    func testAnInvalidPortStaysWithAMessageAndSavesAndSendsNothing() async {
        settings.summaryTool = .ollama
        let page = makePage()
        let section = page.ollamaSection
        await models.refresh().value
        let loaded = models.state
        for text in ["0", "65536", "abc", ""] {
            section.port.stringValue = text
            fire(section.port)
            section.refreshModels.performClick(nil)
            page.refresh()
            XCTAssertEqual(section.port.stringValue, text)
            XCTAssertEqual(section.status.stringValue, "⚠️ Type a port from 1 to 65535.", text)
            XCTAssertEqual(models.state, loaded, "a request would show as loading")
        }
        XCTAssertNil(defaults.object(forKey: "ollamaPort"))

        section.port.stringValue = "11434"
        fire(section.port)
        XCTAssertTrue(section.status.stringValue.contains("No Ollama model is chosen"))
        XCTAssertEqual(models.state, loaded, "the port did not change")
    }

    func testALateAnswerDoesNotReplaceThePortThatTheUserTypes() async throws {
        settings.summaryTool = .ollama
        let page = makePage()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 600), styleMask: [], backing: .buffered, defer: true)
        window.contentView = page
        let field = page.ollamaSection.port
        let answer = models.refresh()
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor())
        editor.string = "115"

        await answer.value

        XCTAssertEqual(models.state, .loaded(["llama3.1:8b", "qwen3:4b"]))
        XCTAssertEqual(field.currentEditor()?.string, "115")
    }

    func testRefreshAsksTheSamePortAgain() async {
        settings.summaryTool = .ollama
        let section = makePage().ollamaSection
        await models.refresh().value
        section.refreshModels.performClick(nil)
        XCTAssertEqual(section.model.itemTitles, ["Choose a model", "llama3.1:8b", "qwen3:4b"], "the list stays while it loads")
        await waitForList()
        XCTAssertEqual(transport.paths, ["/api/version", "/api/tags", "/api/version", "/api/tags"])
    }

    func testOnlyAValidNewPortIsSavedAndLoadsTheListAgain() async {
        settings.summaryTool = .ollama
        let section = makePage().ollamaSection
        section.port.stringValue = "11434"
        fire(section.port)
        XCTAssertNil(defaults.object(forKey: "ollamaPort"))
        XCTAssertEqual(models.state, .idle)

        section.port.stringValue = " 11500 "
        fire(section.port)
        await waitForList()
        XCTAssertEqual(settings.ollamaPort, 11500)
        XCTAssertEqual(section.port.stringValue, "11500")

        // A click on Refresh does not end the edit of the port.
        section.port.stringValue = "11501"
        section.refreshModels.performClick(nil)
        await waitForList()
        XCTAssertEqual(transport.requests.map { $0.url?.port }, [11500, 11500, 11501, 11501])
    }

    func testTheOtherPagesWarnOnlyWhenNoModelIsChosen() {
        func note(model: String?) -> String? {
            MissingToolNote.summary(for: .ollama, hasKey: { _ in false }, ollamaModel: model, shellPaths: .inert)
        }
        XCTAssertEqual(note(model: nil), "⚠️ No Ollama model is chosen, so meetings get a transcript but no summary. "
            + "Choose one in Settings → AI.")
        XCTAssertNil(note(model: "llama3.1:8b"))
    }
}
