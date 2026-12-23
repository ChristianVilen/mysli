#!/bin/bash
# Prints the Developer ID certificate for releases, as its hash.
# A Mac can hold more than one Developer ID certificate, so select by team.
set -euo pipefail

identity=$(security find-identity -v -p codesigning |
    awk '/Developer ID Application:.*\(AYBZ665Q8U\)/ && !id {id = $2} END {print id}')
if [ -z "$identity" ]; then
    echo "error: no valid Developer ID Application identity for team AYBZ665Q8U" >&2
    exit 1
fi
echo "$identity"
