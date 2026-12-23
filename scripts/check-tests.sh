#!/bin/bash
# Run after a full test run. Fails when a test takes more than the limit and
# scripts/slow-tests-allowed.txt gives no reason for it, or when AGENTS.md
# is over 150 lines. On a busy Mac, a slow test is only a warning.
#
# Usage: scripts/check-tests.sh [result.xcresult]
# Without an argument, it reads the newest test result in the DerivedData
# folder of this checkout.
set -eu

cd "$(dirname "$0")/.."
# The goal is 0.1 s, but XCTest adds up to about 0.12 s to some async tests at
# random in this test host. A 0.1 s limit would fail one run and pass the next.
limit=0.15
allowed=scripts/slow-tests-allowed.txt
failed=0

result=${1:-}
if [ -z "$result" ]; then
    project="$PWD/Mysli.xcodeproj"
    for info in ~/Library/Developer/Xcode/DerivedData/Mysli-*/info.plist; do
        if [ "$(/usr/libexec/PlistBuddy -c 'Print :WorkspacePath' "$info" 2>/dev/null)" = "$project" ]; then
            result=$(/bin/ls -dt "$(dirname "$info")"/Logs/Test/*.xcresult 2>/dev/null | head -1)
        fi
    done
fi
[ -n "$result" ] || { echo "No test result found. Run the tests, or pass a .xcresult path." >&2; exit 2; }

tests=$(xcrun xcresulttool get test-results tests --path "$result") || { echo "Cannot read $result." >&2; exit 2; }
# Every test that ran, slowest first, as "Class/testName()\tseconds".
durations=$(jq -r '
    [.. | objects | select(.nodeType == "Test Case" and .result != "Skipped")]
    | sort_by(-.durationInSeconds)[] | "\(.nodeIdentifier)\t\(.durationInSeconds * 1000 | round / 1000)"' <<< "$tests")
[ -n "$durations" ] || { echo "$result has no test that ran." >&2; exit 2; }
slow=$(awk -F'\t' -v limit="$limit" '($2 + 0) > limit' <<< "$durations")

# Other builds on the Mac make every test slower, so the times prove nothing then.
load=$(sysctl -n vm.loadavg | awk '{ print $2 }')
cores=$(sysctl -n hw.ncpu)
busy=0
if awk -v l="$load" -v c="$cores" 'BEGIN { exit !(l > c) }'; then busy=1; fi

unexplained=0
while IFS=$'\t' read -r test seconds; do
    [ -n "$test" ] || continue
    if ! grep -Fq "$test" "$allowed"; then
        echo "Slow test without a reason in $allowed: $test ($seconds s)"
        unexplained=1
    fi
done <<< "$slow"
if [ "$unexplained" = 1 ]; then
    if [ "$busy" = 1 ]; then
        echo "Only a warning: the Mac is busy (load $load, $cores cores)."
    else
        failed=1
    fi
fi

# An entry for a test that now meets the 0.1 s goal only makes the list longer.
while read -r test _; do
    case "$test" in ''|'#'*) continue ;; esac
    seconds=$(awk -F'\t' -v t="$test" '$1 == t { print $2 }' <<< "$durations")
    if [ -z "$seconds" ] || awk -v s="$seconds" 'BEGIN { exit !(s < 0.1) }'; then
        echo "No longer slow, remove it from $allowed: $test"
    fi
done < "$allowed"

if ! scripts/check-rules.sh; then
    failed=1
fi

exit $failed
