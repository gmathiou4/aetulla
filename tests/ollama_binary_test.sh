#!/usr/bin/env bash
# Y-180: update --with-ollama. Runs the real apply_ollama_binary with stubbed system commands: nothing real is touched.
# usage: /bin/bash tests/ollama_binary_test.sh
set -u
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T=$(mktemp -d) || exit 1; trap 'rm -rf "$T"' EXIT
R=$T/repo; mkdir -p "$R" "$T/home"
cp -R "$SRC/lib" "$SRC/versions.lock" "$R/"
: > "$R/.env"
export HOME="$T/home" AETULLA_HOME="$T/home/.aetulla" CALLS="$T/calls" OVR="$T/override"
unset COMPOSE_PROFILES COMPOSE_PROJECT_NAME AETULLA_CTR_PREFIX AETULLA_BACKUP_DIR

pass=0; fail=0
check() { if [[ "$2" == "$3" ]]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL $1: got [$2] want [$3]"; fi; }
run() {
    : > "$CALLS"; : > "$T/results"; : > "$T/lock"; : > "$T/flag"
    (
        set +u; set -o pipefail; export AET_ROOT="$R" DROP="${DROP:-0}"
        docker() { return 1; }
        source "$R/lib/aetulla.sh"
        AET_LOG=$T/log; AET_RESULTS=$T/results; AET_WORK_LOCK=$T/lock
        confirm() { echo confirm >> "$CALLS"; [[ -z "${NO_CONFIRM:-}" ]]; }
        sudo() { "$@"; }
        curl() {
            case "$*" in
                *install.sh*) [[ -z "${FAIL_DL:-}" ]] || return 22
                    echo 'echo "installer ${OLLAMA_VERSION:-unpinned}" >> "$CALLS"; [ "$DROP" != 1 ] || rm -f "$OVR"' ;;
                */api/version*) printf '{"version":"%s"}\n' "${FAKE_V:-2.0}" ;;
            esac
        }
        systemctl() {
            [[ -z "${NO_UNIT:-}" ]] || return 127
            if [[ $1 == cat ]]; then
                echo '# /etc/systemd/system/ollama.service'
                [[ ! -f "$OVR" ]] || echo '# /etc/systemd/system/ollama.service.d/override.conf'
            else
                echo "systemctl $*" >> "$CALLS"; [[ $1 != "${FAIL_CTL:-}" ]]
            fi
        }
        apply_ollama_binary 1.0 2.0
        r=$?; echo "$AET_APPLY_FAILED" > "$T/flag"; exit "$r"
    ) > "$T/out" 2>&1
    rc=$?
}
# One check per case: result row, exit code, "an update step failed" flag, lock, and what was asked and run.
outcome() { echo "$(cat "$T/results") rc=$rc flag=$(cat "$T/flag") lock=$(cat "$T/lock") calls=$(tr '\n' ';' < "$CALLS")"; }
FULL="confirm;installer 2.0;systemctl daemon-reload;systemctl restart ollama;"
WRONG="ollama-binary|1.0|1.0|failed|version is '1.0', expected 2.0 rc=1 flag=1 lock= calls=$FULL"

rm -f "$OVR"; run
check plain "$(outcome)" "ollama-binary|1.0|2.0|updated| rc=0 flag=0 lock=OLLAMA_VERSION=2.0 calls=$FULL"
: > "$OVR"; run
check override-kept "$(outcome)" "ollama-binary|1.0|2.0|updated|override.conf intact rc=0 flag=0 lock=OLLAMA_VERSION=2.0 calls=$FULL"
: > "$OVR"; DROP=1 run
check override-lost "$(outcome)" "ollama-binary|1.0|2.0|failed|override.conf is gone rc=1 flag=1 lock= calls=$FULL"

rm -f "$OVR"; FAKE_V=1.0 run
check wrong-version "$(outcome)" "$WRONG"
: > "$OVR"; FAKE_V=1.0 run
check wrong-version-with-override "$(outcome)" "$WRONG"

rm -f "$OVR"; NO_CONFIRM=1 run
check refused "$(outcome)" "ollama-binary|1.0|2.0|skipped|not confirmed rc=1 flag=0 lock= calls=confirm;"
FAIL_DL=1 run
check download-fails "$(outcome)" "ollama-binary|1.0|2.0|failed|installer rc=1 flag=1 lock= calls=confirm;"
FAIL_CTL=restart run
check restart-fails "$(outcome)" "ollama-binary|1.0|2.0|failed|restart rc=1 flag=1 lock= calls=$FULL"

NO_UNIT=1 run
check no-systemd "$(outcome)" "ollama-binary|1.0|2.0|skipped|no systemd service: update it the way you installed it rc=1 flag=0 lock= calls="

echo "passed=$pass failed=$fail"
[[ $fail -eq 0 ]]
