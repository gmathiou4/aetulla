#!/usr/bin/env bash
# Y-131: what setup.sh is told ends up in .env, which is later `source`d. Runs the real setup.sh from a temp copy
# against fake docker/ollama/curl, typing answers through a pseudo-terminal: nothing real is touched.
# usage: /bin/bash tests/setup_input_test.sh
set -u
# Y-184: run with an empty environment, so nothing from the caller's shell (LLM_MODEL, ports, ...) leaks into the runs.
if [[ -z ${Y184_CLEAN:-} ]]; then exec env -i Y184_CLEAN=1 PATH="$PATH" HOME="${HOME:-/}" /bin/bash "${BASH_SOURCE[0]}" "$@"; fi
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
R=$T/repo; mkdir -p "$R" "$T/bin" "$T/home"
cp -R "$SRC/lib" "$SRC/bin" "$SRC/installer" "$SRC/setup.sh" "$SRC/.env.example" "$SRC/docker-compose.yml" "$SRC/versions.lock" "$R/"

# `compose up` fails on purpose: it ends the installer after .env was written AND sourced.
cat > "$T/bin/docker" <<'STUB'
#!/usr/bin/env bash
echo "docker $*" >> "$FAKE_LOG"
case "$1" in
    volume|inspect) exit 1 ;;
    compose) [[ "$*" != *" up -d --build "* ]] ;;
    *) exit 0 ;;
esac
STUB
printf '#!/bin/sh\nprintf "NAME\\nqwen3:8b x\\nqwen2.5:3b-instruct x\\nqwen2.5:14b-instruct x\\nhf.co/org/m:Q4_K_M x\\nnomic-embed-text:latest x\\n"\n' > "$T/bin/ollama"; printf '#!/bin/sh\nexit 0\n' > "$T/bin/curl"
chmod +x "$T/bin/"*
export PATH="$T/bin:$PATH" HOME="$T/home" AETULLA_HOME="$T/home/.aetulla" FAKE_LOG="$T/calls.log"
unset COMPOSE_PROFILES COMPOSE_PROJECT_NAME AETULLA_CTR_PREFIX QDRANT_COLLECTION AETULLA_ADMIN_EMAIL MEM0_USER_ID

# Types one argument per prompt, Ctrl-D once they run out. Each prompt is logged with a checksum of .env AT THAT MOMENT,
# which shows whether a rejected answer wrote anything.
cat > "$T/drive.py" <<'PY'
import hashlib, os, pty, sys

repo, answers = sys.argv[1], sys.argv[2:]
pid, fd = pty.fork()
if pid == 0:
    os.chdir(repo)
    os.execv("/bin/bash", ["bash", "setup.sh"])
out, seen = b"", 0
while True:
    try:
        chunk = os.read(fd, 4096)
    except OSError:
        break
    if not chunk:
        break
    out += chunk
    while out.count(b"]: ") > seen:
        try:
            with open(os.path.join(repo, ".env"), "rb") as f:
                state = hashlib.sha256(f.read()).hexdigest()
        except FileNotFoundError:
            state = "none"
        print(f"ENV-AT-PROMPT {seen} {state}")
        os.write(fd, (answers[seen] + "\n").encode() if seen < len(answers) else b"\x04")
        seen += 1
status = os.waitpid(pid, 0)[1]
print(out.decode(errors="replace").replace("\r", ""))
sys.exit(os.waitstatus_to_exitcode(status))
PY

pass=0; fail=0; RC=0
check() { if [[ "$2" == "$3" ]]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL $1: got [$2] want [$3]"; fi; }
fresh() { rm -f "$R"/.env "$R"/.env.bak* "$R"/PWNED; }
env_file() { fresh; printf '%s\n' QDRANT_API_KEY=a QDRANT_READ_ONLY_API_KEY=b "$@" > "$R/.env"; }
tty() { : > "$FAKE_LOG"; RC=0; python3 -I "$T/drive.py" "$R" "$@" > "$T/setup.log" 2>&1 || RC=$?; }
notty() { : > "$FAKE_LOG"; RC=0; ( cd "$R" && /bin/bash setup.sh </dev/null ) > "$T/setup.log" 2>&1 || RC=$?; }
line() { grep "^$1=" "$R/.env" 2>/dev/null | cut -d= -f2-; }
at_prompt() { awk -v n="$1" '$1 == "ENV-AT-PROMPT" && $2 == n {print $3}' "$T/setup.log"; }
sum() { python3 -I -c 'import hashlib,sys;print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$R/.env"; }
reached_up() { grep -c ' up -d --build ' "$FAKE_LOG"; }   # 1 = `source .env` passed
shown() { sed -n "s/^.*$1 \[\([^]]*\)\]: .*$/\1/p" "$T/setup.log" | head -1; }
pwned() { [[ -e "$R/PWNED" ]] && echo yes || echo no; }
ids() { echo "$(line MEM0_USER_ID) $(line QDRANT_COLLECTION)"; }

# --- first install ---
fresh; tty "" ""
check enter-shows-admin "$(shown 'username')" admin
check enter-writes-shown-name "$(ids)" "admin openmemory_admin"
check enter-writes-shown-tz "$(line TZ)" "$(shown Timezone)"
check enter-reaches-up "$(reached_up)" 1

fresh; AETULLA_ADMIN_EMAIL=Anna.S@example.org tty "" ""
check email-default "$(shown 'username') $(line MEM0_USER_ID)" "annas annas"

fresh; tty "John Smith" anna ""
check space-rejected "$(grep -c 'Use 1 to 32' "$T/setup.log")" 1
check space-wrote-nothing "$(at_prompt 1)" none
check space-then-valid "$(ids) $(reached_up)" "anna openmemory_anna 1"

fresh; tty 'x$(touch PWNED)' anna ""
check subst-rejected "$(at_prompt 1) $(pwned)" "none no"
check subst-then-valid "$(line MEM0_USER_ID)" anna

fresh; tty "John Smith"
check gave-up "$RC $([[ -e "$R/.env" ]] && echo written || echo none)" "1 none"
tty anna ""
check rerun-after-rejected "$(ids) $(reached_up)" "anna openmemory_anna 1"

fresh; tty Anna ""
check lowercased "$(line MEM0_USER_ID) $(grep -c 'Using lowercase' "$T/setup.log")" "anna 1"

fresh; tty "$(printf 'a%.0s' {1..33})" 'a;b' "a'b" '-a' anna ""
check other-bad-names "$(grep -c 'Use 1 to 32' "$T/setup.log") $(line MEM0_USER_ID)" "4 anna"

# --- timezone ---
fresh; tty "" Mars/Base europe/lisbon '$(touch PWNED)' ../zoneinfo/UTC Europe Europe/Lisbon
check bad-zones "$(grep -c 'Unknown timezone' "$T/setup.log") $(pwned)" "5 no"
check bad-zone-wrote-nothing "$(at_prompt 5)" none
check good-zone "$(line TZ)" Europe/Lisbon
fresh; tty "" UTC
check utc "$(line TZ)" UTC

# --- re-run over a .env broken by the old bug ---
env_file 'MEM0_USER_ID=John Smith' 'QDRANT_COLLECTION=openmemory_John Smith'; tty "" ""
check broken-asks "$(shown 'username')" admin
check broken-recovers "$(ids) $(reached_up)" "admin openmemory_admin 1"
env_file 'MEM0_USER_ID=x$(touch PWNED)' 'QDRANT_COLLECTION=openmemory_x$(touch PWNED)'; tty anna ""
check broken-subst-recovers "$(ids) $(pwned)" "anna openmemory_anna no"
env_file MEM0_USER_ID=anna 'QDRANT_COLLECTION=openmemory_John Smith'; tty "" ""
check broken-collection-only "$(ids)" "anna openmemory_anna"

env_file 'MEM0_USER_ID=John Smith' 'QDRANT_COLLECTION=openmemory_John Smith'; before=$(sum); notty
check notty-broken-fails "$RC $(sum)" "1 $before"
check notty-broken-no-backup "$(find "$R" -name '.env.bak*' | wc -l | tr -d ' ')" 0

fresh; before=none; QDRANT_COLLECTION='a b' notty
check bad-env-collection "$RC $([[ -e "$R/.env" ]] && echo written || echo "$before")" "1 none"

# --- a valid re-run keeps what is there ---
env_file MEM0_USER_ID=anna QDRANT_COLLECTION=my_memories; tty "" ""
check rerun-shows-stored "$(shown 'username')" anna
check rerun-keeps "$(ids)" "anna my_memories"
env_file MEM0_USER_ID=anna QDRANT_COLLECTION=my_memories; notty
check notty-rerun-keeps "$(ids) $(reached_up)" "anna my_memories 1"
env_file MEM0_USER_ID=John.Smith QDRANT_COLLECTION=openmemory_John.Smith; tty "" ""
check old-capitals-kept "$(ids)" "John.Smith openmemory_John.Smith"
env_file MEM0_USER_ID=John.Smith QDRANT_COLLECTION=openmemory_John.Smith; tty John.Smith ""
check old-capitals-retyped "$(line MEM0_USER_ID)" John.Smith
env_file 'MEM0_USER_ID="anna"' QDRANT_COLLECTION=openmemory_anna; tty "" ""
check quoted-stored "$(ids)" "anna openmemory_anna"

# --- Y-184: instance settings (AET_SET_*) are checked per key before .env is written ---
fresh; LLM_MODEL='qwen3:8b x' notty
check model-space-rejected "$RC $([[ -e "$R/.env" ]] && echo written || echo none) $(find "$R" -name '.env.bak*' | wc -l | tr -d ' ') $(reached_up)" "1 none 0 0"
fresh; LLM_MODEL='qwen3:8b x' tty "" ""
check bad-setting-asks-nothing "$RC $(grep -c ENV-AT-PROMPT "$T/setup.log")" "1 0"
fresh; OPEN_WEBUI_PORT='$(touch PWNED)' notty
check port-subst-rejected "$RC $(pwned) $([[ -e "$R/.env" ]] && echo written || echo none)" "1 no none"
check recovers-after-bad-env-value "$(notty; echo "$RC $(reached_up) $(line LLM_MODEL)")" "1 1 qwen3:8b"   # .env.example default
fresh; LLM_MODEL='qwen3:8b x' notty; notty
check rerun-without-bad-value "$(reached_up) $(pwned)" "1 no"

# key | one valid value | one invalid value (@T@ = scratch dir). Valid: written as given and setup goes on to `up`.
# Invalid: exit 1, no .env, no backup copy, no `up`, nothing executed.
while IFS='|' read -r k good bad; do
    good=${good//@T@/$T}; bad=${bad//@T@/$T}
    fresh; export "$k=$good"; notty
    check "$k-valid" "$(reached_up) $(line "$k")" "1 $good"
    fresh; export "$k=$bad"; notty
    check "$k-invalid" "$RC $([[ -e "$R/.env" ]] && echo written || echo none) $(reached_up) $(pwned)" "1 none 0 no"
    unset "$k"
done <<'TABLE'
COMPOSE_PROJECT_NAME|aet184|Bad Name
AETULLA_CTR_PREFIX|aet184-|-bad
QDRANT_COLLECTION|my_mem|a b
OPEN_WEBUI_PORT|13000|$(touch PWNED)
N8N_PORT|15678|0
MEM0_PORT|18765|65536
QDRANT_HTTP_PORT|16333|x
QDRANT_GRPC_PORT|65535|1.5
LITELLM_PORT|14000|-1
QDRANT_API_KEY|abc123|a b
QDRANT_READ_ONLY_API_KEY|def456|k;touch PWNED
LLM_MODEL|qwen2.5:3b-instruct|qwen3:8b x
KEEPALIVE_MODEL|hf.co/org/m:Q4_K_M|$(touch PWNED)
AETULLA_LOCK_DIR|@T@/locks|/tmp/a b
AETULLA_BACKUP_DIR|@T@/bk|/tmp/`touch PWNED`
AETULLA_ADMIN_EMAIL|a.b@example.org|a b@c.d
COMPOSE_PROFILES|voice|voice;x
TABLE
fresh; export QDRANT_API_KEY=$(printf 'k%.0s' {1..255}); notty
check key-255-chars "$(reached_up)" 1
fresh; export QDRANT_API_KEY=$(printf 'k%.0s' {1..256}); notty
check key-256-chars "$RC $(reached_up)" "1 0"
unset QDRANT_API_KEY
fresh; AETULLA_ADMIN_EMAIL='x@y' notty
check email-needs-domain "$RC $(reached_up)" "1 0"

# --- empty is legitimate (an install from before the prefix existed has none) ---
fresh; AETULLA_CTR_PREFIX= notty
check empty-prefix-env "$(reached_up)" 1
# every instance setting setup checks: setup.sh's SETTING_KEYS plus COMPOSE_PROFILES (one list for both loops below)
KEYS="COMPOSE_PROJECT_NAME AETULLA_CTR_PREFIX QDRANT_COLLECTION OPEN_WEBUI_PORT N8N_PORT MEM0_PORT QDRANT_HTTP_PORT QDRANT_GRPC_PORT
    QDRANT_API_KEY QDRANT_READ_ONLY_API_KEY LITELLM_PORT LLM_MODEL KEEPALIVE_MODEL AETULLA_LOCK_DIR AETULLA_BACKUP_DIR AETULLA_ADMIN_EMAIL COMPOSE_PROFILES"
fresh; for k in $KEYS; do export "$k="; done
notty
check all-empty "$(reached_up)" 1
for k in $KEYS; do unset "$k"; done
# a stored .env shaped like an old pre-release install: empty prefix, no COMPOSE_PROFILES, no project name
env_file COMPOSE_PROJECT_NAME= AETULLA_CTR_PREFIX= OPEN_WEBUI_PORT=3000 N8N_PORT=5678 MEM0_PORT=8765 QDRANT_HTTP_PORT=6333 \
    QDRANT_GRPC_PORT=6334 LLM_MODEL=qwen2.5:14b-instruct MEM0_USER_ID=anna QDRANT_COLLECTION=openmemory_anna; notty
check old-install-passes "$(reached_up) $(line AETULLA_CTR_PREFIX)|$(line LLM_MODEL)" "1 |qwen2.5:14b-instruct"

# --- Y-187: a hand-quoted stored project name / prefix is read without its quotes (reached_up = passed; the stubs stop every run after `up`) ---
env_file 'COMPOSE_PROJECT_NAME="ai-stack"' 'AETULLA_CTR_PREFIX="aet2-"' MEM0_USER_ID=anna QDRANT_COLLECTION=openmemory_anna; notty
check quoted-project-prefix "$(reached_up) $(line COMPOSE_PROJECT_NAME)|$(line AETULLA_CTR_PREFIX)" "1 ai-stack|aet2-"
env_file "COMPOSE_PROJECT_NAME='ai-stack'" "AETULLA_CTR_PREFIX=''" MEM0_USER_ID=anna QDRANT_COLLECTION=openmemory_anna; notty
check single-quoted-project-empty-prefix "$(reached_up) $(line COMPOSE_PROJECT_NAME)|$(line AETULLA_CTR_PREFIX)" "1 ai-stack|"
# the refusal names where the bad value came from
env_file 'COMPOSE_PROJECT_NAME="Bad Name"' MEM0_USER_ID=anna QDRANT_COLLECTION=openmemory_anna; notty
check bad-stored-names-env-file "$RC $(grep -c 'COMPOSE_PROJECT_NAME (from .env)' "$T/setup.log")" "1 1"
fresh; COMPOSE_PROJECT_NAME='Bad Name' notty
check bad-env-names-environment "$RC $(grep -c 'COMPOSE_PROJECT_NAME (from the environment)' "$T/setup.log")" "1 1"

# --- what setup itself produces must pass its own rules ---
fresh; cp "$R/.env.example" "$R/.env"; notty
check example-defaults-only "$(reached_up)" 1
fresh; notty; first=$(reached_up); notty
check own-env-passes-again "$first $(reached_up) $(line QDRANT_API_KEY | wc -c | tr -d ' ')" "1 1 65"   # setup's hex key: 64 chars + newline
fresh; notty; printf '%s\n' "$(line COMPOSE_PROJECT_NAME)|$(line AETULLA_CTR_PREFIX)" > "$T/ident"
check default-identity "$(cat "$T/ident")" "aetulla|aetulla-"

# --- a folder name with capitals and a dot ---
R0=$R; R=$T/Aetulla.Test; cp -R "$R0" "$R"
fresh; notty
check odd-folder-name "$(reached_up) $(line COMPOSE_PROJECT_NAME)" "1 aetulla"
env_file QDRANT_API_KEY=a; notty
check odd-folder-rerun "$(reached_up)" 1
rm -rf "$R"; R=$R0

echo "passed=$pass failed=$fail"
[[ $fail -eq 0 ]]
