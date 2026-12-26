#!/usr/bin/env bash
# Y-179: `aetulla status` exits non-zero unless the stack is up and healthy. Runs the real bin/ and lib/ from a temp copy against a fake docker.
# usage: /bin/bash tests/status_exit_test.sh
set -u
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T=$(mktemp -d) || exit 1; trap 'rm -rf "$T"' EXIT
R=$T/repo; mkdir -p "$R" "$T/bin" "$T/home"
cp -R "$SRC/lib" "$SRC/bin" "$SRC/installer" "$SRC/setup.sh" "$SRC/.env.example" "$SRC/docker-compose.yml" "$SRC/versions.lock" "$R/"

cat > "$T/bin/docker" <<'STUB'
#!/usr/bin/env bash
name=${!#}
case "$1" in
    info) [[ "${FAKE_DOWN:-}" != 1 ]] ;;
    volume) exit 1 ;;
    compose) [[ "$*" != *"config --format json"* ]] || cat "$FAKE_CFG" ;;
    inspect) if [[ "$*" == *State.Running* ]]; then
                 if [[ " ${FAKE_STOPPED:-} " == *" $name "* ]]; then echo false; else echo true; fi
             fi ;;
    *) exit 0 ;;
esac
STUB
cat > "$T/bin/curl" <<'STUB'
#!/usr/bin/env bash
[[ "$*" == */health/liveliness* && "${FAKE_LITELLM:-}" != bad ]]
STUB
chmod +x "$T/bin/docker" "$T/bin/curl"
cat > "$T/cfg.json" <<'JSON'
{"services": {
 "mem0_store": {"image": "img-mem0_store"}, "ollama-keepalive": {"image": "img-ollama-keepalive"},
 "open-webui": {"image": "img-open-webui"}, "mem0": {"image": "img-mem0"},
 "playwright": {"image": "img-playwright", "command": "playwright run-server", "build": {"args": {"PLAYWRIGHT_VERSION": "1.0"}}},
 "web-extractor": {"image": "img-web-extractor", "build": {"args": {"PLAYWRIGHT_VERSION": "1.0"}}}
}}
JSON
export PATH="$T/bin:$PATH" HOME="$T/home" AETULLA_HOME="$T/home/.aetulla" FAKE_LOG="$T/calls.log" FAKE_CFG="$T/cfg.json" FAKE_PW=1.0
export FAKE_STOPPED=litellm
unset COMPOSE_PROFILES COMPOSE_PROJECT_NAME AETULLA_CTR_PREFIX AETULLA_BACKUP_DIR
unset HEALTH_FORCE_FAIL

pass=0; fail=0
check() { if [[ "$2" == "$3" ]]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL $1: got [$2] want [$3]"; fi; }
env_file() { printf '%s\n' "$@" > "$R/.env"; }
aet() { : > "$FAKE_LOG"; ( set +u; export AET_ROOT="$R"; set -o pipefail; source "$R/lib/aetulla.sh"; "$@" ) 2>&1; }

# --- the real CLI: a stack that is not up is a failure ---
cli() { bash "$R/bin/aetulla" status >/dev/null 2>&1; echo $?; }
env_file X=1
check all-stopped "$(FAKE_STOPPED='mem0_store ollama-keepalive mem0 open-webui litellm' cli)" 1
check one-stopped "$(FAKE_STOPPED='mem0 litellm' cli)" 1
check docker-down "$(FAKE_DOWN=1 cli)" 1
rm -f "$R/.env"
check no-env-file "$(cli)" 1

# --- everything running: the exit code follows the health checks (only their result is replaced) ---
verdict() {
    wait_for() { [[ "$1" != "${BAD:-}" ]] || { FAILED+=("$1"); return 1; }; }
    cmd_status
}
env_file X=1
aet verdict >/dev/null; check healthy "$?" 0
BAD=mem0 aet verdict >/dev/null; check core-check-fails "$?" 1
BAD=model-ids aet verdict >/dev/null; check end-to-end-check-fails "$?" 1
env_file COMPOSE_PROFILES=n8n
BAD=n8n aet verdict >/dev/null; check n8n-check-fails "$?" 1

# --- an optional service (litellm without a master key) that runs but is unhealthy: 2, never hiding a real failure ---
env_file X=1
FAKE_STOPPED='' aet verdict >/dev/null; check optional-healthy "$?" 0
FAKE_STOPPED='' FAKE_LITELLM=bad aet verdict >/dev/null; check optional-unhealthy "$?" 2
BAD=mem0 FAKE_STOPPED='' FAKE_LITELLM=bad aet verdict >/dev/null; check core-and-optional-unhealthy "$?" 1
check core-stopped-optional-unhealthy "$(FAKE_STOPPED=mem0 FAKE_LITELLM=bad cli)" 1
# update and rollback call health_all: an optional service must not fail it
core_health() { wait_for() { :; }; health_all; }
FAKE_STOPPED='' FAKE_LITELLM=bad aet core_health >/dev/null; check health-all-ignores-optional "$?" 0

# --- egress-check's health gate: the real block, against a fake `aetulla status` that only sets the exit code ---
G=$T/gate; mkdir -p "$G/bin" "$G/work"
printf '#!/bin/sh\necho "✓ ok"\nexit $FAKE_RC\n' > "$G/bin/aetulla"; chmod +x "$G/bin/aetulla"
sed -n '/^# ---- 2b\./,/^# ---- 2c\./p' "$SRC/bin/egress-check.sh" > "$G/block"
gate() {
    ( cd "$G" || exit 1; set -euo pipefail; export FAKE_RC=$1; WORK=$G/work
      say() { :; }; die() { exit 2; }
      . ./block; echo passed ) 2>/dev/null
}
out=$(gate 0); check gate-healthy "$?/${out##*$'\n'}" 0/passed
out=$(gate 2); check gate-optional-unhealthy "$?/${out##*$'\n'}" 0/passed
out=$(gate 1); check gate-unhealthy "$?/$out" 2/

echo "passed=$pass failed=$fail"
[[ $fail -eq 0 ]]
