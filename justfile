# List available commands
default:
    @just --list

# Build the app (Debug)
build:
    xcodebuild -project Mysli.xcodeproj -scheme Mysli -configuration Debug build

# Build for release into build/release, signed with the Developer ID certificate in the keychain
build-release:
    scripts/build-release.sh

# Run all tests in parallel and check timing + repo rules
test:
    xcodebuild -project Mysli.xcodeproj -scheme Mysli -parallel-testing-enabled YES -maximum-parallel-testing-workers 4 test
    scripts/check-tests.sh

# Run unit tests only
test-unit:
    xcodebuild -project Mysli.xcodeproj -scheme Mysli -only-testing:MysliTests test

# Run a single test class or method, e.g. `just test-one SettingsTests`
test-one filter:
    xcodebuild -project Mysli.xcodeproj -scheme Mysli -only-testing:MysliTests/{{filter}} test

# Check mechanical AGENTS.md rules without running tests
check-rules:
    scripts/check-rules.sh

# Live health snapshot for running Mysli or Mysli RC (supports --rc, --release, --sample)
diagnose *args:
    scripts/diagnose.sh {{args}}

# Quantitative read-only report for a meeting folder (defaults to latest meeting)
inspect-meeting *args:
    scripts/inspect-meeting.py {{args}}

# Render opt-in UI snapshots, e.g. `just snapshots panel /tmp/panel` (or `scripts/snapshots.sh --list`)
snapshots surface out:
    scripts/snapshots.sh {{surface}} {{out}}

# Run opt-in real-model Whisper live verification using temporary speech fixtures
test-real:
    scripts/test-real.sh

# Run opt-in macOS contract tests (fake + real macOS adapters, no permission prompts)
test-contract:
    scripts/test-contract.sh

# Run MysliTests under Thread Sanitizer, Main Thread Checker, and random order (optional: --iterations N, --only Class)
test-stress *args:
    scripts/test-stress.sh {{args}}

# Build the XCUITest target without running it (safe while the desktop is in use)
build-ui-tests:
    xcodebuild -project Mysli.xcodeproj -scheme MysliUITests build-for-testing

# Run XCUITest smoke flows against the isolated --uitesting host (takes over mouse and keyboard)
test-ui:
    scripts/test-ui.sh

# Render core UI snapshots into one HTML contact sheet for visual verification
verify-ui out="/tmp/mysli-verify":
    scripts/verify-ui.sh {{out}} --open

# Lint, format-check, validate changelog, and build the marketing site
site-check:
    python3 scripts/changelog.py validate
    python3 scripts/test-changelog.py
    cd site && pnpm run check && pnpm run build

# Run the Cloudflare Worker unit tests
worker-test:
    cd workers/appcast && npm test

# Clean build artifacts
clean:
    xcodebuild -project Mysli.xcodeproj -scheme Mysli clean

# Clean and rebuild
rebuild: clean build

# Move the Xcode build folders of removed worktrees to the Trash
clean-caches:
    scripts/clean-caches.sh

# The public release comes from .github/workflows/release.yml, not from here.
# Needs the notary profile: xcrun notarytool store-credentials mysli-notary
# Test the release steps on this Mac: notarize the release build and write Mysli.zip and Mysli.dmg.
package-local notary_profile="mysli-notary": build-release
    scripts/notarize.sh --keychain-profile "{{notary_profile}}"

# Draft a plain-English changelog entry for the next release using local claude/agy CLI
changelog bump="patch":
    python3 scripts/changelog.py draft --bump {{bump}}

# Make a public release: drafts plain-English changelog locally (if missing), pushes it, then starts
# release.yml on GitHub (signs, notarizes, publishes DMG/zip/appcast, and updates the Homebrew cask).
# getmysli.app shows the new version when the release is public.
release bump="patch":
    #!/bin/bash
    set -euo pipefail
    branch=$(git branch --show-current)
    if [ "$branch" != "main" ]; then
        echo "Switch to main before releasing (currently on '$branch')." >&2
        exit 1
    fi
    dirty=$(git status --porcelain -- ':!site/src/data/changelog.json')
    if [ -n "$dirty" ]; then
        echo "Commit or stash other changes before releasing:" >&2
        echo "$dirty" >&2
        exit 1
    fi
    git fetch origin main --tags --quiet
    behind=$(git rev-list --count HEAD..origin/main)
    if [ "$behind" -gt 0 ]; then
        echo "Local main is $behind commit(s) behind origin/main. Pull first." >&2
        exit 1
    fi
    version=$(python3 scripts/changelog.py next-version "{{bump}}")
    if ! python3 scripts/changelog.py has "$version"; then
        python3 scripts/changelog.py draft "$version"
    else
        echo "Using existing plain-English changelog entry for V$version."
    fi
    if ! git diff --quiet -- site/src/data/changelog.json; then
        python3 scripts/changelog.py validate
        git add site/src/data/changelog.json
        git commit -m "Update changelog for V$version"
    fi
    ahead=$(git rev-list --count origin/main..HEAD)
    if [ "$ahead" -gt 0 ]; then
        git push origin main
    fi
    gh workflow run release.yml -f bump={{bump}}

# Mysli RC has its own bundle identifier and preferences and no update feed. It never touches /Applications/Mysli.app.
# The old Mysli RC goes to the Trash.
# Not notarized: an app that is built on this Mac runs without the ticket.
# Build the current checkout as Mysli RC and install it next to Mysli, to test a branch without a release.
install-local:
    #!/bin/bash
    set -e
    scripts/build-release.sh --rc
    # The name and the identifier come from the build, because only scripts/build-release.sh sets them.
    built=build/release/Build/Products/Release/Mysli.app
    rc_id=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$built/Contents/Info.plist")
    name=$(/usr/libexec/PlistBuddy -c "Print :CFBundleName" "$built/Contents/Info.plist")
    released_id=io.github.christianvilen.mysli
    if [ "$rc_id" = "$released_id" ] || [ "$name" = Mysli ]; then
        echo "The build in build/release is the released Mysli, not Mysli RC. Nothing in /Applications changed." >&2
        exit 1
    fi
    app="/Applications/$name.app"
    # Copy and check the new app before the old one moves, so that a failed copy leaves the working app in place.
    staging=$(mktemp -d "/Applications/.$name-install.XXXXXX")
    trap 'mv "$staging" "$HOME/.Trash/$name-install-failed-$(date +%Y%m%d-%H%M%S)" 2>/dev/null || true' EXIT
    ditto "$built" "$staging/$name.app"
    codesign --verify --deep --strict "$staging/$name.app"
    # Both apps run an executable named Mysli, so find Mysli RC by its bundle identifier, not by process name.
    is_running() { [ "$(osascript -e "application id \"$1\" is running" 2>/dev/null)" = true ]; }
    if is_running "$rc_id"; then
        osascript -e "tell application id \"$rc_id\" to quit" >/dev/null 2>&1 || true
    fi
    for _ in {1..120}; do
        is_running "$rc_id" || break
        sleep 0.5
    done
    if is_running "$rc_id"; then
        echo "$name is still running. Quit it, and then try again." >&2
        exit 1
    fi
    if [ -d "$app" ]; then
        mv "$app" "$HOME/.Trash/$name-$(date +%Y%m%d-%H%M%S).app"
    fi
    mv "$staging/$name.app" "$app"
    rmdir "$staging"
    echo "Installed to $app"
    if is_running "$released_id"; then
        echo "Mysli is also running. Both apps use the same shortcuts and the Fn key, so quit Mysli to test $name."
    fi
    # Launch with a clean GUI environment so parent-session process reapers
    # (such as Chasm's CHASM_RUN_ID tracking) cannot terminate Mysli RC later.
    launch_env=(
        HOME="$HOME"
        USER="$USER"
        LOGNAME="${LOGNAME:-$USER}"
        SHELL="${SHELL:-/bin/zsh}"
        TMPDIR="${TMPDIR:-/tmp}"
        PATH="/usr/bin:/bin:/usr/sbin:/sbin"
    )
    if [ -n "${SSH_AUTH_SOCK:-}" ]; then
        launch_env+=(SSH_AUTH_SOCK="$SSH_AUTH_SOCK")
    fi
    env -i "${launch_env[@]}" /usr/bin/open "$app"
