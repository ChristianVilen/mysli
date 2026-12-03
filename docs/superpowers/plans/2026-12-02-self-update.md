# Self-update: DMG download, Sparkle updates, release on demand

Status: shipped in https://github.com/ChristianVilen/mysli/pull/63 on 2026-12-03. Manual checks that nobody did yet: item 18, the move question from a real DMG, the "already checking" alert, and the wait in `just install`.

You are the main session for this branch (`self-update`). The user settled every decision below in a grilling round. Do not run the grilling skill again, and do not re-open these decisions. Ask the user only when something blocks you or when a fact makes a decision impossible.

First step: save this file as `docs/superpowers/plans/2026-12-02-self-update.md` in the branch, and commit it after you show it to the user.

## Goal

A user who is not technical can install Mysli from a download button on the website and gets updates without Terminal.

## What exists now

- The release is signed with Developer ID and notarized. `scripts/build-release.sh` builds, `scripts/notarize.sh` notarizes and writes `Mysli.zip`. `justfile` has `release`, `package`, and `install`.
- `.github/workflows/release.yml` runs on each push to `main`, makes the next tag (`V1.1.N`, newest `V1.1.63`), creates the GitHub release with `Mysli.zip`, and updates the cask in the repository `ChristianVilen/homebrew-mysli` (it rewrites only `version` and `sha256`).
- `Mysli/Info.plist` has the fixed values `CFBundleShortVersionString` `1.0` and `CFBundleVersion` `1`, so the app always reports 1.0.
- The website is an Astro site in `site/`. `.github/workflows/deploy-site.yml` deploys it on a push to `main` that changes `site/**`. The install text is in `site/src/components/Install.astro`.

## Decisions

### Release

1. **Trigger.** `release.yml` runs only from `workflow_dispatch`, with an input `bump`: `patch`, `minor`, or `major` (default `patch`). A push to `main` makes no release. Add `just publish bump="patch"`, which runs `gh workflow run release.yml -f bump={{bump}}`.
2. **First version.** `V1.2.0` (run with `bump=minor`). Tags keep the `V` prefix, so the cask URL does not change. The app gets the number without the `V`.
3. **Version in the app.** The workflow passes the version to `scripts/build-release.sh`, which gives it to xcodebuild for `CFBundleShortVersionString` and `CFBundleVersion` (the same value, for example `1.2.0`; Sparkle compares `CFBundleVersion`). `Info.plist` uses build-setting placeholders. A build without a version (`just install`, `just package`, Xcode) shows the newest tag plus `-local`, for example `1.2.0-local`. A plain Xcode build must still have a valid version.
4. **Release notes.** The commit subjects since the previous tag. The same text goes into the GitHub release and into the appcast.
5. **Assets.** Each release has `Mysli.dmg` (for the website) and `Mysli.zip` (for Sparkle and Homebrew), with these fixed names, plus `appcast.xml`.
6. **DMG.** Plain: the app and an `Applications` shortcut, volume name `Mysli`, made with Apple's `hdiutil`. No background picture and no new tool. Sign it with the Developer ID certificate, notarize it, and staple it. Extend `scripts/notarize.sh`, so that `just package` also makes and checks the DMG.

### Sparkle

7. **Package.** `https://github.com/sparkle-project/Sparkle`, exactly `2.10.1` (the newest release, 2026-10-25). Read the Sparkle documentation before you start, especially the parts about code signing with Hardened Runtime for an app without a sandbox, `generate_appcast` / `sign_update`, and the delegate methods. Prove with `just package` that notarization accepts the app with Sparkle in it, and that `codesign --verify --deep --strict` passes. If the nested Sparkle helpers need a new signature, do it in `scripts/build-release.sh`.
8. **Feed.** The appcast is a file in each GitHub release. The app reads `https://github.com/ChristianVilen/mysli/releases/latest/download/appcast.xml`. The workflow makes it with the tools from the Sparkle 2.10.1 release archive, downloaded in CI. Do not install anything globally.
9. **Update key.** Sparkle signs updates with an EdDSA key. The public key goes into `Info.plist` (`SUPublicEDKey`). The private key goes into a new GitHub secret `SPARKLE_PRIVATE_KEY`. The user makes the key with Sparkle's `generate_keys` on their own Mac, saves a copy in 1Password, and sets the secret in their own Terminal. Give the user the exact commands when you need the public key. The private key must never come into an agent session, a log, or a file in the repository.
10. **Updater only in release builds.** Only a build from the release workflow has the feed URL. A build without a feed never starts Sparkle. This keeps Sparkle from replacing a branch build from `just install` with a release.
11. **Behaviour.** Sparkle checks one time each day, downloads in the background, and installs at the next quit. No permission question at first launch (`SUEnableAutomaticChecks` and `SUAutomaticallyUpdate` on). Mysli never quits or restarts itself for an update. Its clipboard history is in memory only, and a restart would erase it.
12. **Idle rule.** When the user selects Install in a Sparkle window, Mysli delays the restart until it is idle: no recording, no paused recording, no dictation, and no meeting processing. Use Sparkle's delegate for a postponed relaunch.
13. **Controls.**
    - The status menu gets "Check for Updates…" next to "Settings…". Key equivalents come only from `StatusMenu.applicationMenu()`.
    - The Help page in Settings (where "Show Setup Again" is) gets an "Updates" group: the text "Mysli 1.2.0", a switch "Install updates automatically" (on by default), and a "Check Now" button.
    - In a build without a feed, the group shows "Mysli 1.2.0-local · Updates are off in this build", and the switch and the button are not available. "Check for Updates…" says the same.
    - Sparkle's windows must work with `OrdinaryWindowActivation` (Mysli is an `LSUIElement` app). Read the `AGENTS.md` rules about windows and preferences: launch never writes a preference, only a user action does.

### First launch

14. **Move to Applications.** Only in a build with the updater on. At launch, when the app does not run from `/Applications` or `~/Applications` (for example from Downloads, from the opened DMG, or from a temporary copy that macOS made, "App Translocation"), Mysli asks: "Move Mysli to the Applications folder?", with **Move**, **Don't Move**, and a "Don't ask again" check box. It asks before the setup guide, and again at each launch until the app moves or the user selects "Don't ask again".
    - **Move** copies the app to `/Applications` (an existing copy goes to the Trash), starts the new copy, quits, and moves the old copy to the Trash. For a translocated app, find the original location.
    - Permissions stay, because the Developer ID signature does not change.

### Website, Homebrew, docs

15. **Website.** In `Install.astro`: a large **Download for Mac** button that links to `https://github.com/ChristianVilen/mysli/releases/latest/download/Mysli.dmg`, with "Needs macOS 26 Tahoe" below it. Under that, a smaller "Or install with Homebrew" block with the commands that the site shows now. The link gives no file until the first release with a DMG exists, so the user must run the release soon after the push.
16. **Homebrew cask.** The workflow continues to update `version` and `sha256` of the zip. `auto_updates true` comes later, in a separate pull request in `ChristianVilen/homebrew-mysli`, only after the test in item 18 passes. Without that flag, `brew upgrade` continues to update the app if the updater in 1.2.0 is broken.
17. **Docs.**
    - `README.md`: the install section (download first, Homebrew second), a short section about updates, and the privacy text: once a day Mysli sends a request to GitHub, which gets the IP address and the app version.
    - `AGENTS.md`: change the rule "A push to `main` makes a public release…" (the release now comes only from the workflow), and the rule that `argmax-oss-swift` is the only package. Ask the user before you add a new rule.
18. **Test after the merge** (the user does this; write it in the plan as a manual check that nobody did yet):
    1. Run the release with `bump=minor` → `V1.2.0`.
    2. Install the DMG from the website on the user's Mac.
    3. Run the release with `bump=patch` → `V1.2.1`.
    4. Check that Mysli finds 1.2.1 and installs it.
    5. Then add `auto_updates true` to the cask.

## How to work

- **Your Mac is in use.** The user records meetings on this Mac. Never run `just install`, and never quit, replace, or start `/Applications/Mysli.app` without a yes from the user in this session. Builds, tests, and `just package` are fine.
- Follow the user's global `CLAUDE.md`. Subagents write the code (`implementer-opus` for the Sparkle setup, the idle rule, and the move to Applications; `implementer-sonnet` for the workflow, the scripts, the site, and other clear work). You review each diff. Show each change to the user before each commit. No co-author line. Never push.
- **Tests (decided by the user):** TDD for exactly two rules: the idle rule (item 12) and the location rule (item 14: which app location gives the question). No tests for the Sparkle setup, the UI, the scripts, or the workflow. Pass this decision into each subagent brief. Follow the test rules in `AGENTS.md`. At the end, run the full test suite and then `scripts/check-tests.sh`.
- **Order of commits:**
  1. The plan file.
  2. Version numbers, release trigger, `just publish`.
  3. DMG.
  4. Sparkle package, feed, update key, behaviour, idle rule, controls.
  5. Move to Applications.
  6. Website, `README.md`, `AGENTS.md`.
- **Safety of the push.** When `main` is pushed, GitHub runs the workflow file of the pushed head commit. Make sure that the commit with the new trigger is in the branch before the user merges and pushes, or the push makes a release.
- **Final report to the user.** In plain English (ASD-STE100), for a reader who is not a native speaker: what changed, what you checked, what you did not check, and the steps that the user must do (make the key, set the secret, merge, push, run the release, the test in item 18).
