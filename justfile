# List available commands
default:
    @just --list

# Build the app (Debug)
build:
    xcodebuild -project Mysli.xcodeproj -scheme Mysli -configuration Debug build

# Build for release into build/release, signed with the Developer ID certificate in the keychain
build-release:
    scripts/build-release.sh

# Run all tests
test:
    xcodebuild -project Mysli.xcodeproj -scheme Mysli test

# Run unit tests only
test-unit:
    xcodebuild -project Mysli.xcodeproj -scheme Mysli -only-testing:MysliTests test

# Clean build artifacts
clean:
    xcodebuild -project Mysli.xcodeproj -scheme Mysli clean

# Clean and rebuild
rebuild: clean build

# The public release comes from .github/workflows/release.yml, not from here.
# Needs the notary profile: xcrun notarytool store-credentials mysli-notary
# Test the release steps on this Mac: notarize the release build and write Mysli.zip and Mysli.dmg.
package-local notary_profile="mysli-notary": build-release
    scripts/notarize.sh --keychain-profile "{{notary_profile}}"

# Make a public release: GitHub signs, notarizes, and publishes the app, and updates the Homebrew cask.
release bump="patch":
    gh workflow run release.yml -f bump={{bump}}

# Mysli RC has its own bundle identifier and preferences and no update feed. It never touches /Applications/Mysli.app.
# The old Mysli RC goes to the Trash.
# Not notarized: an app that is built on this Mac runs without the ticket.
# Build the current checkout as Mysli RC and install it next to Mysli, to test a branch without a release.
install-local:
    #!/bin/bash
    set -e
    scripts/build-release.sh --rc
    app="/Applications/Mysli RC.app"
    rc_id=io.github.christianvilen.mysli.rc
    # Copy and check the new app before the old one moves, so that a failed copy leaves the working app in place.
    staging=$(mktemp -d /Applications/.Mysli-RC-install.XXXXXX)
    trap 'mv "$staging" "$HOME/.Trash/Mysli-RC-install-failed-$(date +%Y%m%d-%H%M%S)" 2>/dev/null || true' EXIT
    ditto build/release/Build/Products/Release/Mysli.app "$staging/Mysli RC.app"
    codesign --verify --deep --strict "$staging/Mysli RC.app"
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
        echo "Mysli RC is still running. Quit it, and then try again." >&2
        exit 1
    fi
    if [ -d "$app" ]; then
        mv "$app" "$HOME/.Trash/Mysli RC-$(date +%Y%m%d-%H%M%S).app"
    fi
    mv "$staging/Mysli RC.app" "$app"
    rmdir "$staging"
    echo "Installed to $app"
    if is_running io.github.christianvilen.mysli; then
        echo "Mysli is also running. Both apps use the same shortcuts and the Fn key, so quit Mysli to test Mysli RC."
    fi
    open "$app"
