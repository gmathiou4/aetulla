#!/usr/bin/env bash
# A rejected or half-failed build leaves the image names on the previous images and the lock on the old values.
# Docker, compose, health and the data restore are stubbed; apply_component and its rollback are the real ones.
set -o pipefail
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || exit 1
WORK=$(mktemp -d) || exit 1
trap 'rm -rf "$WORK"' EXIT

mkdir -p "$WORK/repo" "$WORK/home" "$WORK/state" "$WORK/img" "$WORK/bk" || exit 1
cp -R "$SRC/lib" "$SRC/bin" "$SRC/docker-compose.yml" "$SRC/versions.lock" "$WORK/repo/" || exit 1
: > "$WORK/repo/.env"

unset COMPOSE_PROJECT_NAME COMPOSE_PROFILES AETULLA_CTR_PREFIX AETULLA_LOCK_DIR HEALTH_FORCE_FAIL
export HOME="$WORK/home"
export AET_ROOT="$WORK/repo"
export AETULLA_HOME="$WORK/state"
export AETULLA_BACKUP_DIR="$WORK/backups"

docker() { return 1; }
# shellcheck disable=SC1091
source "$AET_ROOT/lib/aetulla.sh"

BK="$WORK/bk"
AET_WORK_LOCK="$WORK/work.lock"
AET_RESULTS="$WORK/results"
AET_LOG="$WORK/run.log"
printf '%s\n' mem0=id-old-mem0 playwright=id-old-playwright web-extractor=id-old-web-extractor > "$BK/local-images.env"

local_image_name() { echo "img-$1"; }
docker() {
    case $1 in
        tag)     [[ "$3" != "$FAIL_TAG" ]] || return 1
                 echo "$2" > "$WORK/img/$3" ;;
        image)   echo id-old-tts ;;
        inspect) cat "$WORK/img/img-${@: -1}" ;;     # the container runs what its image name points at
        *)       return 0 ;;
    esac
}
dc() { # a build moves the image names of the services it was given, then succeeds or fails
    local a
    [[ " $* " == *" build "* ]] || return 0
    for a in "$@"; do
        case $a in mem0|playwright|web-extractor|tts) echo new > "$WORK/img/img-$a" ;; esac
    done
    lock_get "$LOCK_KEY" > "$WORK/lock-at-build"
    return "$BUILD_RC"
}
save_ctr_logs() { return 0; }
restore_data() { return 0; }
verify_after_health() { return 0; }
sleep() { return 0; }                                # no waiting between retries
apply_health() { # fails as often as HEALTH_FAILS says, then passes
    FAILED=()
    (( HEALTH_FAILS > 0 )) || return 0
    HEALTH_FAILS=$((HEALTH_FAILS - 1)); FAILED=(mem0); return 1
}
pre_reject() { return 1; }
pre_interrupt() { on_interrupt INT; }                # Ctrl-C after the build has moved the names

FAILURES=0
check() { # check NAME CMD...
    local name=$1; shift
    if "$@"; then echo "ok   $name"; else echo "FAIL $name"; FAILURES=$((FAILURES + 1)); fi
}
image_is() { [[ "$(cat "$WORK/img/img-$1" 2>/dev/null)" == "$2" ]]; }
lock_is() { [[ "$(lock_get "$1")" == "$2" ]]; }
result_has() { grep -q "$1" "$AET_RESULTS"; }

new_case() { # new_case LOCK_KEY : old images, old lock, nothing failing
    local s
    for s in mem0 playwright web-extractor tts; do echo "id-old-$s" > "$WORK/img/img-$s"; done
    cp "$WORK/repo/versions.lock" "$AET_WORK_LOCK" || exit 1
    : > "$AET_RESULTS"; : > "$WORK/lock-at-build"
    LOCK_KEY=$1; OLD_VALUE=$(env_get "$WORK/repo/versions.lock" "$1")
    BUILD_RC=0; FAIL_TAG=; HEALTH_FAILS=0
}
run_apply() { # sets RC
    apply_component "$@" > "$WORK/apply.log" 2>&1
    RC=$?
}

# --- pre-check rejects the new mem0 build --------------------------------------
new_case MEM0_BASE_DIGEST
run_apply mem0 "mem0" build "MEM0_BASE_DIGEST=sha256:new" old new pre_reject
check "pre-check: fails" test "$RC" -ne 0
check "pre-check: the build used the new lock value" test "$(cat "$WORK/lock-at-build")" = sha256:new
check "pre-check: mem0 image restored" image_is mem0 id-old-mem0
check "pre-check: lock reverted" lock_is MEM0_BASE_DIGEST "$OLD_VALUE"
check "pre-check: result is skipped" result_has skipped

# --- interrupted after the build moved the name --------------------------------
new_case MEM0_BASE_DIGEST
( run_apply mem0 "mem0" build "MEM0_BASE_DIGEST=sha256:new" old new pre_interrupt )   # exits the subshell
RC=$?
check "interrupt: exit 130" test "$RC" -eq 130
check "interrupt: the build had run" test "$(cat "$WORK/lock-at-build")" = sha256:new
check "interrupt: mem0 image restored" image_is mem0 id-old-mem0

# --- build fails after some names already moved --------------------------------
new_case PLAYWRIGHT_VERSION
BUILD_RC=1
run_apply playwright "playwright web-extractor" build "PLAYWRIGHT_VERSION=9.9.9" old new "" tts
check "build fails: fails" test "$RC" -ne 0
check "build fails: the build used the new lock value" test "$(cat "$WORK/lock-at-build")" = 9.9.9
check "build fails: playwright image restored" image_is playwright id-old-playwright
check "build fails: web-extractor image restored" image_is web-extractor id-old-web-extractor
check "build fails: tts image restored" image_is tts id-old-tts
check "build fails: lock reverted" lock_is PLAYWRIGHT_VERSION "$OLD_VALUE"

# --- one docker tag fails: the others are still restored -----------------------
new_case PLAYWRIGHT_VERSION
BUILD_RC=1; FAIL_TAG=img-playwright
run_apply playwright "playwright web-extractor" build "PLAYWRIGHT_VERSION=9.9.9" old new "" tts
check "tag fails: fails" test "$RC" -ne 0
check "tag fails: web-extractor image restored" image_is web-extractor id-old-web-extractor
check "tag fails: tts image restored" image_is tts id-old-tts
check "tag fails: result says NOT restored" result_has "NOT restored"

# --- build succeeds, health fails: component rollback --------------------------
new_case MEM0_BASE_DIGEST
HEALTH_FAILS=1
run_apply mem0 "mem0" build "MEM0_BASE_DIGEST=sha256:new" old new
check "health fails: fails" test "$RC" -ne 0
check "health fails: mem0 image restored" image_is mem0 id-old-mem0
check "health fails: lock reverted" lock_is MEM0_BASE_DIGEST "$OLD_VALUE"
check "health fails: result is rolled back" result_has "rolled back"

[[ $FAILURES -eq 0 ]] || { echo "$FAILURES check(s) failed"; cat "$WORK/apply.log"; exit 1; }
echo "all rejected build checks passed"
