#!/bin/bash
# Generates temporary 16 kHz Int16 mono speech fixtures using macOS `say` + `afconvert`
# and runs opt-in real-model Whisper live verification (`RealWhisperLiveTests`).
set -eu

cd "$(dirname "$0")/.."

dir=$(mktemp -d /tmp/mysli-real-audio.XXXXXX)
trap 'rm -rf "$dir"' EXIT

say -o "$dir/english.aiff" "Let's ship the release on Friday afternoon."
afconvert -f caff -d LEI16@16000 -c 1 "$dir/english.aiff" "$dir/english.caf"
rm -f "$dir/english.aiff"

TEST_RUNNER_MYSLI_REAL_WHISPER_AUDIO="$dir" \
    xcodebuild -project Mysli.xcodeproj -scheme Mysli \
    -only-testing:MysliTests/RealWhisperLiveTests test
