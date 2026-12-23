---
name: mysli-map
description: >-
  Subsystem map and key DI seams for Mysli's 300+ flat Swift files in `Mysli/`
  and test helpers in `MysliTests/`. Use when orienting in an unfamiliar area of
  the codebase before reading or editing code.
---

# Mysli Codebase Map

`Mysli/`, `MysliTests/`, and `MysliUITests/` are flat synchronized Xcode folders (never edit `project.pbxproj` to add or remove files). Most UI is AppKit; only ~10 files import SwiftUI. `CONTEXT.md` defines the domain terms. When a file is missing from this map, `ls Mysli | grep <Prefix>` finds its siblings: files of one feature share a prefix.

## Core app, menu & window lifecycle

- **Entry & launch modes:** `main.swift`, `AppLaunchMode.swift`, `AppDelegate.swift`, `PassiveAppDelegate.swift` (XCTest host), `SettingsPreviewAppDelegate.swift` (`--uitesting` host).
- **Menu & status icon:** `StatusMenu.swift` (sole owner of `applicationMenu()` key equivalents), `EnabledMenuSection.swift`, `ToolsMenuSection.swift` (the rows that start a tool), `MicrophoneMenuSection.swift`, `MeetingMenuText.swift` (next meeting and short titles), `ToolController.swift`, `MysliTool.swift`.
- **Mysli window (Home, Meetings, Ask, Settings):** `WorkspaceWindowController.swift`, `WorkspaceSidebarView.swift` (`WorkspaceTab`), `WorkspaceAskComponents.swift`.
- **Home:** `HomeView.swift`, `HomeControls.swift`, `HomeModel.swift` (`HomeSnapshot`), `HomeCoordinator.swift`.
- **Feature spotlights** (`docs/feature-spotlights.md`): `FeatureSpotlight.swift`, `FeatureSpotlightArtwork.swift`, `FeatureSpotlightCoordinator.swift`, `FeatureSpotlightOverlayView.swift`, `FeatureSpotlightStore.swift`, `FeatureSpotlightPreviews.swift`.
- **Shared text & colour:** `ReadableColor.swift` (text colours with enough contrast), `DurationInWords.swift`.
- **Windows & motion:** `OrdinaryWindowActivation.swift` (accessory ↔ regular app mode), `FloatingPanel.swift`, `FloatingListChrome.swift` (shared list highlight and row views), `PanelDragView.swift`, `Motion.swift`, `DisplayFrameTicks.swift`, `AppKitPreview.swift`, `SavedConfirmationBadge.swift`, `MultiTextViewFind.swift` (one find bar across several text views).
- **Updates & install:** `AppUpdating.swift` (`Bundle.appName`, `Bundle.shortVersion`), `SparkleUpdater.swift` (only file importing Sparkle), `UpdateRelaunchGate.swift`, `MoveToApplications.swift`, `MoveToApplicationsQuestion.swift`.
- **Hotkeys & screens:** `HotkeyManager.swift`, `HotkeyRegistration.swift` (`CarbonHotkeyRegistrar`), `CarbonHotkeyAPI.swift` (5-call OS seam), `HotkeyShortcut.swift`, `HotkeyHealth.swift`, `ShortcutRecorderRow.swift`, `SystemShortcutConflictGuide.swift` (Spotlight and screenshot conflict guide and section), `Screens.swift` (`ScreenGeometry`, `Screens` seam), `ScreenCoordinates.swift`.
- **Notifications & permissions:** `Notifier.swift` (`Notifying`, `SystemNotifier`), `PermissionsManager.swift`, `AccessibilityTrust.swift` (the only file that asks macOS for the Accessibility permission: off, only some apps, or the whole Mac), `RequiredPermissions.swift`, `PermissionListView.swift`, `PermissionGuide.swift`, `PermissionGuideController.swift`, `PermissionGuidePanel.swift`, `PermissionGuidePlacement.swift`, `PermissionGuideIconView.swift`, `PermissionGuidePreviews.swift`, `SystemSettingsWindow.swift`.
- **Logs:** `Log.swift`, `LogOutput.swift`, `LogFiles.swift`, `LogFileReader.swift`, `LogFilter.swift`, `LogLine.swift`, `LogText.swift`, `LogWindowController.swift`, `AppStateLog.swift`.
- **Problem report:** `ProblemReport.swift` (report text and `SafeProblemCode`), `ProblemReportContext.swift` (reads the app state), `ProblemReportMailer.swift` (mail app choice and `mailto:` draft), `AppleMailShare.swift`, `ProblemReportWindowController.swift`, `ProblemReportPreviews.swift`.
- **Microphone for meetings and dictation:** `MicrophoneChoice.swift`, `MicrophoneMenuItems.swift`, `CoreAudioMicrophones.swift`.
- **Concurrency & process:** `OffMainActor.swift`, `ProcessCommandRunner.swift`, `ShellToolPaths.swift`.

## Settings & onboarding

- **State & search:** `Settings.swift`, `SettingsPageRegistry.swift`, `SettingsSearch.swift`, `SettingsSearchDestination.swift`, `SettingsGuides.swift`.
- **Window & pages:** `SettingsWindowController.swift`, `SettingsSidebarController.swift`, `SettingsWindowViews.swift`, `SettingsWindowPickers.swift`, `AISettingsView.swift`, `SettingsAPIKeysView.swift`, `OtherSavedAPIKeysView.swift`, `KnowledgeBasesSettingsView.swift`, `SettingsPermissionsView.swift`, `SettingsUpdatesView.swift`, `SettingsHelpView.swift`, `LauncherSettingsView.swift`, `SettingsPreviews.swift`.
- **Onboarding:** `Onboarding.swift`, `OnboardingView.swift`, `OnboardingAIStep.swift`, `OnboardingMeetingsStep.swift`, `OnboardingKnowledgeBaseStep.swift`, `OnboardingVisuals.swift` (SwiftUI mesh backdrop), `OnboardingPreviews.swift`.

## AI, API keys & speech models

- **Keys & HTTP:** `APIKeyStore.swift` (`APIKeyStoring`, `CachedAPIKeyStore`, `APIKeys`), `APIKeyEntry.swift`, `HTTPTransport.swift`, `LLMProvider.swift`, `LLMClients.swift`, `AnthropicClient.swift`, `GeminiClient.swift`.
- **Apple on-device:** `AppleOnDevicePolisher.swift` (only file importing FoundationModels), `DictationOnDeviceChild.swift`, `OnDeviceSummaryRunner.swift`, `OnDeviceSummaryPrompt.swift`.
- **Prompts:** `SummaryPrompt.swift`, `PromptFormatting.swift` (shared prompt cleaning).
- **Models & Whisper/SpeakerKit:** `SpeechModels.swift`, `SpeechModelRow.swift`, `ModelInstall.swift`, `WhisperInferenceQueue.swift`, `WhisperKitTranscriber.swift` (imports WhisperKit), `SpeakerKitRoomLabeller.swift` (imports SpeakerKit + WhisperKit), `RoomLabels.swift`.

## The seven tools

1. **Screenshots:** `CaptureFlow.swift`, `CaptureManager.swift`, `SelectionSession.swift`, `SelectionView.swift`, `OverlayWindow.swift`, `FlashView.swift`, `SizeLabel.swift`, `ScreenshotMotion.swift`, `ThumbnailDurationChoice.swift`, `WindowListProvider.swift`, `ImageStore.swift`, `ThumbnailStackManager.swift`, `ThumbnailPanel.swift`, `CombineButton.swift`, `EditorWindow.swift` (an ordinary `NSWindow`), `EditorAnnotation.swift`, `EditorLiveText.swift` (VisionKit seam), `DrawingView.swift`, `CropBox.swift`, `CropOverlayView.swift`, `CapturePreviews.swift`.
2. **Clipboard history:** `ClipboardHistoryController.swift`, `ClipboardHistory.swift`, `ClipboardItem.swift`, `ClipboardPasteboard.swift`, `PasteboardImage.swift`, `ContentHash.swift`, `ClipboardPanel.swift`, `ClipboardRowViews.swift`, `ClipboardPreviewView.swift`, `ClipboardThumbnails.swift`, `ClipboardPreviews.swift`.
3. **Window tiling:** `WindowTilingController.swift`, `TilingLayoutEngine.swift`, `TilingScreenRules.swift`, `TilingSnapOutline.swift`, `TilingSplitResize.swift` (coupled divider resize, one Space at a time), `AccessibilityWindowControl.swift`, `StageManagerDetector.swift`.
4. **Keep Awake:** `KeepAwakeController.swift`, `KeepAwakePanelView.swift`, `WakeManager.swift`, `WakeSession.swift`, `RekkuAwake.swift` (watches the separate Rekku agent's awake state).
5. **Dictation:** `DictationController.swift`, `DictationSetup.swift`, `DictationDomain.swift`, `DictationKeyInput.swift`, `DictationKeyPopUp.swift`, `DictationLanguagePopUp.swift`, `DictationMicrophone.swift`, `DictationPCMAccumulator.swift`, `DictationSpeech.swift`, `DictationFormatting.swift`, `DictationQuotes.swift`, `DictationText.swift`, `DictationMeaning.swift` (finds a lost "not" or number), `DictationContext.swift`, `DictationPolisher.swift`, `DictationClaudeProcess.swift`, `DictationAPIChild.swift`, `DictationPasteboard.swift`, `DictationPanel.swift`, `DictationPillEffects.swift`, `DictationPreviews.swift`.
6. **Meeting notes:**
   - *Recording & live:* `MeetingNotesController.swift`, `MeetingRecorder.swift`, `MeetingAudioCapture.swift`, `MicrophoneSwitch.swift` (a change of the microphone while recording), `MultichannelMixer.swift` (3 or more channels to mono, also for dictation), `MeetingEchoCanceller.swift`, `SpeexEchoCanceller.swift` (only file importing CSpeexDSP), `RecordingClock.swift`, `RecordingAudioLevels.swift`, `RecordingAudioMeterView.swift`, `LiveTranscriber.swift`, `FixedLanguageLiveTranscriber.swift`, `WhisperLiveTranscriber.swift`, `LiveTranscript.swift`, `LiveTranslation.swift`, `LiveRemoteWhisperWorker.swift`, `EarlyTranscript.swift`, `EarlyTranscriptWorker.swift`.
   - *Language:* `MeetingLanguage.swift`, `MeetingLanguagePopUp.swift`, `MultilingualDetection.swift`.
   - *Panel & typed notes:* `MeetingControlsPanel.swift`, `MeetingPanelViews.swift`, `MeetingPanelCopy.swift`, `MeetingPanelPlacement.swift`, `MeetingAuroraEffects.swift`, `MeetingTranscriptDrawer.swift`, `MeetingNotesHosting.swift`, `MeetingTypedNotes.swift`, `MeetingTypedNotesView.swift`, `MeetingNoteEntries.swift`, `MeetingScreenshot.swift`, `MeetingPreviews.swift`, `ScreenShareObserver.swift`.
   - *Processing & summary:* `MeetingFolder.swift`, `MeetingProcessor.swift`, `MeetingTranscriber.swift`, `MeetingSummarizer.swift`, `MeetingContextFile.swift`, `RegularTextFile.swift`, `MeetingBackgroundGenerator.swift`, `MeetingBackgroundSheetController.swift`, `MeetingTitle.swift`, `Transcript.swift`, `MeetingTranscriptText.swift`, `Labels.swift`.
   - *Known words & word review:* `KnownWords.swift`, `KnownWordsFile.swift`, `Corrector.swift`, `SoundAlikeWords.swift`, `WordReview.swift`, `WordReviewController.swift`, `WordReviewWindow.swift`.
   - *Ask:* `MeetingAsk.swift`, `MeetingAskView.swift`.
   - *Meeting Prep:* `MeetingPrepSheetController.swift`, `MeetingPrepLoader.swift`, `MeetingPrepStore.swift`, `MeetingPrepBriefGenerator.swift`.
   - *Knowledge bases* (`docs/knowledge-bases.md`): `KnowledgeBase.swift`, `LocalMarkdownKnowledgeBase.swift` (all reads and writes of pages), `KnowledgeBaseContext.swift`, `KnowledgeBaseFiler.swift`, `KnowledgeBaseFilingSheetController.swift`, `DiscardChangesAlert.swift` (the question before an edited sheet closes), `KnowledgeBaseEditorSheetController.swift`, `KnowledgeBaseGlossarySheetController.swift`, `KnowledgeBaseSetupAssistant.swift`.
   - *Meeting viewer:* `MeetingViewerSplitController.swift`, `MeetingViewerSidebarController.swift`, `MeetingViewerDetailController.swift`, `MeetingViewerServices.swift`, `MeetingViewerFiles.swift`, `MeetingDetailHeaderBar.swift`, `MeetingJobStatusBar.swift`, `MeetingExecutiveSummaryView.swift`, `MeetingSummaryColumnView.swift`, `MeetingLibrary.swift`, `MeetingListing.swift`, `MeetingTrash.swift` (Move to Trash), `MeetingSearch.swift`, `MeetingActionItems.swift`, `MeetingActionItemsSidebarView.swift`, `MeetingDocumentPage.swift`, `MeetingDocumentRenderer.swift`, `MeetingViewerPreviews.swift`.
   - *Calendar reminders:* `CalendarReminderController.swift`, `CalendarReminderDriver.swift`, `CalendarReminderNotifications.swift`, `CalendarReminderStore.swift` (receipts in Application Support, never defaults), `CalendarReminderTimePopUp.swift`, `CalendarOccurrence.swift`, `EventKitCalendarSource.swift`.
   - *Teams speaker names:* `TeamsAccessibility.swift`, `TeamsWebContentSwitch.swift`, `TeamsSpeakerObserver.swift`, `TeamsSpeakerRecording.swift`, `TeamsSpeakerEvidence.swift`, `TeamsScanDiagnostics.swift`.
7. **Launcher** (opt-in; `docs/launcher.md`):
   - *Panel & controller:* `LauncherController.swift`, `LauncherPanel.swift`, `LauncherPanelViews.swift`, `LauncherModeRailView.swift`, `LauncherActionMenuOverlay.swift`, `LauncherFooterView.swift`, `LauncherItem.swift`, `LauncherPreviews.swift`.
   - *Ranking:* `LauncherFuzzyMatcher.swift`, `LauncherTextFolding.swift`, `LauncherRanker.swift`, `LauncherFrecencyStore.swift`, `LauncherIconCache.swift`.
   - *Sources:* `LauncherAppIndex.swift`, `LauncherRunningApps.swift`, `LauncherSystemSettings.swift`, `LauncherMysliActions.swift`, `LauncherMeetingSource.swift`.
   - *File search & preview:* `LauncherFileIndex.swift` (`getattrlistbulk` + `FSEvents` tree, protected-folder gate), `LauncherFileTreeSearch.swift`, `LauncherFileQueryParser.swift`, `LauncherFileSession.swift`, `LauncherFilePreviewPane.swift`, `LauncherExpandedFilePreviewView.swift`, `LauncherFilePreviewContent.swift`, `LauncherFileThumbnailLoader.swift`.
   - *Calculator:* `LauncherCalculator.swift`, `LauncherExpressionParser.swift`, `LauncherUnitConverter.swift`, `LauncherDateMath.swift`, `LauncherTimezoneConverter.swift`.
   - *Emoji & menus:* `LauncherEmojiIndex.swift`, `LauncherEmojiGridState.swift`, `LauncherEmojiGridView.swift`, `LauncherEmojiInserter.swift`, `LauncherEmojiSkinTone.swift`, `launcher-emoji-data.json`, `LauncherMenuBarSource.swift`, `LauncherMenuSession.swift`.

## Key test helpers (`MysliTests/`)

- `Mocks.swift`: shared fakes for screens, hotkeys, permissions, notifiers, pasteboards, and more.
- `MeetingTestSupport.swift`: temp meeting folders, fake transcribers, summarizers, and clocks.
- `DictationFakes.swift`: `DictationTestGate` (continuation gate that also buffers an early resume), `DictationTestClock`, and dictation fakes.
- `LauncherTestFakes.swift`, `HTTPFakes.swift`, `AudioTestSignal.swift`: Launcher, HTTP transport, and audio fakes.
- `PictureWriter.swift`: light/dark PNG capture helper used by snapshot tests.
