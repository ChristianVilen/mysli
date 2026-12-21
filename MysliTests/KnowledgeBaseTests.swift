import AppKit
import XCTest
@testable import Mysli

final class KnowledgeBaseTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("mysli-kb-tests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        super.tearDown()
    }

    private func writeFile(_ relativePath: String, content: String, in root: URL? = nil) throws -> URL {
        let base = root ?? tempDir!
        let url = base.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: url, options: .atomic)
        return url
    }

    private func makeIsolatedSettings() -> (settings: Settings, defaults: UserDefaults, suite: String) {
        let suite = "mysli.test.kb.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (Settings(defaults: defaults, loginItem: FakeLoginItem()), defaults, suite)
    }

    // MARK: - Settings Persistence Contract

    func testSettingsKnowledgeBasesRoundTripAndNormalization() {
        let (settings, defaults, suite) = makeIsolatedSettings()
        defer { defaults.removePersistentDomain(forName: suite) }

        // Reading malformed data returns empty without writing.
        defaults.set(Data("not-json".utf8), forKey: Settings.knowledgeBasesKey)
        XCTAssertEqual(settings.knowledgeBases, [])
        XCTAssertEqual(defaults.data(forKey: Settings.knowledgeBasesKey), Data("not-json".utf8))

        let first = KnowledgeBaseProfile(name: "Team Docs", kind: .localFolder(path: "/tmp/team"),
                                         isEnabled: true, isDefault: false, useForSummaryContext: true)
        let second = KnowledgeBaseProfile(name: "Personal", kind: .localFolder(path: "/tmp/personal"),
                                          isEnabled: true, isDefault: false, useForSummaryContext: false)
        settings.knowledgeBases = [first, second]

        let loaded = settings.knowledgeBases
        XCTAssertEqual(loaded.count, 2)
        // Normalization promotes first enabled KB to default when none was marked default.
        XCTAssertTrue(loaded[0].isDefault)
        XCTAssertFalse(loaded[1].isDefault)
        XCTAssertEqual(settings.summaryContextKnowledgeBases.map(\.name), ["Team Docs"])
        XCTAssertEqual(settings.askKnowledgeBases.map(\.name), ["Team Docs", "Personal"])

        settings.knowledgeBases = []
        XCTAssertNil(defaults.object(forKey: Settings.knowledgeBasesKey))
    }

    // MARK: - Frontmatter Parsing

    func testMarkdownFrontmatterParsesScalarsTagsAndIgnoresFencedHeadings() {
        let md = """
            ---
            title: "Portal Architecture"
            mysli_meeting: 2026-12-10_09-00, 2026-12-10_09-30
            tags:
              - architecture
              - backend
            ---
            # Ignored Because Frontmatter Has Title

            ## Overview
            ```markdown
            # Not A Heading
            ```
            ### Caching Rules
            """
        let meta = MarkdownFrontmatter.parse(md, fallbackTitle: "fallback")
        XCTAssertEqual(meta.title, "Portal Architecture")
        XCTAssertEqual(meta.frontmatter["mysli_meeting"], "2026-12-10_09-00, 2026-12-10_09-30")
        XCTAssertEqual(meta.tags, ["architecture", "backend"])
        XCTAssertEqual(meta.headings, ["Ignored Because Frontmatter Has Title", "Overview", "Caching Rules"])
    }

    // MARK: - LocalMarkdownKnowledgeBase

    func testLocalStoreListsMarkdownSkipsExcludedSymlinkEscapesAndNUL() async throws {
        let vault = tempDir.appendingPathComponent("vault")
        let outside = tempDir.appendingPathComponent("outside.md")
        try Data("# Secret\n".utf8).write(to: outside)
        _ = try writeFile("Docs/Architecture.md", content: "# Architecture\n\nService mesh details.\n", in: vault)
        _ = try writeFile(".git/HEAD.md", content: "# Ignored\n", in: vault)
        _ = try writeFile(".obsidian/notes.md", content: "# Ignored\n", in: vault)
        let nulURL = vault.appendingPathComponent("Docs/Broken.md")
        try Data([0x23, 0x20, 0x41, 0x00, 0x42]).write(to: nulURL)
        try FileManager.default.createSymbolicLink(at: vault.appendingPathComponent("Docs/Escape.md"), withDestinationURL: outside)

        let profile = KnowledgeBaseProfile(name: "Vault", kind: .localFolder(path: vault.path))
        let store = LocalMarkdownKnowledgeBase(profile: profile)

        let pages = try await store.listPages()
        XCTAssertEqual(pages.map(\.relativePath), ["Docs/Architecture.md"])
        XCTAssertEqual(pages.first?.title, "Architecture")

        let read = try await store.readPage(id: KnowledgeBasePageID("Docs/Architecture.md"), maxBytes: 1024)
        XCTAssertTrue(read?.contains("Service mesh details.") == true)

        let escaped = try await store.readPage(id: KnowledgeBasePageID("Docs/Escape.md"), maxBytes: 1024)
        XCTAssertNil(escaped)

        // Files larger than maxBytes return a clean UTF-8 prefix instead of nil (even across multi-byte chars).
        _ = try writeFile("Docs/Large.md", content: "# Large\n\n" + String(repeating: "äöü🚀 ", count: 200), in: vault)
        let prefix = try await store.readPage(id: KnowledgeBasePageID("Docs/Large.md"), maxBytes: 64)
        XCTAssertNotNil(prefix)
        XCTAssertLessThanOrEqual(prefix?.utf8.count ?? 999, 64)
        XCTAssertTrue(prefix?.hasSuffix("…") == true)
    }

    func testLocalStoreFindsDuplicatesByKeyAndDateTitle() async throws {
        let vault = tempDir.appendingPathComponent("vault")
        _ = try writeFile("Meetings/2026-12-10 Platform Sync.md", content: """
            ---
            mysli_meeting: 2026-12-10_14-00
            ---
            # Platform Sync
            """, in: vault)
        _ = try writeFile("Meetings/2026-12-11 Release Planning.md", content: """
            # Release Planning Review
            """, in: vault)

        let profile = KnowledgeBaseProfile(name: "Vault", kind: .localFolder(path: vault.path))
        let store = LocalMarkdownKnowledgeBase(profile: profile)

        let exact = try await store.findDuplicates(meetingFolderName: "2026-12-10_14-00", date: nil, title: "Unrelated")
        XCTAssertEqual(exact.map(\.page.relativePath), ["Meetings/2026-12-10 Platform Sync.md"])
        XCTAssertEqual(exact.first?.reason, .exactKey("2026-12-10_14-00"))

        let fuzzy = try await store.findDuplicates(meetingFolderName: "2026-12-11_09-00", date: nil, title: "Release Planning")
        XCTAssertEqual(fuzzy.map(\.page.relativePath), ["Meetings/2026-12-11 Release Planning.md"])
        XCTAssertEqual(fuzzy.first?.reason, .sameDateAndTitle)
    }

    func testLocalStoreWritePageAtomicAndRejectsTraversalAndNUL() async throws {
        let vault = tempDir.appendingPathComponent("vault")
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        let profile = KnowledgeBaseProfile(name: "Vault", kind: .localFolder(path: vault.path))
        let store = LocalMarkdownKnowledgeBase(profile: profile)

        let result = try await store.writePage(KnowledgeBasePageDraft(
            relativePath: "Meetings/2026-12-19 Sync.md",
            markdown: "# Sync\n\nNotes.\n",
            mode: .create
        ))
        XCTAssertEqual(result.id, KnowledgeBasePageID("Meetings/2026-12-19 Sync.md"))
        XCTAssertEqual(try String(contentsOf: vault.appendingPathComponent("Meetings/2026-12-19 Sync.md"), encoding: .utf8),
                       "# Sync\n\nNotes.\n")

        do {
            _ = try await store.writePage(KnowledgeBasePageDraft(relativePath: "../escape.md", markdown: "bad", mode: .create))
            XCTFail("Expected invalidPath")
        } catch KnowledgeBaseStoreError.invalidPath {}

        do {
            _ = try await store.writePage(KnowledgeBasePageDraft(relativePath: "ok.md", markdown: "a\0b", mode: .create))
            XCTFail("Expected containsNUL")
        } catch KnowledgeBaseStoreError.containsNUL {}
    }

    // MARK: - Setup Scanner & Reply Parsing

    func testSetupScannerDiscoversGenericSkillsGlossaryAndMeetingsFolder() throws {
        let vault = tempDir.appendingPathComponent("team-kb")
        let largeSkillBody = "# Ingest\nUse frontmatter.\n" + String(repeating: "rule line details\n", count: 250)
        _ = try writeFile(".claude/skills/ingest/SKILL.md", content: largeSkillBody, in: vault)
        _ = try writeFile(".claude/notes.md", content: "# Private hidden note outside skills\n", in: vault)
        _ = try writeFile(".agents/skills/review/SKILL.md", content: "# Review skill\n", in: vault)
        _ = try writeFile("Meta/Conventions.md", content: "# Conventions\n", in: vault)
        _ = try writeFile("Docs/Glossary.md", content: "# Glossary\n- **Widget** — Core component\n", in: vault)
        _ = try writeFile("Docs/Team and stakeholders.md", content: "# Team\n| Name | Role |\n| --- | --- |\n| Ada | Lead |\n", in: vault)
        _ = try writeFile("Docs/Open items by stakeholder.md", content: "# Open items\n- 2026-10-21: waiting on vendor\n", in: vault)
        _ = try writeFile("Docs/Team meeting notes.md", content: "# Team meeting notes\n", in: vault)
        _ = try writeFile("Docs/Meeting notes/2026-12-01 Kickoff.md", content: """
            ---
            mysli_meeting: 2026-12-01_10-00
            tags: [planning]
            ---
            # Kickoff
            """, in: vault)

        let manifest = KnowledgeBaseSetupScanner.scan(folder: vault)
        XCTAssertTrue(manifest.candidateInstructionFiles.contains(".claude/skills/ingest/SKILL.md"))
        XCTAssertTrue(manifest.candidateInstructionFiles.contains(".agents/skills/review/SKILL.md"))
        XCTAssertFalse(manifest.candidateInstructionFiles.contains(".claude/notes.md"))
        XCTAssertTrue(manifest.previews.contains { $0.relativePath == ".claude/skills/ingest/SKILL.md" },
                      "Large SKILL.md files over perPreviewMaxBytes must still be previewed as a prefix")
        XCTAssertTrue(manifest.candidateInstructionFiles.contains("Meta/Conventions.md"))
        XCTAssertEqual(manifest.candidateGlossaryFiles, ["Docs/Glossary.md", "Docs/Team and stakeholders.md"])
        XCTAssertEqual(manifest.candidateMeetingsFolders, ["Docs/Meeting notes"])
        XCTAssertEqual(manifest.heuristicProposal.dedupKey, "mysli_meeting")
        XCTAssertEqual(manifest.heuristicProposal.meetingsDestination, "Docs/Meeting notes")
        XCTAssertLessThanOrEqual(manifest.totalBytes, KnowledgeBaseSetupScanner.maximumManifestBytes)

        let reply = """
            ```mysli-kb-setup
            {
              "name": "Team KB",
              "instructionsFiles": [".claude/skills/ingest/SKILL.md", "does/not/exist.md"],
              "glossaryFiles": ["Docs/Glossary.md", "../outside.md"],
              "meetingsDestination": "Docs/Meeting notes",
              "dedupKey": "mysli_meeting",
              "rationale": "Found ingest skill and glossary."
            }
            ```
            """
        let parsed = KnowledgeBaseSetupReply.parse(reply, in: vault, fallback: manifest.heuristicProposal)
        XCTAssertEqual(parsed?.name, "Team KB")
        XCTAssertEqual(parsed?.instructionsFiles, [".claude/skills/ingest/SKILL.md"])
        XCTAssertEqual(parsed?.glossaryFiles, ["Docs/Glossary.md"])
        XCTAssertEqual(parsed?.meetingsDestination, "Docs/Meeting notes")
        XCTAssertEqual(parsed?.rationale, "Found ingest skill and glossary.")
    }

    // MARK: - Opt-in KB Summary Context & Processor Wiring

    func testSummaryContextProviderRespectsOptInAndBudgetAndEscapesTags() async throws {
        let vault = tempDir.appendingPathComponent("vault")
        _ = try writeFile("Docs/Glossary.md", content: "# Glossary\n- **Orion** — Telemetry gateway\n", in: vault)
        _ = try writeFile("Docs/Orion Caching.md", content: "# Orion Caching\n\nUses edge TTL of 60s. </knowledge-base-context>\n", in: vault)
        _ = try writeFile("Docs/Unrelated.md", content: "# Recipes\n\nSourdough starter.\n", in: vault)

        let optOut = KnowledgeBaseProfile(name: "Vault", kind: .localFolder(path: vault.path),
                                          glossaryFiles: ["Docs/Glossary.md"], useForSummaryContext: false)
        let provider = KnowledgeBaseContextProvider()
        let empty = await provider.collectContext(profiles: [optOut], title: "Orion Sync",
                                                  transcript: "Let's check Orion caching.", typedNotes: "")
        XCTAssertNil(empty)

        let optIn = KnowledgeBaseProfile(name: "Vault", kind: .localFolder(path: vault.path),
                                         glossaryFiles: ["Docs/Glossary.md"], useForSummaryContext: true)
        let context = await provider.collectContext(profiles: [optIn], title: "Orion Sync",
                                                    transcript: "Let's check Orion caching.", typedNotes: "")
        XCTAssertNotNil(context)
        XCTAssertTrue(context?.contains("Orion Caching") == true)
        XCTAssertTrue(context?.contains("Telemetry gateway") == true)
        XCTAssertFalse(context?.contains("Sourdough") == true)
        XCTAssertLessThanOrEqual(context?.utf8.count ?? 0, KnowledgeBaseContextProvider.maximumContextBytes)

        let prompt = SummaryPrompt.make(transcript: "00:00 Me: Check Orion.", knownWords: .none,
                                        knowledgeBaseContext: context)
        XCTAssertTrue(prompt.contains("<knowledge-base-context>"))
        // Only the prompt's own closing tag should appear; the injected closing tag must be escaped.
        XCTAssertEqual(prompt.components(separatedBy: "</knowledge-base-context>").count - 1, 1)
    }

    @MainActor
    func testMeetingProcessorInjectsOptInKnowledgeBaseContextIntoSummaryPrompt() async throws {
        let vault = tempDir.appendingPathComponent("vault")
        _ = try writeFile("Docs/Apollo.md", content: "# Apollo\n\nApollo is the billing ledger.\n", in: vault)
        let profile = KnowledgeBaseProfile(name: "Engineering", kind: .localFolder(path: vault.path),
                                           useForSummaryContext: true)

        let meetingRoot = tempDir.appendingPathComponent("meetings")
        let folder = try MeetingFolder.create(in: meetingRoot, startingAt: localDate(2026, 12, 19, 10, 0))
        try folder.write("# Meeting\n\n00:00 Me: Apollo migration finishes Friday.\n", to: .transcript)
        let runner = FakeCommandRunner()
        runner.results["claude"] = .reply("## Summary\n\nApollo done.\n```mysli-review\n[]\n```")
        let processor = makeMeetingProcessor(runner: runner, knowledgeBases: { [profile] })

        let outcome = await processor.process(folder, engines: [.cli(.claude)], progress: { _ in })
        guard case .done = outcome else { return XCTFail("Expected done, got \(outcome)") }
        let sentPrompt = runner.calls.first?.input ?? ""
        XCTAssertTrue(sentPrompt.contains("<knowledge-base-context>"))
        XCTAssertTrue(sentPrompt.contains("Apollo is the billing ledger."))
    }

    // MARK: - Ask Across Meetings + Knowledge Base

    func testMeetingAskerCombinesMeetingsAndKnowledgeBaseWithClickableSources() async throws {
        let vault = tempDir.appendingPathComponent("vault")
        let pageURL = try writeFile("Docs/Deployment.md", content: "# Operations Guide\n\nCanary rollouts use Tuesday windows.\n", in: vault)
        let kbProfile = KnowledgeBaseProfile(name: "Ops KB", kind: .localFolder(path: vault.path), useForAsk: true)

        let meetingsRoot = tempDir.appendingPathComponent("meetings")
        let meeting = try MeetingFolder.create(in: meetingsRoot, startingAt: localDate(2026, 12, 18, 11, 0))
        try meeting.saveDisplayTitle("Weekly Sync")
        try meeting.write("# Weekly Sync\n\n## Summary\n\nConfirmed canary freeze next week.\n", to: .summary)

        let runner = FakeCommandRunner()
        runner.results["claude"] = .reply("""
            Canary rollouts normally run on Tuesdays [2], with a freeze next week [1].
            ```mysli-sources
            [1, 2]
            ```
            """)
        let asker = MeetingAsker(runner: runner, keys: InMemoryAPIKeyStore(),
                                 transport: FakeHTTPTransport(), shellPaths: .inert,
                                 home: tempDir, isExecutable: { _ in true })

        let outcome = await asker.ask("When do canary rollouts run?",
                                      in: meetingsRoot,
                                      knowledgeBases: [kbProfile],
                                      scope: .both,
                                      engines: [.cli(.claude)])
        guard case .answered(let answer) = outcome else { return XCTFail("Expected answered, got \(outcome)") }
        XCTAssertEqual(answer.scope, .both)
        XCTAssertFalse(answer.usedFallback, "Body text 'canary' in KB page should match without fallback")
        XCTAssertEqual(answer.sources.count, 2)
        XCTAssertNotNil(answer.sources[0].meeting)
        if case .knowledgeBasePage(let kbName, let relPath, let url) = answer.sources[1].target {
            XCTAssertEqual(kbName, "Ops KB")
            XCTAssertEqual(relPath, "Docs/Deployment.md")
            XCTAssertEqual(url?.resolvingSymlinksInPath(), pageURL.resolvingSymlinksInPath())
        } else {
            XCTFail("Expected second source to be a knowledge base page")
        }
    }

    @MainActor
    func testAskControllerShowsScopeWhenKBEnabledAndOpensKBCitationURL() async throws {
        let pageURL = URL(fileURLWithPath: "/tmp/kb/Docs/Runbook.md")
        let kbProfile = KnowledgeBaseProfile(name: "Ops KB", kind: .localFolder(path: "/tmp/kb"), useForAsk: true)
        var openedExternalURL: URL?

        struct FakeAsker: MeetingAsking {
            let pageURL: URL
            func ask(_ question: String, in meetingsFolder: URL, engines: [SummaryEngine]) async -> MeetingAskOutcome {
                .noSummaries
            }
            func ask(_ question: String, in meetingsFolder: URL, knowledgeBases: [KnowledgeBaseProfile],
                     scope: MeetingAskScope, engines: [SummaryEngine]) async -> MeetingAskOutcome {
                guard scope == .knowledgeBase, knowledgeBases.count == 1 else { return .noSummaries }
                return .answered(MeetingAskAnswer(
                    markdown: "See [1].",
                    sources: [MeetingAskSource(number: 1,
                                               target: .knowledgeBasePage(knowledgeBaseName: "Ops KB",
                                                                          relativePath: "Docs/Runbook.md",
                                                                          url: pageURL),
                                               title: "Runbook",
                                               start: nil)],
                    usedFallback: false,
                    checkedSummaryCount: 1
                ))
            }
        }

        let services = MeetingViewerServices(
            meetingsFolder: { self.tempDir },
            recordingMeeting: { nil },
            hasJob: { _ in false },
            wordsToCheck: { _ in 0 },
            knownWords: { .empty },
            checkWords: { _ in },
            canUpdateSummary: { _ in false },
            updateSummary: { _, _ in },
            updateNotes: { _ in },
            canRetry: { _ in false },
            retry: { _ in },
            notesView: { _ in nil },
            leftNotes: { _ in },
            openURL: { openedExternalURL = $0 },
            summaryEngines: { [.cli(.claude)] },
            askKnowledgeBases: { [kbProfile] },
            asker: FakeAsker(pageURL: pageURL)
        )
        let controller = MeetingAskController(services: services, onOpenMeeting: { _ in })
        defer { controller.reset() }
        XCTAssertFalse(controller.view.scopeControl.isHidden)
        controller.view.selectScope(.knowledgeBase)

        let task = controller.submit("Runbook?")
        await task?.value

        XCTAssertEqual(controller.view.sourceButtons.count, 1)
        controller.view.sourceButtons[0].performClick(nil)
        controller.view.sourceInspector.openFullSourceButton.performClick(nil)
        XCTAssertEqual(openedExternalURL, pageURL)
    }

    // MARK: - Glossary Extraction & Append-Only Import

    func testGlossaryExtractorParsesTablesBulletsHeadingsAndSkipsKnownWords() throws {
        let glossary = """
            # Glossary

            | Term | Meaning |
            | --- | --- |
            | **Zephyr** | Message bus |
            | ExistingTerm | Already known |

            | Date | Update |
            | --- | --- |
            | 2026-10-21 | Waiting on lab config |

            | Item | Status |
            | --- | --- |
            | Router allowlist | In progress |

            - **Helios** — Search cluster
            - PlainBullet — Short note
            - 2026-10-21 — still working on config
            - 2026-10-22, later — allowlist entered
            - **2026-11-23 to 2026-11-25** — Salina update
            - #5293 — live in westus
            - Status: open
            - Owner: Ada

            ## Overview
            ### Calypso
            """
        let existing = KnownWordsList(markdown: "## Correct as heard\n- **ExistingTerm** (correct as heard; added 2026-12-01)\n")
        let result = KnowledgeBaseGlossaryExtractor.extract(
            from: [("Docs/Glossary.md", glossary)],
            excluding: existing
        )

        XCTAssertEqual(result.skippedKnownCount, 1)
        XCTAssertEqual(result.candidates.map(\.term), ["Zephyr", "Helios", "PlainBullet", "Calypso"])

        let knownWordsURL = tempDir.appendingPathComponent("known-words.md")
        let lockURL = tempDir.appendingPathComponent("known-words.lock")
        let file = KnownWordsFile(url: { knownWordsURL }, lockURL: lockURL, now: { localDate(2026, 12, 19, 12, 0) })
        try file.add([
            try KnownWordAddition.correctAsHeard("Zephyr"),
            try KnownWordAddition.correctAsHeard("Helios"),
        ])
        let updated = file.read()
        XCTAssertTrue(updated.knows("Zephyr"))
        XCTAssertTrue(updated.knows("Helios"))
    }

    // MARK: - Settings UI Wiring

    @MainActor
    func testSettingsSidebarIncludesKnowledgeBasesAndAIHelperPopulatesFields() async throws {
        let (settings, defaults, suite) = makeIsolatedSettings()
        defer { defaults.removePersistentDomain(forName: suite) }

        let nav = SettingsSidebarRow.navigation(enabledTools: settings.enabledTools, drawerExpanded: false)
        let meetingsIndex = try XCTUnwrap(nav.firstIndex {
            if case .page(.meetings) = $0 { return true }
            return false
        })
        let kbIndex = try XCTUnwrap(nav.firstIndex {
            if case .page(.knowledgeBases) = $0 { return true }
            return false
        })
        XCTAssertEqual(kbIndex, meetingsIndex + 1, "Knowledge Bases sits directly next to Meetings")

        let vault = tempDir.appendingPathComponent("docs-vault")
        _ = try writeFile("Conventions.md", content: "# Conventions\n", in: vault)
        _ = try writeFile("Glossary.md", content: "# Glossary\n", in: vault)

        struct FakeDetector: KnowledgeBaseSetupDetecting {
            func detect(manifest: KnowledgeBaseSetupManifest, in folder: URL, engines: [SummaryEngine]) async -> KnowledgeBaseSetupOutcome {
                .detected(KnowledgeBaseSetupProposal(
                    name: "Detected Docs",
                    instructionsFiles: ["Conventions.md"],
                    glossaryFiles: ["Glossary.md"],
                    meetingsDestination: nil,
                    dedupKey: "mysli_meeting",
                    excludeFolders: KnowledgeBaseProfile.defaultExcludedFolders,
                    rationale: "Detected conventions and glossary."
                ))
            }
        }

        var savedProfile: KnowledgeBaseProfile?
        let sheet = KnowledgeBaseEditorSheetController(
            profile: KnowledgeBaseProfile(name: "docs-vault", kind: .localFolder(path: vault.path)),
            isNew: false,
            folderURL: vault,
            settings: settings,
            apiKeys: APIKeys(store: InMemoryAPIKeyStore(), check: { _, _ in }),
            detector: FakeDetector(),
            onSave: { savedProfile = $0 },
            onDismiss: { _ in }
        )
        await sheet.runAIDetection().value

        XCTAssertEqual(sheet.nameField.stringValue, "Detected Docs")
        XCTAssertEqual(sheet.instructionsField.stringValue, "Conventions.md")
        XCTAssertEqual(sheet.glossaryField.stringValue, "Glossary.md")
        // Saving has not written to Settings or called onSave yet.
        XCTAssertNil(savedProfile)
        XCTAssertTrue(settings.knowledgeBases.isEmpty)

        // Invalid path-traversal entries typed into fields are stripped on build.
        sheet.instructionsField.stringValue = "Conventions.md, ../escape.md, /etc/passwd"
        sheet.saveButton.performClick(nil)
        XCTAssertEqual(savedProfile?.name, "Detected Docs")
        XCTAssertEqual(savedProfile?.instructionsFiles, ["Conventions.md"])

        // Decoded JSON with blank dedupKey falls back cleanly via effectiveDedupKey.
        let json = """
            {"id":"\(UUID().uuidString)","name":"Vault","kind":{"localFolder":{"path":"/tmp/v"}},"isEnabled":true,"isDefault":false,"instructionsFiles":[],"glossaryFiles":[],"dedupKey":"  ","excludeFolders":[],"useForSummaryContext":false,"useForAsk":true}
            """
        let decoded = try JSONDecoder().decode(KnowledgeBaseProfile.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.effectiveDedupKey, KnowledgeBaseProfile.defaultDedupKey)
    }

    @MainActor
    func testKnowledgeBaseSheetsKeepBoundedWidthWithLongTextAndDismissOnCancel() async throws {
        let (settings, defaults, suite) = makeIsolatedSettings()
        defer { defaults.removePersistentDomain(forName: suite) }

        let longDetail = String(repeating: "very long glossary description with details ", count: 15)
        let vault = tempDir.appendingPathComponent("vault")
        _ = try writeFile("Docs/Glossary.md", content: "| **Widget** | \(longDetail) |\n", in: vault)

        let profile = KnowledgeBaseProfile(
            name: "team-docs",
            kind: .localFolder(path: vault.path),
            instructionsFiles: [
                ".claude/skills/ingest/SKILL.md",
                ".claude/skills/meeting/SKILL.md",
                "Meta/Very-Long-Conventions-Document-Path-That-Must-Not-Widen-The-Sheet.md"
            ],
            glossaryFiles: ["Docs/Glossary.md"]
        )

        var glossaryDismissed = false
        let knownWordsURL = tempDir.appendingPathComponent("known-words.md")
        let lockURL = tempDir.appendingPathComponent("known-words.lock")
        let glossarySheet = KnowledgeBaseGlossarySheetController(
            profile: profile,
            store: LocalMarkdownKnowledgeBase(profile: profile),
            knownWords: KnownWordsFile(url: { knownWordsURL }, lockURL: lockURL),
            onDismiss: { _ in glossaryDismissed = true }
        )
        await glossarySheet.loadTask?.value
        let glossaryWindow = try XCTUnwrap(glossarySheet.window)
        glossaryWindow.layoutIfNeeded()
        XCTAssertLessThanOrEqual(glossaryWindow.frame.width, 600)
        XCTAssertGreaterThanOrEqual(glossaryWindow.frame.width, 440)
        XCTAssertLessThanOrEqual(glossaryWindow.contentView?.fittingSize.width ?? 0, 600)
        glossarySheet.cancelOperation(nil)
        XCTAssertTrue(glossaryDismissed)

        struct NoopDetector: KnowledgeBaseSetupDetecting {
            func detect(manifest: KnowledgeBaseSetupManifest, in folder: URL, engines: [SummaryEngine]) async -> KnowledgeBaseSetupOutcome {
                .cancelled
            }
        }
        var editorDismissed = false
        let editorSheet = KnowledgeBaseEditorSheetController(
            profile: profile,
            isNew: false,
            folderURL: vault,
            settings: settings,
            apiKeys: APIKeys(store: InMemoryAPIKeyStore(), check: { _, _ in }),
            detector: NoopDetector(),
            onSave: { _ in },
            onDismiss: { _ in editorDismissed = true }
        )
        let editorWindow = try XCTUnwrap(editorSheet.window)
        editorWindow.layoutIfNeeded()
        XCTAssertLessThanOrEqual(editorWindow.frame.width, 660)
        XCTAssertGreaterThanOrEqual(editorWindow.frame.width, 520)
        XCTAssertLessThanOrEqual(editorWindow.contentView?.fittingSize.width ?? 0, 660)
        editorSheet.cancelOperation(nil)
        XCTAssertTrue(editorDismissed)
    }
}
