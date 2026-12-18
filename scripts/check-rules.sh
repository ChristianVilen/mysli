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
check_imports "FoundationModels" "Mysli/AppleOnDevicePolisher\.swift"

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

# An async setUp or tearDown costs 0.1 to 0.2 s for each test in this host, so it must await something.
if hits=$(python3 - MysliTests/*.swift <<'PY'
import re, sys
start = re.compile(r'override func (setUp|tearDown)(WithError)?\(\) async')
for path in sys.argv[1:]:
    lines = open(path, encoding="utf-8").read().splitlines()
    for number, line in enumerate(lines):
        if not start.search(line):
            continue
        depth, body = 0, []
        for candidate in lines[number:]:
            body.append(candidate)
            depth += candidate.count("{") - candidate.count("}")
            if depth <= 0 and "{" in "".join(body):
                break
        if not any("await" in part for part in body):
            print(f"{path}:{number + 1}: {line.strip()}")
PY
); [ -n "$hits" ]; then
    echo "Make setUp and tearDown sync when they await nothing:"
    echo "$hits"
    failed=1
fi

if hits=$(grep -rn 'CGEvent\.tapCreate' Mysli/*.swift 2>/dev/null | grep -v '^Mysli/DictationKeyInput\.swift:'); then
    echo "CGEvent.tapCreate is allowed only in Mysli/DictationKeyInput.swift:"
    echo "$hits"
    failed=1
fi

tap_creates=$(grep -c 'CGEvent\.tapCreate' Mysli/DictationKeyInput.swift 2>/dev/null || true)
if [ "$tap_creates" -gt 1 ]; then
    echo "Mysli/DictationKeyInput.swift has $tap_creates CGEvent.tapCreate calls; only one passive Fn tap is allowed."
    failed=1
fi

if hits=$(grep -rn 'CGEvent\.tapEnable(' Mysli/*.swift 2>/dev/null | grep -vE '^[^:]+:[0-9]+:[[:space:]]*//' | grep -vE 'enable:[[:space:]]*true\b'); then
    echo "Never disable a CGEvent tap in place (CGEvent.tapEnable(enable: false) posts .tapDisabledByUserInput back into the callback); pass literal enable: true only:"
    echo "$hits"
    failed=1
fi

exit $failed
