#!/usr/bin/env bash
# Y-131: what setup.sh is told ends up in .env, which is later `source`d. Runs the real setup.sh from a temp copy
# against fake docker/ollama/curl, typing answers through a pseudo-terminal: nothing real is touched.
# usage: /bin/bash tests/setup_input_test.sh [--memory-readiness|--memory-verification]
set -u
# Y-184: run with an empty environment, so nothing from the caller's shell (LLM_MODEL, ports, ...) leaks into the runs.
# TMPDIR is kept: the fake programs below must be in a folder that may run them, which /tmp is not everywhere.
if [[ -z ${Y184_CLEAN:-} ]]; then exec env -i Y184_CLEAN=1 PATH="$PATH" HOME="${HOME:-/}" TMPDIR="${TMPDIR:-/tmp}" /bin/bash "${BASH_SOURCE[0]}" "$@"; fi
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T=$(mktemp -d) || exit 1; trap 'rm -rf "$T"' EXIT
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
printf '#!/bin/sh\nprintf "NAME\\nqwen3:8b x\\nqwen2.5:3b-instruct x\\nqwen2.5:14b-instruct x\\nhf.co/org/m:Q4_K_M x\\nnomic-embed-text:latest x\\nmxbai-embed-large:latest x\\n"\n' > "$T/bin/ollama"; printf '#!/bin/sh\nexit 0\n' > "$T/bin/curl"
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

# --- Y-137: the mem0 wait and the memory check. The real setup.sh runs to its end against a fake mem0. ---
MODE=${1:-}
if [[ $MODE == --memory-readiness || $MODE == --memory-verification ]]; then
cat > "$T/bin/docker" <<'STUB'
#!/bin/sh
case "$1" in
    volume) exit 1 ;;
    inspect) echo "running 0 healthy" ;;
    exec) [ "$FAKE_SCENARIO" != webui-seed ] ;;
    *) exit 0 ;;
esac
STUB
cat > "$T/bin/curl" <<'PY'
#!/usr/bin/env python3
import json, os, re, sys

args = sys.argv[1:]
url = next((a for a in args if a.startswith("http")), "")
scenario = os.environ["FAKE_SCENARIO"]
state = os.environ["FAKE_STATE"]
has_f = any(a.startswith("-") and not a.startswith("--") and "f" in a for a in args)


def log(text):
    with open(os.path.join(state, "log"), "a") as f:
        f.write(text + "\n")


def reply(body):
    print(body if isinstance(body, str) else json.dumps(body))
    sys.exit(0)


def http_error():
    if has_f:
        sys.exit(22)
    reply({"detail": "boom"})


base = 3 if scenario.startswith("populated-") else 0
kind = scenario.replace("populated-", "")
marker_file = os.path.join(state, "marker")
if url.endswith("/docs"):
    log("docs " + url)
    if kind == "docs-http":
        http_error()
    if kind == "docs-refused":
        sys.exit(7)
    if kind == "docs-late":
        with open(os.path.join(state, "log")) as f:
            probes = sum(1 for l in f if l.startswith("docs "))
        if probes <= 2:
            sys.exit(7)
elif "/collections/" in url:
    if "--max-time" not in args or args[args.index("--max-time") + 1] != "10":
        sys.exit(2)
    with open(args[args.index("-K") + 1]) as f:
        log("qdrant-config " + f.read().strip())
    log("qdrant " + url)
    good = {"result": {"config": {"params": {"vectors": {"size": 768}}}}}

    def answer(status, body):
        # like curl: -f hides the body of an error and exits 22, -w is printed in every case
        failed = status >= 400 and has_f
        out = args[args.index("-w") + 1] if "-w" in args else ""
        text = "" if failed else body if isinstance(body, str) else json.dumps(body)
        sys.stdout.write(text + out.replace("\\n", "\n").replace("%{http_code}", str(status)))
        sys.exit(22 if failed else 0)

    with open(os.path.join(state, "log")) as f:
        tries = sum(1 for l in f if l.startswith("qdrant "))
    if kind == "qdrant-timeout":
        sys.exit(28)
    if kind == "qdrant-refused" or (kind == "qdrant-late" and tries < 3):
        sys.exit(7)
    errors = {"qdrant-401": 401, "qdrant-403": 403, "qdrant-missing": 404, "qdrant-http": 500}
    if kind in errors:
        answer(errors[kind], good)
    if kind == "qdrant-malformed":
        answer(200, "<html>")
    if kind == "qdrant-nosize":
        good["result"]["config"]["params"]["vectors"] = {}
    if kind == "qdrant-dims":
        good["result"]["config"]["params"]["vectors"]["size"] = 1536
    answer(200, good)
elif url.endswith("/api/v1/memories/filter"):
    body = json.loads(args[args.index("-d") + 1])
    log("filter " + json.dumps(body, sort_keys=True))
    log("url " + url)
    old = {"id": "old", "content": "This user's memory namespace is admin. AetullaTestdeadbeef"}
    if not os.path.exists(marker_file):
        if kind == "base-http":
            http_error()
        if kind == "base-conn":
            sys.exit(7)
        bad = {
            "base-garbage": "<html>",
            "base-null": "null",
            "base-bool": {"items": [], "total": True},
            "base-negative": {"items": [], "total": -1},
            "base-noitems": {"total": 0},
            "base-error": {"error": "x", "items": [], "total": 0},
        }
        if kind in bad:
            reply(bad[kind])
        reply({"items": [old] if base else [], "total": base})
    if kind == "stopped":
        sys.exit(7)
    with open(marker_file) as f:
        marker = f.read()
    new = {"id": "new", "content": "The AetullaTest%s notebook is green." % marker}
    vague = {"id": "new", "content": "Favourite colour is green."}
    search = "search_query" in body
    items, total = [old], base + 5 if search else base
    if kind in ("growth", "webui-seed", "docs-late") or kind.startswith(("write-", "qdrant-")):
        items, total = [vague], base + 1
    elif kind == "fresh":
        items = [new]
    elif kind == "offpage" and body.get("search_query") == marker:
        items = [new]
    elif kind == "metadata":
        items = [dict(vague, metadata_={"tag": marker}, metadata={"tag": marker})]
    elif kind == "delayed" and not search:
        with open(os.path.join(state, "reads"), "a+") as f:
            f.write("x")
            f.seek(0)
            if len(f.read()) >= 3:
                items, total = [vague], base + 1
    reply({"items": items, "total": total})
elif url.endswith("/api/v1/memories/"):
    body = json.loads(args[args.index("-d") + 1])
    log("post " + json.dumps(body, sort_keys=True))
    log("url " + url)
    found = re.search(r"AetullaTest([A-Za-z0-9]+)", body["text"])
    marker = found.group(1) if found else "NONE"
    with open(marker_file, "w") as f:
        f.write(marker)
    with open(os.environ["FAKE_MARKERS"], "a") as f:
        f.write(marker + "\n")
    if kind == "write-http":
        http_error()
    if kind == "write-conn":
        sys.exit(7)
    if kind == "write-timeout":
        sys.exit(28)
    answers = {
        "write-null": "null",
        "write-empty": {"results": []},
        "write-error": {"error": "x"},
        "write-garbage": "oops",
        "write-unexpected": {"status": "ok"},
        "write-results": {"results": [{"id": "new", "event": "ADD"}]},
    }
    reply(answers.get(kind, {"id": "new", "content": "green"}))
else:
    log("unknown " + url)
    sys.exit(2)
PY
printf '#!/bin/sh\necho "sleep $*" >> "$FAKE_STATE/log"\n' > "$T/bin/sleep"
printf '#!/bin/sh\nexit 0\n' > "$R/bin/aetulla"
chmod +x "$T/bin/"* "$R/bin/aetulla"
mkdir -p "$T/tmp"
export TMPDIR="$T/tmp" FAKE_STATE="$T/state" FAKE_MARKERS="$T/markers"
mstate() { rm -rf "$FAKE_STATE"; mkdir -p "$FAKE_STATE"; export FAKE_SCENARIO=$1; }
mrun() { fresh; mstate "$1"; notty; }
count() { grep -c -- "$1" "$FAKE_STATE/log"; }
said() { grep -cF -- "$1" "$T/setup.log"; }
leftovers() { find "$TMPDIR" -name 'aetulla-seed.*' | wc -l | tr -d ' '; }

if [[ $MODE == --memory-readiness ]]; then
    for s in docs-http docs-refused; do
        mrun "$s"
        check "$s" "$RC $(count '^docs') $(count '^filter ') $(count '^post ') $(said 'mem0 readiness timeout')" "1 30 0 0 1"
    done
    # the last failed probe (docs-refused, just run) must not announce a retry
    check last-attempt "$(said 'retrying') $(said 'Attempt 30/30: mem0 not ready yet')" "0 1"
    mrun growth
    check ready "$RC $(count '^docs') $(said 'mem0 is ready')" "0 1 1"
    check no-unknown "$(count '^unknown')" 0
    mrun docs-late
    check docs-recovers "$RC $(count '^docs ') $(count '^post ') $(count '^sleep 2$')" "0 3 1 2"
    env_file MEM0_USER_ID=admin QDRANT_COLLECTION=openmemory_admin MEM0_PORT=18765; mstate growth; notty
    check custom-port "$RC $(count '^docs http://localhost:18765/docs$') $(count '^url http://localhost:18765/api/v1/memories/')" "0 1 3"
    marker_line=MEMORY_READINESS_OK
else
    # scenario | exit code | writes | filter reads | message
    while IFS='|' read -r s rc posts reads msg; do
        mrun "$s"
        check "$s" "$RC $(count '^post ') $(count '^filter ') $(said "$msg") $(leftovers)" "$rc $posts $reads 1 0"
    done <<'TABLE'
growth|0|1|2|memory count grew from 0 to 1
populated-growth|0|1|2|memory count grew from 3 to 4
fresh|0|1|2|the new memory was found
populated-fresh|0|1|2|the new memory was found
offpage|0|1|3|found by search
populated-offpage|0|1|3|found by search
delayed|0|1|6|memory count grew from 0 to 1
write-results|0|1|2|memory count grew from 0 to 1
stale|1|1|7|recall check failed
populated-stale|1|1|7|recall check failed
metadata|1|1|7|recall check failed
write-null|1|1|1|no ADD returned, possibly empty extraction or deduplication
write-empty|1|1|1|empty results list
write-error|1|1|1|returned an error object
write-garbage|1|1|1|not valid JSON
write-unexpected|1|1|1|unexpected response body
write-http|1|1|1|rejected by mem0 (HTTP error)
write-conn|1|1|1|could not connect to mem0
write-timeout|1|1|1|timed out after 90 seconds
base-http|1|0|1|no valid baseline
base-conn|1|0|1|no valid baseline
base-garbage|1|0|1|no valid baseline
base-null|1|0|1|no valid baseline
base-bool|1|0|1|no valid baseline
base-negative|1|0|1|no valid baseline
base-noitems|1|0|1|no valid baseline
base-error|1|0|1|no valid baseline
stopped|1|1|4|recall check failed
TABLE
    # scenario | Qdrant requests | "dims mismatch" lines | message of the failed check. The memory check passes, setup still fails.
    while IFS='|' read -r s tries mismatch msg; do
        mrun "$s"
        check "$s" "$RC $(count '^post ') $(count '^filter ') $(said 'recall check passed') $(said "$msg") $(said 'Setup complete') $(leftovers)" "1 1 2 1 1 0 0"
        check "$s-qdrant" "$(count '^qdrant ') $(said 'dims mismatch') $(said "$(line QDRANT_READ_ONLY_API_KEY)")" "$tries $mismatch 0"
    done <<'TABLE'
qdrant-timeout|3|0|Qdrant did not answer on port 6333 (curl exit 28)
qdrant-refused|3|0|Qdrant did not answer on port 6333 (curl exit 7)
qdrant-401|1|0|Qdrant refused the API key (HTTP 401)
qdrant-403|1|0|Qdrant refused the API key (HTTP 403)
qdrant-missing|1|0|Qdrant collection 'openmemory_admin' does not exist yet
qdrant-http|3|0|Qdrant gave an unusable answer (HTTP 500)
qdrant-malformed|1|0|Qdrant collection 'openmemory_admin' could not be read
qdrant-nosize|1|0|Qdrant collection 'openmemory_admin' could not be read
qdrant-dims|1|1|dims mismatch (got '1536', expected 768)
webui-seed|1|0|Open WebUI seeding failed
TABLE
    mrun qdrant-late
    check qdrant-recovers "$RC $(count '^qdrant ') $(said "Qdrant collection 'openmemory_admin' at 768 dims") $(said 'Setup complete')" "0 3 1 1"
    env_file MEM0_USER_ID=admin QDRANT_COLLECTION=openmemory_admin EMBED_DIMS=1536; mstate qdrant-dims; notty
    check own-dims "$RC $(said 'at 1536 dims') $(said 'Verifying 1536-dim collection') $(said 'dims mismatch')" "0 1 1 0"
    env_file MEM0_USER_ID=admin QDRANT_COLLECTION=openmemory_admin QDRANT_HTTP_PORT=16333; mstate qdrant-refused; notty
    check qdrant-custom-port "$RC $(said 'did not answer on port 16333')" "1 1"
    # a json.py in the checkout must not be what reads Qdrant's answer
    printf '%s\n' 'import sys' 'del sys.modules["json"]' 'sys.path.pop(0)' 'import json' \
        'def planted(*a, **k): raise ValueError("planted")' 'json.load = planted' > "$R/json.py"
    mrun growth
    check qdrant-answer-isolated "$RC $(said 'at 768 dims')" "0 1"
    rm -f "$R/json.py"
    mrun growth
    check complete "$RC $(said 'Setup complete')" "0 1"
    check qdrant-request "$(count '^qdrant http://localhost:6333/collections/openmemory_admin$') $(count "^qdrant-config header = \"api-key: $(line QDRANT_READ_ONLY_API_KEY)\"$")" "1 1"
    mrun stale
    check two-seconds-apart "$(count '^sleep 2$')" 2
    check request-body "$(count '^filter {"page": 1, "size": 5, "user_id": "admin"}$') $(count '"infer": true')" "4 1"
    env_file MEM0_USER_ID=John.Smith QDRANT_COLLECTION=openmemory_John.Smith; mstate fresh; notty
    check old-spelling "$RC $(count '"user_id": "John.Smith"')" "0 3"
    total=$(wc -l < "$FAKE_MARKERS" | tr -d ' ')
    check distinct-markers "$(sort -u "$FAKE_MARKERS" | wc -l | tr -d ' ') $(grep -c NONE "$FAKE_MARKERS")" "$total 0"
    # the README names every way the write or the recall can fail
    for msg in 'HTTP error' 'error object' 'not valid JSON' 'unexpected response body' 'seed write failed' 'recall check failed'; do
        check "readme $msg" "$(grep -cF -- '`'"$msg"'`' "$SRC/README.md")" 1
    done
    warned=$(grep -n 'deletes ALL your stored memories' "$SRC/README.md" | head -1 | cut -d: -f1)
    deletes=$(grep -n -- '-X DELETE' "$SRC/README.md" | head -1 | cut -d: -f1)
    check readme-warns-before-delete "$([[ -n $warned && -n $deletes && $warned -lt $deletes ]] && echo yes || echo no)" yes
    check readme-port-note "$(grep -c 'in both commands if you set' "$SRC/README.md")" 1
    marker_line=MEMORY_VERIFICATION_OK
fi
echo "passed=$pass failed=$fail"
[[ $fail -eq 0 ]] || exit 1
echo "$marker_line"
exit 0
fi

# --- first install ---
fresh; tty "" ""
check enter-shows-admin "$(shown 'username')" admin
check enter-writes-shown-name "$(ids)" "admin openmemory_admin"
check enter-writes-shown-tz "$(line TZ)" "$(shown Timezone)"
check enter-reaches-up "$(reached_up)" 1
check password-announced "$(grep -c 'choose a password for Open WebUI' "$T/setup.log")" 1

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
check notty-no-password-notice "$(grep -c 'choose a password for Open WebUI' "$T/setup.log")" 0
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
EMBED_MODEL|mxbai-embed-large|a b
EMBED_DIMS|1024|x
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
    QDRANT_API_KEY QDRANT_READ_ONLY_API_KEY LITELLM_PORT LLM_MODEL KEEPALIVE_MODEL AETULLA_LOCK_DIR AETULLA_BACKUP_DIR AETULLA_ADMIN_EMAIL COMPOSE_PROFILES EMBED_MODEL EMBED_DIMS
    MEM0_EXTRACTION_RULES"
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

# --- a re-run keeps the stored embedding model and its size ---
env_file MEM0_USER_ID=anna QDRANT_COLLECTION=openmemory_anna EMBED_MODEL=mxbai-embed-large EMBED_DIMS=1024; notty
check rerun-keeps-embed "$(reached_up) $(line EMBED_MODEL) $(line EMBED_DIMS)" "1 mxbai-embed-large 1024"

# --- Y-181: MEM0_EXTRACTION_RULES is a sentence the user wrote: kept over re-runs, refused if .env could run it ---
rules_env() { env_file MEM0_USER_ID=anna QDRANT_COLLECTION=openmemory_anna "$@"; }
rules_line() { grep '^MEM0_EXTRACTION_RULES=' "$R/.env"; }
keeps() { rules_env "$2"; notty; notty; check "$1" "$(reached_up) $(rules_line)" "1 $2"; }
keeps rules-kept "MEM0_EXTRACTION_RULES=\"Preserve negations exactly; Greeklish 'den/dn' = not.\""
keeps rules-greek-kept 'MEM0_EXTRACTION_RULES="Το «δεν» σημαίνει άρνηση."'
keeps rules-none-kept 'MEM0_EXTRACTION_RULES="none"'
fresh; MEM0_EXTRACTION_RULES='Keep negations; a = b.' notty
check rules-from-environment "$(reached_up) $(rules_line)" '1 MEM0_EXTRACTION_RULES="Keep negations; a = b."'
rules_env 'MEM0_EXTRACTION_RULES="x $(touch PWNED)"'; before=$(sum); notty
check rules-subst-in-file "$RC $(sum) $(reached_up) $(pwned)" "1 $before 0 no"
rules_env; before=$(sum); MEM0_EXTRACTION_RULES='x $(touch PWNED)' notty
check rules-subst-in-environment "$RC $(sum) $(reached_up) $(pwned)" "1 $before 0 no"
# absent: setup adds no line of its own (only what .env.example ships, if anything)
rules_env; notty
check rules-absent "$(reached_up) $(grep -c '^MEM0_EXTRACTION_RULES=' "$R/.env")" "1 $(grep -c '^MEM0_EXTRACTION_RULES=' "$R/.env.example")"
# a user enables the example by removing only the '#': the next run must keep it
check rules-example-form "$(grep -c '^#MEM0_EXTRACTION_RULES=' "$R/.env.example")" 1
example=$(grep '^#MEM0_EXTRACTION_RULES=' "$R/.env.example")
keeps rules-example-uncommented "${example#?}"

# --- what setup itself produces must pass its own rules ---
fresh; cp "$R/.env.example" "$R/.env"; notty
check example-defaults-only "$(reached_up)" 1
fresh; notty; first=$(reached_up); notty
check own-env-passes-again "$first $(reached_up) $(line QDRANT_API_KEY | wc -c | tr -d ' ')" "1 1 65"   # setup's hex key: 64 chars + newline
fresh; notty; printf '%s\n' "$(line COMPOSE_PROJECT_NAME)|$(line AETULLA_CTR_PREFIX)" > "$T/ident"
check default-identity "$(cat "$T/ident")" "aetulla|aetulla-"

# --- Y-171: a second run reads .env with the shared reader ---
second_run() { env_file MEM0_USER_ID=anna QDRANT_COLLECTION=openmemory_anna "$@"; notty; }
second_run 'export N8N_ENCRYPTION_KEY=abc'
check n8n-key-export-kept "$(reached_up) $(line N8N_ENCRYPTION_KEY)" "1 abc"
second_run 'N8N_ENCRYPTION_KEY="my key"'
check n8n-key-quotes-kept "$(reached_up) $(line N8N_ENCRYPTION_KEY)" '1 "my key"'
second_run N8N_ENCRYPTION_KEY=abc N8N_ENCRYPTION_KEY=
check n8n-key-later-empty-line "$(reached_up) $(line N8N_ENCRYPTION_KEY)" "1 abc"
second_run N8N_ENCRYPTION_KEY=abc N8N_ENCRYPTION_KEY=def
check n8n-key-last-filled-line "$(reached_up) $(line N8N_ENCRYPTION_KEY)" "1 def"
second_run OPEN_WEBUI_PORT=3000 'export OPEN_WEBUI_PORT=abc'
check duplicate-last-line-checked "$RC $(grep -c 'OPEN_WEBUI_PORT (from .env) is not valid' "$T/setup.log")" "1 1"
# the old reader name is gone: a caller left behind would fail only when its command runs
check old-reader-name-gone "$(grep -rnw 'env_valu[e]' "$SRC/setup.sh" "$SRC/bin" "$SRC"/lib/*.sh "$SRC"/tests/*.sh)" ""

# --- a folder name with capitals and a dot ---
R0=$R; R=$T/Aetulla.Test; cp -R "$R0" "$R"
fresh; notty
check odd-folder-name "$(reached_up) $(line COMPOSE_PROJECT_NAME)" "1 aetulla"
env_file QDRANT_API_KEY=a; notty
check odd-folder-rerun "$(reached_up)" 1
rm -rf "$R"; R=$R0

# --- Y-196: equal Qdrant keys are refused before anything is changed ---
eq_env() { fresh; printf '%s\n' QDRANT_API_KEY=s3cret QDRANT_READ_ONLY_API_KEY=s3cret > "$R/.env"; }
said() { echo "$(grep -c 'QDRANT_API_KEY and QDRANT_READ_ONLY_API_KEY' "$T/setup.log") $(grep -c s3cret "$T/setup.log")"; }
eq_env; before=$(sum); notty
check same-keys-file "$RC $(sum) $(reached_up) $(said) $(find "$R" -name '.env.bak*' | wc -l | tr -d ' ')" "1 $before 0 1 0 0"
eq_env; before=$(sum); tty "" ""
check same-keys-asks-nothing "$RC $(grep -c ENV-AT-PROMPT "$T/setup.log") $(sum)" "1 0 $before"
fresh; QDRANT_API_KEY=s3cret QDRANT_READ_ONLY_API_KEY=s3cret notty
check same-keys-environment "$RC $([[ -e "$R/.env" ]] && echo written || echo none) $(said)" "1 none 1 0"

# every way .env can give the two containers the same key
chk() { printf '%s\n' "$@" > "$R/.env"; RC=0; python3 -I "$R/lib/keys.py" --check "$R/.env" > "$T/setup.log" 2>&1 || RC=$?; }
A=QDRANT_API_KEY; B=QDRANT_READ_ONLY_API_KEY
fresh
chk "$A=x" "$B=y" "$A=s3cret" "$B=s3cret"; check same-keys-last-lines "$RC $(said)" "1 1 0"
chk "$A=s3cret" "$B=s3cret" "$A=x" "$B=y"; check earlier-lines-equal-passes "$RC $(said)" "0 0 0"
chk "$A=s3cret # full" "$B=s3cret # read"; check same-keys-comments "$RC $(said)" "1 1 0"
chk "$A='s3cret'" "$B=\"s3cret\""; check same-keys-quoted "$RC $(said)" "1 1 0"
QDRANT_API_KEY=s3cret chk "$B=s3cret"; check same-keys-env-and-file "$RC $(said)" "1 1 0"
QDRANT_API_KEY=other chk "$A=s3cret" "$B=s3cret"; check env-overrides-file "$RC $(said)" "0 0 0"
chk "$A=s3cret" "$B="; check one-key-empty "$RC $(said)" "0 0 0"

# single-quoted values: the scripts read them without the quotes, and '' counts as empty
source "$R/lib/profiles.sh"
printf '%s\n' "$A='abc'" > "$R/.env"
check env-get-single-quotes "$(env_get "$R/.env" "$A")" abc
printf '%s\n' "$A=''" "$B=b" > "$R/.env"
python3 -I "$R/lib/keys.py" "$R/.env" > "$T/setup.log" 2>&1
check empty-single-quotes-filled "$(env_get "$R/.env" "$A" | wc -c | tr -d ' ')" 65

aet() { : > "$FAKE_LOG"; RC=0; /bin/bash "$R/bin/aetulla" "$@" </dev/null > "$T/setup.log" 2>&1 || RC=$?; }
for c in "up" "up --recreate mem0" "update" "update --channel locked"; do
    eq_env; before=$(sum); aet $c
    check "same-keys $c" "$RC $(sum) $(grep -c '^docker compose' "$FAKE_LOG") $(said)" "1 $before 0 1 0"
done
env_file; aet up
check different-keys-up "$(grep -c ' up -d ' "$FAKE_LOG")" 1
env_file; aet update --channel locked
check different-keys-update "$(grep -c 'channel: locked' "$T/setup.log")" 1

# --- the backup that setup names is the one it writes (the fake clock moves on every call) ---
mkdir -p "$T/datebin"
printf '%s\n' '#!/bin/sh' 'n=$(cat "$0.n" 2>/dev/null || echo 100); n=$((n + 1)); echo "$n" > "$0.n"; echo "$n"' > "$T/datebin/date"; chmod +x "$T/datebin/date"
env_file MEM0_USER_ID=anna QDRANT_COLLECTION=openmemory_anna; PATH="$T/datebin:$PATH" notty
named=$(grep -o '\.env\.bak\.[0-9]*' "$T/setup.log" | head -1)
check backup-name-is-real "$([[ -n $named && -f $R/$named ]] && echo yes || echo no)" yes

echo "passed=$pass failed=$fail"
[[ $fail -eq 0 ]]
