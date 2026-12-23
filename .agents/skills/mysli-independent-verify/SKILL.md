---
name: mysli-independent-verify
description: >-
  Run an independent verification pass on a Mysli branch or PR using a fresh
  agent that did not write the change. Use before merging a non-trivial change,
  before `just install-local`, or when asked for an independent check with
  screenshot and test evidence.
---

# Independent verification pass for Mysli

Have a fresh agent that did not write the change verify the branch against written pass and fail criteria, using real command output and rendered screenshots as evidence.

## 1. Rules for independence

- Start a fresh subagent with no shared conversation history.
- The verifier edits no tracked files and makes no commits.
- Give the verifier only the base branch or commit range, the stated goal, and the pass and fail criteria.
- Wrap every `xcodebuild` and `just test*` call with `lockf /tmp/mysli-xcodebuild.lock`.
- Run `just test-ui` and `just test-app` when the change needs them. They run in the test VM and do not disturb the user.
- Never run `just test-ui-here` unless the brief says that the user confirmed a free desktop.
- Never touch `/Applications`, running Mysli or Mysli RC, Keychain, `~/mysli-meetings`, or macOS preferences.

## 2. Checks the verifier runs

First, read `AGENTS.md`, `.agents/skills/mysli-verify/SKILL.md`, `git log --stat <base>..HEAD`, and `git diff <base>...HEAD` (plus `git diff` for any uncommitted changes).

Then run the checks that match the changed files:

| What changed | Command to run |
| :--- | :--- |
| Any change | `just check-rules` and `lockf /tmp/mysli-xcodebuild.lock just test` |
| UI views, windows, sheets, or layout in `Mysli/` | `lockf /tmp/mysli-xcodebuild.lock just snapshots <surface> <out-dir>` and inspect light and dark PNGs with `read_file` against the five visual checks in `.agents/skills/mysli-verify/SKILL.md` |
| macOS adapters, fakes, or `*ContractTests.swift` | `lockf /tmp/mysli-xcodebuild.lock just test-contract` |
| Locks, async tasks, audio callbacks, or shared test doubles | `lockf /tmp/mysli-xcodebuild.lock just test-stress --only <TestClass> --iterations 2` (or full `just test-stress` before merging) |
| Windows, sheets, menus, focus, or `MysliUITests/` | `lockf /tmp/mysli-xcodebuild.lock just test-ui` |
| `AppDelegate`, setup, global shortcuts, clipboard history, capture, tiling, Launcher, or `RealAppTests` | `lockf /tmp/mysli-xcodebuild.lock just test-app` |
| Website files in `site/` | `just site-check` |

## 3. Diff audit checklist

Check the diff directly for problems automated suites miss:

1. **AGENTS.md compliance.** Verify import boundaries, logging privacy, preference-write rules, no team ID or signing settings in `project.pbxproj`, and `AGENTS.md` line count at or below 150.
2. **Test honesty.** Confirm new tests check observable behavior rather than internal calls, changed assertions state the reason in the commit message, and every macOS fake states where its behavior was observed.
3. **Doc accuracy.** Confirm every command, file path, and claim in modified docs matches the actual repository.
4. **Edge cases.** Look for missing cleanup, leaked locks or sleep assertions, keyboard focus regressions, or unhandled error paths in the diff.

## 4. Required verifier report

Return four sections:

1. **Verdict.** `PASS` or `FAIL`. Any failed command, visual defect, broken doc claim, or rule violation makes the verdict `FAIL`.
2. **Criteria checked.** One line per pass or fail criterion with concrete evidence: exact command, exit code, test count, and PNG paths inspected.
3. **Defects found.** File path, line number, and exact failure for each problem. Write `None` when clean.
4. **Not checked.** List checks that did not run, including manual checks in the signed app (dictation, recording, VoiceOver, and the flows that `just test-app` does not cover), and `just test-ui` or `just test-app` if the test VM did not work.

## 5. Brief template for spawning the verifier

```text
Verify the Mysli branch in <worktree-path> against <base> following `.agents/skills/mysli-independent-verify/SKILL.md`.

Goal of the change:
- <plain statement of what the change is supposed to achieve>

Pass and fail criteria:
- <observable requirement 1>
- <observable requirement 2>

Do not run `just test-ui-here`. Use `just test-ui` and `just test-app`, which run in the test VM.

Do not edit any tracked files. Return the four-section verifier report.
```
