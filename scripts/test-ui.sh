#!/bin/bash
# Runs MysliUITests in the Parallels test VM, so nothing shows on this Mac.
# Starts the VM when it does not run, and then also stops it at the end.
# Setup and requirements: docs/testing-vm-parallels.md.
#
# Usage: scripts/test-ui.sh [test]
# test is the name of one test method, such as testTabsAndFindWorkFromTheKeyboard. Without it, all tests run.
# A run in which no test ran fails.
#
# MYSLI_TEST_VM, MYSLI_TEST_VM_USER, and MYSLI_TEST_VM_KEY change the VM, its user, and the SSH key.
set -euo pipefail

cd "$(dirname "$0")/.."

out=build/vm-tests
source scripts/test-vm.sh

read_test_name "$@"

started_vm=false
clean_up() {
    if [ "$started_vm" = true ]; then
        shut_down_vm
    elif [ "$tests_running" = true ]; then
        # The end of the SSH connection does not stop xcodebuild in a VM that stays on.
        in_vm 'pkill -x xcodebuild' || true
    fi
}

check_vm_setup
lock_vm
at_end clean_up

if ! vm_is running; then
    started_vm=true
    start_vm
fi

# The VM starts while the build runs.
build_tests
wait_for_desktop
warn_if_xcode_differs
copy_products

run_tests "" "${test_name:+-only-testing:MysliUITests/MysliUITests/$test_name}"
[ "$status" -eq 0 ] || echo "The UI tests failed. Full log: $out/test.log" >&2
exit "$status"
