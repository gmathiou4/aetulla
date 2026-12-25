#!/usr/bin/env bash
# Both .env readers (lib/profiles.sh, lib/envfile.py) and Docker Compose against the shared fixture, and lib/keys.py.
# bash 3.2 compatible.
set -u
root=$(cd "$(dirname "$0")/.." && pwd) || exit 1
# shellcheck disable=SC1091
source "$root/lib/profiles.sh" || exit 1
fixtures=$root/tests/fixtures/envfile
d=$(mktemp -d) || exit 1
trap 'rm -rf "$d"' EXIT
failed=0
fail() { echo "FAIL: $*" >&2; failed=1; }
check() { [[ $2 == "$3" ]] || fail "$1: got [$2], want [$3]"; } # check CASE GOT WANT

# ---- every name in the fixture ---------------------------------------------------------------------------------------
python3 -I - "$fixtures/expected.json" >"$d/expected.txt" <<'PY' || { echo "FAIL: cannot read expected.json" >&2; exit 1; }
import json, sys
with open(sys.argv[1], encoding="utf-8") as f:
    expected = json.load(f)
if not expected:
    sys.exit("expected.json is empty")
for name, value in expected.items():
    print(f"{name}={value}")
PY
while IFS= read -r line; do
    name=${line%%=*}
    check "$name" "$(env_get "$fixtures/sample.env" "$name")" "${line#*=}"
done <"$d/expected.txt"

# ---- missing file, missing key (the "." keeps the newline and shows the status was 0) --------------------------------
empty_line=$'\n.'
check "missing file" "$(env_get "$d/no-such-file" KEY && echo .)" "$empty_line"
check "missing key" "$(env_get "$fixtures/sample.env" F_no_such_key && echo .)" "$empty_line"
check "missing key with default" "$(env_get "$fixtures/sample.env" F_no_such_key fallback)" "fallback"
check "raw keeps quotes, drops comment" "$(env_raw "$fixtures/sample.env" F_dq_cmt)" '"b # c"'

# ---- hidden failure: awk error propagates ---------------------------------------------------------------------------
( awk() { return 1; }; env_get "$fixtures/sample.env" F_dq >/dev/null ) && fail "awk failure: reported success"

# ---- values are text: never completed, never run ---------------------------------------------------------------------
printf '%s\n' 'F_open_dq="abc' "F_open_sq='abc" 'F_cmd=$(touch X)' >"$d/odd.env"
check "unclosed double quote" "$(env_get "$d/odd.env" F_open_dq)" '"abc'
check "unclosed single quote" "$(env_get "$d/odd.env" F_open_sq)" "'abc"
check "command substitution" "$(cd "$d" && env_get "$d/odd.env" F_cmd)" '$(touch X)'
[[ ! -e $d/X ]] || fail "command substitution: the value was run, file X exists"

# ---- a UTF-8 BOM does not hide the first assignment ------------------------------------------------------------------
printf '\357\273\277F_bom=1\n' >"$d/bom.env"
check "BOM" "$(env_get "$d/bom.env" F_bom)" 1
python3 -I -B -c 'import sys; sys.path.insert(0, sys.argv[1]); import envfile; sys.exit(envfile.read(sys.argv[2]) != {"F_bom": "1"})' \
    "$root/lib" "$d/bom.env" || fail "envfile: BOM"

# ---- lib/aetulla.sh checks AET_ROOT before it loads the reader from there --------------------------------------------
out=$(env -u AET_ROOT bash -c 'set -u; . "$1"' _ "$root/lib/aetulla.sh" 2>&1)
[[ $out == *"AET_ROOT must be set by bin/aetulla"* ]] || fail "AET_ROOT unset: got [$out]"

# ---- lib/aetulla.sh reads its own settings with the shared reader ----------------------------------------------------
mkdir "$d/repo" && cp -R "$root/lib" "$root/docker-compose.yml" "$d/repo/" || exit 1
aet_settings() { # what lib/aetulla.sh reads while it loads; docker is outside the project, so it is faked
    env -u COMPOSE_PROJECT_NAME -u AETULLA_CTR_PREFIX -u AETULLA_BACKUP_KEEP -u AETULLA_BACKUP_DIR -u AETULLA_HOME \
        HOME="$d" AET_ROOT="$d/repo" \
        bash -c 'docker() { return 1; }; . "$AET_ROOT/lib/aetulla.sh"; echo "$AET_PROJECT|$AET_CTR_PREFIX|$AET_BACKUP_KEEP"'
}
printf '%s\n' 'COMPOSE_PROJECT_NAME=one' 'export COMPOSE_PROJECT_NAME=two' 'AETULLA_CTR_PREFIX=a-' 'AETULLA_CTR_PREFIX=b-' \
    'AETULLA_BACKUP_KEEP=1' 'AETULLA_BACKUP_KEEP=5 # comment' >"$d/repo/.env"
check "aetulla.sh duplicate keys" "$(aet_settings)" "two|b-|5"
printf '%s\n' 'COMPOSE_PROJECT_NAME="solo"' >"$d/repo/.env"
check "aetulla.sh single line and defaults" "$(aet_settings)" "solo||3"

# ---- Docker Compose reads the fixture the same way -------------------------------------------------------------------
if docker compose version >/dev/null 2>&1; then
    {
        printf 'services:\n  reader:\n    image: busybox\n    environment:\n'
        while IFS= read -r line; do
            name=${line%%=*}
            printf '      %s: "${%s-}"\n' "$name" "$name"
        done <"$d/expected.txt"
    } >"$d/compose.yml"
    if env -i PATH="$PATH" HOME="$HOME" docker compose --env-file "$fixtures/sample.env" -f "$d/compose.yml" config --format json >"$d/config.json"; then
        python3 -I - "$fixtures/expected.json" "$d/config.json" <<'PY' || fail "Docker Compose disagrees with expected.json"
import json, sys
with open(sys.argv[1], encoding="utf-8") as f:
    expected = json.load(f)
with open(sys.argv[2], encoding="utf-8") as f:
    got = json.load(f)["services"]["reader"]["environment"]
bad = [name for name in expected if got.get(name) != expected[name]]
for name in bad:
    print(f"FAIL: compose {name}: got {got.get(name)!r}, want {expected[name]!r}", file=sys.stderr)
sys.exit(1 if bad else 0)
PY
    else
        fail "docker compose config did not run"
    fi
else
    echo "SKIPPED: docker compose not available"
fi

# ---- the Python reader against the same fixture ----------------------------------------------------------------------
python3 -I -B - "$root/lib" "$fixtures" "$d/no-such-file" <<'PY' || fail "lib/envfile.py"
import json, sys
sys.path.insert(0, sys.argv[1])
import envfile
with open(sys.argv[2] + "/expected.json", encoding="utf-8") as f:
    expected = json.load(f)
got = envfile.read(sys.argv[2] + "/sample.env")
bad = [name for name in expected if got.get(name, "") != expected[name]]
for name in bad:
    print(f"FAIL: envfile {name}: got {got.get(name)!r}, want {expected[name]!r}", file=sys.stderr)
try:
    envfile.read(sys.argv[3])
except FileNotFoundError:
    pass
else:
    sys.exit("FAIL: envfile: a missing file did not raise")
sys.exit(1 if bad else 0)
PY

# ---- lib/owui.py reads .env and the personal overlay.env with the shared reader --------------------------------------
mkdir "$d/owui-root" "$d/owui-state" || exit 1
printf '%s\n' 'MEM0_USER_ID=base' 'OPEN_WEBUI_PORT=3000' >"$d/owui-root/.env"
printf '%s\n' 'MEM0_USER_ID=first' 'export MEM0_USER_ID=last # comment' >"$d/owui-state/overlay.env"
python3 -I -B - "$root/lib" "$d/owui-root" "$d/owui-state" <<'PY' || fail "lib/owui.py overlay.env"
import sys
sys.path.insert(0, sys.argv[1])
import owui
got = owui.settings_env(sys.argv[2], sys.argv[3])
want = {"MEM0_USER_ID": "last", "OPEN_WEBUI_PORT": "3000"}
if got != want:
    sys.exit(f"FAIL: overlay.env: got {got!r}, want {want!r}")
if owui.settings_env(sys.argv[2], sys.argv[3] + "/none") != {"MEM0_USER_ID": "base", "OPEN_WEBUI_PORT": "3000"}:
    sys.exit("FAIL: a missing overlay.env changed the .env settings")
PY

# ---- lib/keys.py fills by the last assignment ------------------------------------------------------------------------
A=QDRANT_API_KEY
B=QDRANT_READ_ONLY_API_KEY
fill() { python3 -I -B "$root/lib/keys.py" "$d/fill.env" >"$d/fill.out"; }

printf '%s\n' "$A=old" "$B=r" "$A=" >"$d/fill.env"
fill || fail "fill filled-then-empty: keys.py failed"
check "fill filled-then-empty: earlier lines" "$(head -n 2 "$d/fill.env")" "$A=old"$'\n'"$B=r"
[[ $(tail -n 1 "$d/fill.env") =~ ^QDRANT_API_KEY=[0-9a-f]{64}$ ]] || fail "fill filled-then-empty: last line not filled"
check "fill filled-then-empty: line count" "$(grep -c '' "$d/fill.env" | tr -d ' ')" 3

printf '%s\n' "$A=" "$B=r" "export $A=new" >"$d/fill.env"
cp "$d/fill.env" "$d/fill.before"
fill || fail "fill empty-then-filled: keys.py failed"
cmp -s "$d/fill.before" "$d/fill.env" || fail "fill empty-then-filled: the file was changed"

printf 'NOTE=\xff\n%s=a\n' "$A" >"$d/fill.env"
cp "$d/fill.env" "$d/fill.before"
fill || fail "fill non-UTF-8: keys.py failed"
head -n 2 "$d/fill.env" | cmp -s "$d/fill.before" - || fail "fill non-UTF-8: existing bytes changed"

# ---- lib/keys.py --check compares the last assignments ---------------------------------------------------------------
same() { # same LINE... -> exit status of --check
    printf '%s\n' "$@" >"$d/same.env"
    env -u "$A" -u "$B" python3 -I -B "$root/lib/keys.py" --check "$d/same.env" >/dev/null 2>&1
    echo $?
}
check "same keys: only earlier lines equal" "$(same "$A=s" "$B=s" "$A=x" "$B=y")" 0
check "same keys: last values equal" "$(same "$A=x" "$B=y" "$A=s" "export $B='s'")" 1

# ---- lib/aetulla.sh refuses a .env it cannot read (root can read any file) -------------------------------------------
if [[ $(id -u) != 0 ]]; then
    chmod 000 "$d/repo/.env"
    out=$(aet_settings 2>&1) && fail "unreadable .env: reported success"
    [[ $out == *"cannot read"* ]] || fail "unreadable .env: got [$out]"
    chmod 600 "$d/repo/.env"
fi

# ---- lib/aetulla.sh env_merge adds only the keys .env does not set ---------------------------------------------------
merge() { HOME="$d" AET_ROOT="$d/repo" bash -c 'docker() { return 1; }; . "$AET_ROOT/lib/aetulla.sh" && env_merge'; }
printf '%s\n' 'export QDRANT_API_KEY=abc' '  SPACED = x' >"$d/repo/.env"
printf '%s\n' '# comment' 'QDRANT_API_KEY=' 'SPACED=' 'NEW=1 # note' >"$d/repo/.env.example"
check "env_merge first run" "$(merge)" "added keys: NEW"
check "env_merge export line not added again" "$(grep -c QDRANT_API_KEY "$d/repo/.env" | tr -d ' ')" 1
check "env_merge spaced line not added again" "$(grep -c SPACED "$d/repo/.env" | tr -d ' ')" 1
check "env_merge missing key added as written" "$(grep -cxF 'NEW=1 # note' "$d/repo/.env" | tr -d ' ')" 1
cp "$d/repo/.env" "$d/merge.before"
check "env_merge second run" "$(merge)" "no new keys"
cmp -s "$d/merge.before" "$d/repo/.env" || fail "env_merge second run: the file was changed"
rm "$d/repo/.env"
merge >/dev/null 2>&1 && fail "env_merge without .env: reported success"
[[ ! -e $d/repo/.env ]] || fail "env_merge without .env: the file was created"

# ---- bin/egress-check.sh derives the project name from the folder as compose does ------------------------------------
mkdir "$d/Aetulla.Test" || exit 1
got=$(ROOT=$d/Aetulla.Test; unset COMPOSE_PROJECT_NAME; eval "$(grep '^PROJECT=' "$root/bin/egress-check.sh")"; echo "$PROJECT")
check "egress-check project name" "$got" aetullatest

(( failed )) || echo "OK: envfile"
exit "$failed"
