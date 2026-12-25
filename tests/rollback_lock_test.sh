#!/usr/bin/env bash
# Rollback leaves the lock that belongs to the restored data, also when the start or the health check fails;
# a backup records the lock that is in effect. Docker and the data steps are stubbed.
set -o pipefail
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || exit 1
WORK=$(mktemp -d) || exit 1
trap 'rm -rf "$WORK"' EXIT

mkdir -p "$WORK/repo" "$WORK/home" "$WORK/state" "$WORK/backups" || exit 1
cp -R "$SRC/lib" "$SRC/bin" "$SRC/docker-compose.yml" "$SRC/versions.lock" "$WORK/repo/" || exit 1
: > "$WORK/repo/.env"

unset COMPOSE_PROJECT_NAME COMPOSE_PROFILES AETULLA_CTR_PREFIX AETULLA_BACKUP_KEEP AETULLA_LOCK_DIR
export HOME="$WORK/home"
export AET_ROOT="$WORK/repo"
export AETULLA_HOME="$WORK/state"
export AETULLA_BACKUP_DIR="$WORK/backups"
GIT_MODE=dev

docker() { return 1; }
# shellcheck disable=SC1091
source "$AET_ROOT/lib/aetulla.sh"

# never write outside the temp folder
case "$AET_LOCK_RESOLVED" in "$WORK"/*) ;; *) echo "FAIL setup: resolved.lock is outside the temp folder"; exit 1 ;; esac
mkdir -p "$AET_STATE" || exit 1

FAIL=none      # which stubbed step fails: none | health | dc | qdrant
preflight_light() { return 0; }
qd_backup_usable() { return 0; }
qd_space_ok() { return 0; }
local_images_usable() { return 0; }
restore_data() { return 0; }
restore_qdrant() { [[ $FAIL != qdrant ]]; }
restore_local_images() { return 0; }
dc() { [[ $FAIL != dc ]]; }
local_auth_filter() { return 0; }
health_all() { FAILED=(); [[ $FAIL != health ]]; }
verify_after_health() { return 0; }
verify_local_images() { return 0; }

set_versions() { # set_versions OPENWEBUI N8N QDRANT OUT : versions.lock with these versions
    sed -e "s/^OPENWEBUI_VERSION=.*/OPENWEBUI_VERSION=$1/" -e "s/^N8N_VERSION=.*/N8N_VERSION=$2/" \
        -e "s/^QDRANT_VERSION=.*/QDRANT_VERSION=$3/" "$AET_LOCK_COMMITTED" > "$4"
}
OLD="$WORK/old.lock"; NEW="$WORK/new.lock"
set_versions 0.1.0 1.0.0 1.0.0 "$OLD"
set_versions 99.0.0 99.0.0 99.0.0 "$NEW"

FAILURES=0
check() { # check NAME CMD...
    local name=$1; shift
    if "$@"; then echo "ok   $name"; else echo "FAIL $name"; FAILURES=$((FAILURES + 1)); fi
}
same() { cmp -s "$1" "$2"; }
absent() { [[ ! -e "$1" ]]; }
hw_is() { # hw_is LOCKFILE : every high-water mark equals the version in LOCKFILE
    local k
    for k in "${HW_KEYS[@]}"; do
        [[ "$(env_get "$(hw_file)" "$k")" == "$(env_get "$1" "$k")" ]] || return 1
    done
}

run_rollback() { # run_rollback FAIL [BACKUP_LOCK] : sets RC; without BACKUP_LOCK the backup has none
    local bk="$WORK/fake-backup"
    rm -rf "$bk"; mkdir -p "$bk"
    printf 'MEM0_GUARD=1\nGIT_MODE=dev\n' > "$bk/meta.env"
    : > "$bk/images.prev.yml"
    [[ -z "${2:-}" ]] || cp "$2" "$bk/versions.prev.lock"
    cp "$NEW" "$AET_LOCK_RESOLVED"
    cp "$NEW" "$(hw_file)"
    FAIL=$1
    ( cmd_rollback "$bk" ) > "$WORK/rollback.log" 2>&1
    RC=$?
    FAIL=none
}

for f in health dc; do
    run_rollback "$f" "$OLD"
    check "$f fails: resolved.lock is the backup lock" same "$AET_LOCK_RESOLVED" "$OLD"
    check "$f fails: highwater.lock has the old versions" hw_is "$OLD"
    check "$f fails: exit not 0" test "$RC" -ne 0
done

run_rollback qdrant "$OLD"
check "qdrant restore fails: resolved.lock unchanged" same "$AET_LOCK_RESOLVED" "$NEW"
check "qdrant restore fails: exit not 0" test "$RC" -ne 0

run_rollback health "$AET_LOCK_COMMITTED"
check "backup lock = versions.lock: no resolved.lock" absent "$AET_LOCK_RESOLVED"
check "backup lock = versions.lock: exit not 0" test "$RC" -ne 0

run_rollback health
check "backup without a lock: resolved.lock unchanged" same "$AET_LOCK_RESOLVED" "$NEW"
check "backup without a lock: exit not 0" test "$RC" -ne 0

run_rollback none "$OLD"
check "all pass: resolved.lock is the backup lock" same "$AET_LOCK_RESOLVED" "$OLD"
check "all pass: exit 0" test "$RC" -eq 0
[[ $RC -eq 0 ]] || cat "$WORK/rollback.log"

# --- backup_create records the effective lock --------------------------------
backup_dbs() { echo '{}' > "$1/manifest.json"; }
backup_qdrant() { return 0; }
backup_local_images() { return 0; }
snapshot_images() { : > "$1"; }
ctr_image() { return 0; }
ctr_pw_version() { return 0; }

cp "$NEW" "$AET_LOCK_RESOLVED"
BK=
check "backup with resolved.lock: succeeds" eval 'backup_create > "$WORK/backup.log" 2>&1'
check "backup with resolved.lock: records it" same "$BK/versions.prev.lock" "$AET_LOCK_RESOLVED"

sleep 1      # the backup folder name is the time
rm -f "$AET_LOCK_RESOLVED"
BK=
check "backup without resolved.lock: succeeds" eval 'backup_create > "$WORK/backup.log" 2>&1'
check "backup without resolved.lock: records versions.lock" same "$BK/versions.prev.lock" "$AET_LOCK_COMMITTED"

[[ $FAILURES -eq 0 ]] || { echo "$FAILURES check(s) failed"; exit 1; }
echo "all rollback lock checks passed"
