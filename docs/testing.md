# Testing layers in Mysli

Mysli has a fast unit suite of over 2,400 tests, yet most bugs seen in real use happened at the border with macOS, audio hardware, Teams, or external CLIs. Fakes replaced those borders, and some green tests asserted behavior that macOS rejects.

Adding more fake-only unit tests will not close that gap. Research on agent-written tests points to the same pattern: mocks often diverge from the real system ([arXiv:2610.14629](https://arxiv.org/abs/2610.14629)), and tests generated from existing code often assert what the code does instead of what the user needs ([arXiv:2610.11835](https://arxiv.org/abs/2610.11835), [arXiv:2410.21136](https://arxiv.org/abs/2410.21136)).

Mysli splits verification into separate layers so that fast checks stay fast while real macOS borders get checked in dedicated runs.

## Test layers at a glance

| Layer | Command | Speed | What it proves | What it does not prove |
| :--- | :--- | :--- | :--- | :--- |
| Fast unit and format-matrix suite | `just test` | ~10 s | App rules, pure logic, wiring with fakes, audio format conversion (`1` to `9` channels, `8` to `96` kHz, Float32, Int16, Int32, interleaved and non-interleaved), and repo rules (`scripts/check-tests.sh`). | Real macOS services, window focus, permissions, capture, global hotkeys, or `AppDelegate` startup. |
| Sanitizer and random-order stress suite | `just test-stress` | ~1.5 min | Data races (Thread Sanitizer with `halt_on_error=1`), background UI calls (Main Thread Checker), and test-order dependencies (`testExecutionOrdering: random`) across all of `MysliTests`. | Real macOS services, permissions, capture, or `AppDelegate` startup. |
| macOS contract tests | `just test-contract` | <1 s | The same contract checks pass on both the test fakes and the real macOS adapters (`CoreAudioMicrophones`, `IOKitSleepPreventer`, `SystemFSEventsWatcher`, `CarbonHotkeyAPI`, and named `NativeDictationPasteboard`). | Seams that require permissions (Screen Recording, Accessibility, Microphone, Calendar, Notifications) or hardware devices not connected to the Mac. |
| Opt-in real model and pasteboard tests | `just test-real`, `Real*Tests` | Seconds to minutes | Real Whisper or Apple speech transcription on audio fixtures, real named `NSPasteboard` behavior (`RealDictationPasteboardTests`), and a real Ollama server with an installed model and made-up text (`RealOllamaTests`). | Live ScreenCaptureKit streams, Teams Accessibility trees, or real cloud APIs. |
| Native UI snapshots | `just snapshots <surface> <dir>` | Seconds | Light and dark AppKit and SwiftUI rendering, padding, alignment rails, and clipping with synthetic data. | Window ordering, keyboard routing, live sheets, Liquid Glass compositing in off-screen renders, or VoiceOver. |
| XCUITest smoke suite, in a VM | `just build-ui-tests`, `just test-ui` | ~20 s of tests, ~1.5 min with the start and stop of the VM | Real window server behavior in the `--uitesting` preview host: window opens active in front, `.regular` and `.accessory` activation policy switches, keyboard tab navigation, `Command+F`, `Command+,`, `Escape` on sheets and find bars, and `Command+W`. | Real `AppDelegate` startup, onboarding, real hotkeys, ScreenCaptureKit capture, dictation, tiling, clipboard history, Launcher, or user preferences. |
| Tests of the real app, in a VM | `just test-app` | ~50 s of tests, ~2 min with the build and the VM | The real, signed Mysli with its production `AppDelegate` and real macOS permissions: first start, clipboard history and paste, full screen capture, tiling left and right, opening an app from Launcher, one saved setting, opening the status menu, moving the audio of a finished meeting to the Trash, Ask with the scope **Both**, and sending a meeting to a knowledge base. | The quality of an AI answer, dictation, meeting recording, Teams, real microphones, more than one display, Spaces, the items of the status menu, updates, or VoiceOver. |
| Manual check in Mysli RC | `just install-local` | Minutes | End-to-end behavior in the signed app with real permissions, audio devices, Spaces, global hotkeys, paste, and VoiceOver. | Automated regression coverage across every change. |

## Layer 1: Fast suite (`just test`)

`just test` runs `MysliTests` in parallel and then runs `scripts/check-tests.sh`.

- Every test must stay under `0.1 s` (`scripts/check-tests.sh` fails above `0.15 s` unless the test is justified in `scripts/slow-tests-allowed.txt`). On a busy Mac (load average above the number of cores), a slow test is only a warning.
- Tests in `just test` use fakes, temporary folders, and isolated defaults. They never touch the Keychain, the network, the login shell, real capture, EventKit, Teams Accessibility, notification delivery, permission prompts, model downloads, the log folder, or `~/mysli-meetings`.
- The test host never comes to the front and shows no window (`Mysli/UnitTestApplication.swift`). After a change to that host, or if a test takes the focus, run `scripts/check-test-focus.sh just test`.
- `MysliTests/AudioFormatMatrixTests.swift` runs synthetic buffers (`1, 2, 3, 4, 5, 8, 9` channels, `8` to `96` kHz, Float32, Int16, and Int32, interleaved and non-interleaved) through `MultichannelMixer`, `AudioTrackWriter`, `ScreenCaptureRecording`, `DictationPCMAccumulator`, and `DictationMicrophone` without audio hardware or permissions.
- `MysliTests/StateMachineTests.swift` runs deterministic seeded random action sequences against `RecordingClock`, `OrdinaryWindowActivation`, `MeetingRecorder`, and `DictationController` to catch ordering, sleep-assertion, folder-lock, and cleanup bugs.

When to run: one time before a merge into `main`, again when the code changes after that run, and on every pull request in CI. While you work, run only the affected classes with `just test-one <TestClass>`. Wrap `xcodebuild` and `just test` with `lockf /tmp/mysli-xcodebuild.lock` when other agents run in parallel.

## Layer 2: Contract tests (`just test-contract`)

A fake that makes an untested assumption about macOS hides bugs. Contract tests run the same assertions against both the test fake and the real macOS implementation, following the pattern described in [Software Engineering at Google, Chapter 13](https://abseil.io/resources/swe-book/html/ch13.html) and [Martin Fowler's ContractTest note](https://martinfowler.com/bliki/ContractTest.html).

- Contract tests live in `MysliTests/*ContractTests.swift` and skip during `just test` unless `TEST_RUNNER_MYSLI_CONTRACT_TESTS=1` is set.
- `scripts/test-contract.sh` discovers every `*ContractTests.swift` file and runs it with `TEST_RUNNER_MYSLI_CONTRACT_TESTS=1`.
- Contract tests in `just test-contract` must need zero permission prompts, must never change macOS settings or default devices, and must never touch user files, Keychain entries, or the general clipboard.
- Current contract suites:
  - `CoreAudioMicrophonesContractTests`: checks `TestMicrophones`, `FixedMicrophones`, and real `CoreAudioMicrophones` against `MicrophoneListing`, checks `CoreAudioInput.deviceID(uid:)` and `defaultInputFormat()`, and verifies process-private `CADefaultDeviceAggregate` filtering without changing the system default input.
  - `SleepPreventingContractTests`: checks `FakeSleepPreventer` and real `IOKitSleepPreventer` against `SleepPreventing`, and verifies `PreventUserIdleSystemSleep`, `PreventUserIdleDisplaySleep`, `end()`, and `deinit` release via `IOPMCopyAssertionsByProcess`.
  - `FileWatcherContractTests`: checks `FakeFileWatcher` and real `SystemFSEventsWatcher` against `LauncherFileWatching` (including empty-root rejection and restart) and verifies real FSEvents create delivery in a temporary directory.
  - `CarbonHotkeyContractTests`: checks `FakeHotkeySystem` and real `CarbonHotkeyAPI` using an unused key combination (`Control+Option+Shift+Command+F19`), including `CopySymbolicHotKeys`, handler install/remove, exclusive duplicate rejection across shortcuts, and re-registration after release.
  - `DictationPasteboardContractTests`: checks `DictationTestPasteboard` and real `NativeDictationPasteboard` (backed by a unique named `NSPasteboard`, never `NSPasteboard.general`) for multi-item round-trip, transient marker, first-read callback without changing `changeCount`, restore, and clear.
  - `AccessibilityTrustContractTests`: checks that macOS 27.3 and later has both constants for "all apps", and that `AccessibilityTrust` agrees with `AXIsProcessTrusted()`. It passes with and without the permission.
  - `URLSessionTransportContractTests`: checks that the real `URLSessionTransport` returns a redirect from `127.0.0.1` and does not follow it. The server is a listener in the test process, so nothing leaves the Mac.

When to run: whenever you change a macOS adapter or its fake, and before cutting a release.

## Layer 3: XCUITest smoke suite (`just build-ui-tests`, `just test-ui`)

`MysliUITests` is a separate UI test target in a synchronized `MysliUITests/` folder with its own scheme (`MysliUITests.xcscheme`), so `just test` never runs it.

- `just build-ui-tests` builds `Mysli.app` and `MysliUITests.xctest` with `build-for-testing` without launching the app or touching the desktop.
- `just test-ui` runs `scripts/test-ui.sh`. The script builds on this Mac and runs the tests in the Parallels VM `mysli-test-seed`, so nothing shows on your screen and Mysli can stay open. It starts the VM if the VM is not running, and then it also stops the VM at the end. If the VM is missing, the script stops with an error. It never runs the tests on this Mac instead. [How to set up the Parallels test VM](testing-vm-parallels.md) describes the setup.
- To run one test, add its name: `just test-ui testTabsAndFindWorkFromTheKeyboard`. If no test has that name, the command fails.
- The script copies the last result to `build/vm-tests/Results.xcresult`, also when a test fails. The full logs are `build/vm-tests/build.log` and `build/vm-tests/test.log`.
- `just test-ui-here` runs `scripts/test-ui-here.sh`, the backup that runs the same tests on this Mac. It takes over the mouse and the keyboard. It first checks whether `io.github.christianvilen.mysli` is running, and then exits with an error without quitting it, because `XCUIApplication.launch()` can quit a running Mysli and erase its clipboard history. It ignores a running Mysli RC (`io.github.christianvilen.mysli.rc`).
- The tests launch the built app with `--uitesting` (`SettingsPreviewAppDelegate`), drive the real window server, and check five flows:
  1. First ordinary window opens in front, activates the app, and accepts `Command+,` from the keyboard.
  2. Opening a second ordinary window (**Report a Problem** from **Settings -> Help**) keeps the app `.regular`; closing it with `Command+W` keeps `.regular`; closing the last window with `Command+W` returns the app to `.accessory` without quitting.
  3. Switching tabs with the keyboard (`Down` arrow in the workspace sidebar), opening the native find bar in **Meetings** with `Command+F`, and searching **Settings** with `Command+F` all accept input and dismiss cleanly on `Escape`.
  4. `Escape` closes the **Meeting Prep** sheet without closing the workspace window, and `Command+W` then closes the window.
  5. `performAccessibilityAudit(for: [.parentChild, .action])` checks accessibility tree links and valid actions on Home, Meetings, and Settings.

### Limits of `--uitesting`

`--uitesting` runs `SettingsPreviewAppDelegate`, not `AppDelegate`. It exercises the real window server, `OrdinaryWindowActivation.shared`, `StatusMenu.applicationMenu()`, `WorkspaceWindowController`, hosted `SettingsWindowController`, `ProblemReportWindowController`, `MeetingPrepSheetController`, and `MeetingViewerDetailController` on temporary synthetic meetings. It does not exercise `AppDelegate` launch wiring, onboarding, `HotkeyManager`, `PermissionsManager`, recording, dictation, capture, tiling, clipboard history, Launcher, or `SparkleUpdater`. Layer 4 tests some of these.

When to run: run `just test-ui` after changes to windows, menus, focus, sheets, or keyboard handling. It needs no free desktop. Run `just build-ui-tests` when you only need to know that the tests compile. Run `just test-ui-here` only when the VM does not work and the user confirms that the desktop is free.

## Layer 4: Tests of the real app (`just test-app`)

`RealAppTests` in `MysliUITests/RealAppTests.swift` starts `/Applications/Mysli.app` in the Parallels VM, without `--uitesting`. `AppDelegate` has no test branches, so these tests run the code that users run.

`scripts/test-app.sh` starts each run from the VM snapshot `app-tests-clean`. In this snapshot, a person approved the macOS permissions of Mysli one time. macOS connects a permission to the identifier and the team of the app, so the script signs each build with the Developer ID certificate, and the permissions stay valid. A person must approve them, because an MDM profile cannot grant Screen Recording, Microphone, or Input Monitoring, and Apple does not support changes to the TCC database ([Apple Developer Forums 834560](https://developer.apple.com/forums/thread/834560)). At the end, the VM is off and back at the snapshot.

The tests check these flows:

1. The first start opens the setup, shows the status item, and downloads no speech model before the user chooses the tools.
2. The clipboard history shortcut opens the history over TextEdit. The older of two texts gets pasted, and TextEdit stays the front app.
3. The full screen shortcut shows a thumbnail. The file and the clipboard have the same picture, and it shows the screen.
4. The tiling shortcuts move a TextEdit window to the right half, and then to the left half.
5. The Launcher shortcut, the name of an app, and Return start that app.
6. A setting that the user changes is still changed after Mysli quits and starts again.
7. A click on the status item opens the status menu while TextEdit is in front.
8. **Move to Trash…** beside **Meeting audio** in Settings moves the audio of a finished meeting to the Trash after the user confirms. The other files of that meeting stay the same, and a meeting without speech keeps its audio. The meetings are made up, in a new folder.
9. A question in **Ask** with the scope **Both** sends text from a finished meeting and from a vault page, and the answer shows both as sources.
10. **Send to Knowledge Base** shows a draft of a page and changes nothing in the vault before the user saves. After **Save to Knowledge Base**, the vault has exactly one new page, and all other files have the same bytes.

Flows 9 and 10 use a made-up vault in a new folder. The VM has no AI tool, so `MysliUITests/OllamaStandIn.swift` takes the place of the Ollama server and gives one fixed answer. These two tests prove the request and the handling of the reply, never the quality of an AI answer. They do not cover **Detect Setup with AI**, a summary with knowledge base context, a merge into an existing page, review flags, or opening a source.

To run one test, add its name: `just test-app testLauncherStartsAnApp`. The result is `build/vm-app/Results.xcresult`. When a test fails, the logs of Mysli are in `build/vm-app/MysliLogs/`.

These tests delete preferences, paste, and move windows, so three things keep them away from the Mac of a person:

- Each test fails in `setUpWithError` when the Mac is not a VM, or when the variable from `scripts/test-app.sh` is missing. It does not skip, because a skipped test looks like a pass.
- The `MysliUITests` scheme skips the class, also when `-only-testing` names it. The script removes this skip only in the copy in the VM.
- The cleanup code runs only after the check passed.

When to run: after a change to one of these flows, to `AppDelegate`, or to shortcuts or permissions. [How to set up the Parallels test VM](testing-vm-parallels.md) describes how to prepare the snapshot.

## Layer 5: Sanitizer and random-order stress plan (`just test-stress`)

`MysliStress.xctestplan` (attached to `MysliStress.xcscheme`) runs `MysliTests` with Thread Sanitizer, Main Thread Checker, timeouts, and random test order.

- `just test-stress` runs `scripts/test-stress.sh` into a separate derived-data directory (`build/stress`) so it never invalidates the normal `just test` build cache.
- It exports `TEST_RUNNER_TSAN_OPTIONS=halt_on_error=1` so any data race aborts and fails the run immediately, then verifies the `.xcresult` summary.
- Pass `--iterations N` to repeat tests until failure (`-run-tests-until-failure`) or `--only TestClass` to stress one class quickly (for example, `just test-stress --only StateMachineTests --iterations 5`).
- `.github/workflows/stress.yml` runs `scripts/test-stress.sh --iterations 2` on GitHub, only when you start it by hand. It makes no release.

When to run: run `just test-stress` on your Mac after a change to locks, async work, audio callbacks, or shared test doubles. Nothing runs it for you.

## Independent verification pass

Before merging a non-trivial change, a fresh agent that did not write the code can verify the branch against written pass and fail criteria using real command output and rendered light and dark screenshots. The procedure, check matrix, and read-only brief template live in `.agents/skills/mysli-independent-verify/SKILL.md`.

## Rules for writing honest tests

- **Check the requirement, not the code.** Write assertions from what the user should observe, not by mirroring internal calls.
- **See every new test fail first.** Break the production code or run the test against the old code, observe the failure, and then restore the fix.
- **Explain changed assertions.** Whenever you change an existing assertion, write the reason in the commit message.
- **Document fake provenance.** Every fake of a macOS API must include a comment stating where its behavior was observed: a real run, Apple documentation, or not verified.

## Next steps not included yet

1. **VoiceOver spoken-text checks inside `MysliUITests`.** `XCUIVoiceOverService` ([Apple docs](https://developer.apple.com/documentation/xcuiautomation/xcuivoiceoverservice)) was tested on macOS 27.3 (`26C62`), where `enable()` times out because macOS blocks its own test runner from turning VoiceOver on automatically. Revisit once macOS fixes programmatic VoiceOver startup.
2. **More flows in `RealAppTests`.** Dictation, meeting recording, and the items of the status menu have no test in the real app.
