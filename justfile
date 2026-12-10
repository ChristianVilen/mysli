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

# The old app goes to the Trash.
# Not notarized: an app that is built on this Mac runs without the ticket.
# Build the current checkout and install it to /Applications, to test a branch without a release.
install-local: build-release
    #!/bin/bash
    set -e
    # Copy and check the new app before the old one moves, so that a failed copy leaves the working app in place.
    staging=$(mktemp -d /Applications/.Mysli-install.XXXXXX)
    trap 'mv "$staging" "$HOME/.Trash/Mysli-install-failed-$(date +%Y%m%d-%H%M%S)" 2>/dev/null || true' EXIT
    ditto build/release/Build/Products/Release/Mysli.app "$staging/Mysli.app"
    codesign --verify --deep --strict "$staging/Mysli.app"
    osascript -e 'tell application "Mysli" to quit' 2>/dev/null || true
    # Sparkle installs a downloaded update when Mysli quits. Wait, so that it cannot write over this build.
    # Every Sparkle app names its updater Autoupdate, so match the bundle identifier that Sparkle gives it.
    still_running() { pgrep -xq Mysli || pgrep -fq '/Autoupdate io\.github\.christianvilen\.mysli( |$)'; }
    for _ in {1..120}; do
        still_running || break
        sleep 0.5
    done
    if still_running; then
        echo "Mysli or a Sparkle update is still running. Try again when it ends." >&2
        exit 1
    fi
    if [ -d /Applications/Mysli.app ]; then
        mv /Applications/Mysli.app "$HOME/.Trash/Mysli-$(date +%Y%m%d-%H%M%S).app"
    fi
    mv "$staging/Mysli.app" /Applications/Mysli.app
    rmdir "$staging"
    echo "Installed to /Applications/Mysli.app"
    open /Applications/Mysli.app
