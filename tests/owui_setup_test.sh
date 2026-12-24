#!/usr/bin/env bash
# Y-175: what the installer says and leaves behind for each way the Open WebUI sign-in can end. Runs the real
# setup.sh (without the container and model steps) and lib/owui.py in temp checkouts with fake dependencies.
# usage: /bin/bash tests/owui_setup_test.sh
set -u
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DRIVER="$SRC/tests/owui_setup_driver.py"
T=$(mktemp -d) || exit 1
T=$(cd "$T" && pwd) || exit 1
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/home"

cat > "$T/bin/docker" <<'STUB'
#!/usr/bin/env bash
case "$1" in
    volume|inspect) exit 1 ;;
    *) exit 0 ;;
esac
STUB
cat > "$T/bin/curl" <<'STUB'
#!/usr/bin/env bash
case "$*" in
    */collections/*) printf '{"result":{"config":{"params":{"vectors":{"size":%s}}}}}\n' "${EMBED_DIMS:-768}" ;;
    */api/v1/memories/filter*|*/api/v1/memories/*)     # a memory server with one drawer: it gives back what was written
        FAKE_MEM="${FAKE_SERVER:-$HOME/fake}.mem" python3 -I - "$*" "${!#}" <<'PY' ;;
import json, os, pathlib, sys
store, body = pathlib.Path(os.environ["FAKE_MEM"]), json.loads(sys.argv[2])
if "/filter" in sys.argv[1]:
    texts = json.loads(store.read_text()) if store.exists() and os.environ.get("FAKE_RECALL", "ok") == "ok" else []
    print(json.dumps({"items": [{"content": x} for x in reversed(texts)], "total": len(texts)}))
else:
    texts = json.loads(store.read_text()) if store.exists() else []
    store.write_text(json.dumps(texts + [body["text"]])); print(json.dumps({"id": "m1", "content": body["text"]}))
PY
esac
exit 0
STUB
printf '#!/bin/sh\nprintf "NAME\\nqwen3:8b x\\nnomic-embed-text:latest x\\n"\n' > "$T/bin/ollama"
chmod +x "$T/bin/"*
export PATH="$T/bin:$PATH" HOME="$T/home" DRIVER
unset COMPOSE_PROFILES COMPOSE_PROJECT_NAME AETULLA_CTR_PREFIX QDRANT_COLLECTION AETULLA_ADMIN_EMAIL MEM0_USER_ID \
    AETULLA_HOME AETULLA_OWUI_KEY_FILE AETULLA_OWUI_URL AETULLA_LOCK_DIR AETULLA_BACKUP_DIR OPEN_WEBUI_PORT KEY_FILE \
    FAKE_FAULT FAKE_RECALL FAKE_PASSWORD

pass=0; fail=0; RC=0; C=""; LOG=""
check() { if [[ "$2" == "$3" ]]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL $1: got [$2] want [$3]"; fi; }

checkout() { # checkout NAME -> $C
    C=$T/$1
    mkdir -p "$C/config/openwebui" || exit 1
    cp -R "$SRC/lib" "$SRC/bin" "$SRC/installer" "$SRC/.env.example" "$SRC/docker-compose.yml" "$SRC/versions.lock" "$C/" || exit 1
    python3 -I "$DRIVER" splice "$SRC/setup.sh" "$C/setup.sh" "$T/seed_write.json" || exit 1
    echo '{"auth.enable_api_keys": true}' > "$C/config/openwebui/admin.json"
    echo '{}' > "$C/config/openwebui/functions.json"
    echo '{}' > "$C/config/openwebui/models.json"
    cat > "$C/bin/aetulla" <<'STUB'
#!/usr/bin/env bash
if [[ $1 == owui ]]; then shift; exec python3 -I "$DRIVER" owui "$(cd "$(dirname "$0")/.." && pwd)" "$@"; fi
exit 0
STUB
    chmod +x "$C/bin/aetulla"
}

# run_tty NAME / run_notty NAME: setup.sh in $C against the fake server of NAME -> $RC, $LOG
run_tty() { LOG=$T/$1.log; RC=0; FAKE_SERVER="$T/$1.server" python3 -I "$DRIVER" tty "$C" > "$LOG" 2>&1 || RC=$?; }
run_notty() {
    LOG=$T/$1.log; RC=0
    ( cd "$C" && FAKE_SERVER="$T/$1.server" /bin/bash setup.sh </dev/null ) > "$LOG" 2>&1 || RC=$?
}

admin() { echo "$HOME/.aetulla/instances/$1/owui-admin"; }
key() { echo "$HOME/.aetulla/instances/$1/owui-api-key"; }
stored_email() { sed -n 1p "$(admin "$1")"; }
stored_password() { sed -n 2p "$(admin "$1")"; }
shown_email() { sed -n 's/^  email  *//p' "$LOG"; }
said() { grep -cF -- "$1" "$LOG"; }
leaks() { cat "$LOG" "$C/.env" | grep -cF -- "$1"; }     # lines of the transcript or .env that hold the password
files() { for f in "$@"; do if [[ -e $f ]]; then echo present; else echo absent; fi; done | paste -sd' ' -; }

P1='first pass-word 1!'
P2='second pass-word 2?'
SIGNIN='✓ Open WebUI sign-in'    # the heading only: setup's "not set up" warning has the same words without the mark

# --- new account at a terminal ---
checkout one; FAKE_PASSWORD=$P1 run_tty one
check new-rc "$RC" 0
check new-asked-twice "$(grep -c '^Password: ' "$LOG") $(grep -c '^Repeat it: ' "$LOG")" "1 1"
check new-complete "$(said 'Setup complete')" 1
check new-address "$(grep -c '^  address   http://localhost:3000$' "$LOG")" 1
check new-password-stored "$([[ $(stored_password aetulla) == "$P1" ]] && echo yes)" yes
check new-email-shown "$(shown_email)" "$(stored_email aetulla)"
check new-email-before-password "$(sed -n 's/^  Your sign-in email: //p' "$LOG")" "$(stored_email aetulla)"
check new-email-random "$(stored_email aetulla | grep -cE '^admin@aetulla-[0-9a-f]{16}\.local$')" 1
check new-note "$(said 'the one you just chose')" 1
check new-heading "$(said "$SIGNIN")" 1
check new-no-leak "$(leaks "$P1")" 0
first_env=$C/.env
first=$(cat "$(admin aetulla)" "$(key aetulla)" "$first_env" | cksum)
first_credentials=$(cat "$(admin aetulla)" "$(key aetulla)" | cksum)
C1=$C

# --- second project on the same machine, custom port ---
checkout two; COMPOSE_PROJECT_NAME=second OPEN_WEBUI_PORT=4321 FAKE_PASSWORD=$P2 run_tty two
check second-rc "$RC" 0
check second-complete "$(said 'Setup complete. ')$(said 'Setup complete.')" "01"
check second-address "$(grep -c '^  address   http://localhost:4321$' "$LOG") $(said 'localhost:3000')" "1 0"
check second-client-port "$(grep -cF '"base": "http://127.0.0.1:4321"' "$T/two.server")" 1
check second-email-shown "$(shown_email)" "$(stored_email second)"
check second-email-differs "$([[ $(stored_email second) != "$(stored_email aetulla)" ]] && echo yes)" yes
check second-key-differs "$([[ -s $(key second) && $(cat "$(key second)") != "$(cat "$(key aetulla)")" ]] && echo yes)" yes
check second-no-leak "$(leaks "$P2")" 0
check second-first-untouched "$(cat "$(admin aetulla)" "$(key aetulla)" "$first_env" | cksum)" "$first"

# --- rerun of an existing account ---
C=$C1; FAKE_PASSWORD=$P2 run_tty one
check rerun-rc "$RC" 0
check rerun-not-asked "$(said 'Password: ')" 0
check rerun-complete "$(said 'Setup complete')" 1
check rerun-note "$(said 'the one this account already has')" 1
check rerun-email "$(shown_email)" "$(stored_email aetulla)"
check rerun-no-leak "$(leaks "$P1")" 0
check rerun-files-unchanged "$(cat "$(admin aetulla)" "$(key aetulla)" | cksum)" "$first_credentials"

# --- redirected input ---
checkout three; COMPOSE_PROJECT_NAME=third run_notty three
random=$(stored_password third)
check notty-rc "$RC" 0
check notty-not-asked "$(said 'Password: ')" 0
check notty-random "$([[ ${#random} -ge 43 ]] && echo yes)" yes
check notty-note "$(said 'a random one')" 1
check notty-email "$(shown_email)" "$(stored_email third)"
check notty-complete "$(said 'Setup complete')" 1
check notty-no-leak "$(leaks "$random")" 0

# --- the server has users, this install has no sign-in file ---
checkout lost; cp "$T/one.server" "$T/lost.server"; COMPOSE_PROJECT_NAME=lost run_notty lost
check missing-rc "$RC" 0
check missing-told "$(said 'sign-in is not set up')" 1
check missing-no-success "$(said 'Setup complete') $(said "$SIGNIN")" "0 0"
check missing-no-files "$(files "$(admin lost)" "$(key lost)")" "absent absent"

# --- rejected signup ---
checkout rejected; COMPOSE_PROJECT_NAME=rejected FAKE_FAULT=signup FAKE_PASSWORD=$P2 run_tty rejected
check rejected-rc "$RC" 1
check rejected-told "$(said 'admin/API key setup failed')" 1
check rejected-no-success "$(said 'Setup complete') $(said "$SIGNIN")" "0 0"
check rejected-no-files "$(files "$(admin rejected)" "$(admin rejected).pending" "$(key rejected)")" "absent absent absent"
check rejected-no-leak "$(leaks "$P2")" 0

# --- failed apply ---
checkout noapply; COMPOSE_PROJECT_NAME=noapply FAKE_FAULT=apply FAKE_PASSWORD=$P2 run_tty noapply
check apply-rc "$RC" 1
check apply-told "$(said 'applying config/openwebui/ failed')" 1
check apply-no-success "$(said 'Setup complete')" 0
check apply-no-leak "$(leaks "$P2")" 0

# --- failed recall ---
checkout norecall; COMPOSE_PROJECT_NAME=norecall FAKE_RECALL=fail FAKE_PASSWORD=$P2 run_tty norecall
check recall-rc "$RC" 1
check recall-told "$(said 'End-to-end recall check failed')" 1
check recall-no-success "$(said 'Setup complete')" 0
check recall-no-leak "$(leaks "$P2")" 0

check end-first-untouched "$(cat "$(admin aetulla)" "$(key aetulla)" | cksum)" "$first_credentials"

# --- both probes look up the same key file ---
checkout Aetulla.Test
chat_lookup() { ( set +u; export AET_ROOT="$C"; set -o pipefail; source "$C/lib/aetulla.sh"; chat_key_file ) 2>&1 | tail -n1; }
egress_lookup() { # the real assignment line of bin/egress-check.sh
    ( ROOT=$C; die() { echo "DIE $*"; exit 2; }
      eval "$(grep '^KEY_FILE=' "$C/bin/egress-check.sh")"; echo "${KEY_FILE:-}" ) 2>&1 | tail -n1
}
both() { check "$1-chat" "$(chat_lookup)" "$2"; check "$1-egress" "$(egress_lookup)" "$2"; }

export HOME="$T/probe-home"
export AETULLA_OWUI_URL=http://127.0.0.1:9
S=$HOME/.aetulla
mkdir -p "$S/instances/aetullatest"
echo sk-shared > "$S/owui-api-key"      # nothing answers at this address, so the key cannot be verified and is not used
both unverified-legacy "$S/instances/aetullatest/owui-api-key"
echo legacy > "$S/instances/aetullatest/owui-legacy"
both verified-legacy "$S/owui-api-key"
COMPOSE_PROJECT_NAME=other both project-override "$S/instances/other/owui-api-key"
AETULLA_OWUI_KEY_FILE="$T/my-key" both key-override "$T/my-key"
AETULLA_HOME="$T/custom" both home-override "$T/custom/owui-api-key"

echo "passed=$pass failed=$fail"
[[ $fail -eq 0 ]]
