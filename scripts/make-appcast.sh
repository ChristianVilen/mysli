#!/bin/bash
# Writes appcast.xml in the repository root, for the Mysli.zip from scripts/notarize.sh.
#
# Usage: scripts/make-appcast.sh TAG NOTES.md <key options of generate_appcast>
#   local:  scripts/make-appcast.sh V1.2.0 notes.md --account mysli
#   CI:     printf '%s' "$KEY" | scripts/make-appcast.sh V1.2.0 notes.md --ed-key-file -
set -euo pipefail

tag=$1
notes=$(cat "$2")
shift 2
cd "$(dirname "$0")/.."
version=${tag#V}

# Standard input can hold the key, which only generate_appcast must read.
tools=$(scripts/sparkle-tools.sh < /dev/null)
# generate_appcast embeds the notes file that has the base name of the zip.
feed=$(mktemp -d)
cp Mysli.zip "$feed/Mysli.zip"
printf '%s\n' "$notes" > "$feed/Mysli.md"
rm -f appcast.xml
"$tools/generate_appcast" "$@" \
    --download-url-prefix "https://github.com/ChristianVilen/mysli/releases/download/$tag/" \
    --embed-release-notes \
    -o appcast.xml \
    "$feed"
rm "$feed/Mysli.zip" "$feed/Mysli.md"

grep -q 'sparkle:edSignature' appcast.xml
grep -qF "<sparkle:version>$version</sparkle:version>" appcast.xml
grep -qF "/$tag/Mysli.zip\"" appcast.xml
