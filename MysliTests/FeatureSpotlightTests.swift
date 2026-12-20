import Cocoa
import XCTest
@testable import Mysli

@MainActor
final class FeatureSpotlightTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var settings: Settings!
    private var currentTime: Date!

    override func setUp() {
        super.setUp()
        suiteName = "FeatureSpotlightTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        settings = Settings(defaults: defaults, loginItem: FakeLoginItem())
        currentTime = Date(timeIntervalSinceReferenceDate: 800_000_000)
    }

    override func tearDown() {
        if let suiteName {
            defaults.removePersistentDomain(forName: suiteName)
        }
        settings = nil
        defaults = nil
        suiteName = nil
        currentTime = nil
        super.tearDown()
    }

    func testSemanticVersionParsesLocalAndVPrefixedTagsAndCompares() {
        XCTAssertEqual(SemanticVersion("1.4.0"), SemanticVersion(1, 4, 0))
        XCTAssertEqual(SemanticVersion("1.4.0-local"), SemanticVersion(1, 4, 0))
        XCTAssertEqual(SemanticVersion("V1.5.2+42"), SemanticVersion(1, 5, 2))
        XCTAssertEqual(SemanticVersion("1.4"), SemanticVersion(1, 4, 0))
        XCTAssertNil(SemanticVersion(""))
        XCTAssertNil(SemanticVersion("1"))
        XCTAssertNil(SemanticVersion("1.4.x"))
        XCTAssertLessThan(SemanticVersion(1, 4, 0), SemanticVersion(1, 4, 1))
        XCTAssertLessThan(SemanticVersion(1, 4, 9), SemanticVersion(1, 5, 0))
    }

    func testFreshInstallSkipsCurrentVersionSpotlightsButSeesFutureUpgradeSpotlights() {
        let store = makeStore()
        let freshContext = FeatureSpotlightContext(
            onboardingFinished: true,
            onboardingFinishedVersion: SemanticVersion(1, 4, 0),
            meetingsEnabled: true,
            onDeviceSummaryAvailable: true
        )
        XCTAssertTrue(store.orderedEligibleSpotlights(for: freshContext).isEmpty)
        XCTAssertNil(store.nextAutomaticSpotlight(for: freshContext))

        let futureSpotlight = FeatureSpotlight(
            id: .askAcrossMeetings,
            introducedVersion: SemanticVersion(1, 5, 0),
            priority: 500,
            makeTitle: { _ in "Future" },
            makeBody: { _ in "Future body" },
            primaryButtonTitle: "Try",
            action: .openWorkspaceAsk,
            isEligible: { _ in true }
        )
        let eligible = store.orderedEligibleSpotlights(for: freshContext, catalog: FeatureSpotlight.all + [futureSpotlight])
        XCTAssertEqual(eligible.map(\.id), [.askAcrossMeetings])
        XCTAssertNil(defaults.object(forKey: FeatureSpotlightStore.defaultsKey), "Reads must never write defaults")
    }

    func testEligibilityPredicatesAutoSkipConfiguredOrUnavailableFeatures() {
        let store = makeStore()

        let allAvailable = FeatureSpotlightContext(
            onboardingFinished: true,
            onboardingFinishedVersion: nil,
            meetingsEnabled: true,
            teamsSpeakerNamesEnabled: false,
            accessibilityGranted: false,
            hasKnowledgeBases: false,
            onDeviceSummaryAvailable: true,
            summaryTool: .automatic
        )
        XCTAssertEqual(
            store.orderedEligibleSpotlights(for: allAvailable).map(\.id),
            [.teamsSpeakerNames, .knowledgeBases, .appleOnDeviceSummaries, .askAcrossMeetings]
        )

        let partiallyConfigured = FeatureSpotlightContext(
            onboardingFinished: true,
            onboardingFinishedVersion: nil,
            meetingsEnabled: true,
            teamsSpeakerNamesEnabled: true,
            accessibilityGranted: true,
            hasKnowledgeBases: true,
            onDeviceSummaryAvailable: false,
            summaryTool: .automatic
        )
        XCTAssertEqual(store.orderedEligibleSpotlights(for: partiallyConfigured).map(\.id), [.askAcrossMeetings])

        let onDeviceSelected = FeatureSpotlightContext(
            onboardingFinished: true,
            onboardingFinishedVersion: nil,
            meetingsEnabled: true,
            teamsSpeakerNamesEnabled: true,
            accessibilityGranted: false,
            hasKnowledgeBases: true,
            onDeviceSummaryAvailable: true,
            summaryTool: .appleOnDevice
        )
        XCTAssertEqual(store.orderedEligibleSpotlights(for: onDeviceSelected).map(\.id), [.teamsSpeakerNames])

        let meetingsOff = FeatureSpotlightContext(onboardingFinished: true, meetingsEnabled: false)
        XCTAssertTrue(store.orderedEligibleSpotlights(for: meetingsOff).isEmpty)
    }

    func testRemindLaterSnoozesThreeDaysAndRetiresAfterTwoReminders() {
        let context = FeatureSpotlightContext(
            onboardingFinished: true,
            meetingsEnabled: true,
            hasKnowledgeBases: true,
            onDeviceSummaryAvailable: false
        )
        let singleCatalog = [FeatureSpotlight.spotlight(for: .teamsSpeakerNames)!]

        var store = makeStore()
        XCTAssertTrue(store.canRemindLater(for: .teamsSpeakerNames))
        XCTAssertEqual(store.nextAutomaticSpotlight(for: context, catalog: singleCatalog)?.id, .teamsSpeakerNames)

        store.remindLaterOrDismiss(.teamsSpeakerNames)
        XCTAssertTrue(store.canRemindLater(for: .teamsSpeakerNames))

        currentTime = currentTime.addingTimeInterval(2 * 86_400)
        store = makeStore()
        XCTAssertNil(store.nextAutomaticSpotlight(for: context, catalog: singleCatalog))
        XCTAssertEqual(store.nextManualSpotlight(for: context, catalog: singleCatalog)?.id, .teamsSpeakerNames)

        currentTime = currentTime.addingTimeInterval(86_400)
        store = makeStore()
        XCTAssertEqual(store.nextAutomaticSpotlight(for: context, catalog: singleCatalog)?.id, .teamsSpeakerNames)

        store.remindLaterOrDismiss(.teamsSpeakerNames)
        XCTAssertFalse(store.canRemindLater(for: .teamsSpeakerNames))

        currentTime = currentTime.addingTimeInterval(3 * 86_400)
        store = makeStore()
        XCTAssertEqual(store.nextAutomaticSpotlight(for: context, catalog: singleCatalog)?.id, .teamsSpeakerNames)

        store.remindLaterOrDismiss(.teamsSpeakerNames)
        XCTAssertEqual(store.record(for: .teamsSpeakerNames)?.status, .dismissed)

        currentTime = currentTime.addingTimeInterval(30 * 86_400)
        store = makeStore()
        XCTAssertNil(store.nextAutomaticSpotlight(for: context, catalog: singleCatalog))
    }

    func testSnoozedHigherPrioritySpotlightYieldsToUnsnoozedLowerPriorityOneAfterCooldown() {
        let context = FeatureSpotlightContext(
            onboardingFinished: true,
            meetingsEnabled: true,
            hasKnowledgeBases: false,
            onDeviceSummaryAvailable: false
        )
        let store = makeStore()
        store.remindLaterOrDismiss(.teamsSpeakerNames)

        currentTime = currentTime.addingTimeInterval(24 * 3_600)
        let nextSession = makeStore()
        XCTAssertEqual(nextSession.nextAutomaticSpotlight(for: context)?.id, .knowledgeBases)
    }

    func testAutomaticCooldownPermanentDismissAndSessionSuppression() {
        let context = FeatureSpotlightContext(
            onboardingFinished: true,
            meetingsEnabled: true,
            hasKnowledgeBases: false,
            onDeviceSummaryAvailable: false
        )

        let sessionStore = makeStore()
        sessionStore.notePresentedInSession()
        XCTAssertNil(sessionStore.nextAutomaticSpotlight(for: context))
        XCTAssertNil(defaults.object(forKey: FeatureSpotlightStore.defaultsKey))

        let nextSession = makeStore()
        XCTAssertEqual(nextSession.nextAutomaticSpotlight(for: context)?.id, .teamsSpeakerNames)
        nextSession.dismissPermanently(.teamsSpeakerNames)
        XCTAssertEqual(nextSession.record(for: .teamsSpeakerNames)?.status, .dismissed)

        currentTime = currentTime.addingTimeInterval(12 * 3_600)
        let duringCooldown = makeStore()
        XCTAssertNil(duringCooldown.nextAutomaticSpotlight(for: context))
        XCTAssertEqual(duringCooldown.nextManualSpotlight(for: context)?.id, .knowledgeBases)

        currentTime = currentTime.addingTimeInterval(12 * 3_600)
        let afterCooldown = makeStore()
        XCTAssertEqual(afterCooldown.nextAutomaticSpotlight(for: context)?.id, .knowledgeBases)
    }

    func testManualFallbackRespectsFeatureEligibilityAndPrefersUnseenOrSnoozedOverCompleted() {
        let store = makeStore()
        let meetingsOff = FeatureSpotlightContext(onboardingFinished: true, meetingsEnabled: false)
        XCTAssertNil(store.nextManualSpotlight(for: meetingsOff, fallbackToCatalog: true))
        XCTAssertFalse(store.hasFeatureEligibleSpotlights(for: meetingsOff))

        let allConfigured = FeatureSpotlightContext(
            onboardingFinished: true,
            meetingsEnabled: true,
            teamsSpeakerNamesEnabled: true,
            accessibilityGranted: true,
            hasKnowledgeBases: true,
            onDeviceSummaryAvailable: false,
            summaryTool: .appleOnDevice
        )
        XCTAssertNil(store.nextManualSpotlight(for: allConfigured, fallbackToCatalog: true))

        let onlyAskEligible = FeatureSpotlightContext(
            onboardingFinished: true,
            meetingsEnabled: true,
            teamsSpeakerNamesEnabled: true,
            accessibilityGranted: true,
            hasKnowledgeBases: true,
            onDeviceSummaryAvailable: false,
            summaryTool: .automatic
        )
        store.markCompleted(.askAcrossMeetings)
        XCTAssertNil(store.nextManualSpotlight(for: onlyAskEligible, fallbackToCatalog: false))
        XCTAssertEqual(store.nextManualSpotlight(for: onlyAskEligible, fallbackToCatalog: true)?.id, .askAcrossMeetings)

        let snoozedContext = FeatureSpotlightContext(
            onboardingFinished: true,
            meetingsEnabled: true,
            teamsSpeakerNamesEnabled: false,
            accessibilityGranted: false,
            hasKnowledgeBases: false,
            onDeviceSummaryAvailable: false,
            summaryTool: .automatic
        )
        store.markCompleted(.teamsSpeakerNames)
        store.remindLaterOrDismiss(.knowledgeBases)
        XCTAssertEqual(store.nextManualSpotlight(for: snoozedContext, fallbackToCatalog: true)?.id, .knowledgeBases)
    }

    func testMalformedStoredDataReadsAsEmptyWithoutWritingAndRecoversOnUserAction() {
        defaults.set(Data("not-json".utf8), forKey: FeatureSpotlightStore.defaultsKey)
        let store = makeStore()
        let context = FeatureSpotlightContext(onboardingFinished: true, meetingsEnabled: true)
        XCTAssertEqual(store.nextAutomaticSpotlight(for: context)?.id, .teamsSpeakerNames)
        XCTAssertEqual(defaults.data(forKey: FeatureSpotlightStore.defaultsKey), Data("not-json".utf8))

        store.dismissPermanently(.teamsSpeakerNames)
        XCTAssertEqual(makeStore().record(for: .teamsSpeakerNames)?.status, .dismissed)
    }

    func testCoordinatorSuppressionGuardsAndWorkspaceAndGeneralTriggers() {
        var onboardingDone = true
        var recordingOrDictating = false
        var screenSharing = false
        var screenShareChecks = 0

        let (workspace, settingsController, coordinator, _) = makeCoordinator(
            onboardingFinished: { onboardingDone },
            isRecordingOrDictating: { recordingOrDictating },
            isScreenSharing: {
                screenShareChecks += 1
                return screenSharing
            }
        )
        defer {
            workspace.close()
            settingsController.close()
        }

        settingsController.show(.keepAwake)
        XCTAssertNil(settingsController.spotlightOverlay)
        workspace.show(.ask)
        XCTAssertNil(workspace.spotlightOverlay)
        XCTAssertEqual(screenShareChecks, 0)

        recordingOrDictating = true
        XCTAssertFalse(coordinator.maybePresentAutomatic(in: .workspace))
        XCTAssertEqual(screenShareChecks, 0)
        recordingOrDictating = false

        onboardingDone = false
        XCTAssertFalse(coordinator.maybePresentAutomatic(in: .workspace))
        XCTAssertEqual(screenShareChecks, 0)
        onboardingDone = true

        screenSharing = true
        XCTAssertFalse(coordinator.maybePresentAutomatic(in: .workspace))
        XCTAssertEqual(screenShareChecks, 1)
        screenSharing = false

        settings.meetingsEnabled = false
        XCTAssertFalse(coordinator.maybePresentAutomatic(in: .workspace))
        XCTAssertEqual(screenShareChecks, 1)
        settings.meetingsEnabled = true

        settingsController.show(.general)
        XCTAssertEqual(settingsController.spotlightOverlay?.spotlight.id, .teamsSpeakerNames)

        // Second automatic spotlight in the same session is suppressed on Workspace Home too.
        workspace.show(.home)
        XCTAssertNil(workspace.spotlightOverlay)
        _ = coordinator
    }

    func testActiveSheetBlocksAutomaticAndManualSpotlightsWithoutNavigating() {
        var sheetOpen = true
        let (workspace, settingsController, coordinator, _) = makeCoordinator(
            hasActiveSheet: { _ in sheetOpen },
            isWindowVisible: { _ in true }
        )
        defer {
            workspace.close()
            settingsController.close()
        }

        settingsController.show(.keepAwake, spotlight: .suppress)
        XCTAssertFalse(coordinator.maybePresentAutomatic(in: .settings))
        XCTAssertFalse(coordinator.presentManual(in: .settings, fallbackToCatalog: true))
        XCTAssertNil(settingsController.spotlightOverlay)
        XCTAssertEqual(settingsController.selectedPage, .keepAwake)

        sheetOpen = false
        XCTAssertTrue(coordinator.presentManual(in: .settings, fallbackToCatalog: true))
        XCTAssertNotNil(settingsController.spotlightOverlay)
        XCTAssertEqual(settingsController.selectedPage, .keepAwake)
    }

    func testWorkspaceOverlayKeyboardLoopVoiceOverDismissalAndFinalShow() throws {
        let (workspace, settingsController, coordinator, store) = makeCoordinator()
        defer {
            workspace.close()
            settingsController.close()
        }

        workspace.show(.home)
        let overlay = try XCTUnwrap(workspace.spotlightOverlay)
        XCTAssertEqual(overlay.spotlight.id, .teamsSpeakerNames)
        XCTAssertNil(defaults.object(forKey: FeatureSpotlightStore.defaultsKey), "Showing overlay must write zero preferences")

        for control in overlay.controls {
            if let button = control as? NSButton {
                XCTAssertEqual(button.keyEquivalent, "")
            }
        }

        XCTAssertTrue(overlay.isAccessibilityElement())
        XCTAssertEqual(overlay.accessibilityRole(), .sheet)
        XCTAssertTrue(overlay.isAccessibilityModal())
        XCTAssertEqual(overlay.accessibilityChildren()?.count, 5)
        XCTAssertTrue(overlay.primaryButton.nextKeyView === overlay.dismissPermanentlyButton)
        XCTAssertTrue(overlay.dismissPermanentlyButton.nextKeyView === overlay.remindButton)
        XCTAssertTrue(overlay.remindButton.nextKeyView === overlay.primaryButton)

        let a11yChildren = workspace.window?.contentView?.accessibilityChildren() as? [NSView]
        XCTAssertEqual(a11yChildren?.count, 1)
        XCTAssertTrue(a11yChildren?.first === overlay)

        workspace.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: workspace.window))
        XCTAssertNil(workspace.spotlightOverlay)
        XCTAssertNil(defaults.object(forKey: FeatureSpotlightStore.defaultsKey))

        XCTAssertTrue(coordinator.presentManual(in: .workspace))
        workspace.cancelOperation(nil)
        XCTAssertNil(workspace.spotlightOverlay)
        XCTAssertEqual(store.record(for: .teamsSpeakerNames)?.status, .snoozed)
        XCTAssertEqual(store.record(for: .teamsSpeakerNames)?.remindCount, 1)

        XCTAssertTrue(coordinator.presentManual(in: .workspace))
        workspace.cancelOperation(nil)
        XCTAssertTrue(coordinator.presentManual(in: .workspace))
        let finalOverlay = try XCTUnwrap(workspace.spotlightOverlay)
        XCTAssertFalse(finalOverlay.canRemindLater)
        XCTAssertEqual(finalOverlay.remindButton.title, "Dismiss")
        XCTAssertTrue(finalOverlay.dismissPermanentlyButton.isHidden)
        XCTAssertEqual(finalOverlay.controls.count, 2)
        XCTAssertTrue(finalOverlay.primaryButton.nextKeyView === finalOverlay.remindButton)
        XCTAssertTrue(finalOverlay.remindButton.nextKeyView === finalOverlay.primaryButton)

        finalOverlay.remindButton.performClick(nil)
        XCTAssertEqual(store.record(for: .teamsSpeakerNames)?.status, .dismissed)

        XCTAssertTrue(coordinator.presentManual(in: .workspace))
        XCTAssertEqual(workspace.spotlightOverlay?.spotlight.id, .knowledgeBases)
        workspace.spotlightOverlay?.dismissPermanentlyButton.performClick(nil)
        XCTAssertEqual(store.record(for: .knowledgeBases)?.status, .dismissed)
    }

    func testWorkspaceSpotlightSuppressesPrepSheetAndDismissesOnTabSwitch() throws {
        let workspace = WorkspaceWindowController(
            services: makeViewerServices(),
            now: { self.currentTime },
            activation: .fake(),
            present: { _ in },
            presentSheet: { _, _ in }
        )
        defer { workspace.close() }

        let spotlight = try XCTUnwrap(FeatureSpotlight.spotlight(for: .teamsSpeakerNames))
        workspace.show(.home, spotlight: .suppress)
        workspace.presentSpotlight(spotlight, canRemindLater: true, onPrimaryAction: {}, onRemindOrDismiss: {}, onDismissPermanently: {})
        XCTAssertNotNil(workspace.spotlightOverlay)

        let occurrence = CalendarOccurrence(
            id: .init(calendar: "work", item: "sync", originalOccurrence: currentTime),
            title: "Sync", start: currentTime, end: currentTime.addingTimeInterval(1800), videoLink: false, seriesID: nil
        )
        let prep = MeetingPrepSheetController(
            occurrence: occurrence, isAutoRecordEnabled: false, initialNotes: "", summaryTool: .automatic,
            summaryEngines: { [] }, loadContext: { MeetingPrepContext(lastMeeting: nil, relatedDocs: []) },
            briefGenerator: InertMeetingPrepBriefGenerator(), onSetAutoRecord: { _ in }, onSaveNotes: { _ in },
            toggleActionItem: { _, _ in }, openURL: { _ in }, onOpenMeeting: { _ in }, onRecordNow: { _ in }, onDismiss: { _ in }
        )
        workspace.presentPrepSheet(prep)
        XCTAssertNil(workspace.prepSheet)

        workspace.selectTab(.ask)
        XCTAssertNil(workspace.spotlightOverlay)

        workspace.show(.home, spotlight: .suppress)
        workspace.presentPrepSheet(prep)
        XCTAssertTrue(workspace.hasActiveSheet)
        workspace.presentSpotlight(spotlight, canRemindLater: true, onPrimaryAction: {}, onRemindOrDismiss: {}, onDismissPermanently: {})
        XCTAssertNil(workspace.spotlightOverlay)
    }

    func testOverlayFitsMinimumWindowSizeWithoutOverlap() {
        let spotlight = FeatureSpotlight.spotlight(for: .teamsSpeakerNames)!
        let overlay = FeatureSpotlightOverlayView(spotlight: spotlight, canRemindLater: true)
        overlay.frame = NSRect(x: 0, y: 0, width: 640, height: 420)
        overlay.layoutSubtreeIfNeeded()

        XCTAssertFalse(overlay.cardFrame.intersects(overlay.remindButton.frame))
        XCTAssertTrue(overlay.bounds.contains(overlay.cardFrame))
        XCTAssertTrue(overlay.bounds.contains(overlay.remindButton.frame))
    }

    func testCoordinatorRoutesTeamsAndKnowledgeBaseCTAsWithoutTeleportingWhenVisible() {
        var requestedAccessibility = 0
        let (workspace, settingsController, coordinator, store) = makeCoordinator(
            accessibilityGranted: { false },
            requestAccessibility: { requestedAccessibility += 1 },
            isWindowVisible: { _ in true }
        )
        defer {
            workspace.close()
            settingsController.close()
        }

        settingsController.show(.general, spotlight: .suppress)
        XCTAssertTrue(coordinator.presentManual(in: .settings, fallbackToCatalog: true))
        XCTAssertEqual(settingsController.selectedPage, .general)
        XCTAssertEqual(settingsController.spotlightOverlay?.spotlight.id, .teamsSpeakerNames)

        settingsController.spotlightOverlay?.primaryButton.performClick(nil)
        XCTAssertNil(settingsController.spotlightOverlay)
        XCTAssertTrue(settings.teamsSpeakerNamesEnabled)
        XCTAssertEqual(requestedAccessibility, 1)
        XCTAssertEqual(store.record(for: .teamsSpeakerNames)?.status, .completed)

        XCTAssertTrue(coordinator.presentManual(in: .settings))
        XCTAssertEqual(settingsController.spotlightOverlay?.spotlight.id, .knowledgeBases)
        settingsController.spotlightOverlay?.primaryButton.performClick(nil)
        XCTAssertEqual(settingsController.selectedPage, .knowledgeBases)

        let grantedDefaults = UserDefaults(suiteName: "\(suiteName!).granted")!
        defer { grantedDefaults.removePersistentDomain(forName: "\(suiteName!).granted") }
        let grantedSettings = Settings(defaults: grantedDefaults, loginItem: FakeLoginItem())
        let grantedStore = FeatureSpotlightStore(defaults: grantedDefaults, now: { self.currentTime })
        let grantedCoordinator = FeatureSpotlightCoordinator(
            store: grantedStore,
            settings: grantedSettings,
            workspaceWindow: workspace,
            settingsWindow: settingsController,
            services: .init(
                onboardingFinished: { true },
                hasActiveSheet: { _ in false },
                accessibilityGranted: { true },
                onDeviceSummaryAvailable: { false },
                isRecordingOrDictating: { false },
                isScreenSharing: { false },
                requestAccessibility: { requestedAccessibility += 1 },
                onAvailabilityChanged: { _ in }
            )
        )
        XCTAssertTrue(grantedCoordinator.presentManual(in: .settings))
        settingsController.spotlightOverlay?.primaryButton.performClick(nil)
        XCTAssertTrue(grantedSettings.teamsSpeakerNamesEnabled)
        XCTAssertEqual(requestedAccessibility, 1)
        XCTAssertEqual(settingsController.selectedPage, .meetings)
    }

    func testCoordinatorRoutesAIAndAskCTAsAndUpdatesMenuAndHighlightsAvailability() {
        var menuAvailability: [Bool] = []
        settings.teamsSpeakerNamesEnabled = true
        let (workspace, settingsController, coordinator, store) = makeCoordinator(
            accessibilityGranted: { true },
            onDeviceSummaryAvailable: { true },
            onAvailabilityChanged: { menuAvailability.append($0) }
        )
        defer {
            workspace.close()
            settingsController.close()
        }
        store.markCompleted(.knowledgeBases)
        coordinator.refreshMenuAvailability()
        XCTAssertEqual(menuAvailability.last, true)
        XCTAssertTrue(settingsController.showWhatsNew.isEnabled)

        XCTAssertTrue(coordinator.presentManual(in: .workspace))
        XCTAssertEqual(workspace.spotlightOverlay?.spotlight.id, .appleOnDeviceSummaries)
        workspace.spotlightOverlay?.primaryButton.performClick(nil)
        XCTAssertEqual(settingsController.selectedPage, .ai)

        XCTAssertTrue(coordinator.presentManual(in: .workspace))
        XCTAssertEqual(workspace.spotlightOverlay?.spotlight.id, .askAcrossMeetings)
        workspace.spotlightOverlay?.primaryButton.performClick(nil)
        XCTAssertEqual(workspace.selectedTab, .ask)
        XCTAssertEqual(menuAvailability.last, false)

        settings.meetingsEnabled = false
        coordinator.refreshMenuAvailability()
        XCTAssertFalse(settingsController.showWhatsNew.isEnabled)
    }

    func testHostedSettingsSpotlightsShareWorkspaceWindowWithoutOpeningSecondWindow() {
        var presented: [NSWindow] = []
        let workspace = WorkspaceWindowController(
            services: makeViewerServices(),
            now: { self.currentTime },
            activation: .fake(),
            present: { presented.append($0) },
            presentSheet: { _, _ in },
            isWindowVisible: { _ in true }
        )
        let settingsController = SettingsWindowController(
            settings: settings,
            apiKeys: APIKeys(store: InMemoryAPIKeyStore(), check: { _, _ in }),
            permissionActions: .inert,
            meetingLanguages: FixedMeetingLanguages(),
            openURL: { _ in },
            chooseFolder: { _, _, completion in completion(nil) },
            chooseContext: { _, _, completion in completion(nil) },
            present: { presented.append($0) },
            activation: .fake(),
            isWindowVisible: { _ in true }
        )
        workspace.attachSettings(settingsController)
        defer {
            workspace.close()
            settingsController.close()
        }

        let store = makeStore()
        let coordinator = FeatureSpotlightCoordinator(
            store: store,
            settings: settings,
            workspaceWindow: workspace,
            settingsWindow: settingsController,
            services: .init(
                onboardingFinished: { true },
                hasActiveSheet: { _ in workspace.hasActiveSheet },
                accessibilityGranted: { true },
                onDeviceSummaryAvailable: { false },
                isRecordingOrDictating: { false },
                isScreenSharing: { false },
                requestAccessibility: {},
                onAvailabilityChanged: { _ in }
            )
        )
        coordinator.start()

        settingsController.show(.general, spotlight: .suppress)
        XCTAssertEqual(workspace.selectedTab, .settings)
        XCTAssertTrue(presented.allSatisfy { $0 === workspace.window })

        XCTAssertTrue(coordinator.presentManual(in: .settings, fallbackToCatalog: true))
        XCTAssertTrue(workspace.spotlightOverlay === settingsController.spotlightOverlay)
        XCTAssertEqual(workspace.spotlightOverlay?.spotlight.id, .teamsSpeakerNames)
        workspace.spotlightOverlay?.primaryButton.performClick(nil)
        XCTAssertEqual(workspace.selectedTab, .settings)
        XCTAssertEqual(settingsController.selectedPage, .meetings)
        XCTAssertTrue(presented.allSatisfy { $0 === workspace.window })

        store.markCompleted(.knowledgeBases)
        XCTAssertTrue(coordinator.presentManual(in: .settings))
        XCTAssertEqual(workspace.spotlightOverlay?.spotlight.id, .askAcrossMeetings)
        workspace.spotlightOverlay?.primaryButton.performClick(nil)
        XCTAssertEqual(workspace.selectedTab, .ask)
        XCTAssertNil(workspace.spotlightOverlay)
        XCTAssertTrue(presented.allSatisfy { $0 === workspace.window })
    }

    /// Opt-in snapshot writer for visual verification:
    /// `just snapshots spotlights /tmp/mysli-spotlights-verify`
    func testWritesSpotlightSnapshots() throws {
        let folder = try pictureFolder(
            "MYSLI_SPOTLIGHT_SNAPSHOTS",
            skipMessage: "Set MYSLI_SPOTLIGHT_SNAPSHOTS to write spotlight overlay pictures"
        )
        let workspaceCases: [(FeatureSpotlightID, Bool, NSSize, String)] = [
            (.teamsSpeakerNames, true, NSSize(width: 960, height: 660), "spotlight-teams-speaker-names"),
            (.knowledgeBases, true, NSSize(width: 960, height: 660), "spotlight-knowledge-bases"),
            (.appleOnDeviceSummaries, true, NSSize(width: 960, height: 660), "spotlight-apple-on-device"),
            (.askAcrossMeetings, true, NSSize(width: 960, height: 660), "spotlight-ask-across-meetings"),
            (.teamsSpeakerNames, false, NSSize(width: 960, height: 660), "spotlight-final-dismiss")
        ]
        for (id, canRemind, size, name) in workspaceCases {
            let host = FeatureSpotlightPreviews.overHome(id, canRemindLater: canRemind, size: size)
            host.view.frame = NSRect(origin: .zero, size: size)
            host.view.layoutSubtreeIfNeeded()
            try writePictures(of: host.view, named: name, in: folder)
        }
        let minSize = NSSize(width: 640, height: 420)
        let minHost = FeatureSpotlightPreviews.overSettings(.teamsSpeakerNames, canRemindLater: true, size: minSize)
        minHost.view.frame = NSRect(origin: .zero, size: minSize)
        minHost.view.layoutSubtreeIfNeeded()
        try writePictures(of: minHost.view, named: "spotlight-min-size-640x420", in: folder)
    }

    private func makeStore() -> FeatureSpotlightStore {
        FeatureSpotlightStore(defaults: defaults, now: { self.currentTime })
    }

    private func makeViewerServices() -> MeetingViewerServices {
        MeetingViewerServices(
            meetingsFolder: { FileManager.default.temporaryDirectory.appendingPathComponent("empty-spotlights-\(UUID().uuidString)", isDirectory: true) },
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
        )
    }

    private func makeCoordinator(
        onboardingFinished: @escaping () -> Bool = { true },
        hasActiveSheet: @escaping (FeatureSpotlightCoordinator.Target) -> Bool = { _ in false },
        accessibilityGranted: @escaping () -> Bool = { false },
        onDeviceSummaryAvailable: @escaping () -> Bool = { false },
        isRecordingOrDictating: @escaping () -> Bool = { false },
        isScreenSharing: @escaping () -> Bool = { false },
        requestAccessibility: @escaping () -> Void = {},
        onAvailabilityChanged: @escaping (Bool) -> Void = { _ in },
        isWindowVisible: @escaping (NSWindow) -> Bool = { _ in false }
    ) -> (WorkspaceWindowController, SettingsWindowController, FeatureSpotlightCoordinator, FeatureSpotlightStore) {
        let workspace = WorkspaceWindowController(
            services: makeViewerServices(),
            now: { self.currentTime },
            activation: .fake(),
            present: { _ in },
            presentSheet: { _, _ in },
            isWindowVisible: isWindowVisible
        )
        let controller = SettingsWindowController(
            settings: settings,
            apiKeys: APIKeys(store: InMemoryAPIKeyStore(), check: { _, _ in }),
            permissionActions: .inert,
            meetingLanguages: FixedMeetingLanguages(),
            openURL: { _ in },
            chooseFolder: { _, _, completion in completion(nil) },
            chooseContext: { _, _, completion in completion(nil) },
            present: { _ in },
            activation: .fake(),
            isWindowVisible: isWindowVisible
        )
        let store = makeStore()
        let coordinator = FeatureSpotlightCoordinator(
            store: store,
            settings: settings,
            workspaceWindow: workspace,
            settingsWindow: controller,
            services: .init(
                onboardingFinished: onboardingFinished,
                hasActiveSheet: hasActiveSheet,
                accessibilityGranted: accessibilityGranted,
                onDeviceSummaryAvailable: onDeviceSummaryAvailable,
                isRecordingOrDictating: isRecordingOrDictating,
                isScreenSharing: isScreenSharing,
                requestAccessibility: requestAccessibility,
                onAvailabilityChanged: onAvailabilityChanged
            )
        )
        coordinator.start()
        return (workspace, controller, coordinator, store)
    }
}
