import Carbon
import XCTest
@testable import Mysli

@MainActor
final class OnboardingWindowTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!
    private var settings: Settings!
    private var model: Onboarding!
    private var controller: SettingsWindowController!
    private var screenshotConflict = false

    override func setUp() {
        suite = "OnboardingWindowTests.\(UUID())"
        defaults = UserDefaults(suiteName: suite)!
        settings = Settings(defaults: defaults, loginItem: FakeLoginItem())
        screenshotConflict = false
        model = makeModel()
    }

    private func makeModel() -> Onboarding {
        Onboarding(settings: settings, defaults: defaults, screenshotConflicts: { [unowned self] in screenshotConflict ? [.captureArea] : [] })
    }

    override func tearDown() {
        controller?.close()
        controller = nil
        defaults.removePersistentDomain(forName: suite)
    }

    private func makeController(_ model: Onboarding, onDeviceAvailable: @escaping @MainActor () -> Bool = { false },
                                moveToApplications: (() -> Void)? = nil) -> SettingsWindowController {
        let tools = ToolController(settings: settings, applyEffect: { _, _ in }, setCalendarReminders: { _ in })
        model.onApplyChoices = { tools.apply($0) }
        return SettingsWindowController(settings: settings, apiKeys: APIKeys(store: InMemoryAPIKeyStore(), check: { _, _ in }),
                                        onboarding: model, onDeviceAvailable: onDeviceAvailable,
                                        moveToApplications: moveToApplications,
                                        repeatingCheck: { _ in {} }, present: { _ in },
                                        activation: .fake(), isWindowVisible: { _ in true })
    }

    private func clearAllTools(in view: OnboardingView) throws {
        for tool in MysliTool.allCases where model.selectedTools.contains(tool) {
            try XCTUnwrap(view.toolButtons[tool]).performClick(nil)
        }
    }

    func testSetupAndNormalPagesShareOneWindowAndPollOnlyOnTheAccessStep() throws {
        controller = makeController(model)
        var polling: [Bool] = []
        controller.onPermissionsVisibilityChanged = { polling.append($0) }
        let window = try XCTUnwrap(controller.window)
        controller.show(.meetings)
        let view = try XCTUnwrap(controller.onboardingView)
        XCTAssertTrue(view.window === window)
        XCTAssertTrue(view.nextButton.isEnabled, "Meetings and Dictation start selected")
        XCTAssertFalse(view.isOptionalUtilitiesExpanded, "utilities start tucked in the optional group")
        XCTAssertFalse(view.skipButton.isHidden)
        XCTAssertTrue(view.backButton.isHidden)
        try clearAllTools(in: view)
        XCTAssertFalse(view.nextButton.isEnabled)
        view.optionalUtilitiesToggle.performClick(nil)
        XCTAssertTrue(view.isOptionalUtilitiesExpanded)
        try XCTUnwrap(view.toolButtons[.clipboard]).performClick(nil)
        XCTAssertEqual(polling, [])
        view.nextButton.performClick(nil)
        XCTAssertEqual(polling, [true])
        XCTAssertFalse(settings.meetingsEnabled)
        XCTAssertFalse(view.completionRing.isComplete)
        controller.renderPermissions(.init(accessibility: true, screenRecording: true, microphone: .granted,
                                           calendar: .notDetermined, notifications: .notDetermined))
        XCTAssertTrue(view.completionRing.isComplete)
        XCTAssertFalse(view.completionRing.isHidden)
        XCTAssertFalse(try XCTUnwrap(view.permissionList.rows.first { $0.permission == .microphone }).view.grantButton.isEnabled)
        view.nextButton.performClick(nil)
        XCTAssertTrue(model.isFinished)
        XCTAssertTrue(controller.window === window)
        XCTAssertNil(view.window)
        XCTAssertTrue(controller.launchAtLogin.window === window)
        XCTAssertEqual(controller.selectedPage, .general)
        XCTAssertEqual(polling, [true, false])
    }

    func testFinishingOnboardingWithCallbackClosesSettingsAndInvokesCallback() throws {
        var policies: [NSApplication.ActivationPolicy] = []
        let activation = OrdinaryWindowActivation.fake(setPolicy: { policies.append($0) }, activateApp: {})
        let tools = ToolController(settings: settings, applyEffect: { _, _ in }, setCalendarReminders: { _ in })
        model.onApplyChoices = { tools.apply($0) }
        controller = SettingsWindowController(
            settings: settings,
            apiKeys: APIKeys(store: InMemoryAPIKeyStore(), check: { _, _ in }),
            onboarding: model,
            repeatingCheck: { _ in {} },
            present: { _ in },
            activation: activation,
            isWindowVisible: { _ in true }
        )
        let workspace = WorkspaceWindowController(
            services: MeetingViewerServices(
                meetingsFolder: { FileManager.default.temporaryDirectory },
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
                leftNotes: { _ in }
            ),
            activation: activation,
            present: { _ in },
            presentSheet: { _, _ in }
        )
        defer { workspace.close() }

        var polling: [Bool] = []
        var finishedCount = 0
        controller.onPermissionsVisibilityChanged = { polling.append($0) }
        controller.onOnboardingFinished = {
            finishedCount += 1
            workspace.show(.home)
        }

        controller.show()
        let view = try XCTUnwrap(controller.onboardingView)
        try clearAllTools(in: view)
        view.optionalUtilitiesToggle.performClick(nil)
        try XCTUnwrap(view.toolButtons[.clipboard]).performClick(nil)
        view.nextButton.performClick(nil)
        XCTAssertEqual(polling, [true])

        view.nextButton.performClick(nil)
        XCTAssertTrue(model.isFinished)
        XCTAssertEqual(finishedCount, 1)
        XCTAssertNil(controller.onboardingView)
        XCTAssertEqual(controller.selectedPage, .general)
        XCTAssertEqual(policies, [.regular], "opening Workspace before closing Settings must not bounce through .accessory")
        XCTAssertTrue(activation.hasOpenWindows)
        XCTAssertEqual(polling, [true, false])
    }

    func testKnowledgeBaseStepAppearsAfterMeetingsAndAllowsContinuingEmpty() throws {
        controller = makeController(model)
        controller.show()
        let view = try XCTUnwrap(controller.onboardingView)
        view.nextButton.performClick(nil)
        XCTAssertEqual(model.step, .meetings)
        view.nextButton.performClick(nil)
        XCTAssertEqual(model.step, .knowledgeBase)
        let kbStep = try XCTUnwrap(view.knowledgeBaseStep)
        XCTAssertTrue(view.nextButton.isEnabled)
        XCTAssertTrue(kbStep.controls.contains { $0 === kbStep.knowledgeBasesView.addLocalFolderButton })
        view.nextButton.performClick(nil)
        XCTAssertEqual(model.step, .ai)
    }

    func testTheAccessStepOfAResumedSetupFitsAboveTheFooter() throws {
        for tool in MysliTool.allCases { model.setTool(tool, enabled: true) }
        while model.step != .permissions { model.advance() }
        // Resumed, so that the page also has its banner.
        controller = makeController(makeModel())
        controller.window?.setContentSize(NSSize(width: 760, height: 700))
        controller.show()
        let view = try XCTUnwrap(controller.onboardingView)
        controller.renderPermissions(.init(accessibility: false, screenRecording: false, microphone: .notDetermined,
                                           calendar: .notDetermined, notifications: .notDetermined))
        view.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(view.permissionList.enclosingScrollView)
        let document = try XCTUnwrap(scroll.documentView)
        let last = try XCTUnwrap((view.permissionList.superview as? NSStackView)?.arrangedSubviews.last)
        XCTAssertLessThanOrEqual(last.convert(last.bounds, to: document).maxY, scroll.documentVisibleRect.maxY)
    }

    private func chooseKeepAwakeAndContinue() {
        for tool in MysliTool.allCases { model.setTool(tool, enabled: tool == .keepAwake) }
        model.advance()
    }

    func testGeneralPageButtonSwapsSetupInAndOutOfTheSameWindow() throws {
        chooseKeepAwakeAndContinue()
        model.advance()
        controller = makeController(model)
        let window = try XCTUnwrap(controller.window)
        controller.show(.general)
        XCTAssertNil(controller.onboardingView)
        for _ in 0..<2 {
            controller.restartSetup.performClick(nil)
            let view = try XCTUnwrap(controller.onboardingView)
            XCTAssertTrue(view.window === window)
            XCTAssertNil(controller.launchAtLogin.window)
            XCTAssertEqual(window.contentView?.subviews.filter { $0 === view }.count, 1)
            view.skipButton.performClick(nil)
            XCTAssertTrue(model.isFinished)
            XCTAssertNil(view.window)
            XCTAssertTrue(controller.launchAtLogin.window === window)
            XCTAssertEqual(controller.selectedPage, .general)
            controller.show(.general)
        }
    }

    func testReopeningAfterRestartUsesTheSavedStepWithoutWriting() throws {
        chooseKeepAwakeAndContinue()
        let resumed = makeModel()
        controller = makeController(resumed)
        let before = defaults.persistentDomain(forName: suite)! as NSDictionary
        controller.show(.permissions)
        XCTAssertTrue(try XCTUnwrap(controller.onboardingView?.window) === controller.window)
        XCTAssertEqual(resumed.step, .permissions)
        XCTAssertTrue(resumed.wasResumed)
        XCTAssertEqual(defaults.persistentDomain(forName: suite)! as NSDictionary, before)
        XCTAssertFalse(controller.showScreenshotSetupIfNeeded(issues: [.init(shortcut: .captureArea, failure: .systemConflict)]))
    }

    private func openAIStep(tools: Set<MysliTool>, onDeviceAvailable: @escaping @MainActor () -> Bool = { false }) throws -> (OnboardingView, OnboardingAIStep) {
        controller = makeController(model, onDeviceAvailable: onDeviceAvailable)
        controller.show()
        let view = try XCTUnwrap(controller.onboardingView)
        for tool in MysliTool.allCases where model.selectedTools.contains(tool) != tools.contains(tool) {
            try XCTUnwrap(view.toolButtons[tool]).performClick(nil)
        }
        while model.step != .ai { view.nextButton.performClick(nil) }
        return (view, try XCTUnwrap(view.aiStep))
    }

    func testToolCardsTintWhenSelectedAndMeshBackdropHidesOnLaterSteps() throws {
        controller = makeController(model)
        controller.show()
        let view = try XCTUnwrap(controller.onboardingView)
        XCTAssertFalse(view.meshBackdrop.isHidden)
        let meetingsCard = try XCTUnwrap(view.toolCards[.meetings])
        XCTAssertNotNil(meetingsCard.glassTintColor, "Meetings starts selected")

        try XCTUnwrap(view.toolButtons[.meetings]).performClick(nil)
        XCTAssertNil(meetingsCard.glassTintColor)

        try XCTUnwrap(view.toolButtons[.meetings]).performClick(nil)
        XCTAssertNotNil(meetingsCard.glassTintColor)

        view.nextButton.performClick(nil)
        XCTAssertTrue(view.meshBackdrop.isHidden)
        XCTAssertFalse(view.meshBackdrop.isAnimating)
    }

    func testCompletionRingShowsOnlyWhenAllRequiredPermissionsAreGranted() throws {
        controller = makeController(model)
        controller.show()
        let view = try XCTUnwrap(controller.onboardingView)
        try clearAllTools(in: view)
        try XCTUnwrap(view.toolButtons[.keepAwake]).performClick(nil)
        view.nextButton.performClick(nil)
        XCTAssertEqual(model.step, .permissions)
        XCTAssertFalse(view.completionRing.isComplete, "no permissions required means nothing turned green")
        XCTAssertTrue(view.completionRing.isHidden)

        view.backButton.performClick(nil)
        try XCTUnwrap(view.toolButtons[.screenshots]).performClick(nil)
        view.nextButton.performClick(nil)
        controller.renderPermissions(.init(accessibility: false, screenRecording: false, microphone: .notDetermined,
                                           calendar: .notDetermined, notifications: .notDetermined))
        XCTAssertFalse(view.completionRing.isComplete)
        controller.renderPermissions(.init(accessibility: false, screenRecording: true, microphone: .notDetermined,
                                           calendar: .notDetermined, notifications: .notDetermined))
        XCTAssertTrue(view.completionRing.isComplete)
        XCTAssertFalse(view.completionRing.isHidden)
    }

    func testAIStepOpensUnselectedWithoutWritingSummaryTool() throws {
        let (_, aiStep) = try openAIStep(tools: [.meetings])
        XCTAssertEqual(settings.summaryTool, .automatic)
        XCTAssertNil(defaults.object(forKey: "summaryTool"))
        for tool in [SummaryTool.claudeAPI, .geminiAPI, .claude, .antigravity] {
            XCTAssertEqual(aiStep.summaryOptionButtons[tool]?.state, .off)
        }
        XCTAssertNil(aiStep.summaryOptionButtons[.appleOnDevice])
        XCTAssertFalse(aiStep.summaryChooseHint.isHidden)
        XCTAssertTrue(aiStep.summaryAPIKeys.isHidden)
        XCTAssertTrue(aiStep.summaryModelGroup.isHidden)
        XCTAssertTrue(aiStep.summaryCLIGroup.isHidden)
        XCTAssertTrue(aiStep.dictationSection.isHidden)
    }

    func testAIStepProgressiveDisclosureForEachSummaryTool() throws {
        let (_, aiStep) = try openAIStep(tools: [.meetings])

        try XCTUnwrap(aiStep.summaryOptionButtons[.claudeAPI]).performClick(nil)
        XCTAssertEqual(settings.summaryTool, .claudeAPI)
        XCTAssertTrue(aiStep.summaryChooseHint.isHidden)
        XCTAssertFalse(aiStep.summaryAPIKeys.isHidden)
        XCTAssertEqual(aiStep.summaryAPIKeys.visibleProviders, [.anthropic])
        XCTAssertFalse(aiStep.summaryModelGroup.isHidden)
        XCTAssertTrue(aiStep.summaryCLIGroup.isHidden)
        XCTAssertTrue(aiStep.dictationSection.isHidden)
        XCTAssertTrue(aiStep.controls.contains { $0 === aiStep.summaryModel })
        XCTAssertFalse(aiStep.controls.contains { $0 === aiStep.summaryDictationModel })

        try XCTUnwrap(aiStep.summaryOptionButtons[.geminiAPI]).performClick(nil)
        XCTAssertEqual(settings.summaryTool, .geminiAPI)
        XCTAssertFalse(aiStep.summaryAPIKeys.isHidden)
        XCTAssertEqual(aiStep.summaryAPIKeys.visibleProviders, [.google])
        XCTAssertFalse(aiStep.summaryModelGroup.isHidden)
        XCTAssertTrue(aiStep.summaryCLIGroup.isHidden)
        XCTAssertTrue(aiStep.dictationSection.isHidden)

        try XCTUnwrap(aiStep.summaryOptionButtons[.claude]).performClick(nil)
        XCTAssertEqual(settings.summaryTool, .claude)
        XCTAssertTrue(aiStep.summaryAPIKeys.isHidden)
        XCTAssertEqual(aiStep.summaryAPIKeys.visibleProviders, [])
        XCTAssertTrue(aiStep.summaryModelGroup.isHidden)
        XCTAssertFalse(aiStep.summaryCLIGroup.isHidden)

        try XCTUnwrap(aiStep.summaryOptionButtons[.antigravity]).performClick(nil)
        XCTAssertEqual(settings.summaryTool, .antigravity)
        XCTAssertTrue(aiStep.summaryAPIKeys.isHidden)
        XCTAssertTrue(aiStep.summaryModelGroup.isHidden)
        XCTAssertFalse(aiStep.summaryCLIGroup.isHidden)
        XCTAssertNil(aiStep.summaryOptionButtons[.appleOnDevice], "Hidden when Apple Intelligence is unavailable")
    }

    func testAIStepShowsOllamaOnlyToAUserWhoAlreadyChoseIt() throws {
        func step() -> OnboardingAIStep {
            OnboardingAIStep(settings: settings, apiKeys: APIKeys(store: InMemoryAPIKeyStore(), check: { _, _ in }),
                             shellPaths: .inert, speechModels: FixedSpeechModels(), selectedTools: [.meetings],
                             onDeviceAvailable: { true }, openURL: { _ in })
        }
        XCTAssertNil(step().summaryOptionButtons[.ollama])

        settings.summaryTool = .ollama
        let again = step()
        XCTAssertEqual(again.summaryOptionButtons.sorted { $0.value.tag < $1.value.tag }.map(\.key), SummaryTool.explicitChoices)
        XCTAssertEqual(again.summaryOptionButtons[.ollama]?.state, .on)
        XCTAssertTrue(again.summaryChooseHint.isHidden)
        try XCTUnwrap(again.summaryOptionButtons[.claude]).performClick(nil)
        XCTAssertEqual(again.summaryOptionButtons[.ollama]?.state, .off, "the user can go back")
    }

    func testAIStepOffersAppleOnDeviceWhenAvailableAndUnifiesDictation() throws {
        let (_, aiStep) = try openAIStep(tools: [.meetings, .dictation], onDeviceAvailable: { true })
        try XCTUnwrap(aiStep.summaryOptionButtons[.appleOnDevice]).performClick(nil)
        XCTAssertEqual(settings.summaryTool, .appleOnDevice)
        XCTAssertEqual(settings.dictationPolishTool, .appleOnDevice)
        XCTAssertTrue(aiStep.summaryAPIKeys.isHidden)
        XCTAssertTrue(aiStep.summaryModelGroup.isHidden)
        XCTAssertTrue(aiStep.summaryCLIGroup.isHidden)
        XCTAssertTrue(aiStep.dictationSection.isHidden)
    }

    func testAIStepWithMeetingsAndDictationShowsSeparateDictationOnlyForAntigravity() throws {
        let (_, aiStep) = try openAIStep(tools: [.meetings, .dictation])

        try XCTUnwrap(aiStep.summaryOptionButtons[.claudeAPI]).performClick(nil)
        XCTAssertTrue(aiStep.dictationSection.isHidden)
        XCTAssertTrue(aiStep.controls.contains { $0 === aiStep.summaryDictationModel })
        XCTAssertEqual(settings.dictationPolishTool, .claudeAPI)

        try XCTUnwrap(aiStep.summaryOptionButtons[.geminiAPI]).performClick(nil)
        XCTAssertTrue(aiStep.dictationSection.isHidden)
        XCTAssertEqual(aiStep.summaryAPIKeys.visibleProviders, [.google])
        XCTAssertTrue(aiStep.controls.contains { $0 === aiStep.summaryDictationModel })
        XCTAssertEqual(settings.dictationPolishTool, .geminiAPI)

        try XCTUnwrap(aiStep.summaryOptionButtons[.claude]).performClick(nil)
        XCTAssertTrue(aiStep.dictationSection.isHidden)
        XCTAssertEqual(settings.dictationPolishTool, .claudeCode)

        try XCTUnwrap(aiStep.summaryOptionButtons[.antigravity]).performClick(nil)
        XCTAssertFalse(aiStep.dictationSection.isHidden)
        XCTAssertEqual(settings.summaryTool, .antigravity)

        try XCTUnwrap(aiStep.dictationOptionButtons[.geminiAPI]).performClick(nil)
        XCTAssertFalse(aiStep.dictationAPIKeys.isHidden)
        XCTAssertEqual(aiStep.dictationAPIKeys.visibleProviders, [.google])
        XCTAssertFalse(aiStep.dictationModelGroup.isHidden)
        XCTAssertTrue(aiStep.dictationCLIGroup.isHidden)
        XCTAssertEqual(settings.dictationPolishTool, .geminiAPI)

        try XCTUnwrap(aiStep.dictationOptionButtons[.localOnly]).performClick(nil)
        XCTAssertTrue(aiStep.dictationAPIKeys.isHidden)
        XCTAssertTrue(aiStep.dictationModelGroup.isHidden)
        XCTAssertTrue(aiStep.dictationCLIGroup.isHidden)
        XCTAssertEqual(settings.dictationPolishTool, .localOnly)
    }

    func testAIStepShowsASavedPolishToolThatDiffersFromTheSummaryToolWithoutWriting() throws {
        settings.summaryTool = .claudeAPI
        settings.dictationPolishTool = .localOnly
        let (_, aiStep) = try openAIStep(tools: [.meetings, .dictation])
        XCTAssertFalse(aiStep.dictationSection.isHidden)
        XCTAssertEqual(aiStep.dictationOptionButtons[.localOnly]?.state, .on)
        XCTAssertFalse(aiStep.controls.contains { $0 === aiStep.summaryDictationModel })
        XCTAssertEqual(settings.dictationPolishTool, .localOnly)

        try XCTUnwrap(aiStep.summaryOptionButtons[.claudeAPI]).performClick(nil)
        XCTAssertEqual(settings.dictationPolishTool, .claudeAPI)
        XCTAssertTrue(aiStep.dictationSection.isHidden)
        XCTAssertTrue(aiStep.controls.contains { $0 === aiStep.summaryDictationModel })
    }

    func testDictationKeyDetailNamesTheAlternativeShortcutInEffect() throws {
        controller = makeController(model)
        controller.show()
        let view = try XCTUnwrap(controller.onboardingView)
        XCTAssertEqual(view.dictationKeyDetail.stringValue,
                       "Hold this key to dictate. Fn needs Input Monitoring. Control + Option + D does not.")

        XCTAssertNil(settings.setKeyCombination(KeyCombination(keyCode: UInt32(kVK_ANSI_K), modifiers: UInt32(controlKey | optionKey)),
                                                for: .dictation))
        view.showSavedSettings()
        XCTAssertEqual(view.dictationKeyDetail.stringValue,
                       "Hold this key to dictate. Fn needs Input Monitoring. Control + Option + K does not.")

        settings.unbindShortcut(.dictation)
        view.showSavedSettings()
        XCTAssertEqual(view.dictationKeyDetail.stringValue, "Hold this key to dictate. Fn needs Input Monitoring.")
    }

    func testAIStepInDictationOnlyModeAndSwitchingToolsOnBack() throws {
        let (view, aiStep) = try openAIStep(tools: [.dictation])
        XCTAssertTrue(aiStep.summarySection.isHidden)
        XCTAssertFalse(aiStep.dictationSection.isHidden)
        XCTAssertEqual(aiStep.dictationOptionButtons[.claudeCode]?.state, .on, "the tool in effect without a key")
        XCTAssertFalse(aiStep.dictationCLIGroup.isHidden)
        XCTAssertNil(defaults.object(forKey: "dictationPolishTool"))

        try XCTUnwrap(aiStep.dictationOptionButtons[.claudeAPI]).performClick(nil)
        XCTAssertEqual(settings.summaryTool, .automatic)
        XCTAssertNil(defaults.object(forKey: "summaryTool"))
        XCTAssertEqual(settings.dictationPolishTool, .claudeAPI)
        XCTAssertFalse(aiStep.dictationAPIKeys.isHidden)
        XCTAssertEqual(aiStep.dictationAPIKeys.visibleProviders, [.anthropic])
        XCTAssertFalse(aiStep.dictationModelGroup.isHidden)
        XCTAssertTrue(aiStep.dictationCLIGroup.isHidden)

        try XCTUnwrap(aiStep.dictationOptionButtons[.claudeCode]).performClick(nil)
        XCTAssertEqual(settings.summaryTool, .automatic)
        XCTAssertNil(defaults.object(forKey: "summaryTool"))
        XCTAssertEqual(settings.dictationPolishTool, .claudeCode)
        XCTAssertTrue(aiStep.dictationAPIKeys.isHidden)
        XCTAssertTrue(aiStep.dictationModelGroup.isHidden)
        XCTAssertFalse(aiStep.dictationCLIGroup.isHidden)

        view.backButton.performClick(nil)
        XCTAssertEqual(model.step, .tools)
        try XCTUnwrap(view.toolButtons[.meetings]).performClick(nil)
        while model.step != .ai { view.nextButton.performClick(nil) }
        XCTAssertFalse(aiStep.summarySection.isHidden)
    }

    func testAIStepOffersAppleOnDeviceOnlyWhenAvailable() throws {
        let keys = APIKeys(store: InMemoryAPIKeyStore(), check: { _, _ in })
        var available = false
        let step = OnboardingAIStep(settings: settings, apiKeys: keys, shellPaths: .inert,
                                    speechModels: FixedSpeechModels(), selectedTools: [.dictation],
                                    onDeviceAvailable: { available }, openURL: { _ in })
        XCTAssertNil(step.dictationOptionButtons[.appleOnDevice])

        available = true
        step.refresh()
        let button = try XCTUnwrap(step.dictationOptionButtons[.appleOnDevice])
        XCTAssertTrue(step.controls.contains { $0 === button })
        button.performClick(nil)
        XCTAssertEqual(settings.dictationPolishTool, .appleOnDevice)
        XCTAssertTrue(step.dictationAPIKeys.isHidden)
        XCTAssertTrue(step.dictationModelGroup.isHidden)
        XCTAssertTrue(step.dictationCLIGroup.isHidden)

        available = false
        step.refresh()
        XCTAssertNil(step.dictationOptionButtons[.appleOnDevice])
        XCTAssertEqual(settings.dictationPolishTool, .appleOnDevice, "Refresh never overwrites a stored choice.")
    }

    /// TEST_RUNNER_MYSLI_ONBOARDING_SNAPSHOTS=<folder> xcodebuild -project Mysli.xcodeproj -scheme Mysli test -only-testing:MysliTests/OnboardingWindowTests/testPictures
    func testPictures() throws {
        guard let path = ProcessInfo.processInfo.environment["MYSLI_ONBOARDING_SNAPSHOTS"] else {
            throw XCTSkip("Set MYSLI_ONBOARDING_SNAPSHOTS to write onboarding pictures.")
        }
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        screenshotConflict = true
        controller = makeController(model)
        controller.showScreenshotConflicts([.captureArea])
        controller.show()
        func capture(_ view: NSView, in window: NSWindow, name: String) throws {
            window.orderFront(nil)
            for (appearanceName, appearance, size) in [
                ("light", NSAppearance.Name.aqua, NSSize(width: 760, height: 700)),
                ("dark", .darkAqua, NSSize(width: 760, height: 700)),
                ("dark-compact", .darkAqua, NSSize(width: 640, height: 420))
            ] {
                window.appearance = NSAppearance(named: appearance)
                window.setContentSize(size)
                view.layoutSubtreeIfNeeded()
                let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                window.appearance?.performAsCurrentDrawingAppearance {
                    view.cacheDisplay(in: view.bounds, to: bitmap)
                }
                let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                try data.write(to: folder.appendingPathComponent("\(name)-\(appearanceName).png"))
            }
        }
        func captureStep(_ suffix: String = "") throws {
            let window = try XCTUnwrap(controller.window)
            let view = try XCTUnwrap(controller.onboardingView)
            controller.renderPermissions(.init(accessibility: true, screenRecording: true, microphone: .notDetermined,
                                               calendar: .notDetermined, notifications: .notDetermined))
            try capture(view, in: window, name: "onboarding-\(view.model.step.rawValue)\(suffix)")
        }
        let view = try XCTUnwrap(controller.onboardingView)
        try captureStep("-default")
        view.setOptionalUtilitiesExpanded(true)
        for tool in MysliTool.allCases where !model.selectedTools.contains(tool) {
            try XCTUnwrap(view.toolButtons[tool]).performClick(nil)
        }
        try captureStep()
        view.nextButton.performClick(nil)
        while model.step != .permissions {
            try captureStep()
            if model.step == .ai, let aiStep = view.aiStep {
                try XCTUnwrap(aiStep.summaryOptionButtons[.claudeAPI]).performClick(nil)
                try captureStep("-claude-api")
                try XCTUnwrap(aiStep.summaryOptionButtons[.claude]).performClick(nil)
                try captureStep("-claude-code")
                defaults.removeObject(forKey: "summaryTool")
                aiStep.refresh()
            }
            view.nextButton.performClick(nil)
        }
        controller.close()
        controller = makeController(makeModel(), moveToApplications: {})
        controller.showScreenshotConflicts([.captureArea])
        controller.show()
        try captureStep()
        try XCTUnwrap(controller.onboardingView).nextButton.performClick(nil)
        // One refused, one missing, and one allowed permission, so that the pages show each state and their hints.
        settings.teamsSpeakerNamesEnabled = true
        controller.renderPermissions(.init(accessibility: false, screenRecording: true, microphone: .denied,
                                           calendar: .notDetermined, notifications: .notDetermined))
        for page in SettingsPage.allCases {
            controller.show(page)
            let window = try XCTUnwrap(controller.window)
            try capture(try XCTUnwrap(window.contentView), in: window, name: "settings-\(page.title.lowercased().replacingOccurrences(of: " ", with: "-"))")
        }
    }
}
