#!/bin/bash
# Makes the window of Mysli.dmg again: background.png (the animated picture) and
# DS_Store (the Finder layout). Run it by hand after a design change, and commit
# both files. The release only copies them (see scripts/notarize.sh).
#
# One layout file works in every later disk image, as long as the volume name
# (Mysli), the name of the picture, and the names of the items stay the same.
# Seen on macOS 27.3. Not tested on macOS 26.
#
# Usage: scripts/dmg/make.sh
#   CHROME=<path> uses another Chrome binary.
set -euo pipefail
cd "$(dirname "$0")/../.."

export CHROME="${CHROME:-/Applications/Google Chrome.app/Contents/MacOS/Google Chrome}"
WORK=build/dmg

fail() {
  echo "error: $1" >&2
  exit 1
}
[ -x "$CHROME" ] || fail "Google Chrome is missing: $CHROME"
command -v node > /dev/null || fail "node is missing. Install it with: brew install node"
command -v python3 > /dev/null || fail "python3 is missing. Install it with: brew install python"
[ -d site/node_modules ] || fail "site/node_modules is missing. Run \`pnpm install\` and \`pnpm run build\` in site/."

mkdir -p "$WORK/frames" "$WORK/Mysli.app" "$WORK/mount"
[ -x "$WORK/venv/bin/python" ] || python3 -m venv "$WORK/venv"
"$WORK/venv/bin/python" -m pip install --quiet --disable-pip-version-check \
  dmgbuild==2.0.0 ds_store==1.3.4 mac_alias==2.2.4 numpy==2.5.5 pillow==13.0.0

rm -f "$WORK"/frames/*.png
node scripts/dmg/frames.mjs "$WORK"
"$WORK/venv/bin/python" scripts/dmg/encode.py "$WORK" "$WORK/background.png"

"$WORK/venv/bin/dmgbuild" -s scripts/dmg/settings.py -D app="$WORK/Mysli.app" \
  -D background="$WORK/background.png" Mysli "$WORK/layout.dmg" > /dev/null
hdiutil attach "$WORK/layout.dmg" -nobrowse -readonly -noautoopen -mountpoint "$WORK/mount" > /dev/null
trap 'hdiutil detach "$WORK/mount" > /dev/null' EXIT
cp "$WORK/mount/.DS_Store" scripts/dmg/DS_Store
cp "$WORK/background.png" scripts/dmg/background.png
ls -l scripts/dmg/DS_Store scripts/dmg/background.png
