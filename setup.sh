#!/usr/bin/env bash
# One-shot installer: ≤2 questions -> .env -> models -> stack up -> seed ->
# verify -> smoke test -> green/red summary.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
ok()   { echo -e "${GREEN}✓${NC} $1"; }
fail() { echo -e "${RED}✗${NC} $1"; }
warn() { echo -e "${YELLOW}!${NC} $1"; }

STATUS_OK=1

require_cmd() {
    command -v "$1" >/dev/null 2>&1 || { fail "$1 not found on PATH"; exit 1; }
}
require_cmd docker
require_cmd ollama
require_cmd python3

# How long to wait for Open WebUI (see wait_for_openwebui). Checked before anything is changed.
OWUI_WAIT_SECONDS="${AETULLA_SETUP_WAIT_SECONDS:-2700}"
case "$OWUI_WAIT_SECONDS" in
    ''|*[!0-9]*) fail "AETULLA_SETUP_WAIT_SECONDS must be a whole number of seconds"; exit 1 ;;
esac
OWUI_WAIT_SECONDS=$((10#$OWUI_WAIT_SECONDS))

# A first start can be slow (a model download when HF_HUB_OFFLINE=0, a slow disk), and Docker calls the container
# "unhealthy" long before it ends. So health alone never ends this wait: only a container that exited or restarted does.
# Returns 0 healthy, 1 broken, 2 still starting when the time is up.
wait_for_openwebui() { # wait_for_openwebui CONTAINER MAX_SECONDS
    local ctr=$1 max=$2 start=$SECONDS next=30 first="" misses=0 noted=0 info state restarts health elapsed
    while :; do
        elapsed=$((SECONDS - start))
        if info=$(docker inspect --format '{{.State.Status}} {{.RestartCount}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$ctr" 2>/dev/null); then
            misses=0
            read -r state restarts health <<<"$info"
            [[ "$state" == running && "$health" == healthy ]] && return 0
            [[ -n "$first" ]] || first=$restarts
            if [[ "$state" == exited || "$state" == dead ]]; then fail "open-webui stopped (state: ${state})"; return 1; fi
            if (( restarts > first )); then fail "open-webui restarted while starting (restart count: ${restarts})"; return 1; fi
        else
            health=unknown
            misses=$((misses + 1))
            if (( misses >= 12 )); then fail "cannot inspect ${ctr}: is Docker still running?"; return 1; fi
        fi
        (( elapsed < max )) || return 2
        if (( elapsed >= next )); then
            if (( ! noted )); then
                echo "  The first start of Open WebUI can take a few minutes. This is normal."
                noted=1
            fi
            echo "  still waiting: $((elapsed / 60))m $((elapsed % 60))s, health: ${health}"
            next=$((elapsed + 30))
        fi
        sleep 5
    done
}

# Default for the timezone question: the host's own zone, UTC when it cannot be read.
detect_tz() {
    local tz="" link
    if [[ $(uname -s) == Darwin ]]; then
        link=$(readlink /etc/localtime 2>/dev/null || true)
        if [[ $link == *zoneinfo/* ]]; then tz=${link#*zoneinfo/}; fi
    else
        tz=$(head -n1 /etc/timezone 2>/dev/null || true)
        if [[ -z $tz ]]; then tz=$(timedatectl show -p Timezone --value 2>/dev/null || true); fi
    fi
    echo "${tz:-UTC}"
}

# Answers and stored values are checked BEFORE .env is written: .env is later `source`d, where a space aborts
# setup and $(...) runs.
valid_user_id() { local LC_ALL=C; [[ $1 =~ ^[a-z0-9][a-z0-9_-]{0,31}$ ]]; }   # a new answer
# Already stored by an earlier install: capitals and dots work, and renaming would hide the stored memories.
safe_stored_name() { local LC_ALL=C; [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; }
valid_tz() {
    local LC_ALL=C zones=/usr/share/zoneinfo
    [[ $1 == UTC ]] && return 0
    [[ $1 =~ ^[A-Za-z][A-Za-z0-9_+/-]*$ && -f $zones/$1 && $(head -c4 "$zones/$1") == TZif ]] || return 1
    # macOS ignores case in file names, the containers do not: the spelling must match exactly.
    [[ -n $(cd -P "$zones" && find . -path "./$1") ]]
}

# Instance settings (AET_SET_* below) get one rule per key, checked BEFORE .env is written. Nothing is escaped: a value that
# does not match is refused, because .env is later `source`d (a space aborts setup, $(...) runs). Each rule is a plain
# character class, so it behaves the same in bash 3.2 and on BSD tools.
valid_port() { local LC_ALL=C; [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && (( 10#$1 <= 65535 )); }
valid_model() { local LC_ALL=C; [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9._:/-]*$ ]]; }             # ollama name: qwen3:8b, hf.co/org/m:Q4
valid_dims() { local LC_ALL=C; [[ $1 =~ ^[1-9][0-9]{0,4}$ ]]; }
valid_project() { local LC_ALL=C; [[ $1 =~ ^[a-z0-9][a-z0-9_-]*$ ]]; }                   # compose project name rules
valid_prefix() { local LC_ALL=C; [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]]; }             # container-name characters
valid_email() { local LC_ALL=C; [[ $1 =~ ^[A-Za-z0-9._+-]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ ]]; }
valid_path() { local LC_ALL=C; [[ $1 =~ ^[A-Za-z0-9_./+@][A-Za-z0-9._/+@-]*$ ]]; }       # no space, quote, $, ;, `, ...
valid_token() { local LC_ALL=C; [[ $1 =~ ^[A-Za-z0-9._~-]{1,255}$ ]]; }                  # API keys (setup generates 64 hex; 255 = the regex repeat limit of bash 3.2 and macOS)
valid_profiles() { local LC_ALL=C; [[ $1 =~ ^[A-Za-z0-9*][A-Za-z0-9_.*-]*(,[A-Za-z0-9*][A-Za-z0-9_.*-]*)*$ ]]; }
# Free text, written to .env in double quotes: refuse what is special inside them.
valid_rules() { case $1 in *[\"\$\`\\]*|*$'\n'*|*$'\r'*) return 1 ;; esac; }
setting_ok() { # setting_ok KEY VALUE
    case $1 in
        COMPOSE_PROJECT_NAME) valid_project "$2" ;;
        AETULLA_CTR_PREFIX) valid_prefix "$2" ;;
        QDRANT_COLLECTION) safe_stored_name "$2" ;;
        OPEN_WEBUI_PORT|N8N_PORT|MEM0_PORT|QDRANT_HTTP_PORT|QDRANT_GRPC_PORT|LITELLM_PORT) valid_port "$2" ;;
        QDRANT_API_KEY|QDRANT_READ_ONLY_API_KEY) valid_token "$2" ;;
        LLM_MODEL|KEEPALIVE_MODEL|EMBED_MODEL) valid_model "$2" ;;
        EMBED_DIMS) valid_dims "$2" ;;
        AETULLA_LOCK_DIR|AETULLA_BACKUP_DIR) valid_path "$2" ;;
        AETULLA_ADMIN_EMAIL) valid_email "$2" ;;
        COMPOSE_PROFILES) valid_profiles "$2" ;;
        MEM0_EXTRACTION_RULES) valid_rules "$2" ;;
        *) return 1 ;;
    esac
}
SETTING_KEYS="COMPOSE_PROJECT_NAME AETULLA_CTR_PREFIX QDRANT_COLLECTION OPEN_WEBUI_PORT N8N_PORT MEM0_PORT QDRANT_HTTP_PORT
    QDRANT_GRPC_PORT QDRANT_API_KEY QDRANT_READ_ONLY_API_KEY LITELLM_PORT LLM_MODEL KEEPALIVE_MODEL AETULLA_LOCK_DIR
    AETULLA_BACKUP_DIR AETULLA_ADMIN_EMAIL EMBED_MODEL EMBED_DIMS MEM0_EXTRACTION_RULES"
# Which keys the caller set, recorded before setup assigns any of them itself: the error message names the real source.
FROM_ENV=" "
for k in $SETTING_KEYS COMPOSE_PROFILES; do
    if [[ -n "${!k:-}" ]]; then FROM_ENV="$FROM_ENV$k "; fi
done
# check_settings [early]: the value setup would use (environment first, else the stored .env line) must pass its rule.
# Nothing is written here. API keys are never printed. A stored collection is handled by the Y-131 code (it is replaced).
# In the late pass a key setup filled in itself (stored value or derived default) is named as such, not as the environment.
check_settings() {
    local k v src bad=0
    for k in $SETTING_KEYS COMPOSE_PROFILES; do
        if [[ $FROM_ENV == *" $k "* ]]; then v=${!k}; src="the environment"
        else
            v=$(env_get .env "$k"); src=".env"
            if [[ -n "${!k:-}" && ${!k} != "$v" ]]; then v=${!k}; src="setup's derived value"; fi
        fi
        [[ -n $v ]] || continue
        [[ $1 == early && $k == QDRANT_COLLECTION && $src == .env ]] && continue
        setting_ok "$k" "$v" && continue
        bad=1
        case $k in
            *_KEY) fail "$k (from $src) may hold only letters, digits, '.', '_', '~' and '-' (up to 255)." ;;
            *) fail "$k (from $src) is not valid: $(printf '%q' "$v")" ;;
        esac
    done
    if (( bad )); then
        echo "  Nothing was changed. Fix the value, or remove that line from .env, then run ./setup.sh again."
        exit 1
    fi
}

echo "=== Aetulla setup ==="
echo ""

# Identity of this instance. A re-run keeps what the existing .env had (changing it would hide the stored memories);
# a first install takes "admin" (or the name in AETULLA_ADMIN_EMAIL) as memory namespace, and gets its own project name.
# shellcheck disable=SC1091
source lib/profiles.sh
# the folder name, normalised the way compose does it (lowercase, only a-z 0-9 _ -, no leading - or _): "Aetulla.Test" -> aetullatest
legacy_project=$(basename "$PWD" | tr '[:upper:]' '[:lower:]' | LC_ALL=C tr -cd 'a-z0-9_-' | sed 's/^[-_]*//')
[[ -n $legacy_project ]] || legacy_project=aetulla
if [[ -f .env ]] || docker volume inspect "${legacy_project}_open-webui_data" >/dev/null 2>&1; then
    FIRST_INSTALL=0
else
    FIRST_INSTALL=1
fi
# The generated sign-in email is random, so it never names the memory namespace.
derived_id=${AETULLA_ADMIN_EMAIL:-admin}
derived_id=$(printf '%s' "${derived_id%%@*}" | LC_ALL=C tr '[:upper:]' '[:lower:]' | LC_ALL=C tr -cd 'a-z0-9_-')
valid_user_id "$derived_id" || derived_id=default_user

if [[ -n "${QDRANT_COLLECTION:-}" ]] && ! safe_stored_name "$QDRANT_COLLECTION"; then
    fail "QDRANT_COLLECTION in the environment may hold only letters, digits, '.', '_' and '-'. Nothing was changed."
    exit 1
fi
stored_id=$(env_get .env MEM0_USER_ID)
stored_collection=$(env_get .env QDRANT_COLLECTION)
BAD_ID=0; BAD_COLLECTION=0
if [[ -n "$stored_id" ]] && ! safe_stored_name "$stored_id"; then BAD_ID=1; fi
if [[ -n "$stored_collection" ]] && ! safe_stored_name "$stored_collection"; then BAD_COLLECTION=1; fi

check_settings early     # a bad value is refused before any question is asked
python3 -I lib/keys.py --check .env || exit 1

# The default shown in [brackets] is exactly what Enter writes.
if [[ $BAD_ID == 1 ]]; then DEFAULT_ID=$derived_id
elif [[ -n "$stored_id" ]]; then DEFAULT_ID=$stored_id
elif [[ $FIRST_INSTALL == 1 ]]; then DEFAULT_ID=$derived_id
else DEFAULT_ID=default_user
fi
DEFAULT_TZ=$(detect_tz)
if ! valid_tz "$DEFAULT_TZ"; then
    warn "The detected timezone is not in /usr/share/zoneinfo: the default is UTC."
    DEFAULT_TZ=UTC
fi

if [[ $BAD_ID == 1 ]]; then warn "MEM0_USER_ID in .env is not a usable name and will not be reused. Memories stored under it are not moved."; fi
if [[ $BAD_COLLECTION == 1 ]]; then warn "QDRANT_COLLECTION in .env is not a usable name and will not be reused."; fi

# ask PROMPT DEFAULT -> $answer. Ctrl-D ends setup before anything is written.
ask() { read -r -p "$1 [$2]: " answer || { echo ""; fail "No answer. Nothing was changed."; exit 1; }; }

# No controlling terminal (e.g. piped/CI/unattended run): skip prompts and
# take every default rather than let `read` hit EOF, which under `set -e`
# would kill the script before printing anything useful.
if [[ -t 0 ]]; then
    echo "Later, setup asks you to choose a password for Open WebUI (only if it has no account yet)."
    # ── Question 1/2: user id ───────────────────────────────────────────
    while :; do
        ask "Memory namespace / username" "$DEFAULT_ID"
        if [[ -z "$answer" || "$answer" == "$DEFAULT_ID" ]]; then MEM0_USER_ID=$DEFAULT_ID; break; fi
        MEM0_USER_ID=$(printf '%s' "$answer" | LC_ALL=C tr '[:upper:]' '[:lower:]')
        if valid_user_id "$MEM0_USER_ID"; then
            [[ "$MEM0_USER_ID" == "$answer" ]] || warn "Using lowercase: ${MEM0_USER_ID}"
            break
        fi
        fail "Use 1 to 32 characters: a-z, 0-9, '_' or '-', starting with a letter or digit. No spaces."
    done

    # ── Question 2/2: timezone ──────────────────────────────────────────
    while :; do
        ask "Timezone" "$DEFAULT_TZ"
        TZ_VALUE="${answer:-$DEFAULT_TZ}"
        valid_tz "$TZ_VALUE" && break
        fail "Unknown timezone. Type UTC or a name like Europe/Lisbon (capitals matter)."
    done
else
    if [[ $BAD_ID == 1 || $BAD_COLLECTION == 1 ]]; then
        fail "Fix or remove those lines in .env, or run ./setup.sh in a terminal. Nothing was changed."
        exit 1
    fi
    warn "No interactive terminal detected — using defaults for all prompts."
    MEM0_USER_ID=$DEFAULT_ID
    TZ_VALUE=$DEFAULT_TZ
fi

if [[ $FIRST_INSTALL == 1 ]]; then
    COMPOSE_PROJECT_NAME="${COMPOSE_PROJECT_NAME:-aetulla}"
    AETULLA_CTR_PREFIX="${AETULLA_CTR_PREFIX-${COMPOSE_PROJECT_NAME}-}"
    QDRANT_COLLECTION="${QDRANT_COLLECTION:-openmemory_${MEM0_USER_ID}}"
else
    COMPOSE_PROJECT_NAME="${COMPOSE_PROJECT_NAME:-$(env_get .env COMPOSE_PROJECT_NAME)}"   # a hand-quoted "x" is x
    AETULLA_CTR_PREFIX="${AETULLA_CTR_PREFIX-$(env_get .env AETULLA_CTR_PREFIX)}"
    # derived from the name: recomputed when either stored value was unusable
    if [[ $BAD_ID == 1 || $BAD_COLLECTION == 1 ]]; then stored_collection="openmemory_${MEM0_USER_ID}"; fi
    QDRANT_COLLECTION="${QDRANT_COLLECTION:-$stored_collection}"
fi
# n8n is optional (lib/profiles.sh). Decided BEFORE .env is rewritten; other profiles (voice) are carried over.
project="${COMPOSE_PROJECT_NAME:-$legacy_project}"
profiles=$(profile_join "$(env_get .env COMPOSE_PROFILES)" "${COMPOSE_PROFILES:-}")
N8N_ON=0
if n8n_in_profiles .env; then
    N8N_ON=1
elif ! n8n_decided .env && n8n_data_exists "$project"; then
    N8N_ON=1
    profiles=$(profile_join "$profiles" n8n)
    warn "n8n stays enabled: found its data (volume ${project}_n8n_data). No owner account yet? Create it as soon as setup ends."
fi
export AET_SET_AETULLA_N8N_DECIDED=1
if [[ -n "$profiles" ]]; then export AET_SET_COMPOSE_PROFILES="$profiles"; fi

# Written into .env when set (process environment): lets a second instance run beside another one.
# Resolved values (project name, prefix, collection) and the profile list are checked here too, still before .env is written.
if [[ -n "$profiles" ]] && ! valid_profiles "$profiles"; then
    fail "COMPOSE_PROFILES is not valid: $(printf '%q' "$profiles"). Nothing was changed."
    exit 1
fi
check_settings late
for k in $SETTING_KEYS; do
    v="${!k:-$(env_get .env "$k")}"
    [[ -n "$v" ]] || continue
    [[ $k != MEM0_EXTRACTION_RULES ]] || v="\"$v\""     # a sentence: .env is sourced
    export "AET_SET_$k=$v"
done

echo ""
echo "=== [1/6] Detecting Ollama host URL ==="
OLLAMA_BASE_URL=$(bash installer/detect_ollama_host.sh)
ok "OLLAMA_BASE_URL=${OLLAMA_BASE_URL}"

echo ""
echo "=== [2/6] Writing .env ==="
# n8n encrypts saved credentials with this key and keeps it in its volume, so a re-run must reuse it.
# Read it BEFORE .env.example replaces .env.
N8N_KEY=$(env_raw .env N8N_ENCRYPTION_KEY)
# .env and its copies hold that key and other secrets: owner-only, set BEFORE anything is written to them.
if [[ -f .env ]]; then
    chmod 600 .env
    bak=".env.bak.$(date +%s)"
    warn ".env already exists, backing up to $bak"
    cp .env "$bak"          # a new copy takes the source's mode
fi
chmod 600 .env.bak.* 2>/dev/null || true    # copies left by earlier runs
touch .env && chmod 600 .env
cp .env.example .env                        # cp onto an existing file keeps its mode
if [[ -n "$N8N_KEY" ]]; then
    ok "kept existing N8N_ENCRYPTION_KEY"
else
    N8N_KEY=$(openssl rand -hex 32)
    ok "generated new N8N_ENCRYPTION_KEY"
fi
# Values are passed via the environment, never string-interpolated into the
# Python source, and matched by plain prefix (no regex, no sed delimiter) —
# a username/timezone containing '#', '/', or any other sed/regex
# metacharacter can't corrupt the substitution or break the script.
OLLAMA_BASE_URL="$OLLAMA_BASE_URL" MEM0_USER_ID="$MEM0_USER_ID" TZ_VALUE="$TZ_VALUE" N8N_KEY="$N8N_KEY" python3 <<'PYEOF'
import os

replacements = {
    "OLLAMA_BASE_URL": os.environ["OLLAMA_BASE_URL"],
    "MEM0_USER_ID": os.environ["MEM0_USER_ID"],
    "TZ": os.environ["TZ_VALUE"],
    "N8N_ENCRYPTION_KEY": os.environ["N8N_KEY"],
}

with open(".env") as f:
    lines = f.readlines()

out = []
for line in lines:
    stripped = line.rstrip("\n")
    matched = False
    for key, value in replacements.items():
        if stripped.startswith(f"{key}="):
            out.append(f"{key}={value}\n")
            matched = True
            break
    if not matched:
        out.append(line)

# instance settings: replace the key if the template has it, else append it
for name, value in os.environ.items():
    if not name.startswith("AET_SET_"):
        continue
    key = name[len("AET_SET_"):]
    line = f"{key}={value}\n"
    hits = [i for i, l in enumerate(out) if l.startswith(f"{key}=")]
    if hits:
        out[hits[0]] = line
    else:
        out.append(line)

with open(".env", "w") as f:
    f.writelines(out)
PYEOF
ok ".env written"
# Local API keys (Qdrant): kept from a previous .env (above), generated when missing. Names only are printed.
ok "$(python3 -I lib/keys.py .env)"

# Load the resolved .env values into this shell so every later reference to
# ${QDRANT_COLLECTION:-...}/${EMBED_MODEL:-...}/etc. reflects what's actually
# configured instead of always silently falling back to the hardcoded
# default (which is exactly what was happening before — none of these were
# ever sourced from .env, so a customized .env had no effect on this script).
set -a
# shellcheck disable=SC1091
source .env
set +a

echo ""
echo "=== [3/6] Pulling models ==="
bash installer/pull_models.sh

echo ""
echo "=== [4/6] Bringing stack up ==="
# The same start path as `bin/aetulla up`: the installed versions, and a stop instead of a downgrade.
bin/aetulla up --setup || { fail "The stack did not start. Setup is NOT finished: see the message above."; exit 1; }
CTR="${AETULLA_CTR_PREFIX:-}"
echo "Waiting for open-webui health check (up to $((OWUI_WAIT_SECONDS / 60)) minutes)..."
rc=0
wait_for_openwebui "${CTR}open-webui" "$OWUI_WAIT_SECONDS" || rc=$?
case $rc in
    0) ok "open-webui healthy" ;;
    2)  fail "open-webui is still starting after $((OWUI_WAIT_SECONDS / 60)) minutes. Setup is NOT finished."
        echo "  It was left running. Watch it with: docker logs -f ${CTR}open-webui"
        echo "  When 'docker ps' shows it as healthy, run ./setup.sh again: that finishes the setup."
        exit 1 ;;
    *)  echo "  Last 20 log lines of ${CTR}open-webui:"
        docker logs --tail 20 "${CTR}open-webui" 2>&1 || true
        fail "Setup is NOT finished. Fix the cause above, then run ./setup.sh again."
        exit 1 ;;
esac

echo ""
echo "=== [5/6] Seeding OpenMemory user + Open WebUI model/function ==="
# mem0 has no compose-level healthcheck (only open-webui does) — on a
# container recreate it can still be booting Uvicorn right after
# `docker compose up -d` returns. Wait for it to accept connections before
# writing, or the seed write races a connection reset.
echo "Waiting for mem0 to accept connections..."
MEM0_READY=0
for i in $(seq 1 30); do
    if curl -f -sS --max-time 2 "http://localhost:${MEM0_PORT:-8765}/docs" >/dev/null 2>&1; then
        MEM0_READY=1
        break
    fi
    echo "Attempt $i/30: mem0 not ready yet" >&2
    sleep 2
done

if [[ "$MEM0_READY" -eq 0 ]]; then
    fail "mem0 readiness timeout after 30 attempts on port ${MEM0_PORT:-8765}. Setup continues without the memory check; run ./setup.sh again later."
    STATUS_OK=0
else
    ok "mem0 is ready on port ${MEM0_PORT:-8765}"
fi

# mem0_filter MARKER [SEARCH_QUERY]: page 1 of this user's memories. Prints "<total> yes|no" (is MARKER in an
# item's content). Fails on an HTTP or connection error and on a malformed answer.
mem0_filter() {
    local payload response
    payload=$(MEM0_USER_ID="$MEM0_USER_ID" QUERY="${2:-}" python3 -c '
import json, os
body = {"user_id": os.environ["MEM0_USER_ID"], "page": 1, "size": 5}
if os.environ["QUERY"]:
    body["search_query"] = os.environ["QUERY"]
print(json.dumps(body))
') || return 1
    response=$(curl -f -sS --max-time 5 -X POST "http://localhost:${MEM0_PORT:-8765}/api/v1/memories/filter" \
        -H "Content-Type: application/json" \
        -d "$payload") || return 1
    printf '%s' "$response" | python3 -I -c '
import json, sys
try:
    data = json.load(sys.stdin)
    items, total = data["items"], data["total"]
except (ValueError, KeyError, TypeError):
    sys.exit(1)
if "error" in data or not isinstance(items, list) or type(total) is not int or total < 0:
    sys.exit(1)
found = any(isinstance(i, dict) and isinstance(i.get("content"), str) and sys.argv[1] in i["content"] for i in items)
print(total, "yes" if found else "no")
' "$1"
}

# One inferred write as a smoke test, read back in step 6. mem0 itself creates the user MEM0_USER_ID when it starts.
MARKER=$(python3 -c 'import secrets; print(secrets.token_hex(8))')
SEED_TEXT="I own a test notebook that is named AetullaTest${MARKER}."
# JSON built via python3's json.dumps, not manual string interpolation —
# a username containing '"', '\', or other JSON-significant characters
# can't corrupt the request body.
SEED_PAYLOAD=$(MEM0_USER_ID="$MEM0_USER_ID" SEED_TEXT="$SEED_TEXT" python3 -c '
import json, os
print(json.dumps({"user_id": os.environ["MEM0_USER_ID"], "text": os.environ["SEED_TEXT"], "infer": True}))
')
SEED_ACCEPTED=0
if (( ! MEM0_READY )); then
    warn "memory check skipped: mem0 is not ready"
elif ! baseline=$(mem0_filter "$MARKER"); then
    fail "OpenMemory memory check failed: no valid baseline from /api/v1/memories/filter, nothing was written"
    STATUS_OK=0
else
    baseline_total=${baseline%% *}
    SEED_RESPONSE="$(mktemp "${TMPDIR:-/tmp}/aetulla-seed.XXXXXX")" || {
        fail "OpenMemory seed write aborted: could not create a private response file"
        exit 1
    }
    trap 'rm -f -- "$SEED_RESPONSE"' EXIT

    seed_rc=0
    curl -f -sS --max-time 90 -X POST "http://localhost:${MEM0_PORT:-8765}/api/v1/memories/" \
        -H "Content-Type: application/json" \
        -d "$SEED_PAYLOAD" > "$SEED_RESPONSE" || seed_rc=$?
    if [[ "$seed_rc" -eq 0 ]]; then
        verdict=$(python3 -I -c '
import json, sys
try:
    data = json.load(sys.stdin)
except ValueError:
    print("malformed")
    sys.exit()
if data is None:
    print("null")
elif not isinstance(data, dict):
    print("unexpected")
elif "error" in data:
    print("error")
elif isinstance(data.get("id"), str) and data["id"] and isinstance(data.get("content"), str):
    print("ok")
elif isinstance(data.get("results"), list):
    print("ok" if data["results"] else "empty")
else:
    print("unexpected")
' < "$SEED_RESPONSE")
        case "$verdict" in
            ok) SEED_ACCEPTED=1 ;;
            null) fail "OpenMemory seed write: no ADD returned, possibly empty extraction or deduplication" ;;
            empty) fail "OpenMemory seed write: mem0 returned an empty results list, nothing was added" ;;
            error) fail "OpenMemory seed write: mem0 returned an error object" ;;
            malformed) fail "OpenMemory seed write: the response is not valid JSON" ;;
            *) fail "OpenMemory seed write: unexpected response body" ;;
        esac
        [[ $SEED_ACCEPTED -eq 1 ]] || STATUS_OK=0
    else
        STATUS_OK=0
        case "$seed_rc" in
            22) fail "OpenMemory seed write rejected by mem0 (HTTP error)" ;;
            28) fail "OpenMemory seed write timed out after 90 seconds" ;;
            7)  fail "OpenMemory seed write failed: could not connect to mem0" ;;
            *)  fail "OpenMemory seed write failed (curl exit $seed_rc)" ;;
        esac
    fi
fi

# Run the seed script inside the open-webui container itself rather than
# against the named volume's host path. On Docker Desktop (Mac/Windows/WSL2 —
# this Kit's primary target), volume data lives inside Docker Desktop's own
# VM and is not reachable at the `docker inspect`-reported path from the
# host; docker cp + docker exec works identically on every backend.
docker cp installer/seed_openwebui.py "${CTR}open-webui":/tmp/seed_openwebui.py
docker cp installer/fixtures/. "${CTR}open-webui":/tmp/fixtures   # "/.": a second run replaces the files instead of nesting a folder
# Pass the resolved config through as the seeded Filter's Valve overrides
# (see seed_openwebui.py) — without this, the wizard's namespace question
# and any .env customization of QDRANT_COLLECTION/EMBED_MODEL would have no
# effect on the actual chat-time recall/store path, only on this script's
# own self-test below.
if docker exec "${CTR}open-webui" python3 /tmp/seed_openwebui.py \
    --db /app/backend/data/webui.db \
    --llm-model "${LLM_MODEL:-qwen3:8b}" \
    --mem0-user-id "${MEM0_USER_ID}" \
    --qdrant-collection "${QDRANT_COLLECTION:-openmemory_default}" \
    --embed-model "${EMBED_MODEL:-nomic-embed-text}" \
    --ollama-url "${OLLAMA_BASE_URL}"; then
    ok "Open WebUI model + Mem0 filter function seeded (active)"
else
    fail "Open WebUI seeding failed"
    STATUS_OK=0
fi

# Admin account, restricted API key and settings as code: no clicks in the web UI. Existing files are never
# overwritten. rc 3 = the sign-in could not be completed; bootstrap says why and how to finish.
owui_rc=0
bin/aetulla owui bootstrap || owui_rc=$?
if [[ $owui_rc -eq 0 ]]; then
    if bin/aetulla owui apply; then ok "Open WebUI settings applied from config/openwebui/"
    else fail "applying config/openwebui/ failed"; STATUS_OK=0; fi
elif [[ $owui_rc -eq 3 ]]; then
    warn "settings not applied: follow the message above, then run: bin/aetulla owui apply"
else
    fail "admin/API key setup failed"; STATUS_OK=0
fi

echo ""
echo "=== [6/6] Verifying ${EMBED_DIMS:-768}-dim collection + end-to-end recall ==="
COLLECTION="${QDRANT_COLLECTION:-openmemory_default}"
QD_NL=$'\n'
# Retry for a short time: Qdrant may still be starting. A good answer or a 4xx is final.
for attempt in 1 2 3; do
    (( attempt == 1 )) || sleep 2
    QD_RC=0
    QD_REPLY=$(curl -f -s --max-time 10 -w '\n%{http_code}' -K <(printf 'header = "api-key: %s"\n' "${QDRANT_READ_ONLY_API_KEY:-}") "http://localhost:${QDRANT_HTTP_PORT:-6333}/collections/${COLLECTION}") || QD_RC=$?
    QD_HTTP=${QD_REPLY##*$QD_NL}      # the last line is the HTTP status
    if [[ $QD_RC -eq 0 || ( $QD_RC -eq 22 && $QD_HTTP == 4?? ) ]]; then break; fi
done
QD_BODY=${QD_REPLY%$QD_NL[0-9][0-9][0-9]}
DIMS=$(printf '%s' "$QD_BODY" | python3 -I -c "import json,sys; print(json.load(sys.stdin)['result']['config']['params']['vectors']['size'])" 2>/dev/null || echo "ERR")
if [[ "$DIMS" == "${EMBED_DIMS:-768}" ]]; then
    ok "Qdrant collection '${COLLECTION}' at ${DIMS} dims"
elif [[ $QD_RC -eq 22 && ( $QD_HTTP == 401 || $QD_HTTP == 403 ) ]]; then
    fail "Qdrant refused the API key (HTTP ${QD_HTTP}). The memory collection was not checked."
    echo "  QDRANT_READ_ONLY_API_KEY in .env must be the key Qdrant was started with. Run: bin/aetulla up"
    STATUS_OK=0
elif [[ $QD_RC -eq 22 && $QD_HTTP == 404 ]]; then
    fail "Qdrant collection '${COLLECTION}' does not exist yet."
    echo "  mem0 creates it when it starts. Run: docker compose restart mem0, then ./setup.sh again."
    STATUS_OK=0
elif [[ $QD_RC -eq 22 ]]; then
    fail "Qdrant gave an unusable answer (HTTP ${QD_HTTP}). The memory collection was not checked."
    echo "  Do not delete anything. See: docker compose logs mem0_store"
    STATUS_OK=0
elif [[ $QD_RC -ne 0 && $QD_RC -ne 22 ]]; then
    fail "Qdrant did not answer on port ${QDRANT_HTTP_PORT:-6333} (curl exit ${QD_RC}). The memory collection was not checked."
    echo "  Do not delete anything. See: docker compose logs mem0_store. Then run ./setup.sh again."
    STATUS_OK=0
elif [[ ! "$DIMS" =~ ^[0-9]+$ ]]; then
    fail "Qdrant collection '${COLLECTION}' could not be read. The memory collection was not checked."
    echo "  Do not delete anything. See: docker compose logs mem0_store"
    STATUS_OK=0
else
    fail "Qdrant collection dims mismatch (got '${DIMS}', expected ${EMBED_DIMS:-768})"
    echo "  Read step 2 of the First-run checklist in README.md before you change anything."
    STATUS_OK=0
fi

# Proof that the write from step 5 landed: the count grew, or this run's marker is in a memory's text.
# A rejected write is never checked: unrelated growth must not turn it into a pass.
if (( SEED_ACCEPTED )); then
    recall=""
    for attempt in 1 2 3; do
        (( attempt == 1 )) || sleep 2
        page=$(mem0_filter "$MARKER") || continue
        total=${page%% *}
        if (( total > baseline_total )); then recall="memory count grew from $baseline_total to $total"; break; fi
        if [[ $page == *" yes" ]]; then recall="the new memory was found"; break; fi
        search=$(mem0_filter "$MARKER" "$MARKER") || continue
        if [[ $search == *" yes" ]]; then recall="the new memory was found by search"; break; fi
    done
    if [[ -n $recall ]]; then
        ok "End-to-end recall check passed ($recall)"
    else
        fail "End-to-end recall check failed: the new memory of ${MEM0_USER_ID} did not show up after 3 attempts"
        STATUS_OK=0
    fi
fi

echo ""
echo "======================================"
if [[ $N8N_ON == 0 ]]; then echo "n8n (automation) is off. To turn it on: bin/aetulla enable n8n"; fi
if [[ "$STATUS_OK" -ne 1 ]]; then
    echo -e "${RED}❌ Setup finished with errors — see above.${NC}"
    exit 1
elif [[ $owui_rc -eq 3 ]]; then
    warn "Setup finished, but the Open WebUI sign-in is not set up. Follow the message in step 5 above."
else
    echo -e "${GREEN}✅ Setup complete.${NC} Open http://localhost:${OPEN_WEBUI_PORT:-3000} and sign in with the account shown in step 5 above."
fi
