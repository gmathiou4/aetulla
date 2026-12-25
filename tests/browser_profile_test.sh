#!/usr/bin/env bash
# Y-166: the browser pair is optional. Runs the real lib/ and setup.sh from a temp copy against a fake docker: nothing real is touched.
# usage: /bin/bash tests/browser_profile_test.sh
set -u
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T=$(mktemp -d) || exit 1; trap 'rm -rf "$T"' EXIT
R=$T/repo; mkdir -p "$R" "$T/bin" "$T/home"
cp -R "$SRC/lib" "$SRC/bin" "$SRC/installer" "$SRC/setup.sh" "$SRC/.env.example" "$SRC/docker-compose.yml" "$SRC/versions.lock" "$R/"

cat > "$T/bin/docker" <<'STUB'
#!/usr/bin/env bash
echo "docker $*" >> "$FAKE_LOG"
case "$1" in
    compose) case "$*" in
                 *" config --format json"*) cat "$FAKE_CFG" ;;
                 *" ps -aq playwright web-extractor") [[ -z "${FAKE_CID:-}" ]] || echo "$FAKE_CID" ;;
                 *" rm -sf playwright web-extractor") exit "${FAKE_RM_RC:-0}" ;;
                 *" up -d --build "*) exit 1 ;;   # ends setup.sh right after the services are named
             esac ;;
    exec) [[ "$*" != *mem0_memory* ]] || echo 1 ;;      # the Mem0 filter is switched on
    volume) exit 1 ;;
    image) [[ "$2" != inspect ]] ;;               # no locally built image exists
    inspect) case "${3:-}" in
                 *State.Running*) echo true ;;
                 *Config.Image*) [[ -z "${FAKE_NO_CTR:-}" ]] || exit 1; echo "img-$4" ;;
                 *Config.Env*) echo "PLAYWRIGHT_VERSION=$FAKE_PW" ;;
                 *) exit 1 ;;
             esac ;;
    *) exit 0 ;;
esac
STUB
chmod +x "$T/bin/docker"
cat > "$T/cfg.json" <<'JSON'
{"services": {
 "mem0_store": {"image": "img-mem0_store"}, "ollama-keepalive": {"image": "img-ollama-keepalive"},
 "open-webui": {"image": "img-open-webui"}, "mem0": {"image": "img-mem0"},
 "playwright": {"image": "img-playwright", "command": "playwright run-server", "build": {"args": {"PLAYWRIGHT_VERSION": "1.0"}}},
 "web-extractor": {"image": "img-web-extractor", "build": {"args": {"PLAYWRIGHT_VERSION": "1.0"}}}
}}
JSON
export PATH="$T/bin:$PATH" HOME="$T/home" AETULLA_HOME="$T/home/.aetulla" FAKE_LOG="$T/calls.log" FAKE_CFG="$T/cfg.json" FAKE_PW=1.0
unset COMPOSE_PROFILES COMPOSE_PROJECT_NAME AETULLA_CTR_PREFIX AETULLA_BACKUP_DIR

pass=0; fail=0
check() { if [[ "$2" == "$3" ]]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL $1: got [$2] want [$3]"; fi; }
env_file() { printf '%s\n' "$@" > "$R/.env"; }
aet() { : > "$FAKE_LOG"; ( set +u; export AET_ROOT="$R"; set -o pipefail; source "$R/lib/aetulla.sh"; "$@" ) 2>&1; }
lists() { echo "${CORE_SERVICES[*]} | ${LOCAL_BUILDS[*]}"; }
health_names() { wait_for() { echo "$1"; }; health_optional() { :; }; health_all; }
matches() { versions_match_running && echo yes || echo no; }
status() { health_all() { :; }; health_e2e() { :; }; ollama_advice() { :; }; cmd_status; }
update() { # only what is outside the choice of services is replaced
    net_ok() { :; }; preflight() { :; }; preflight_light() { :; }; git_mode() { GIT_MODE=dev; GIT_REASON=test; }
    versions_match_running() { return 1; }; update_sync_filter() { :; }; check_playwright_pin() { :; }; compose_image() { ctr_image "$1"; }
    backup_create() { BK=$T/bk; mkdir -p "$BK"; : > "$BK/images.prev.yml"; : > "$BK/meta.env"; }
    env_merge() { echo none; }; health_all() { FAILED=(); }; health_e2e() { :; }; update_notes() { :; }; ollama_advice() { :; }
    dc() { echo "dc $*" >> "$FAKE_LOG"; [[ $1 != "${FAIL_DC:-}" ]]; }
    do_rollback() { echo rolled-back; }
    update_apply_pins
}

OFF="mem0_store ollama-keepalive mem0 open-webui | mem0"
ON="mem0_store ollama-keepalive playwright web-extractor mem0 open-webui | mem0 web-extractor playwright"

# --- the choice ---
env_file X=1; check default-off "$(aet lists)" "$OFF"
env_file COMPOSE_PROFILES=voice; check voice-off "$(aet lists)" "$OFF"
env_file COMPOSE_PROFILES=voice,playwright; check listed-on "$(aet lists)" "$ON"
env_file COMPOSE_PROFILES=playwright; check shell-voice-keeps-it "$(COMPOSE_PROFILES=voice aet lists)" "$ON"

# --- health, status, versions ---
env_file X=1
check off-health "$(aet health_names | grep -cxE 'playwright|web-extractor')" 0
check off-status "$(aet status | grep -c 'web-extractor .*disabled (optional)')" 1
check off-ignores-browser-version "$(FAKE_PW=0.9 aet matches)" yes
env_file COMPOSE_PROFILES=playwright
check on-health "$(aet health_names | grep -cxE 'playwright|web-extractor')" 2
check on-status "$(aet status | grep -c 'web-extractor .*disabled')" 0
check on-same-version "$(aet matches)" yes
check on-old-version "$(FAKE_PW=0.9 aet matches)" no

# --- compose model and old backup tags cover the pair also when it is off ---
env_file X=1
aet cfg_json >/dev/null; check config-lists-profile "$(grep -c -- '--profile playwright' "$FAKE_LOG")" 1
aet drop_backup_images "$T/old" >/dev/null; check drops-old-tags "$(grep -c 'image rm aetulla-rollback/' "$FAKE_LOG")" 3

# --- update builds and reports only what is selected ---
out=$(aet update)
check off-build "$(grep '^dc build' "$FAKE_LOG")" "dc build -q mem0"
check off-summary "$(grep -c '^  playwright ' <<< "$out")" 0
env_file COMPOSE_PROFILES=playwright; out=$(aet update)
check on-build "$(grep '^dc build' "$FAKE_LOG")" "dc build -q mem0 web-extractor playwright"
check on-summary "$(grep -c '^  playwright ' <<< "$out")" 1
out=$(FAIL_DC=build aet update)
check build-failure-reported "$(grep -cE 'image build failed|rolled-back' <<< "$out")" 2

# --- leftover containers of a switched-off pair are removed by up and update ---
stubbed() { # only the guards and the memory security step are replaced
    local f; for f in use_effective_lock hw_check ctr_check local_auth_prepare local_auth_filter; do eval "$f() { :; }"; done
    AUTH_CHANGED=0; "$@"
}
offline_update() { net_ok() { return 1; }; AET_CHANNEL=locked; AET_DRYRUN=0; cmd_update; }
removed() { grep -c ' rm -sf playwright web-extractor$' "$FAKE_LOG"; }
env_file X=1
FAKE_CID=cid aet stubbed cmd_up >/dev/null; check off-up-removes "$(removed)" 1
check off-up-does-not-start-them "$(grep ' up -d ' "$FAKE_LOG" | grep -cE 'playwright|web-extractor')" 0
FAKE_CID=cid aet stubbed offline_update >/dev/null; check off-offline-update-removes "$(removed)" 1
aet stubbed cmd_up >/dev/null; check off-nothing-left "$(removed)" 0
FAKE_CID=cid aet stubbed cmd_up --recreate mem0 >/dev/null; check recreate-removes-nothing "$(removed)" 0
out=$(FAKE_CID=cid FAKE_RM_RC=1 aet stubbed cmd_up)
check remove-failure-reported "$(grep -c 'could not remove playwright / web-extractor' <<< "$out")" 1
env_file COMPOSE_PROFILES=playwright
FAKE_CID=cid aet stubbed cmd_up >/dev/null; check on-up-keeps "$(removed)" 0
FAKE_CID=cid aet stubbed offline_update >/dev/null; check on-update-keeps "$(removed)" 0

# --- channel latest with the pair off ---
latest() { # the real update_apply_latest; what it asks of the outside world and the apply step are replaced
    preflight_light() { :; }; net_ok() { :; }; preflight() { :; }; git_mode() { :; }; ensure_stack_up() { :; }; res() { :; }
    resolve_targets() { T_OWUI=${NEW_OWUI:-}; T_PW=${NEW_PW:-}; T_PY=${NEW_PY:-}; }
    build_rows() { echo 'x|a|b|update|' >> "$PLAN_FILE"; }
    confirm() { :; }; backup_create() { BK=$T/bk; mkdir -p "$BK"; }; env_merge() { echo none; }
    update_notes() { :; }; health_e2e() { :; }; curl() { return 1; }
    apply_component() { echo "apply $1 | $2 | $4"; }
    AET_ONLY=; AET_MODELS=0; AET_WITH_OLLAMA=0; AET_APPLY_FAILED=0
    update_apply_latest
    echo "recorded $(env_get "$AET_LOCK_RESOLVED" PY_BASE_DIGEST)"
}
env_file X=1
out=$(NEW_OWUI=9.9.9 NEW_PW=9.9 aet latest)
check off-latest-owui-only "$(grep '^apply ' <<< "$out")" "apply open-webui | open-webui | OPENWEBUI_VERSION=9.9.9 PLAYWRIGHT_VERSION=9.9"
out=$(NEW_PY=sha256:newbase aet latest)
check off-latest-python-applies-nothing "$(grep -c '^apply ' <<< "$out")" 0
check off-latest-python-recorded "$(grep '^recorded ' <<< "$out")" "recorded sha256:newbase"

# --- setup.sh starts the pair only when selected ---
printf '#!/bin/sh\nprintf "NAME\\nqwen3:8b x\\nnomic-embed-text:latest x\\n"\n' > "$T/bin/ollama"; printf '#!/bin/sh\nexit 0\n' > "$T/bin/curl"
chmod +x "$T/bin/ollama" "$T/bin/curl"
# FAKE_NO_CTR: the stub's "img-NAME" is no version, so setup.sh's version guard must find no container here
setup() { : > "$FAKE_LOG"; ( cd "$R" && FAKE_NO_CTR=1 /bin/bash setup.sh </dev/null ) > "$T/setup.log" 2>&1; }
ups() { grep -c ' up -d --build ' "$FAKE_LOG"; }
started() { sed -n 's/^.* up -d --build //p' "$FAKE_LOG" | grep -oE 'playwright|web-extractor' | paste -sd' ' -; }
rm -rf "$AETULLA_HOME"   # the update cases above left their locks
env_file X=1; FAKE_CID=cid setup
check setup-off-ran-to-up "$(ups)" 1
check setup-off-not-started "$(started)" ""
check setup-off-removes "$(removed)" 1
env_file COMPOSE_PROFILES=playwright; FAKE_CID=cid setup
check setup-on-started "$(started)" "playwright web-extractor"
check setup-on-keeps "$(removed)" 0
env_file X=1; FAKE_CID=cid FAKE_RM_RC=1 setup
check setup-remove-failure-reported "$(grep -c 'could not remove playwright / web-extractor' "$T/setup.log")" 1
check setup-remove-failure-goes-on "$(ups)" 1

# --- egress check: a switched-off pair runs for the check only ---
E=$T/egress; mkdir -p "$E/bin" "$T/ebin"
cp -R "$SRC/lib" "$E/"; cp "$SRC/bin/egress-check.sh" "$E/bin/"
cat > "$E/bin/aetulla" <<'STUB'
#!/usr/bin/env bash
echo "aetulla $*" >> "$FAKE_LOG"
[[ $1 != up ]] || exit "${FAKE_UP_RC:-0}"
STUB
cat > "$T/ebin/docker" <<'STUB'
#!/usr/bin/env bash
echo "docker $*" >> "$FAKE_LOG"
case "$*" in
    volume*) exit 1 ;;   # no n8n data; "volume create" also ends the check right after the browser part
    *" ps --services"*) echo open-webui ;;
    *" ps -q --status running web-extractor") echo "${FAKE_CID:-}" ;;
    *" rm -sf playwright web-extractor") exit "${FAKE_RM_RC:-0}" ;;
esac
STUB
chmod +x "$E/bin/aetulla" "$T/ebin/docker"
echo k > "$T/key"
egress() {
    : > "$FAKE_LOG"
    PATH="$T/ebin:$PATH" AETULLA_OWUI_KEY_FILE="$T/key" /bin/bash "$E/bin/egress-check.sh" --minutes 1 > "$T/egress.log" 2>&1
    rc=$?
}
pair_starts() { grep -cx 'aetulla up --recreate playwright web-extractor' "$FAKE_LOG"; }

echo X=1 > "$E/.env"
FAKE_UP_RC=1 egress
check egress-start-failure-code "$rc" 2
check egress-start-failure-message "$(grep -c 'browser part NOT checked' "$T/egress.log")" 1
check egress-start-failure-no-capture "$(grep -c '^docker run -d' "$FAKE_LOG")" 0
check egress-start-failure-removes "$(removed)" 1
egress
check egress-off-starts "$(pair_starts)" 1
check egress-off-goes-on "$(grep -c '^docker volume create' "$FAKE_LOG")" 1
check egress-off-removes "$(removed)" 1
FAKE_UP_RC=1 FAKE_RM_RC=1 egress
check egress-remove-failure-reported "$(grep -c 'could not remove the temporary' "$T/egress.log")" 1
check egress-remove-failure-keeps-code "$rc" 2

echo COMPOSE_PROFILES=playwright > "$E/.env"
FAKE_UP_RC=1 egress
check egress-on-start-failure-code "$rc" 2
check egress-on-start-failure-keeps "$(removed)" 0
egress
check egress-on-stopped-starts "$(pair_starts)" 1
check egress-on-keeps "$(removed)" 0
FAKE_CID=cid egress
check egress-on-running-not-restarted-early "$(pair_starts)" 0
check egress-on-running-keeps "$(removed)" 0

echo "passed=$pass failed=$fail"
[[ $fail -eq 0 ]]
