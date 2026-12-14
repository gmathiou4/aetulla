#!/usr/bin/env bash
# Y-162: setup.sh's timezone default comes from the host, never from a hard-coded city. Runs the real detect_tz
# with stubbed host commands: nothing real is read.
# usage: /bin/bash tests/detect_tz_test.sh
set -u
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fn=$(sed -n '/^detect_tz()/,/^}/p' "$SRC/setup.sh")
[[ -n "$fn" ]] || { echo "FAIL: detect_tz not found in setup.sh"; exit 1; }
eval "$fn"

# FAKE_OS = uname, FAKE_LINK = /etc/localtime target, FAKE_FILE = /etc/timezone, FAKE_CTL = timedatectl. Empty = absent.
uname() { echo "$FAKE_OS"; }
readlink() { [[ "$*" == /etc/localtime && -n $FAKE_LINK ]] && echo "$FAKE_LINK"; }
head() { [[ "$*" == "-n1 /etc/timezone" && -n $FAKE_FILE ]] && echo "$FAKE_FILE"; }
timedatectl() { [[ -n $FAKE_CTL ]] && echo "$FAKE_CTL"; }

pass=0; fail=0
check() { # check NAME OS LINK FILE CTL WANT
    local got
    FAKE_OS=$2 FAKE_LINK=$3 FAKE_FILE=$4 FAKE_CTL=$5
    got=$(set -euo pipefail; detect_tz)
    if [[ "$got" == "$6" ]]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL $1: got [$got] want [$6]"; fi
}

check mac-symlink     Darwin /var/db/timezone/zoneinfo/Europe/Lisbon "" "" Europe/Lisbon
check linux-file      Linux  "" America/Lima Asia/Tokyo America/Lima
check linux-ctl-only  Linux  "" ""           Asia/Tokyo Asia/Tokyo
check linux-nothing   Linux  "" ""           ""         UTC
check mac-nothing     Darwin "" ""           ""         UTC

echo "passed=$pass failed=$fail"
[[ $fail -eq 0 ]]
