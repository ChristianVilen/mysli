#!/bin/bash
# Runs RealAppTests against the real, signed Mysli in the Parallels test VM, so nothing shows on this Mac.
# Each run starts from the snapshot app-tests-clean, in which the macOS permissions of Mysli are approved.
# At the end, the VM is shut down and is back at the snapshot. Changes in the VM after the snapshot are lost.
# Setup and requirements: docs/testing-vm-parallels.md.
#
# Usage: scripts/test-app.sh [test]
# test is the name of one test method in RealAppTests. Without it, all tests of that class run.
# A run in which no test ran fails.
#
# MYSLI_TEST_VM, MYSLI_TEST_VM_USER, and MYSLI_TEST_VM_KEY change the VM, its user, and the SSH key.
set -euo pipefail

cd "$(dirname "$0")/.."

out=build/vm-app
source scripts/test-vm.sh

snapshot_name=app-tests-clean

# Prints the ID of the snapshot.
find_snapshot() {
    local ids
    ids=$(prlctl snapshot-list "$vm" --json |
        jq -r --arg name "$snapshot_name" 'to_entries[] | select(.value.name == $name) | .key') ||
        fail "Could not read the snapshots of $vm."
    [ -n "$ids" ] || fail "$vm has no snapshot with the name $snapshot_name. $guide"
    [[ "$ids" != *$'\n'* ]] || fail "$vm has more than one snapshot with the name $snapshot_name. $guide"
    echo "$ids"
}

go_to_snapshot() {
    prlctl snapshot-switch "$vm" --id "$snapshot" >/dev/null
}

clean_up() {
    vm_is stopped || shut_down_vm
    # just test-ui uses the same VM and must not meet what these tests left.
    if ! vm_is stopped || ! go_to_snapshot; then
        echo "$vm is not back at the snapshot $snapshot_name." >&2
    fi
}

# Xcode gives the test runner the App Sandbox. With a new signature, macOS then shows a dialog that
# stops the runner before the first test. A runner in the sandbox also cannot change the preferences
# of Mysli. Both seen in the VM on 2026-12-23.
sign_runner_without_sandbox() {
    codesign --force --sign "$identity" --entitlements scripts/test-runner.entitlements \
        "$products/Debug/MysliUITests-Runner.app" >> "$out/build.log" 2>&1 ||
        fail "Could not sign the test runner. Full log: $out/build.log"
}

# The scheme skips RealAppTests, and that skip is stronger than -only-testing. It goes away only in the
# copy in the VM, so that no command on the Mac of a user can run these tests.
allow_real_app_tests_in_vm() {
    in_vm "/usr/libexec/PlistBuddy -c 'Delete :TestConfigurations:0:TestTargets:0:SkipTestIdentifiers' MysliTest/Products/*.xctestrun" ||
        fail "Could not remove the skip of RealAppTests in $vm."
}

read_test_name "$@"
check_vm_setup
identity=$(scripts/developer-id-identity.sh)
lock_vm
snapshot=$(find_snapshot)

at_end clean_up
# When this Mac sleeps, the VM stops too, and the tests fail or take many minutes.
caffeinate -i -w $$ 9>&- &
if ! vm_is stopped; then
    shut_down_vm
    vm_is stopped || fail "The tests need $vm to be shut down first."
fi
go_to_snapshot || fail "Could not go to the snapshot $snapshot_name of $vm."
start_vm

# The VM starts while the build runs.
build_tests CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM=AYBZ665Q8U CODE_SIGN_IDENTITY="$identity"
sign_runner_without_sandbox
wait_for_desktop
warn_if_xcode_differs
copy_products
copy "$products/Debug/Mysli.app/" "$target:/Applications/Mysli.app/"
allow_real_app_tests_in_vm

run_tests "TEST_RUNNER_MYSLI_REAL_APP_TESTS=1" \
    "-only-testing:MysliUITests/RealAppTests${test_name:+/$test_name} \
    -test-timeouts-enabled YES -default-test-execution-time-allowance 60 -maximum-test-execution-time-allowance 60"
if [ "$status" -ne 0 ]; then
    echo "The tests of the real app failed. Full log: $out/test.log" >&2
    if copy "$target:Library/Logs/Mysli/" "$out/MysliLogs/"; then
        echo "Logs of Mysli: $out/MysliLogs" >&2
    else
        echo "The logs of Mysli did not come back from $vm." >&2
    fi
fi
exit "$status"
