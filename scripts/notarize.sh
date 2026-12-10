#!/bin/bash
# Sends the app from scripts/build-release.sh to Apple for notarization and
# writes two files in the repository root: Mysli.zip (for Sparkle and Homebrew)
# and Mysli.dmg (for the website).
#
# Usage: scripts/notarize.sh <notarytool credentials>
#   local:  scripts/notarize.sh --keychain-profile mysli-notary
#   CI:     scripts/notarize.sh --apple-id … --password … --team-id …
set -euo pipefail
cd "$(dirname "$0")/.."

APP=build/release/Build/Products/Release/Mysli.app
BUNDLE_ID=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$APP/Contents/Info.plist")
if [ "$BUNDLE_ID" != io.github.christianvilen.mysli ]; then
  echo "error: build/release holds a test build ($BUNDLE_ID), not Mysli. Run scripts/build-release.sh first." >&2
  exit 1
fi
ZIP=Mysli.zip
DMG=Mysli.dmg

codesign --verify --deep --strict --verbose=2 "$APP"
ditto -c -k --keepParent "$APP" "$ZIP"
xcrun notarytool submit "$ZIP" "$@" --wait
xcrun stapler staple "$APP"
# Zip again, so that the zip holds the stapled ticket.
ditto -c -k --keepParent "$APP" "$ZIP"
spctl -a -vv "$APP"

# A Mac can hold more than one Developer ID certificate, so select by team.
IDENTITY=$(security find-identity -v -p codesigning |
  awk '/Developer ID Application:.*\(AYBZ665Q8U\)/ && !id {id = $2} END {print id}')
if [ -z "$IDENTITY" ]; then
  echo "error: no valid Developer ID Application identity for team AYBZ665Q8U" >&2
  exit 1
fi

STAGING=$(mktemp -d)
trap 'rm -rf "$STAGING"' EXIT
ditto "$APP" "$STAGING/Mysli.app"
ln -s /Applications "$STAGING/Applications"

hdiutil create -volname Mysli -srcfolder "$STAGING" -format UDZO -ov "$DMG"
codesign --sign "$IDENTITY" --timestamp "$DMG"
xcrun notarytool submit "$DMG" "$@" --wait
xcrun stapler staple "$DMG"
xcrun stapler validate "$DMG"
spctl -a -t open --context context:primary-signature -vv "$DMG"
