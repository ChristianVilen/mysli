#!/bin/bash
# Runs one of Mysli's opt-in native UI picture writers (MYSLI_*_SNAPSHOTS).
#
# Usage:
#   scripts/snapshots.sh --list
#   scripts/snapshots.sh <surface> <output-dir>
set -eu

cd "$(dirname "$0")/.."

list_surfaces() {
    cat <<'EOF'
Available snapshot surfaces:
  ai                MYSLI_AI_SETTINGS_SNAPSHOTS      SettingsWindowControllerTests/testWritesAISettingsPictures
  clipboard         MYSLI_CLIPBOARD_SNAPSHOTS        ClipboardHistoryControllerTests/testWritesAPictureOfEachPanelState
  combined          MYSLI_COMBINED_SNAPSHOTS         MeetingCombinedPanelTests
  dictation         MYSLI_DICTATION_SNAPSHOTS        DictationPanelTests/testWritesPictures + SettingsWindowControllerTests/testWritesDictationSettingsPictures
  editor            MYSLI_EDITOR_SNAPSHOTS           EditorWindowTests/testWritesAPictureOfEachEditorState
  flight            MYSLI_FLIGHT_SNAPSHOTS           ScreenshotFlightPictureTests
  home              MYSLI_HOME_SNAPSHOTS             HomeViewTests/testWritesHomeAndPrepPictures
  keep-awake        MYSLI_KEEP_AWAKE_SNAPSHOTS       KeepAwakeControllerTests/testWritesAPictureOfIdleAndRunning
  launcher          MYSLI_LAUNCHER_SNAPSHOTS         LauncherControllerTests/testWritesAPictureOfEachPanelState
  log               MYSLI_LOG_SNAPSHOTS              LogWindowControllerTests/testRendersLogWindowStates
  meeting-viewer    MYSLI_MEETING_VIEWER_SNAPSHOTS   MeetingViewerPictureTests
  onboarding        MYSLI_ONBOARDING_SNAPSHOTS       OnboardingWindowTests/testPictures
  panel             MYSLI_PANEL_SNAPSHOTS            MeetingControlsPanelTests/testWritesAPictureOfEachState
  panel-motion      MYSLI_PANEL_MOTION_SNAPSHOTS     MeetingPanelMotionPictureTests
  permission-guide  MYSLI_PERMISSION_GUIDE_SNAPSHOTS PermissionGuideTests/testWritesAPictureOfEachGuideState
  permissions       MYSLI_PERMISSIONS_SNAPSHOTS      SettingsWindowControllerTests/testWritesPermissionsPictures
  report-problem    MYSLI_REPORT_PROBLEM_SNAPSHOTS   ProblemReportTests/testWritesReportProblemPictures
  settings          MYSLI_SETTINGS_SNAPSHOTS         SettingsWindowControllerTests/testWritesSettingsPictures
  settings-search   MYSLI_SETTINGS_SEARCH_SNAPSHOTS  SettingsWindowControllerTests/testWritesSearchPictures
  spotlights        MYSLI_SPOTLIGHT_SNAPSHOTS        FeatureSpotlightTests/testWritesSpotlightSnapshots
  thumbnail         MYSLI_THUMBNAIL_SNAPSHOTS        ThumbnailStackManagerTests/testWritesAPictureOfOneThumbnailAndAStack
  typed-notes       MYSLI_TYPED_NOTES_SNAPSHOTS      MeetingTypedNotesViewTests/testNativeSnapshots
  workspace         MYSLI_WORKSPACE_SNAPSHOTS        WorkspaceWindowTests/testWritesWorkspaceSnapshots
EOF
}

if [ "${1:-}" = "--list" ] || [ "${1:-}" = "-l" ]; then
    list_surfaces
    exit 0
fi

if [ $# -lt 2 ]; then
    echo "Usage: scripts/snapshots.sh <surface> <output-dir>" >&2
    echo "       scripts/snapshots.sh --list" >&2
    exit 1
fi

surface=$1
out_dir=$2
shift 2

case "$surface" in
    ai)
        var=TEST_RUNNER_MYSLI_AI_SETTINGS_SNAPSHOTS
        targets=(-only-testing:MysliTests/SettingsWindowControllerTests/testWritesAISettingsPictures)
        ;;
    clipboard)
        var=TEST_RUNNER_MYSLI_CLIPBOARD_SNAPSHOTS
        targets=(-only-testing:MysliTests/ClipboardHistoryControllerTests/testWritesAPictureOfEachPanelState)
        ;;
    combined)
        var=TEST_RUNNER_MYSLI_COMBINED_SNAPSHOTS
        targets=(-only-testing:MysliTests/MeetingCombinedPanelTests)
        ;;
    dictation)
        var=TEST_RUNNER_MYSLI_DICTATION_SNAPSHOTS
        targets=(
            -only-testing:MysliTests/DictationPanelTests/testWritesPictures
            -only-testing:MysliTests/SettingsWindowControllerTests/testWritesDictationSettingsPictures
        )
        ;;
    editor)
        var=TEST_RUNNER_MYSLI_EDITOR_SNAPSHOTS
        targets=(-only-testing:MysliTests/EditorWindowTests/testWritesAPictureOfEachEditorState)
        ;;
    flight)
        var=TEST_RUNNER_MYSLI_FLIGHT_SNAPSHOTS
        targets=(-only-testing:MysliTests/ScreenshotFlightPictureTests)
        ;;
    home)
        var=TEST_RUNNER_MYSLI_HOME_SNAPSHOTS
        targets=(-only-testing:MysliTests/HomeViewTests/testWritesHomeAndPrepPictures)
        ;;
    keep-awake)
        var=TEST_RUNNER_MYSLI_KEEP_AWAKE_SNAPSHOTS
        targets=(-only-testing:MysliTests/KeepAwakeControllerTests/testWritesAPictureOfIdleAndRunning)
        ;;
    launcher)
        var=TEST_RUNNER_MYSLI_LAUNCHER_SNAPSHOTS
        targets=(-only-testing:MysliTests/LauncherControllerTests/testWritesAPictureOfEachPanelState)
        ;;
    log)
        var=TEST_RUNNER_MYSLI_LOG_SNAPSHOTS
        targets=(-only-testing:MysliTests/LogWindowControllerTests/testRendersLogWindowStates)
        ;;
    meeting-viewer)
        var=TEST_RUNNER_MYSLI_MEETING_VIEWER_SNAPSHOTS
        targets=(-only-testing:MysliTests/MeetingViewerPictureTests)
        ;;
    onboarding)
        var=TEST_RUNNER_MYSLI_ONBOARDING_SNAPSHOTS
        targets=(-only-testing:MysliTests/OnboardingWindowTests/testPictures)
        ;;
    panel)
        var=TEST_RUNNER_MYSLI_PANEL_SNAPSHOTS
        targets=(-only-testing:MysliTests/MeetingControlsPanelTests/testWritesAPictureOfEachState)
        ;;
    panel-motion)
        var=TEST_RUNNER_MYSLI_PANEL_MOTION_SNAPSHOTS
        targets=(-only-testing:MysliTests/MeetingPanelMotionPictureTests)
        ;;
    permission-guide)
        var=TEST_RUNNER_MYSLI_PERMISSION_GUIDE_SNAPSHOTS
        targets=(-only-testing:MysliTests/PermissionGuideTests/testWritesAPictureOfEachGuideState)
        ;;
    permissions)
        var=TEST_RUNNER_MYSLI_PERMISSIONS_SNAPSHOTS
        targets=(-only-testing:MysliTests/SettingsWindowControllerTests/testWritesPermissionsPictures)
        ;;
    report-problem)
        var=TEST_RUNNER_MYSLI_REPORT_PROBLEM_SNAPSHOTS
        targets=(-only-testing:MysliTests/ProblemReportTests/testWritesReportProblemPictures)
        ;;
    settings)
        var=TEST_RUNNER_MYSLI_SETTINGS_SNAPSHOTS
        targets=(-only-testing:MysliTests/SettingsWindowControllerTests/testWritesSettingsPictures)
        ;;
    settings-search)
        var=TEST_RUNNER_MYSLI_SETTINGS_SEARCH_SNAPSHOTS
        targets=(-only-testing:MysliTests/SettingsWindowControllerTests/testWritesSearchPictures)
        ;;
    spotlights)
        var=TEST_RUNNER_MYSLI_SPOTLIGHT_SNAPSHOTS
        targets=(-only-testing:MysliTests/FeatureSpotlightTests/testWritesSpotlightSnapshots)
        ;;
    thumbnail)
        var=TEST_RUNNER_MYSLI_THUMBNAIL_SNAPSHOTS
        targets=(-only-testing:MysliTests/ThumbnailStackManagerTests/testWritesAPictureOfOneThumbnailAndAStack)
        ;;
    typed-notes)
        var=TEST_RUNNER_MYSLI_TYPED_NOTES_SNAPSHOTS
        targets=(-only-testing:MysliTests/MeetingTypedNotesViewTests/testNativeSnapshots)
        ;;
    workspace)
        var=TEST_RUNNER_MYSLI_WORKSPACE_SNAPSHOTS
        targets=(-only-testing:MysliTests/WorkspaceWindowTests/testWritesWorkspaceSnapshots)
        ;;
    *)
        echo "Unknown surface '$surface'." >&2
        list_surfaces >&2
        exit 1
        ;;
esac

mkdir -p "$out_dir"
env "$var=$out_dir" xcodebuild -project Mysli.xcodeproj -scheme Mysli test "${targets[@]}" "$@"
