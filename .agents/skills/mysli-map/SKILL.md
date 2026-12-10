---
name: mysli-map
description: >-
  Subsystem map and key DI seams for Mysli's 200+ flat Swift files in `Mysli/`
  and test helpers in `MysliTests/`. Use when orienting in an unfamiliar area of
  the codebase before reading or editing code.
---

# Mysli Codebase Map

`Mysli/` and `MysliTests/` are flat synchronized Xcode folders (never edit `project.pbxproj`). Most UI is AppKit; only ~10 files import SwiftUI. `CONTEXT.md` defines the domain terms.

## Core app, menu & window lifecycle

- **Entry & launch modes:** `main.swift`, `AppLaunchMode.swift`, `AppDelegate.swift`, `PassiveAppDelegate.swift` (XCTest host), `SettingsPreviewAppDelegate.swift` (`--uitesting` host).
- **Menu & status icon:** `StatusMenu.swift` (sole owner of `applicationMenu()` key equivalents), `EnabledMenuSection.swift`, `ToolMenuHeader.swift`, `ToolController.swift`, `MysliTool.swift`.
- **Windows & motion:** `OrdinaryWindowActivation.swift` (accessory ↔ regular app mode), `FloatingPanel.swift`, `PanelDragView.swift`, `Motion.swift`, `DisplayFrameTicks.swift`, `AppKitPreview.swift`.
- **Updates & install:** `AppUpdating.swift` (`Bundle.appName`, `Bundle.shortVersion`), `SparkleUpdater.swift` (only file importing Sparkle), `UpdateRelaunchGate.swift`, `MoveToApplications.swift`, `MoveToApplicationsQuestion.swift`.
- **Hotkeys & screens:** `HotkeyManager.swift`, `HotkeyRegistration.swift` (`CarbonHotkeyRegistrar`), `CarbonHotkeyAPI.swift` (5-call OS seam), `HotkeyShortcut.swift`, `HotkeyHealth.swift`, `Screens.swift` (`ScreenGeometry`, `Screens` seam), `ScreenCoordinates.swift`.
- **Notifications & permissions:** `Notifier.swift` (`Notifying`, `SystemNotifier`), `PermissionsManager.swift`, `RequiredPermissions.swift`, `PermissionListView.swift`, `PermissionGuide*.swift`, `SystemSettingsWindow.swift`.
- **Logs:** `Log.swift`, `LogOutput.swift`, `LogFiles.swift`, `LogFileReader.swift`, `LogFilter.swift`, `LogLine.swift`, `LogText.swift`, `LogWindowController.swift`.
- **Concurrency & process:** `OffMainActor.swift`, `ProcessCommandRunner.swift`, `ShellToolPaths.swift`.

## Settings & onboarding

- **State & search:** `Settings.swift`, `SettingsPageRegistry.swift`, `SettingsSearch.swift`, `SettingsSearchDestination.swift`, `SettingsGuides.swift`.
- **Window & pages:** `SettingsWindowController.swift`, `SettingsSidebarController.swift`, `SettingsWindowViews.swift`, `SettingsWindowPickers.swift`, `AISettingsView.swift`, `SettingsAPIKeysView.swift`, `SettingsPermissionsView.swift`, `SettingsUpdatesView.swift`, `SettingsHelpView.swift`, `ScreenshotShortcutGuide.swift`, `ScreenshotShortcutSection.swift`.
- **Onboarding:** `Onboarding.swift`, `OnboardingView.swift`, `OnboardingAIStep.swift`, `OnboardingMeetingsStep.swift`, `OnboardingPreviews.swift`.

## AI, API keys & speech models

- **Keys & HTTP:** `APIKeyStore.swift` (`APIKeyStoring`, `APIKeys`), `APIKeyEntry.swift`, `HTTPTransport.swift`, `LLMProvider.swift`, `LLMClients.swift`, `AnthropicClient.swift`, `GeminiClient.swift`.
- **Models & Whisper/SpeakerKit:** `SpeechModels.swift`, `SpeechModelRow.swift`, `ModelInstall.swift`, `WhisperInferenceQueue.swift`, `WhisperKitTranscriber.swift` (imports WhisperKit), `SpeakerKitRoomLabeller.swift` (imports SpeakerKit + WhisperKit), `RoomLabels.swift`.

## The six tools

1. **Screenshots:** `CaptureFlow.swift`, `CaptureManager.swift`, `SelectionSession.swift`, `SelectionView.swift`, `OverlayWindow.swift`, `FlashView.swift`, `SizeLabel.swift`, `WindowListProvider.swift`, `ImageStore.swift`, `ThumbnailStackManager.swift`, `ThumbnailPanel.swift`, `CombineButton.swift`, `EditorWindow.swift`, `DrawingView.swift`, `CropBox.swift`, `CropOverlayView.swift`, `CapturePreviews.swift`.
2. **Clipboard history:** `ClipboardHistoryController.swift`, `ClipboardHistory.swift`, `ClipboardItem.swift`, `ClipboardPasteboard.swift`, `PasteboardImage.swift`, `ContentHash.swift`, `ClipboardPanel.swift`, `ClipboardRowViews.swift`, `ClipboardThumbnails.swift`, `ClipboardPreviews.swift`.
3. **Window tiling:** `WindowTilingController.swift`, `TilingLayoutEngine.swift`, `TilingScreenRules.swift`, `AccessibilityWindowControl.swift`, `StageManagerDetector.swift`.
4. **Keep Awake:** `KeepAwakeController.swift`, `KeepAwakePanelView.swift`, `WakeManager.swift`, `WakeSession.swift`.
5. **Dictation:** `DictationController.swift`, `DictationSetup.swift`, `DictationDomain.swift`, `DictationKeyInput.swift`, `DictationKeyPopUp.swift`, `DictationMicrophone.swift`, `DictationMicrophoneChoice.swift`, `CoreAudioMicrophones.swift`, `DictationPCMAccumulator.swift`, `DictationSpeech.swift`, `DictationFormatting.swift`, `DictationQuotes.swift`, `DictationText.swift`, `DictationContext.swift`, `DictationPolisher.swift`, `DictationClaudeProcess.swift`, `DictationAPIChild.swift`, `DictationPasteboard.swift`, `DictationPanel.swift`, `DictationMenuSection.swift`, `DictationPreviews.swift`.
6. **Meeting notes:**
   - *Recording & live:* `MeetingNotesController.swift`, `MeetingRecorder.swift`, `MeetingAudioCapture.swift`, `RecordingClock.swift`, `RecordingAudioLevels.swift`, `RecordingAudioMeterView.swift`, `LiveTranscriber.swift`, `LiveTranscript.swift`, `EarlyTranscript.swift`, `EarlyTranscriptWorker.swift`.
   - *Panel & typed notes:* `MeetingControlsPanel.swift`, `MeetingPanelViews.swift`, `MeetingPanelCopy.swift`, `MeetingPanelPlacement.swift`, `MeetingTranscriptDrawer.swift`, `MeetingNotesHosting.swift`, `MeetingTypedNotes.swift`, `MeetingTypedNotesView.swift`, `MeetingNoteEntries.swift`, `MeetingScreenshot.swift`, `MeetingPreviews.swift`.
   - *Processing & summary:* `MeetingFolder.swift`, `MeetingProcessor.swift`, `MeetingTranscriber.swift`, `MeetingSummarizer.swift`, `MeetingContextFile.swift`, `MeetingTitle.swift`, `MeetingLanguagePopUp.swift`, `Transcript.swift`, `MeetingTranscriptText.swift`, `Labels.swift`.
   - *Known words & word review:* `KnownWords.swift`, `KnownWordsFile.swift`, `Corrector.swift`, `SoundAlikeWords.swift`, `WordReview.swift`, `WordReviewController.swift`, `WordReviewWindow.swift`.
   - *Meeting viewer:* `MeetingViewerWindowController.swift`, `MeetingViewerSplitController.swift`, `MeetingViewerSidebarController.swift`, `MeetingViewerDetailController.swift`, `MeetingLibrary.swift`, `MeetingListing.swift`, `MeetingDocumentPage.swift`, `MeetingDocumentRenderer.swift`, `MeetingViewerPreviews.swift`.
   - *Calendar reminders:* `CalendarReminderController.swift`, `CalendarReminderDriver.swift`, `CalendarReminderNotifications.swift`, `CalendarReminderStore.swift`, `CalendarReminderTimePopUp.swift`, `CalendarOccurrence.swift`, `EventKitCalendarSource.swift`.
   - *Teams speaker names:* `TeamsAccessibility.swift`, `TeamsWebContentSwitch.swift`, `TeamsSpeakerObserver.swift`, `TeamsSpeakerRecording.swift`, `TeamsSpeakerEvidence.swift`, `TeamsScanDiagnostics.swift`.

## Key test helpers (`MysliTests/`)

- `Mocks.swift` — shared fakes for screens, hotkeys, permissions, notifiers, pasteboards, etc.
- `MeetingTestSupport.swift` — temp meeting folders, fake transcribers/summarizers/clocks.
- `PictureWriter.swift` — light/dark PNG capture helper used by snapshot tests.
