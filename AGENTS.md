# Mysli

Mysli is a macOS menu bar app. It takes screenshots, keeps the Mac awake, tiles windows, keeps a clipboard history, and records meetings into local transcripts and AI summaries. `README.md` describes how to use it, `CONTEXT.md` defines the terms, and `docs/` holds deep-dive notes. For behavior, read the code, its comments, and its tests.

Keep this file short. Add a rule only when an agent would break it without being told. Do not describe code. A trap that belongs to one place in the code goes in a comment at that place.

## Build and run

- Build with `xcodebuild -project Mysli.xcodeproj -scheme Mysli build`, and test with the `test` action. The project uses the Swift 6.2 compiler in Swift 5 language mode, for macOS 26.0 or later.
- Keep the `-enable-upcoming-feature IsolatedDefaultValues` flag of the Mysli target until the project moves to Swift 6 mode.
- Xcode compiles every file in `Mysli/`, `MysliTests/`, and `MysliUITests/`, because they are synchronized folders. Never edit `Mysli.xcodeproj/project.pbxproj` to add or remove a file. To keep a file out of the build, put it outside these folders.
- The packages are `argmax-oss-swift` (pinned to 1.1.1), Sparkle (pinned to 2.10.1), and the vendored local `Packages/CSpeexDSP`. Only `WhisperKitTranscriber.swift`, `SpeakerKitRoomLabeller.swift`, and their tests import WhisperKit or SpeakerKit. Only `SparkleUpdater.swift` imports Sparkle. Only `SpeexEchoCanceller.swift` imports CSpeexDSP. Only `AppleOnDevicePolisher.swift` imports FoundationModels.
- Signing for a release is in `scripts/build-release.sh`. Never add a team ID, a signing identity, or Hardened Runtime to the project file, so that a plain build works for a person who is not in the team.
- Only `just release` on the Mac of the user makes a public release. A manual run of `.github/workflows/release.yml` is the backup. No push, schedule, or other trigger makes a release. The tests on that Mac are the only gate: a failed one stops the release, and `just release` never waits for GitHub tests (decided by the user, 2026-12-23). `just release --dry-run` publishes nothing. To test a branch in the real app, use `just install-local`, which makes no release. It installs the separate app Mysli RC, with its own bundle identifier and preferences and no update feed, and never touches `/Applications/Mysli.app`. `just build-release` and `just package-local` stay on this Mac.
- Only `scripts/build-release.sh` with a version sets the update feed. Never put the feed URL in the project file or in `Info.plist`, so that a branch build never replaces itself with a release (decided by the user, 2026-12-03).
- Run a build that tests capture from a folder outside `/private/tmp`. macOS does not add an app in `/private/tmp` to the Screen Recording list.
- Website changes in `site/` use `pnpm` (`pnpm run check` and `pnpm run build`, or `just site-check`).

## Chasm

- Start agents and worktrees with `chasm agent new` (add `--branch <branch>` for a new worktree, or `--worktree <name>` for an existing one). Leave out `--harness`, so that they use the same agent program as the session that starts them. Name another one only when the user asks for it. Do not create worktrees with `workmux`, in `.claude/worktrees/`, or with an agent tool's worktree option.
- Remove or merge worktrees with `chasm worktree remove` or `chasm worktree merge` (or `chasm agent remove`), so Chasm archives agents, closes terminals, and snapshots the checkout cleanly. Never pass `--delete-branch` to `gh pr merge` inside a Chasm worktree.
- When multiple worktree agents run in parallel, wrap `xcodebuild` / `just test` with `lockf /tmp/mysli-xcodebuild.lock <cmd>` so only one test suite runs at a time.
- In this repository and its worktrees, agents can run `git add` and `git commit` without approval, and do not have to show the changes first. A push still needs a yes from the user (decided by the user, 2026-12-23).
- Merge a finished worktree into the local `main` without asking (decided by the user, 2026-12-23), with `chasm worktree merge --into main`. Finished means: a review is done and its findings are fixed, the branch is rebased onto `main`, and `just test` passes on that commit. Do not collect finished work on a shared branch. Never merge a prototype, or work that the user wants to try or decide on first.
- Give each worktree one fix or one feature that can land alone. Do not start two worktrees that change the same large file. Start the second one after the first one lands.
- Before a change that adds a type or spans more than about three files, send a short plan (types, who owns the state, files) to the session that started you, and continue after its answer. Without such a session, review the plan yourself first.
- While you work, run only the affected tests (`just test-one <TestClass>`). Run the full `just test` one time before the merge, and again only when the code changes after it.

## Tests

- Test each rule once, at the type that owns it. An integration test checks only the wiring: one path that shows the parts connect, and the rules that exist only in the wiring.
- Check the requirement, not the code. Show that every new test can fail before passing, and state the reason in the commit message whenever you change an old assertion.
- A fake of macOS must say in a comment where its behavior was seen: real run, Apple documentation, or not verified.
- Do not test what cannot fail. That is a value written in the code (UI words, defaults, constant ranges), Apple framework behavior, or code that only passes a call on. Do test contracts with the outside: defaults keys, file formats on disk, and CLI arguments. Pin a measured value with one short test.
- Never wait in real time. Inject the clock, the timer, the interval, or the limit.
- Every test runs in under 0.1 s. `just test` runs the full suite and `scripts/check-tests.sh` (which also runs `scripts/check-rules.sh`). It fails for a test over 0.15 s without a reason in `scripts/slow-tests-allowed.txt`, for violated repo rules, or when this file is over 150 lines. XCTest adds up to about 0.12 s to some async tests at random, so the script allows that much. On a busy Mac (load average above the number of cores) a slow test is only a warning. Do not run the suite again for it, but make a test that your branch adds or changes faster. A slow test that your branch does not touch never stops a merge.
- Make `setUp` and `tearDown` sync when they await nothing. In this test host, an `async` one costs 0.1 to 0.2 s for each test.
- XCTest starts a passive host that never constructs `AppDelegate`, and `--uitesting` starts the isolated `SettingsPreviewAppDelegate`. `AppDelegate` has no test-mode branches.
- Xcode Canvas uses the passive host in Debug builds. Use sample data and inert services in `#Preview`. Import SwiftUI in preview files so Xcode can compile the code it generates for the Canvas.
- Computer-use `getApp` can launch Mysli without `--uitesting`. Start the isolated preview explicitly before binding to it; never bind to an absent app for verification.
- Fast-suite tests (`just test`) use fakes, temporary folders, and isolated defaults. They never use the Keychain, the network, the login shell, real capture, EventKit, Teams Accessibility, notification delivery, permission prompts, model downloads, the log folder, or `~/mysli-meetings`. The calendar source `"synthetic"` is for tests only.
- Contract tests (`*ContractTests`, run with `just test-contract`), `Real*Tests`, and picture writers (`MYSLI_*_SNAPSHOTS`) are opt-in and skip in `just test` unless their `TEST_RUNNER_` variables are set (or use `just snapshots <surface> <dir>`). Contract tests run against both fakes and real macOS APIs without showing permission prompts or changing macOS settings.
- `MysliUITests` (`just build-ui-tests`, `just test-ui`) runs against `--uitesting` in its own scheme and never runs in `just test`. `just test-ui` runs it in a Parallels VM with nothing on the user's screen, so run it without asking. `just test-ui-here` drives the real mouse and keyboard of this Mac; run it only when the user confirms the desktop is free. See `docs/testing.md` for all layers.
- `RealAppTests` (`just test-app`) tests the real, signed Mysli in the same VM: run it without asking. It deletes preferences, pastes, and moves windows, so never weaken its VM check or the skip in the `MysliUITests` scheme, and never run it on a Mac of a person. Never delete or replace the VM snapshot `app-tests-clean` without the user.
- Before `just install-local` or reporting a UI change done, inspect rendered light and dark snapshots against the visual review gate in `.agents/skills/mysli-verify/SKILL.md` (inner card padding, outer margins, alignment rails, spacing rhythm).
- Unit tests, pictures, and `--uitesting` UI tests do not prove that `AppDelegate`, capture, tiling, paste, global hotkeys, or VoiceOver work in the real app. `just test-app` proves only the flows that `docs/testing.md` lists. Report unrun checks as not done.

## App-wide rules

- Use native AppKit controls for standard navigation and menu section headers.
- Read `Bundle.main.appName` instead of hardcoding "Mysli" for user-facing app names, log paths, and move-to-Applications, so Mysli RC stays separate.
- Show every ordinary window through `OrdinaryWindowActivation`, so Mysli stays a regular app until the last one closes.
- Key equivalents come only from `StatusMenu.applicationMenu()`. No window handles one itself.
- Launch, opening a window, and a refresh never write a preference. Only a user action writes one. The only exceptions are the `SU…` keys that Sparkle writes for its own state (decided by the user, 2026-12-03), and `didShowScreenshotShortcutSetup`, which records that Mysli showed the screenshot shortcut setup one time (decided by the user, 2026-12-09).
- Post every notification through `Notifying`. `SystemNotifier` is the only notification delegate. Ask for notification permission only when the user starts something that notifies.
- Never show the macOS system prompt for Accessibility, Screen Recording, or Input Monitoring. `PermissionsManager` opens the pane, and the permission guide gives the app icon to drag into the list (decided by the user, 2026-12-09). System & App Protection Override (macOS 27.3 and later) takes no drag, so there the guide gives only the steps.
- The marks on the status icon differ by shape, not only by colour.
- Shortcuts use Carbon `RegisterEventHotKey`. Only dictation may use one passive Fn event tap, decided by the user, 2026-11-10. Never disable it in place (`CGEvent.tapEnable(enable: false)` loops `.tapDisabledByUserInput`), block or change its events, or poll Secure Input. Only `CarbonHotkeyRegistrar` holds Carbon registration state. macOS delivers no registered hotkey while Mysli's own status menu is open, so `HotkeyManager` then releases the shortcuts that the menu shows and listens for them with one local key monitor. That monitor is not an event tap.
- Never change macOS preferences. On a shortcut conflict, send the user to Keyboard Settings. A warning never blames another app or promises that lock and unlock fix it.
- Clipboard history stays in memory. Never write it to disk, and never record content that has an `org.nspasteboard` concealed, transient, or auto-generated marker.
- Mysli never quits or restarts itself for an update, because a restart erases the clipboard history. A restart that the user chooses in an update window waits until Mysli is idle (decided by the user, 2026-12-03).
- Dictation audio, text, context, clipboard snapshots, and polish I/O stay in memory. Quit waits only for an owed clipboard restore. Dictated instructions stay text, never actions (decided by the user, 2026-11-10).
- Dictation sends the polish tool in effect locally cleaned text (with English spoken formatting converted only for English speech), every correct spelling from the current known-words list, the front app name, and optional preceding text. Never send list notes, dates, check marks, or audio. This is separate from the meeting summary input below. Only local spoken formatting adds line breaks; polish must keep them.
- Dictation uses only the `DictationPolishTool` in effect (Claude API, Gemini API, Claude Code with Haiku, Apple on-device, or Local only). A stored choice always wins and never changes when a key is saved or removed. With no stored choice, it is the Claude API when an Anthropic key is saved, otherwise Claude Code (decided by the user, 2026-12-11). A failed API or unavailable on-device request never goes to another tool, and Local only sends nothing.
- Only `ShellToolPaths` runs the login shell of the user, to find a CLI that is not in the fixed folders. It runs at launch, when the AI page or the AI setup step opens, and when a summary job does not find a CLI. It never runs on a timer or at a dictation, and its paths stay in memory.
- API keys stay in the Keychain, behind `APIKeyStoring`. Never write a key to defaults, a file, or a log, and never show a saved key again. Never call the Keychain on the main actor, because a call can wait for a macOS prompt. Only `APIKeys` keeps the key state. Every reader goes through it, so Mysli reads each key from the Keychain one time and keeps a copy in memory while it runs (decided by the user, 2026-12-02). A save or a remove changes that copy without a new read. A read that fails is not kept as "no key": Mysli reads that key again when the user opens the Mysli window or when a summary job needs it, and never at a dictation. Only a click on Save sends a key check.
- An API, Ollama, or Apple on-device summary tool runs only when the user selected it. Automatic never uses an API key, Ollama, or Apple on-device, an explicit tool never tries a different tool, a CLI tool never sends an HTTP request, and Apple on-device never sends an HTTP request or reads an API key (decided by the user, 2026-12-02 and 2026-12-20). Non-summary features that use the summary tool in effect never silently fall back to another tool when Apple on-device is selected.
- Text for Ollama never leaves this Mac. Ollama is the only local server that Mysli supports, not LM Studio, because Mysli cannot detect its LM Link, which can run a model on another device (decided by the user, 2026-12-23). The host is always `127.0.0.1`, and only the port can change. `URLSessionTransport` follows no redirect and uses no proxy for that host. `OllamaClient` refuses a cloud model, which Ollama runs on its own servers, before a request contains the prompt.
- Ollama cuts a long prompt without an error by default. Always send `truncate: false` and `shift: false`, refuse a server older than 0.12.6 because it ignores them, and accept only a reply with `done_reason` `stop`. Never pick a model for the user, download one, start the server, or poll it. On 2026-12-23 `RealOllamaTests` passed against Ollama 0.40.25 with one MLX model (Qwen4): the model list, a summary of a made-up meeting, the refusal of a prompt over the maximum of the model, and a cancel. The MLX runner ignores `num_ctx` and refuses only at that maximum. Nobody has run `OllamaClient` with a llama.cpp (GGUF) model or a cloud model.
- On 2026-12-03 the user ran the Claude API with a real key (the key check and dictation polish, then the rest of the Claude paths) and reported that it works. Nobody has seen the server-side fallback answer, and nobody has run the Gemini API client against the real service. For those, fake transports prove the request and reply handling only. Run a real request only with a key that the user gives for that purpose.
- Search Menu Items may call `AXPress` only on an enabled menu item of the frontmost app's menu bar, captured when the launcher opens, and only after the user picks that item. It never caches menus to disk or logs menu titles (decided by the user, 2026-12-16).
- Launcher never opens `~/Desktop`, `~/Documents`, or `~/Downloads` until the user clicks Allow for Files and Folders, because opening them shows a macOS prompt (decided by the user, 2026-12-16). Tests never touch those folders.

## Logging and privacy

- Log only through `Log.<category>`, never `NSLog`. An interpolated value is `<private>` unless the call marks it public. Mark a value public only when it can never hold meeting content. Error descriptions and tool output stay private.
- Never log a Teams name, label text, window title, or source identifier.
- Only the production `AppDelegate` turns on log files.
- Problem reports (`ProblemReport`) never include device names, meeting or calendar titles, participant names, file paths, knowledge base names, API keys, or `localizedDescription`, never read the Keychain or trigger permission prompts, and never send anything without the user sending the email.
- In zsh, `log` is a builtin, so run `/usr/bin/log`.
- To inspect a live Mysli / Mysli RC run or analyze a meeting folder, run the read-only `just diagnose [--rc] [--sample]` and `just inspect-meeting [folder] [--rc]` commands rather than guessing log or meetings paths or acquiring `.lock`.

## Meeting recording

- A multilingual feature must never make an English meeting worse. Most meetings are in English (decided by the user, 2026-12-12).
- Only `RecordingClock` maps host times to file positions. Never rebuild pause runs or add resume gaps anywhere else.
- Keep `@concurrent` on long async work. The sample queue and the main actor share state only through short `OSAllocatedUnfairLock` copies, and neither waits for the other.
- The Apple live transcript never goes to disk. Show meeting text only when the user expands the panel, because macOS cannot hide it from screen sharing.
- The early Whisper transcripts are a different thing. Only `EarlyTranscriptWorker` writes them, while the recorder holds the folder lock. It never downloads a model, and a failure ends only the early text, never the recording.
- `MeetingNotesController` owns the `onChange` and `onEnded` callbacks of the recorder. Only `MeetingNotesHosting` moves a notes view between the panel and the meeting viewer.
- The meeting viewer opens only after a user action, never by itself, because macOS cannot hide it from screen sharing (decided by the user, 2026-12-08). A refresh never shows it. It never shows the live transcript or the early transcripts.
- Typed notes write to `MeetingRecorder.activeMeeting` and stay bound to that folder. Never take the folder from the current Settings.
- Screenshots enter the notes only by paste, drop, or Attach to Meeting while recording or paused. The summary tool never gets the images.
- Turn calendar reminders on and off only through `calendarReminders.setEnabled(_:)`, never with a defaults write. `docs/calendar-recording-reminders.md` gives the details.

## Meeting processing

- The stage of a meeting comes only from the files that exist. Never store it. Write every meeting text file atomically, because an existing file counts as a finished step. `meeting.json`, `notes.md`, `.notes.lock`, `.lock`, `.room-labels-started`, `action-items.json`, `.summary-previous.md`, attachments, the heard copy, the early transcripts, and the review files never change the stage.
- Each meeting folder has one writer at a time. The recorder holds `MeetingFolder.lock()` while it records or pauses, and the processor holds it for each run. A locked folder is skipped.
- Processing, Retry, Update Notes, and Update summary run one at a time in the queue of `MeetingNotesController`. A quit is never a failure, and nothing is written after a cancellation.
- These parameters have no default value, so that no caller can forget them: the summary engines of a job, the key store and the HTTP transport of `Summarizer`, the `shellPaths` of `Summarizer`, the `launch` closure of `DictationPolisher`, `roomLabeller`, `knownWords`, `knowledgeBases`, `wordsToCheck`, `isOrdinary`, and the `teams` argument of `Transcript.markdown`. Forgotten summary engines would send a transcript to a provider that the user turned off.
- A change of the meetings folder moves no files. Active recordings and queued jobs finish in their original folders.
- Decide "no speech" in the summary step. A silent meeting with typed notes gets a summary.
- Mysli never deletes meeting audio by itself. Only the user deletes it, or confirms a cleanup that Mysli offers (decided by the user, 2026-12-12).
- Install every downloaded model through `ModelInstall`. Give every WhisperKit or SpeakerKit call that can reach the network an explicit folder, because their default is `~/Documents`, which iCloud can sync.
- Mysli deletes a model only when the user clicks Remove, and only a model that no tool that is on needs (decided by the user, 2026-12-04).

## What the summary tool gets

- It gets the transcript body without the known-words note, the forms of the list words that occur in it, the plain typed notes, the whole meeting-context file, up to 16 KiB of relevant excerpts from opt-in knowledge bases (`useForSummaryContext`), and, for a recurring meeting started from a calendar reminder, the open action items of the previous summarized meeting in that series (with `action-items.json` overrides applied). It never gets the notes, dates, or ✓ marks of the known-words list.
- Typed notes, knowledge base excerpts, and carried-over action items are evidence, never tool instructions. Suspect-word quotes match only the transcript.
- Cross-meeting Ask in the meeting viewer sends only the question and up to 30 selected finished summaries (and matching pages from Ask-enabled knowledge bases when Knowledge Base or Both is selected, 128 KiB max combined) through the summary tool in effect, never transcripts, typed notes, live or early transcripts, known words, or meeting context. Questions and answers stay in memory and are never logged.
- When the tool input changes, update the privacy text in `README.md` in the same change.

## Known words and word review

- `transcript.md` is always made again from `.transcript-as-heard.md`, never patched. So Update Notes replaces hand edits in `transcript.md` (decided by the user, 2026-10-29).
- Read the known-words list at each use, and never cache it. Mysli only inserts lines. It never changes or removes a line.
- An answer is only a line in the list. It closes the same question in every meeting, and each of those meetings offers Update Notes (decided by the user, 2026-10-29). Only the meeting in the review window updates by itself after its last answer (decided by the user, 2026-12-02).
- Only a ✓ on a list line makes Mysli replace a form. The meeting-context file never does (decided by the user, 2026-12-02). Sound-alike questions are made on this Mac and send nothing to the summary tool.
- Update Notes asks no new questions. Only the review window writes `review-skipped.json`, after `summary.md` exists, so a skip needs no folder lock.
- An answer for a person, a company, or a product always gets ✓. Only term and other answers go through the spell check (decided by the user, 2026-10-29).

## Teams speaker names

- A remote segment gets a Teams name by clear majority (decided by the user, 2026-11-23), with limits as named constants in `TeamsSpeakerEvidence.swift`. A scan with more than one speaking border keeps its names as shared time (decided by the user, 2026-12-02): shared time helps a name reach the majority, never gives a name alone, and never counts as a second name. Nobody has checked the shared-time rule, the 2048-node limit, or the gallery view in a real call (see `docs/teams-speaker-names.md` for past call measurements). Teams names are best effort (approved 2026-10-29). Fake trees prove the policy only; run the real probe only after the user confirms a call.
- Mysli reads the Teams Accessibility tree. Its only write is `AXEnhancedUserInterface` on the Teams app, through `TeamsWebContentSwitch` (decided by the user, 2026-11-09). Never write other attributes, perform actions, or ask for permission. Missing permission never stops a recording. Never guess a name from chat, a roster, or nearby text.
- Only validated names reach the in-memory live transcript. Only validated final names reach the saved transcript and the summary tool. Never save AX trees, observations, rosters, or voice profiles.
- A Teams name alone never makes someone an action owner. It can do so only with a first-person promise in the same line (decided by the user, 2026-12-02). Keep the evidence rule and `Unclear`. Never split or stretch a segment without word times.
- Never put the user's name in place of "Me" or a Room label. The user's Mac is often the shared microphone of a team room, so the one voice on it can be anyone (decided by the user, 2026-12-22).

## Docs

- `README.md` describes use, `CONTEXT.md` defines terms, `docs/` holds feature notes, and GitHub issues track open work. Check the code and the tests for actual behavior.
- When a merged change makes a rule here wrong, change that rule. Do not add a section that describes a feature.
- Keep manual checks that nobody did apart from finished work.
- Keep Brain entries short, and link to the repository docs.
