#!/usr/bin/env bash
# Page extractor: `up` rebuilds images with an old Playwright; a switched-off pair is not planned for updates.
# Uses the real lib/ with a fake docker.
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd) || exit 1
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
cp -R "$ROOT/lib" "$ROOT/docker-compose.yml" "$T/" || exit 1
unset COMPOSE_PROFILES COMPOSE_PROJECT_NAME AETULLA_CTR_PREFIX
export FAKE_CFG='{"services":{"playwright":{"command":"playwright run-server","image":"aetulla-playwright:local","build":{"args":{"PLAYWRIGHT_VERSION":"1.0"}}},"web-extractor":{"image":"aetulla-web-extractor:2","build":{"args":{"PLAYWRIGHT_VERSION":"1.0"}}},"tts":{},"mem0":{},"open-webui":{}}}'
FAILS=0
check() { [[ "$2" == "$3" ]] || { echo "FAILED $1: got '$2', want '$3'"; FAILS=1; }; }
aet() { # aet CODE : run CODE with the real lib and a fake docker
    : > "$T/calls"
    AET_ROOT=$T HOME=$T AETULLA_HOME=$T/state bash -c '
        code=$1
        source "$AET_ROOT/lib/aetulla.sh"
        docker() {
            case "$*" in
                *"config --format json"*) echo "$FAKE_CFG" ;;
                "image inspect"*) [[ -n ${FAKE_IMG_PW:-} ]] || return 1; echo "PLAYWRIGHT_VERSION=$FAKE_IMG_PW" ;;
                inspect*|"volume inspect"*) return 1 ;;
                *) echo "$*" >> "$AET_ROOT/calls" ;;
            esac
        }
        for f in use_effective_lock hw_check ctr_check local_auth_prepare local_auth_filter; do eval "$f(){ :; }"; done
        eval "$code"' _ "$1"
}
rebuilt() { grep -cE ' build -q (playwright|web-extractor)$' "$T/calls"; }
rows() { aet 'PLAN_FILE=$AET_ROOT/plan; : > "$PLAN_FILE"; AET_ONLY=; res(){ :; }; curl(){ return 1; }; build_rows >/dev/null; grep -cE "^(playwright|web-extractor)\|" "$PLAN_FILE"'; }

echo COMPOSE_PROFILES=playwright > "$T/.env"
FAKE_IMG_PW=0.9 aet cmd_up >/dev/null; check on-old-image-rebuilt "$(rebuilt)" 2
FAKE_IMG_PW=0.9 aet 'cmd_up --recreate playwright web-extractor' >/dev/null; check recreate-old-image-rebuilt "$(rebuilt)" 2
FAKE_IMG_PW=1.0 aet cmd_up >/dev/null; check on-current-image-kept "$(rebuilt)" 0
aet cmd_up >/dev/null; check on-missing-image-left-to-up "$(rebuilt)" 0
check on-rows "$(rows)" 2
check on-deps "$(aet 'echo "$PY_DEPENDENTS"')" "web-extractor tts"

echo X=1 > "$T/.env"
FAKE_IMG_PW=0.9 aet cmd_up >/dev/null; check off-not-rebuilt "$(rebuilt)" 0
check off-no-rows "$(rows)" 0
check off-deps "$(aet 'echo "$PY_DEPENDENTS"')" "tts"

! grep -q 'one-click installer' "$ROOT/README.md"; check readme-no-plans "$?" 0

(( FAILS == 0 )) && echo "browser refresh: OK"
exit "$FAILS"
