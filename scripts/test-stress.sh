#!/bin/bash
# Runs MysliTests with the MysliStress test plan: Thread Sanitizer,
# Main Thread Checker, random execution order, and runtime issues treated as failures.
# Uses a separate derived data folder (build/stress) so switching between `just test`
# and `just test-stress` does not invalidate the normal Debug build cache.
set -euo pipefail

cd "$(dirname "$0")/.."

iterations=1
only_filters=()
result_bundle=""

while [ $# -gt 0 ]; do
    case "$1" in
        --iterations)
            [ $# -ge 2 ] || { echo "Missing value for --iterations" >&2; exit 2; }
            iterations="$2"
            shift 2
            ;;
        --only)
            [ $# -ge 2 ] || { echo "Missing value for --only" >&2; exit 2; }
            only_filters+=("-only-testing:MysliTests/$2")
            shift 2
            ;;
        --result-bundle)
            [ $# -ge 2 ] || { echo "Missing value for --result-bundle" >&2; exit 2; }
            result_bundle="$2"
            shift 2
            ;;
        *)
            echo "Usage: scripts/test-stress.sh [--iterations N] [--only TestClass[/testMethod]] [--result-bundle PATH]" >&2
            exit 2
            ;;
    esac
done

case "$iterations" in
    ''|*[!0-9]*|0)
        echo "--iterations must be a positive integer (got '$iterations')." >&2
        exit 2
        ;;
esac

if [ -z "$result_bundle" ]; then
    mkdir -p build/stress/Results
    result_bundle="build/stress/Results/Stress-$(date +%Y%m%d-%H%M%S).xcresult"
fi

args=(
    -project Mysli.xcodeproj
    -scheme MysliStress
    -testPlan MysliStress
    -derivedDataPath build/stress
    -destination 'platform=macOS'
    -enableThreadSanitizer YES
    -resultBundlePath "$result_bundle"
)

if [ "$iterations" -gt 1 ]; then
    args+=(-test-iterations "$iterations" -run-tests-until-failure)
fi

if [ "${#only_filters[@]}" -gt 0 ]; then
    args+=("${only_filters[@]}")
fi

# Fail immediately on TSan data races and Main Thread Checker violations.
export TEST_RUNNER_TSAN_OPTIONS="halt_on_error=1"

status=0
xcodebuild "${args[@]}" test || status=$?

# Also inspect the xcresult summary for any runtime warnings or failures that did not abort.
if [ -d "$result_bundle" ]; then
    python3 - "$result_bundle" <<'PY' || status=1
import json, subprocess, sys

path = sys.argv[1]
raw = subprocess.check_output(
    ["xcrun", "xcresulttool", "get", "test-results", "summary", "--path", path],
    text=True,
)
summary = json.loads(raw)
failed = summary.get("failedTests", 0)
passed = summary.get("passedTests", 0)
skipped = summary.get("skippedTests", 0)
result = summary.get("result", "unknown")
print(f"Stress summary: result={result}, passed={passed}, failed={failed}, skipped={skipped}")

issues = []
for failure in summary.get("testFailures", []):
    issues.append(f"{failure.get('testName', '?')}: {failure.get('failureText', '')}")

if failed > 0 or result != "Passed":
    for item in issues:
        print(f"  FAIL: {item}", file=sys.stderr)
    sys.exit(1)
PY
fi

exit "$status"
