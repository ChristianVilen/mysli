# List available commands
default:
    @just --list

# Build the app (Debug)
build:
    xcodebuild -project Mysli.xcodeproj -scheme Mysli -configuration Debug build

# Build for release into build/release, signed with the Developer ID certificate in the keychain
release:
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

# Test the release steps on this Mac: notarize the release build and write Mysli.zip and Mysli.dmg.
# The public release comes from .github/workflows/release.yml, not from here.
# Needs the notary profile: xcrun notarytool store-credentials mysli-notary
package notary_profile="mysli-notary": release
    scripts/notarize.sh --keychain-profile "{{notary_profile}}"

# Make a public release: GitHub signs, notarizes, and publishes the app, and updates the Homebrew cask.
publish bump="patch":
    gh workflow run release.yml -f bump={{bump}}

# Build the current checkout for release and install it to /Applications, to test a branch
# without a release. The old app goes to the Trash.
# Not notarized: an app that is built on this Mac runs without the ticket.
install: release
    #!/bin/bash
    set -e
    osascript -e 'tell application "Mysli" to quit' 2>/dev/null || true
    # Sparkle installs a downloaded update when Mysli quits. Wait, so that it cannot write over this build.
    for _ in {1..120}; do
        pgrep -xq 'Mysli|Autoupdate' || break
        sleep 0.5
    done
    if pgrep -xq 'Mysli|Autoupdate'; then
        echo "Mysli or a Sparkle update is still running. Try again when it ends." >&2
        exit 1
    fi
    if [ -d /Applications/Mysli.app ]; then
        mv /Applications/Mysli.app "$HOME/.Trash/Mysli-$(date +%Y%m%d-%H%M%S).app"
    fi
    ditto build/release/Build/Products/Release/Mysli.app /Applications/Mysli.app
    echo "Installed to /Applications/Mysli.app"
    open /Applications/Mysli.app
