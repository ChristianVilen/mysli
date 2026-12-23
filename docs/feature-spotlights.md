# Feature Spotlights ("What's New")

Feature spotlights are in-window modals inside the Mysli workspace window (`WorkspaceWindowController` on **Home**) and the Settings window (`SettingsWindowController` on **General**) that announce new features and guide upgrading users into optional setup or permissions without interrupting work, meetings, dictation, or screen sharing.

## Trigger and timing

- **Automatic presentation:** Evaluated only when the user opens the workspace window to **Home** or the Settings window to **General** (for example, choosing **Open Mysli**, reopening from the Dock, or choosing **Settings…**).
- **Never overlays Meetings or Ask** (switching tabs away from **Home** immediately dismisses an open spotlight) and never opens a standalone unprompted window at launch or after a Sparkle update.
- **Suppression guards:** Automatic presentation is skipped whenever any of the following holds:
  1. First-run onboarding is not finished (`onboarding.isFinished == false`).
  2. A sheet is attached to the target window (such as Meeting Prep, Filing, or Background).
  3. The window opened for a targeted repair (`Permissions`, `Screenshots`, `Launcher`, etc.) or directly to **Meetings** / **Ask**.
  4. A meeting recording is capturing or dictation is active.
  5. `ScreenShareObserver.isSharingNow()` detects an active screen share.
  6. A spotlight was already shown or closed during the current app session.
- **On-demand access:**
  - **What’s New…** appears in the **Help** submenu of `StatusMenu` (directly above **Check for Updates…**) only while at least one eligible uncompleted/undismissed spotlight exists, presenting the spotlight over **Home** in the workspace window.
  - **Settings → General → What’s new → Show Highlights** opens a feature-eligible spotlight in place inside the Settings window, and is disabled when no spotlight applies to the current configuration.

## Eligibility, pacing, and state

- **Fresh installs:** `Onboarding.finish()` writes `onboardingFinishedVersion` once on the user's explicit **Finish** or **Skip setup** click (never overwritten by **Show Setup Again** and never written for placeholder `0.0.0`). Any spotlight whose `introducedVersion <= onboardingFinishedVersion` is skipped automatically.
- **Upgrades:** Legacy installs (`onboardingFinished == true`, `onboardingFinishedVersion == nil`) and users upgrading to a newer version see spotlights ordered by `priority` descending, `introducedVersion` descending, and catalog order. Each spotlight's pure `isEligible(context)` predicate auto-skips features that are already enabled, configured, or unavailable on this Mac.
- **Pacing:** Max one spotlight at a time, plus a 24-hour cooldown after any spotlight interaction before another automatic spotlight appears.
- **Remind me later & dismissal:**
  - The top-right pill shows **Remind me later** for up to 2 reminders (3-day snooze each). On the final showing, the pill label switches honestly to **Dismiss** and retires the spotlight permanently.
  - Clicking **Don’t show again** on the card's bottom-left permanently dismisses on the first visit.
  - Pressing `Esc` (`cancelOperation`) runs **Remind me later** (or **Dismiss** on the final showing).
  - Closing the window without clicking a spotlight button dismisses the overlay, sets the in-memory session guard, and writes zero preferences.
- **Zero-write invariant:** Launch, opening a window, refreshing, and showing an overlay write no preferences. State (`featureSpotlightStates` in `UserDefaults`) is written only on explicit user actions (primary CTA, Remind me later, Dismiss, or Don’t show again).

## Architecture

- `Mysli/FeatureSpotlight.swift`: `SemanticVersion`, `FeatureSpotlightID`, `FeatureSpotlightContext`, `FeatureSpotlightAction`, and declarative registry `FeatureSpotlight.all`.
- `Mysli/FeatureSpotlightStore.swift`: Eligibility, ordering, snooze/cooldown rules, and `UserDefaults` persistence with injected clock.
- `Mysli/FeatureSpotlightOverlayView.swift`: Dimmed full-window scrim, top-right pill, centered rounded card (`380 pt`), VoiceOver modal isolation, keyboard loop trapping, `Motion.swift` transitions, and Reduce Motion / Reduce Transparency / Increase Contrast support.
- `Mysli/FeatureSpotlightArtwork.swift`: Deterministic SwiftUI mini-UI hero banners.
- `Mysli/FeatureSpotlightCoordinator.swift`: Connects `FeatureSpotlightStore` to `WorkspaceWindowController`, `SettingsWindowController`, `StatusMenu`, and `PermissionsManager` / `PermissionGuideController`.
- `Mysli/FeatureSpotlightPreviews.swift`: Xcode `#Preview` gallery; `--uitesting` also supports **What’s New…** and `--spotlight=<id>`.
- `MysliTests/FeatureSpotlightTests.swift`: Unit tests and opt-in `MYSLI_SPOTLIGHT_SNAPSHOTS` writer (`just snapshots spotlights <dir>`).

## Adding a new spotlight

1. Add a case to `FeatureSpotlightID` in `Mysli/FeatureSpotlight.swift`.
2. Append a declarative `FeatureSpotlight` entry to `FeatureSpotlight.all` with the release `introducedVersion`, `priority`, plain-English copy (interpolating `appName`), CTA `action`, and pure `isEligible` predicate.
3. Add the corresponding hero banner view in `Mysli/FeatureSpotlightArtwork.swift` switching on `FeatureSpotlightID`.
4. Add a preview and snapshot case in `Mysli/FeatureSpotlightPreviews.swift` and `MysliTests/FeatureSpotlightTests.swift`.
