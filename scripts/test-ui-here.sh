#!/bin/bash
# Runs the MysliUITests XCUITest target on this Mac, against the isolated --uitesting host.
# It drives the real mouse and keyboard. scripts/test-ui.sh runs the same tests in a VM.
# Stops before launching anything if released Mysli (io.github.christianvilen.mysli)
# is running, so XCUIApplication.launch() cannot quit it and erase its clipboard history.
# Mysli RC (io.github.christianvilen.mysli.rc) has a separate bundle ID and is ignored.
set -euo pipefail

cd "$(dirname "$0")/.."

bundle_id="io.github.christianvilen.mysli"
if [ -n "$(lsappinfo find "bundleid=$bundle_id" 2>/dev/null)" ]; then
    echo "Mysli ($bundle_id) is currently running." >&2
    echo "UI tests share this bundle identifier and XCUIApplication.launch() can quit a running copy, which erases its clipboard history." >&2
    echo "Quit Mysli first, then run \`just test-ui-here\` again. (Mysli RC is unaffected.)" >&2
    exit 1
fi

exec xcodebuild \
    -project Mysli.xcodeproj \
    -scheme MysliUITests \
    test
