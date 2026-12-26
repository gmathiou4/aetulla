#!/usr/bin/env bash
# bin/aetulla-lock must see a held lock with the host's stat and with a stat that has no -c (macOS).
set -u
root=$(cd "$(dirname "$0")/.." && pwd) || exit 1
T=$(mktemp -d "${TMPDIR:-/tmp}/model_lock.XXXXXX") || exit 1
trap 'rm -rf "$T"' EXIT
mkdir "$T/bsd" || exit 1
printf '%s\n' '#!/bin/sh' '[ "$1" = -f ] && [ "$2" = %m ] || exit 1' 'date +%s' > "$T/bsd/stat"
chmod +x "$T/bsd/stat"
lock() { AETULLA_LOCK_DIR="$T/locks" bash "$root/bin/aetulla-lock" "$@" 2>/dev/null; }
fail=0
check() { [[ $2 == "$3" ]] || { echo "FAIL $1: got [$2] want [$3]"; fail=1; }; }
run() { # run NAME
    local out rc
    lock acquire code; check "$1-acquire" "$?" 0
    out=$(lock status); rc=$?
    check "$1-status" "$rc ${out%% [0-9]*}" "1 held code"
    lock acquire voice; check "$1-second-acquire" "$?" 2
    lock release --no-warm
    check "$1-released" "$(lock status)" free
}
check help-has-no-code "$(lock help | grep -c '^set -u')" 0
run host
PATH="$T/bsd:$PATH"
run macos
exit "$fail"
