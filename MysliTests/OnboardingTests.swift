import XCTest
@testable import Mysli

final class OnboardingTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!
    private var settings: Settings!
    private var sut: Onboarding!
    private var screenshotConflict = false

    override func setUp() {
        suite = "OnboardingTests.\(UUID())"
        defaults = UserDefaults(suiteName: suite)!
        settings = Settings(defaults: defaults, loginItem: FakeLoginItem())
        screenshotConflict = false
        sut = reload()
    }

    override func tearDown() {
        sut = nil
        defaults.removePersistentDomain(forName: suite)
    }

    private func reload() -> Onboarding {
        Onboarding(settings: settings, defaults: defaults, screenshotConflicts: { [unowned self] in screenshotConflict ? [.captureArea] : [] })
    }

    private func choose(_ tools: Set<MysliTool>) {
        for tool in MysliTool.allCases { sut.setTool(tool, enabled: tools.contains(tool)) }
    }

    func testFirstLaunchSelectsCoreToolsAndWritesNothing() {
        XCTAssertEqual(sut.step, .tools)
        XCTAssertFalse(sut.isFinished)
        XCTAssertEqual(sut.selectedTools, MysliTool.defaultSelection)
        XCTAssertTrue(sut.canContinue)
        XCTAssertTrue(defaults.persistentDomain(forName: suite)?.isEmpty ?? true)
    }

    func testContinueFromChooseToolsNeedsAtLeastOneTool() {
        var applied: [ToolSelection] = []
        sut.onApplyChoices = { applied.append($0) }
        choose([])
        XCTAssertFalse(sut.canContinue)
        sut.advance()
        XCTAssertEqual(sut.step, .tools)
        XCTAssertTrue(applied.isEmpty)
        sut.setTool(.keepAwake, enabled: true)
        XCTAssertTrue(sut.canContinue)
        sut.advance()
        XCTAssertEqual(sut.step, .permissions)
        XCTAssertEqual(applied, [ToolSelection(tools: [.keepAwake], calendarReminders: false)])
    }

    func testChoicesAndStepPersistBeforeToolsAreApplied() {
        choose([.clipboard, .windows])
        XCTAssertNil(defaults.string(forKey: "onboardingStep"))
        XCTAssertEqual(defaults.stringArray(forKey: "onboardingTools"), ["clipboard", "windows"])
        let resumed = reload()
        XCTAssertEqual(resumed.step, .tools)
        XCTAssertEqual(resumed.selectedTools, [.clipboard, .windows])
        XCTAssertTrue(settings.dictationEnabled, "the model does not apply tool preferences")
        XCTAssertTrue(settings.meetingsEnabled, "the model does not apply tool preferences")
    }

    func testStepsFollowTheChosenTools() {
        screenshotConflict = true
        let cases: [(Set<MysliTool>, [Onboarding.Step])] = [
            ([.clipboard], [.tools, .permissions]),
            ([.dictation], [.tools, .ai, .permissions]),
            ([.meetings], [.tools, .meetings, .knowledgeBase, .ai, .permissions]),
            ([.screenshots], [.tools, .screenshots, .permissions]),
            (Set(MysliTool.allCases), [.tools, .meetings, .knowledgeBase, .ai, .screenshots, .permissions])
        ]
        for (tools, steps) in cases {
            choose(tools)
            XCTAssertEqual(sut.steps, steps, "\(tools)")
        }
    }

    func testContinueAndBackWalkTheSameStepsInBothDirections() {
        screenshotConflict = true
        choose([.meetings, .screenshots])
        var forward: [Onboarding.Step] = []
        while sut.step != .permissions {
            sut.advance()
            forward.append(sut.step)
        }
        XCTAssertEqual(forward, [.meetings, .knowledgeBase, .ai, .screenshots, .permissions])
        var backward: [Onboarding.Step] = []
        while sut.step != .tools {
            sut.back()
            backward.append(sut.step)
        }
        XCTAssertEqual(backward, [.screenshots, .ai, .knowledgeBase, .meetings, .tools])
        sut.back()
        XCTAssertEqual(sut.step, .tools)
    }

    func testScreenshotStepFollowsMacOSOnChooseToolsAndThenStaysInTheRun() {
        screenshotConflict = true
        choose([.clipboard])
        XCTAssertFalse(sut.steps.contains(.screenshots), "only with Screenshots selected")
        screenshotConflict = false
        choose([.screenshots])
        XCTAssertFalse(sut.steps.contains(.screenshots))
        screenshotConflict = true
        sut.advance()
        XCTAssertEqual(sut.step, .screenshots, "Continue from Choose tools asks macOS again")
        screenshotConflict = false
        XCTAssertTrue(sut.canContinue)
        sut.advance()
        XCTAssertEqual(sut.step, .permissions)
        XCTAssertEqual(sut.steps, [.tools, .screenshots, .permissions], "the dots do not jump")
        sut.back()
        XCTAssertEqual(sut.step, .screenshots)
    }

    func testOnlyChooseToolsAsksMacOSAboutTheShortcuts() {
        var questions = 0
        sut = Onboarding(settings: settings, defaults: defaults, screenshotConflicts: { questions += 1; return [.captureArea] })
        sut.setTool(.clipboard, enabled: true)
        XCTAssertEqual(questions, 0, "no question while Screenshots is not selected")
        sut.setTool(.screenshots, enabled: true)
        XCTAssertEqual(questions, 1)
        XCTAssertEqual(sut.steps, sut.steps)
        XCTAssertEqual(questions, 1, "reading the steps asks nothing")
        sut.advance()
        XCTAssertEqual(questions, 2, "Continue from Choose tools asks again")
        sut.advance()
        sut.back()
        XCTAssertEqual(questions, 2, "the later steps and Back ask nothing")
    }

    func testContinuingSavesTheNextStepBeforeSendingChoicesToApply() {
        choose([.clipboard, .meetings])
        var applied: [ToolSelection] = []
        sut.onApplyChoices = { selection in
            XCTAssertEqual(self.reload().step, .meetings)
            applied.append(selection)
        }
        sut.advance()
        XCTAssertEqual(applied, [ToolSelection(tools: [.clipboard, .meetings], calendarReminders: false)])
        XCTAssertEqual(settings.enabledTools, [.meetings, .dictation], "the model does not apply tool preferences")
        XCTAssertEqual(sut.requiredPermissions.permissions, [.accessibility, .screenRecording, .microphone])
        XCTAssertFalse(reload().wasResumed)
        sut.advance()
        XCTAssertEqual(sut.step, .knowledgeBase)
        sut.advance()
        XCTAssertEqual(sut.step, .ai)
        sut.advance()
        XCTAssertEqual(sut.step, .permissions)
        XCTAssertTrue(reload().wasResumed)
    }

    func testReminderAndKeyChoicesOfLaterStepsReachRequiredPermissions() {
        choose([.meetings, .dictation])
        XCTAssertEqual(sut.requiredPermissions.permissions, [.accessibility, .screenRecording, .microphone, .inputMonitoring])
        settings.calendarRecordingRemindersEnabled = true
        settings.dictationKeyMode = .carbon
        XCTAssertEqual(sut.requiredPermissions.permissions, [.accessibility, .screenRecording, .microphone, .calendar, .notifications])
    }

    func testContinuingAgainKeepsTheReminderChoiceOfTheMeetingsStep() {
        var applied: [ToolSelection] = []
        sut.onApplyChoices = { applied.append($0) }
        choose([.meetings])
        sut.advance()
        settings.calendarRecordingRemindersEnabled = true
        sut.back()
        XCTAssertEqual(sut.step, .tools)
        sut.advance()
        XCTAssertEqual(applied, [ToolSelection(tools: [.meetings], calendarReminders: false),
                                 ToolSelection(tools: [.meetings], calendarReminders: true)])
    }

    func testBackFromLaterStepReturnsToChooseToolsAndKeepsDraftChoices() {
        choose([.keepAwake])
        sut.advance()
        XCTAssertEqual(sut.step, .permissions)
        XCTAssertFalse(settings.clipboardHistoryEnabled)
        sut.back()
        XCTAssertEqual(reload().step, .tools)
        XCTAssertEqual(sut.selectedTools, [.keepAwake])
    }

    func testSkipAtFirstRunTurnsOnTheDefaultToolsAndAppliesNoOtherChoice() {
        settings.screenshotShortcutsEnabled = false
        choose([.dictation])
        var applied: [ToolSelection] = []
        sut.onApplyChoices = { applied.append($0) }
        sut.skip()
        XCTAssertTrue(reload().isFinished)
        XCTAssertEqual(defaults.object(forKey: "onboardingFinished") as? Bool, true)
        XCTAssertFalse(settings.screenshotShortcutsEnabled, "the model does not apply tool preferences")
        XCTAssertEqual(applied, [ToolSelection(tools: MysliTool.defaultSelection, calendarReminders: false)])
    }

    private func finishSetup() {
        choose([.keepAwake])
        sut.advance()
        sut.advance()
    }

    func testToolSwitchesCountAsChosenOnlyFromContinueOnChooseToolsInAFirstRun() {
        sut.setTool(.meetings, enabled: true)
        XCTAssertFalse(sut.toolsAreChosen)
        XCTAssertFalse(reload().toolsAreChosen)
        sut.advance()
        XCTAssertTrue(sut.toolsAreChosen)
        XCTAssertTrue(reload().toolsAreChosen, "a run that resumes after Choose tools")
        sut.back()
        XCTAssertEqual(sut.step, .tools)
        XCTAssertTrue(sut.toolsAreChosen)
        while !sut.isFinished { sut.advance() }
        sut.restart()
        XCTAssertTrue(sut.toolsAreChosen, "Show Setup Again starts from the tools that are on")
        XCTAssertTrue(reload().toolsAreChosen)
    }

    func testSkipAtFirstRunCountsAsChosenTools() {
        sut.skip()
        XCTAssertTrue(sut.toolsAreChosen)
    }

    func testRestartSeedsTheDraftFromCurrentSettingsAndIsGoneAfterRelaunch() {
        finishSetup()
        for tool in MysliTool.allCases { settings.setEnabled(tool, enabled: tool == .meetings || tool == .launcher) }
        var applied: [ToolSelection] = []
        sut.onApplyChoices = { applied.append($0) }
        sut.restart()
        XCTAssertFalse(sut.isFinished)
        XCTAssertEqual(sut.step, .tools)
        XCTAssertEqual(sut.selectedTools, settings.enabledTools)
        XCTAssertNotEqual(sut.selectedTools, MysliTool.defaultSelection)
        XCTAssertTrue(applied.isEmpty)
        XCTAssertTrue(reload().isFinished)
    }

    func testSkipAfterRestartKeepsCurrentToolsAndAppliesNothing() {
        finishSetup()
        for tool in MysliTool.allCases { settings.setEnabled(tool, enabled: tool == .meetings) }
        sut.restart()
        var applied: [ToolSelection] = []
        sut.onApplyChoices = { applied.append($0) }
        sut.skip()
        XCTAssertTrue(reload().isFinished)
        XCTAssertEqual(settings.enabledTools, [.meetings])
        XCTAssertTrue(applied.isEmpty)
        sut.restart()
        sut.advance()
        XCTAssertEqual(applied.count, 1, "a restarted run still applies the choices when the user continues")
    }

    func testRestartWhileSetupIsShowingWritesNothing() {
        sut.setTool(.keepAwake, enabled: true)
        let before = defaults.persistentDomain(forName: suite)! as NSDictionary
        sut.restart()
        XCTAssertEqual(sut.step, .tools)
        XCTAssertEqual(defaults.persistentDomain(forName: suite)! as NSDictionary, before)
    }

    func testFinishAllowsMissingAccessAndLaterLaunchUsesEnabledTools() {
        let missing = PermissionSnapshot(accessibility: false, screenRecording: false, microphone: .denied,
                                         calendar: .denied, notifications: .denied)
        XCTAssertEqual(sut.launchDestination(for: missing), .onboarding)
        choose([.keepAwake])
        sut.advance()
        sut.advance()
        XCTAssertTrue(reload().isFinished)
        for tool in MysliTool.allCases where tool != .keepAwake { settings.setEnabled(tool, enabled: false) }
        XCTAssertEqual(reload().launchDestination(for: missing), .none)
        settings.meetingsEnabled = true
        XCTAssertEqual(reload().launchDestination(for: missing), .permissions)
        let granted = PermissionSnapshot(accessibility: false, screenRecording: true, microphone: .granted,
                                         calendar: .denied, notifications: .denied)
        XCTAssertEqual(reload().launchDestination(for: granted), .none)
    }

    func testThePermissionGuideMayResumeAtLaunchOnlyFromThePermissionsStepOrAfterSetup() {
        XCTAssertFalse(sut.guideMayResumeAtLaunch)
        choose([.keepAwake])
        XCTAssertFalse(sut.guideMayResumeAtLaunch)
        sut.advance()
        XCTAssertEqual(sut.step, .permissions)
        XCTAssertTrue(sut.guideMayResumeAtLaunch)
        sut.advance()
        XCTAssertTrue(reload().guideMayResumeAtLaunch)
    }

    func testResumeGoesToChooseToolsWhenTheSavedStepNoLongerAppliesAndWritesNothing() {
        func resumed() -> Onboarding {
            let before = defaults.persistentDomain(forName: suite)! as NSDictionary
            let resumed = reload()
            XCTAssertEqual(defaults.persistentDomain(forName: suite)! as NSDictionary, before)
            return resumed
        }
        defaults.set("welcome", forKey: "onboardingStep")
        XCTAssertEqual(resumed().step, .tools)
        defaults.set("meetings", forKey: "onboardingStep")
        defaults.set(["clipboard"], forKey: "onboardingTools")
        XCTAssertEqual(resumed().step, .tools)
        defaults.set(["meetings", "future"], forKey: "onboardingTools")
        XCTAssertEqual(resumed().step, .meetings)
        XCTAssertEqual(resumed().selectedTools, [.meetings])
        defaults.set("screenshots", forKey: "onboardingStep")
        defaults.set(["screenshots"], forKey: "onboardingTools")
        XCTAssertEqual(resumed().step, .tools)
        screenshotConflict = true
        XCTAssertEqual(resumed().step, .screenshots)
        defaults.set("future", forKey: "onboardingStep")
        XCTAssertEqual(resumed().step, .tools)
    }

    func testMeshPointsStayStaticWhenMotionIsReducedAndDriftWithPinnedCornersOtherwise() {
        let reduced = OnboardingMeshPoints.points(at: 12.5, reducedMotion: true)
        XCTAssertEqual(reduced, OnboardingMeshPoints.resting)

        let moving = OnboardingMeshPoints.points(at: 12.5, reducedMotion: false)
        XCTAssertEqual(moving.count, 9)
        XCTAssertEqual(moving[0], SIMD2<Float>(0, 0))
        XCTAssertEqual(moving[2], SIMD2<Float>(1, 0))
        XCTAssertEqual(moving[6], SIMD2<Float>(0, 1))
        XCTAssertEqual(moving[8], SIMD2<Float>(1, 1))
        XCTAssertNotEqual(moving[4], OnboardingMeshPoints.resting[4])
        for point in moving {
            XCTAssertTrue((0...1).contains(point.x))
            XCTAssertTrue((0...1).contains(point.y))
        }
    }

    func testFirstFinishAndSkipRecordNormalizedVersionWithoutOverwritingLegacyOrRestart() {
        func makeOnboarding(version: String) -> Onboarding {
            Onboarding(settings: settings, defaults: defaults, screenshotConflicts: { [] }, currentVersion: { version })
        }

        defaults.set(true, forKey: "onboardingFinished")
        let legacy = makeOnboarding(version: "1.5.0")
        legacy.restart()
        legacy.skip()
        XCTAssertNil(settings.onboardingFinishedVersion)

        defaults.removeObject(forKey: "onboardingFinished")
        let placeholder = makeOnboarding(version: "0.0.0-local")
        placeholder.skip()
        XCTAssertNil(settings.onboardingFinishedVersion)

        defaults.removeObject(forKey: "onboardingFinished")
        let viaAdvance = makeOnboarding(version: "1.4.0-local")
        for tool in MysliTool.allCases { viaAdvance.setTool(tool, enabled: tool == .keepAwake) }
        viaAdvance.advance()
        XCTAssertNil(settings.onboardingFinishedVersion)
        viaAdvance.advance()
        XCTAssertTrue(viaAdvance.isFinished)
        XCTAssertEqual(settings.onboardingFinishedVersion, SemanticVersion(1, 4, 0))

        let restarted = makeOnboarding(version: "1.6.0")
        restarted.restart()
        restarted.skip()
        XCTAssertEqual(settings.onboardingFinishedVersion, SemanticVersion(1, 4, 0))

        defaults.removeObject(forKey: "onboardingFinished")
        defaults.removeObject(forKey: Onboarding.finishedVersionKey)
        let viaSkip = makeOnboarding(version: "1.5.1")
        viaSkip.skip()
        XCTAssertEqual(settings.onboardingFinishedVersion, SemanticVersion(1, 5, 1))
    }
}
