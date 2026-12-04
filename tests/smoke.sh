#!/usr/bin/env bash
# Smoke test for turnstone-lxc / make-container.
#
# What it checks (no LXC, no root, no network needed):
#   1. bash -n syntax on both scripts
#   2. shellcheck (if a binary is found on PATH)
#   3. both scripts print their action list and exit non-zero on a bogus action
#   4. the in-container menu exits cleanly on EOF (no infinite loop)
#
# Run:  bash tests/smoke.sh

set -u
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1

fail=0
check() { # check <label> <command...>
    local label="$1"; shift
    if "$@" >/dev/null 2>&1; then
        echo "ok   - $label"
    else
        echo "FAIL - $label"
        fail=1
    fi
}

# 1. syntax
check "turnstone-lxc.sh: bash -n"      bash -n turnstone-lxc.sh
check "make-container.sh: bash -n"     bash -n make-container.sh

# 2. shellcheck (optional)
if command -v shellcheck >/dev/null 2>&1; then
    check "turnstone-lxc.sh: shellcheck" shellcheck turnstone-lxc.sh
    check "make-container.sh: shellcheck" shellcheck make-container.sh
else
    echo "skip - shellcheck not on PATH"
fi

# 3. entry points: bogus action must fail with usage
check "turnstone-lxc.sh: bogus action rejected" \
    bash -c 'bash turnstone-lxc.sh definitely-not-an-action 2>&1 | grep -q "Actions:"'
check "make-container.sh: bogus action rejected" \
    bash -c 'bash make-container.sh definitely-not-an-action 2>&1 | grep -q "Actions:"'

# 4. menu exits cleanly on EOF (this is the regression test for the
#    old infinite 'Invalid choice' loop)
check "turnstone-lxc.sh: menu exits on EOF" \
    bash -c 'printf "" | timeout 10 bash turnstone-lxc.sh >/dev/null 2>&1'
check "make-container.sh: menu exits on EOF" \
    bash -c 'printf "" | timeout 10 bash make-container.sh >/dev/null 2>&1'

echo
[ "$fail" -eq 0 ] && echo "All smoke checks passed." || { echo "Some checks FAILED."; exit 1; }
