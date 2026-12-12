#!/bin/bash
# Checks mechanical AGENTS.md invariants that do not need a test run.
# Called by scripts/check-tests.sh and `just check-rules`.
set -eu

cd "$(dirname "$0")/.."
failed=0

lines=$(wc -l < AGENTS.md)
if [ "$lines" -gt 150 ]; then
    echo "AGENTS.md has $lines lines. Keep it at 150 or fewer."
    failed=1
fi

if hits=$(grep -rn 'NSLog(' Mysli/*.swift 2>/dev/null); then
    echo "NSLog is forbidden in Mysli/ (use Log.<category>):"
    echo "$hits"
    failed=1
fi

check_imports() {
    local module=$1
    shift
    local allowed_pattern=$1
    if hits=$(grep -rnE "^[[:space:]]*(@[[:alnum:]_]+[[:space:]]+)*((public|internal|fileprivate|private|package)[[:space:]]+)?import[[:space:]]+$module\\b" Mysli/ MysliTests/ 2>/dev/null | grep -vE "^($allowed_pattern):"); then
        echo "Forbidden import of $module (allowed only in $allowed_pattern):"
        echo "$hits"
        failed=1
    fi
}

check_imports "WhisperKit" "Mysli/WhisperKitTranscriber\.swift|Mysli/SpeakerKitRoomLabeller\.swift|MysliTests/WhisperKitTranscriberTests\.swift|MysliTests/SpeakerKitRoomLabellerTests\.swift"
check_imports "SpeakerKit" "Mysli/WhisperKitTranscriber\.swift|Mysli/SpeakerKitRoomLabeller\.swift|MysliTests/WhisperKitTranscriberTests\.swift|MysliTests/SpeakerKitRoomLabellerTests\.swift"
check_imports "Sparkle" "Mysli/SparkleUpdater\.swift"
check_imports "CSpeexDSP" "Mysli/SpeexEchoCanceller\.swift"

if hits=$(grep -nE 'DEVELOPMENT_TEAM|CODE_SIGN_IDENTITY|ENABLE_HARDENED_RUNTIME' Mysli.xcodeproj/project.pbxproj 2>/dev/null); then
    echo "Signing/Hardened Runtime settings belong in scripts/build-release.sh, not project.pbxproj:"
    echo "$hits"
    failed=1
fi

if hits=$(grep -n 'MYSLI_UPDATE_FEED_URL' Mysli.xcodeproj/project.pbxproj 2>/dev/null | grep -v 'MYSLI_UPDATE_FEED_URL = "";'); then
    echo "MYSLI_UPDATE_FEED_URL must stay empty in project.pbxproj:"
    echo "$hits"
    failed=1
fi

if hits=$(grep -nE '<string>https?://[^<]*appcast' Mysli/Info.plist 2>/dev/null); then
    echo "Do not hardcode the update feed URL in Mysli/Info.plist:"
    echo "$hits"
    failed=1
fi

exit $failed
