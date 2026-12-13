#!/usr/bin/env bash
# Y-173: n8n is optional. Runs the real lib/ and setup.sh from a temp copy against a fake docker: nothing real is touched.
# usage: /bin/bash tests/n8n_profile_test.sh
set -u
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
R=$T/repo; mkdir -p "$R" "$T/bin" "$T/home"
cp -R "$SRC/lib" "$SRC/bin" "$SRC/installer" "$SRC/setup.sh" "$SRC/.env.example" "$SRC/docker-compose.yml" "$SRC/versions.lock" "$R/"

# FAKE_VOL=1 the n8n volume exists. FAKE_CTR=1 an n8n container exists. `compose up` in setup.sh fails on purpose,
# which ends the installer right after .env is written and the services are named.
cat > "$T/bin/docker" <<'STUB'
#!/usr/bin/env bash
echo "docker $*" >> "$FAKE_LOG"
case "$1" in
    volume) [[ ${FAKE_VOL:-0} == 1 ]] ;;
    info) exit 0 ;;
    compose) [[ ${FAKE_CTR:-0} == 1 && "$*" == *" ps -aq n8n"* ]] && echo cid1
             [[ "$*" != *" up -d --build "* ]] ;;
    inspect) exit 1 ;;
    *) exit 0 ;;
esac
STUB
printf '#!/bin/sh\nprintf "NAME\\nqwen3:8b x\\nnomic-embed-text:latest x\\n"\n' > "$T/bin/ollama"; printf '#!/bin/sh\nexit 0\n' > "$T/bin/curl"
chmod +x "$T/bin/"*
export PATH="$T/bin:$PATH" HOME="$T/home" AETULLA_HOME="$T/home/.aetulla" FAKE_LOG="$T/calls.log"
unset COMPOSE_PROFILES COMPOSE_PROJECT_NAME AETULLA_CTR_PREFIX

pass=0; fail=0
check() { if [[ "$2" == "$3" ]]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL $1: got [$2] want [$3]"; fi; }
env_file() { rm -f "$R"/.env "$R"/.env.bak*; printf '%s\n' QDRANT_API_KEY=a QDRANT_READ_ONLY_API_KEY=b "$@" > "$R/.env"; }
aet() { : > "$FAKE_LOG"; ( set +u; export AET_ROOT="$R"; set -o pipefail; source "$R/lib/aetulla.sh"; "$@" ) 2>&1; }
setup() { : > "$FAKE_LOG"; ( cd "$R" && /bin/bash setup.sh </dev/null ) > "$T/setup.log" 2>&1; }
line() { grep "^$1=" "$R/.env" | paste -sd' ' -; }
state() { echo "$N8N_STATE"; }
named() { grep ' up -d ' "$FAKE_LOG" | grep -cw n8n; }

on() { echo "$N8N_ON"; }

# --- the choice ---
env_file X=1; check fresh-off "$(aet on)" 0
env_file X=1; check existing-data-on "$(FAKE_VOL=1 aet on)" 1
env_file AETULLA_N8N_DECIDED=1; check decided-off "$(FAKE_VOL=1 aet on)" 0
env_file COMPOSE_PROFILES=n8n AETULLA_N8N_DECIDED=1; check shell-voice-keeps-n8n "$(COMPOSE_PROFILES=voice aet on)" 1

# --- up ---
env_file X=1; FAKE_VOL=1 aet cmd_up >/dev/null
check legacy-written "$(line COMPOSE_PROFILES) $(line AETULLA_N8N_DECIDED)" "COMPOSE_PROFILES=n8n AETULLA_N8N_DECIDED=1"
check legacy-started "$(named)" 1
env_file COMPOSE_PROFILES=voice; FAKE_VOL=1 aet cmd_up >/dev/null
check voice-merged "$(line COMPOSE_PROFILES)" COMPOSE_PROFILES=voice,n8n
env_file AETULLA_N8N_DECIDED=1; FAKE_VOL=1 FAKE_CTR=1 aet cmd_up >/dev/null
check off-ran "$(grep -c ' up -d ' "$FAKE_LOG")" 1
check off-not-started "$(named)" 0
check off-container-removed "$(grep -c 'rm -sf n8n' "$FAKE_LOG")" 1
env_file COMPOSE_PROFILES=n8n AETULLA_N8N_DECIDED=1; aet cmd_up --recreate n8n >/dev/null; check recreate-on "$(named)" 1
env_file AETULLA_N8N_DECIDED=1; aet cmd_up --recreate n8n >/dev/null
check recreate-off-runs-nothing "$(grep -c ' up -d ' "$FAKE_LOG")" 0

# --- enable / disable keep other profiles ---
env_file COMPOSE_PROFILES=voice; FAKE_VOL=1 aet cmd_enable n8n >/dev/null
check enable "$(line COMPOSE_PROFILES)" COMPOSE_PROFILES=voice,n8n
FAKE_VOL=1 aet cmd_disable n8n >/dev/null
check disable "$(line COMPOSE_PROFILES)" COMPOSE_PROFILES=voice
check env-mode "$(ls -l "$R/.env" | cut -c1-10)" -rw-------

# --- setup.sh re-run: .env.example replaces .env, the choice and the profiles survive ---
env_file X=1; setup
check setup-ran-to-up "$(grep -c ' up -d --build ' "$FAKE_LOG")" 1
check setup-no-data-off "$(line AETULLA_N8N_DECIDED) $(named)" "AETULLA_N8N_DECIDED=1 0"
env_file X=1; FAKE_VOL=1 setup
check setup-existing-data-on "$(line COMPOSE_PROFILES) $(named)" "COMPOSE_PROFILES=n8n 1"
env_file COMPOSE_PROFILES=n8n AETULLA_N8N_DECIDED=1; FAKE_VOL=1 aet cmd_disable n8n >/dev/null; FAKE_VOL=1 setup
check setup-after-disable-stays-off "$(line AETULLA_N8N_DECIDED) $(grep -c '^COMPOSE_PROFILES=.*n8n' "$R/.env") $(named)" "AETULLA_N8N_DECIDED=1 0 0"
env_file COMPOSE_PROFILES=voice AETULLA_N8N_DECIDED=1; setup
check setup-voice-stays "$(line COMPOSE_PROFILES)" COMPOSE_PROFILES=voice
env_file COMPOSE_PROFILES=voice,n8n AETULLA_N8N_DECIDED=1; setup
check setup-both-stay "$(line COMPOSE_PROFILES) $(named)" "COMPOSE_PROFILES=voice,n8n 1"

echo "passed=$pass failed=$fail"
[[ $fail -eq 0 ]]
