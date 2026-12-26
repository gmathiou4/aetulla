#!/usr/bin/env bash
# Y-136: `ctr_check exact` refuses a container older than resolved.lock, and `up --setup` starts only what is installed. Runs the real lib/ from a temp copy against a fake docker: nothing real is touched.
# usage: /bin/bash tests/setup_rerun_test.sh
set -u
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
R=$T/repo; mkdir -p "$R" "$T/bin" "$T/home"
cp -R "$SRC/lib" "$SRC/bin" "$SRC/installer" "$SRC/setup.sh" "$SRC/.env.example" "$SRC/docker-compose.yml" "$SRC/versions.lock" "$R/"

# FAKE_VOL=1 the n8n volume exists. FAKE_CTR=1 an n8n container exists. `compose up` in setup.sh fails on purpose,
# which ends the installer right after .env is written and the services are named.
# FAKE_OWUI, FAKE_QD, FAKE_N8N: the version of that existing container (unset: no container).
cat > "$T/bin/docker" <<'STUB'
#!/usr/bin/env bash
echo "docker $*" >> "$FAKE_LOG"
case "$1" in
    volume) [[ ${FAKE_VOL:-0} == 1 ]] ;;
    info) exit 0 ;;
    compose) [[ ${FAKE_CTR:-0} == 1 && "$*" == *" ps -aq n8n"* ]] && echo cid1
             [[ "$*" != *" up -d --build "* ]] ;;
    inspect) case "$*" in
                 *Config.Image*open-webui) [[ -n ${FAKE_OWUI:-} ]] && echo "ghcr.io/open-webui/open-webui:v$FAKE_OWUI" ;;
                 *Config.Image*mem0_store) [[ -n ${FAKE_QD:-} ]] && echo "qdrant/qdrant:v$FAKE_QD" ;;
                 *Config.Image*" n8n") [[ -n ${FAKE_N8N:-} ]] && echo "n8nio/n8n:$FAKE_N8N" ;;
                 *) exit 1 ;;
             esac ;;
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

reset() { rm -rf "$AETULLA_HOME"; mkdir -p "$AETULLA_HOME"; env_file X=1; }
lock() { { grep -v "^$2=" "$R/versions.lock"; echo "$2=$3"; } > "$AETULLA_HOME/$1.lock"; }   # lock resolved|highwater KEY VALUE

reset; lock resolved OPENWEBUI_VERSION 9.9.9
out=$(FAKE_OWUI=1.0.0 aet ctr_check exact); check exact-older "$?" 1
check exact-older-message "$(grep -c 'refusing to start' <<< "$out")" 1
FAKE_OWUI=9.9.9 aet ctr_check exact >/dev/null; check exact-equal "$?" 0
FAKE_OWUI=1.0.0 aet ctr_check >/dev/null; check exact-plain "$?" 0
reset
FAKE_OWUI=0.0.1 aet ctr_check exact >/dev/null; check exact-no-resolved "$?" 0
FAKE_OWUI=9.9.9 aet ctr_check exact >/dev/null; check exact-newer-container "$?" 1

reset; env_file X=1 AETULLA_CTR_PREFIX=p-; lock resolved QDRANT_VERSION 9.9.9
out=$(FAKE_QD=1.20.2 aet ctr_check exact)
for want in 'bin/aetulla backup all' 'docker start' 'p-mem0_store' 'bin/aetulla update'; do
    check "exact-message $want" "$(grep -cF "$want" <<< "$out")" 1
done

# `up --setup`
ups() { grep -c ' up -d --build ' "$FAKE_LOG"; }
started() { check "$1" "$(ups)" 1; }
uses() { check "$1-lock" "$(grep ' up -d --build ' "$FAKE_LOG" | grep -cF -- "--env-file $2")" 1; }
refused() { check "$1-no-up" "$(ups)" 0; check "$1-message" "$(grep -c 'refusing to start' <<< "$2")" 1; }

reset; lock resolved OPENWEBUI_VERSION 9.9.9
FAKE_OWUI=9.9.9 aet cmd_up --setup >/dev/null
started mode-newer-lock; uses mode-newer-lock "$AETULLA_HOME/resolved.lock"
reset
aet cmd_up --setup >/dev/null
started mode-fresh; uses mode-fresh "$R/versions.lock"
reset
out=$(FAKE_OWUI=9.9.9 aet cmd_up --setup); refused mode-newer-container "$out"
reset; lock highwater OPENWEBUI_VERSION 9.9.9
out=$(aet cmd_up --setup); refused mode-highwater "$out"
reset; lock resolved QDRANT_VERSION 9.9.9
out=$(FAKE_QD=1.20.2 aet cmd_up --setup); refused mode-older-container "$out"
reset
FAKE_OWUI=0.0.1 aet cmd_up --setup >/dev/null
started mode-committed-lock
reset; env_file AETULLA_N8N_DECIDED=1; lock resolved N8N_VERSION 9.9.9
FAKE_N8N=1.0.0 aet cmd_up --setup >/dev/null
started mode-n8n-off
reset; lock resolved QDRANT_VERSION 9.9.9
FAKE_QD=1.20.2 aet cmd_up >/dev/null
check mode-plain-up "$(grep -c ' up -d ' "$FAKE_LOG")" 1

# the real setup.sh takes the same path
reset; lock resolved OPENWEBUI_VERSION 9.9.9
FAKE_OWUI=9.9.9 setup
started setup-newer-lock; uses setup-newer-lock "$AETULLA_HOME/resolved.lock"
reset
FAKE_OWUI=9.9.9 setup
check setup-no-downgrade-no-up "$(grep -c ' up -d ' "$FAKE_LOG")" 0
check setup-no-downgrade-message "$(grep -c 'refusing to start' "$T/setup.log") $(grep -c 'NOT finished' "$T/setup.log")" "1 1"

# lock-dir: `up` creates the folder .env names, or Docker creates it owned by root
reset; env_file "AETULLA_LOCK_DIR=$T/locks"
unset AETULLA_LOCK_DIR
aet cmd_up >/dev/null
check lock-dir "$([[ -d "$T/locks" ]] && echo yes || echo no)" yes
reset; env_file 'AETULLA_LOCK_DIR=~/tilde-locks'
aet cmd_up >/dev/null
check lock-dir-tilde "$([[ -d "$HOME/tilde-locks" ]] && echo yes || echo no)" yes

echo "passed=$pass failed=$fail"
[[ $fail -eq 0 ]]
