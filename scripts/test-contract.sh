#!/bin/bash
# Runs all opt-in *ContractTests classes against both test fakes and real macOS
# adapters. Never shows a permission prompt and never alters macOS settings.
set -euo pipefail

cd "$(dirname "$0")/.."

filters=()
for file in MysliTests/*ContractTests.swift; do
    [ -e "$file" ] || continue
    name=$(basename "$file" .swift)
    filters+=("-only-testing:MysliTests/$name")
done

if [ "${#filters[@]}" -eq 0 ]; then
    echo "No *ContractTests.swift files found in MysliTests/." >&2
    exit 1
fi

TEST_RUNNER_MYSLI_CONTRACT_TESTS=1 exec xcodebuild \
    -project Mysli.xcodeproj \
    -scheme Mysli \
    "${filters[@]}" \
    test
