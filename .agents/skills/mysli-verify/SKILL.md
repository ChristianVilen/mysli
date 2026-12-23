---
name: mysli-verify
description: >-
  Verify Mysli UI and behavior using its native snapshot writers, isolated
  `--uitesting` preview app, opt-in `Real*Tests`, and rule/timing checks. Use
  whenever changing Mysli UI, windows, panels, menus, or preparing a PR/review.
---

# Mysli Verification Guide

## 1. Fast checks

```bash
just check-rules                      # <0.1s mechanical AGENTS.md checks
just test-one <TestClass>             # targeted unit test, while you work
just test                             # full fast XCTest suite + scripts/check-tests.sh, one time before the merge
just test-stress                      # Thread Sanitizer + Main Thread Checker + random order
just test-contract                    # opt-in macOS contract tests (fakes + real adapters, no prompts)
just build-ui-tests                   # compile MysliUITests without touching the desktop
just test-ui                          # run XCUITest smoke flows in the test VM (safe at any time)
just test-app                         # run RealAppTests against the real signed app in the test VM (safe at any time)
just site-check                       # when touching site/ (Biome + Astro build)
```

See `docs/testing.md` for what each layer proves, what it does not prove, and when to run it.

`scripts/check-tests.sh` enforces:
- Every test runs under `0.15 s` unless justified in `scripts/slow-tests-allowed.txt`. On a busy Mac this is only a warning.
- `scripts/check-rules.sh` passes (`AGENTS.md` ≤ 150 lines, no `NSLog`, import boundaries, no signing/feed URLs in `project.pbxproj` or `Info.plist`).

## 2. Native UI snapshots (light & dark PNGs)

Use `just snapshots <surface> <output-dir>` (wrapping `scripts/snapshots.sh`) to render native AppKit/SwiftUI views with synthetic data. Inspect the generated PNGs directly.

| Surface | Env var (`TEST_RUNNER_` prefix) | Test target |
| :--- | :--- | :--- |
| `clipboard` | `MYSLI_CLIPBOARD_SNAPSHOTS` | `ClipboardHistoryControllerTests/testWritesAPictureOfEachPanelState` |
| `combined` | `MYSLI_COMBINED_SNAPSHOTS` | `MeetingCombinedPanelTests` |
| `dictation` | `MYSLI_DICTATION_SNAPSHOTS` | `DictationPanelTests/testWritesPictures` + `SettingsWindowControllerTests/testWritesDictationSettingsPictures` |
| `editor` | `MYSLI_EDITOR_SNAPSHOTS` | `EditorWindowTests/testWritesAPictureOfEachEditorState` |
| `flight` | `MYSLI_FLIGHT_SNAPSHOTS` | `ScreenshotFlightPictureTests` (points of the flight of a screenshot to the Notes button and of the saved pill to the menu bar icon; not how smooth they are) |
| `keep-awake` | `MYSLI_KEEP_AWAKE_SNAPSHOTS` | `KeepAwakeControllerTests/testWritesAPictureOfIdleAndRunning` |
| `log` | `MYSLI_LOG_SNAPSHOTS` | `LogWindowControllerTests/testRendersLogWindowStates` |
| `meeting-viewer` | `MYSLI_MEETING_VIEWER_SNAPSHOTS` | `MeetingViewerPictureTests` |
| `onboarding` | `MYSLI_ONBOARDING_SNAPSHOTS` | `OnboardingWindowTests/testPictures` |
| `panel` | `MYSLI_PANEL_SNAPSHOTS` | `MeetingControlsPanelTests/testWritesAPictureOfEachState` |
| `panel-motion` | `MYSLI_PANEL_MOTION_SNAPSHOTS` | `MeetingPanelMotionPictureTests` (points in the middle of each motion; not how smooth it is) |
| `permission-guide` | `MYSLI_PERMISSION_GUIDE_SNAPSHOTS` | `PermissionGuideTests/testWritesAPictureOfEachGuideState` |
| `permissions` | `MYSLI_PERMISSIONS_SNAPSHOTS` | `SettingsWindowControllerTests/testWritesPermissionsPictures` |
| `settings` | `MYSLI_SETTINGS_SNAPSHOTS` | `SettingsWindowControllerTests/testWritesSettingsPictures` (General, Keep Awake, and the meeting audio on the Meetings page) |
| `settings-search` | `MYSLI_SETTINGS_SEARCH_SNAPSHOTS` | `SettingsWindowControllerTests/testWritesSearchPictures` |
| `spotlights` | `MYSLI_SPOTLIGHT_SNAPSHOTS` | `FeatureSpotlightTests/testWritesSpotlightSnapshots` |
| `thumbnail` | `MYSLI_THUMBNAIL_SNAPSHOTS` | `ThumbnailStackManagerTests/testWritesAPictureOfOneThumbnailAndAStack` |
| `typed-notes` | `MYSLI_TYPED_NOTES_SNAPSHOTS` | `MeetingTypedNotesViewTests/testNativeSnapshots` |
| `workspace` | `MYSLI_WORKSPACE_SNAPSHOTS` | `WorkspaceWindowTests/testWritesWorkspaceSnapshots` |

For combined typed-notes + panel verification, `scripts/verify-typed-notes.sh <output-dir>` runs both snapshot suites together.

### Visual Review Gate (required before `just install-local` or declaring UI work done)

Never treat a passing snapshot test as visual approval, and never inspect only the one bug you just fixed. Open the rendered light **and** dark PNGs with `read_file` and explicitly audit every surface on these five points:

1. **Inner card padding:** Verify text and controls have breathing room inside every card border on all four sides (typically 12–16 pt; never touching a border or 0 pt on left/right — remember `SettingsLayout.add` pins width and breaks `stack.edgeInsets`, so always pad cards via `SettingsLayout.fill(..., insets:)`).
2. **Outer canvas margins & toolbar clearance:** Check left/right/bottom window margins (20–28 pt) and top clearance under the unified toolbar / sidebar toggle so nothing looks cramped against edges or pushed down by a dead gap.
3. **Shared alignment rails:** Verify icons, headings, section titles, buttons, and split-pane edges line up on clean vertical and horizontal rails (e.g., sidebar brand, nav icons, and footer Settings icon on one rail).
4. **Spacing rhythm & proportion:** Check hierarchy from title → subtitle → section heading → cards → composer/footer; verify sibling cards in a grid share equal height and top-align cleanly, and no cluster looks crammed beside a large empty void.
5. **Dark, Light, and state coverage:** Check both appearances plus idle, populated, active/reader, and compact states; fix any visual flaw and re-render before running `just install-local`.

## 3. Isolated preview host (`--uitesting`) & XCUITest smoke suite

- Build Debug first (`just build`), then launch the built binary explicitly with `--uitesting` (starts `SettingsPreviewAppDelegate` with isolated `Mysli.TestHost` defaults, inert login item, and static menu).
- `just build-ui-tests` compiles `MysliUITests` (`MysliUITests.xcscheme`) safely while the desktop is in use.
- `just test-ui` launches `--uitesting` in the Parallels test VM and checks window activation, `.regular`/`.accessory` policy, keyboard tab/Find navigation, and `Escape`/`Command+W`. Run it yourself, without a question to the user. The result is `build/vm-tests/Results.xcresult`.
- `just test-app` installs the real, signed Mysli in the same VM and checks the first start, clipboard history paste, full screen capture, tiling, Launcher, and a saved setting. Run it after a change to one of these, to `AppDelegate`, or to shortcuts or permissions. Run it yourself, without a question to the user. The result is `build/vm-app/Results.xcresult`.
- `just test-ui-here` runs the tests of `just test-ui` on this Mac and takes over the real mouse and keyboard. **Never run `just test-ui-here` until the user confirms that the desktop is free.** If `just test-ui` fails because of the VM, report that. Do not switch to `just test-ui-here`.
- Never bind computer-use tools to an absent app — `getApp` can launch Mysli without `--uitesting`.
- To test capture in a real build, run from a folder outside `/private/tmp` (macOS does not add apps in `/private/tmp` to Screen Recording).
- To test a branch as a real installed app without touching `/Applications/Mysli.app`, use `just install-local` (installs `/Applications/Mysli RC.app`).

## 4. Opt-in contract tests & `Real*Tests`

- `just test-contract` runs every `MysliTests/*ContractTests.swift` class with `TEST_RUNNER_MYSLI_CONTRACT_TESTS=1` against both fakes and real macOS APIs (zero permission prompts, no macOS setting changes): `CoreAudioMicrophonesContractTests`, `SleepPreventingContractTests`, `FileWatcherContractTests`, `CarbonHotkeyContractTests`, `DictationPasteboardContractTests`, and `AccessibilityTrustContractTests`.
- The `Real*Tests` classes skip unless their `TEST_RUNNER_MYSLI_*` env vars are set. Read the doc comment at the top of each file for the exact command:
  - `MysliTests/RealDictationPasteboardTests.swift`
  - `MysliTests/RealEarlyTranscriptTests.swift`
  - `MysliTests/RealLiveTranscriptTests.swift`
  - `MysliTests/RealMeetingAudioTests.swift`
  - `MysliTests/RealRoomLabelsTests.swift`
  - `MysliTests/WhisperKitTranscriberTests.swift` (`RealDictationSpeechTests`)

Never run a real Teams AX probe (`scripts/teams-ax-probe.swift`) until the user confirms an active call. Never run real Claude/Gemini API calls unless the user provides a key for that purpose.

## 5. Independent verification pass

Before merging a non-trivial change or running `just install-local`, you can run a fresh verifier agent that did not write the code. See `.agents/skills/mysli-independent-verify/SKILL.md` for the read-only brief template, check matrix, and report format.

## 6. Manual checks that automated layers do NOT prove

Always report these as **not done** unless exercised in the real app:
- Real `AppDelegate` startup, screen capture, window tiling, simulated paste, and global hotkeys, except the flows that `just test-app` ran.
- Dictation, meeting recording, real microphones, Teams, more than one display, and VoiceOver. No command checks them in the real app.
- Keyboard and sheet flows if `just test-ui` was not run.
