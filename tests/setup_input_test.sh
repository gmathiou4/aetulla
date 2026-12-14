#!/usr/bin/env bash
# Y-131: what setup.sh is told ends up in .env, which is later `source`d. Runs the real setup.sh from a temp copy
# against fake docker/ollama/curl, typing answers through a pseudo-terminal: nothing real is touched.
# usage: /bin/bash tests/setup_input_test.sh
set -u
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
printf '#!/bin/sh\nprintf "NAME\\nqwen3:8b x\\nnomic-embed-text:latest x\\n"\n' > "$T/bin/ollama"; printf '#!/bin/sh\nexit 0\n' > "$T/bin/curl"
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

echo "passed=$pass failed=$fail"
[[ $fail -eq 0 ]]
