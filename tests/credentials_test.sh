#!/usr/bin/env bash
# Offline tests for the reader, CLI and README examples, independent of the stack and caller's .env.
set -eu
mode=${1:-all}
shell=bash
case $mode in
    exports)
        shell=${2-bash}
        if ! type -P -- "$shell" >/dev/null; then
            echo "Shell unavailable: $shell" >&2
            exit 127
        fi
        case ${shell##*/} in bash|zsh) ;; *) echo "Unsupported shell: $shell" >&2; exit 2 ;; esac ;;
    reader|cli|all|docs) ;;
    *) exit 2 ;;
esac
root=$(CDPATH= cd "$(dirname "$0")/.." && pwd)
keys=$root/lib/keys.py
command_line=(python3 -I "$keys" credentials)
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
mkdir "$T/data"
f=$T/data/.env
admin=QDRANT_API_KEY
ro=QDRANT_READ_ONLY_API_KEY
export QDRANT_API_KEY=InheritedSecret QDRANT_READ_ONLY_API_KEY=InheritedROSecret

fail() { echo "FAIL: $*" >&2; exit 1; }
metadata() {
    python3 -I -c 'import os,sys
s=os.stat(sys.argv[1]); print(s.st_mode, s.st_ino, s.st_mtime_ns)' "$f"
}
check() {
    local label=$1 want=$2 expected=$3 rc=0 before=absent
    shift 3
    if [[ -f $f ]]; then
        cp "$f" "$T/before"
        before=$(metadata)
    fi
    "${command_line[@]}" "$@" >"$T/out" 2>"$T/err" || rc=$?
    [[ $rc == "$want" ]] || fail "$label: status $rc, expected $want"
    if [[ $rc == 0 ]]; then
        printf '%s\n' "$expected" >"$T/expected"
        cmp -s "$T/expected" "$T/out" || fail "$label: stdout"
        [[ ! -s $T/err ]] || fail "$label: stderr"
    else
        [[ ! -s $T/out && -s $T/err ]] || fail "$label: error streams"
        if grep -Eq 'Secret|Traceback|kkkkkkkk|PWNED' "$T/err"; then fail "$label: unsafe diagnostic"; fi
    fi
    if [[ $before == absent ]]; then
        [[ ! -e $f ]] || fail "$label: created file"
    else
        cmp -s "$T/before" "$f" || fail "$label: changed contents"
        [[ $(metadata) == "$before" ]] || fail "$label: changed metadata"
    fi
}

check_export() {
    local label=$1
    # Start a fresh consumer for each invocation. -f also skips zsh startup files.
    env -i PATH="$PATH" LOG="$LOG" "$shell" -f -s -- "$2" "$3" "$4" \
        "${command_line[@]}" "${@:5}" <<'SHELL' || fail "$label: $shell export"
unset QDRANT_API_KEY QDRANT_READ_ONLY_API_KEY
want=$1 name=$2 value=$3
shift 3
if output=$("$@" --export); then
    [ "$want" = 0 ] || exit 1
    eval "$output" || exit 1
else
    rc=$?
    [ "$rc" = "$want" ] && [ -z "$output" ] || exit 1
fi
python3 -I -c '
import os, sys
name, value = sys.argv[1:]
keys = ("QDRANT_API_KEY", "QDRANT_READ_ONLY_API_KEY")
actual = {k: os.environ[k] for k in keys if k in os.environ}
sys.exit(actual != ({name: value} if name else {}))
' "$name" "$value"
SHELL
}

# Run every README block that sends a key, as written, against the real credential reader.
check_readme_keys() {
    local ex=$T/ex block name want
    mkdir -p "$ex/bin" "$ex/real/bin" "$ex/real/lib" "$ex/stubs" "$ex/bk/qdrant"
    cp "$root/bin/aetulla" "$ex/real/bin/"
    cp "$keys" "$root/lib/envfile.py" "$ex/real/lib/"
    : >"$ex/bk/qdrant/c1.snapshot"
    echo 'QDRANT_COLLECTION=c1' >"$ex/.env"
    # Only `credentials` is real: `backup` must not touch a stack.
    printf '%s\n' '#!/bin/sh' 'if [ "$1" = credentials ]; then exec bash real/bin/aetulla "$@"; fi' 'exit 0' >"$ex/bin/aetulla"
    printf '%s\n' '#!/bin/sh' 'exit 0' >"$ex/stubs/docker"
    cat >"$ex/stubs/curl" <<'STUB'
#!/bin/sh
echo call >>calls
while [ $# -gt 0 ]; do
    case $1 in
        -K) cat "$2" >>headers; shift ;;
        http://*) echo "$1" >>urls ;;
    esac
    shift
done
echo '{"vectors": {"size": 768}}'
STUB
    chmod +x "$ex/bin/aetulla" "$ex/stubs/docker" "$ex/stubs/curl"
    python3 -I - "$root/README.md" "$ex" <<'PY' || fail 'readme' 'table, key-in-arguments or key block check failed'
import pathlib, re, sys, textwrap
text = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
assert '-H "api-key' not in text, "key in curl arguments"
for command in ("up", "backup all", "owui bootstrap", "owui apply --dry-run", "owui apply"):
    assert f"\n| `bin/aetulla {command}` |" in text, f"missing table row: {command}"
section = text.split("## Connecting your own tools\n", 1)[1].split("\n## ", 1)[0]
# Interactive zsh does not treat # as a comment, so pasted lines must have none.
for body in re.findall(r"^```bash\n(.*?)^```$", section, re.M | re.S):
    assert "#" not in body, "comment in a paste block"
flat = " ".join(section.split())
for needed in ("always `6333`", "Other ports (tools on this computer)", "http://127.0.0.1:8765",
               "(`set -x`)", "shell profile"):
    assert needed in flat, f"missing in section: {needed}"
assert not re.search(r"\b(planned|coming soon|yet)\b", flat, re.I), "plan in section"
n = 0
for m in re.finditer(r"^([ \t]*)```bash\n(.*?)^\1```$", text, re.M | re.S):
    body = textwrap.dedent(m.group(2))
    if "-K <(" in body and "bin/aetulla credentials" in body:
        n += 1
        pathlib.Path(sys.argv[2], f"block{n}.sh").write_text(body, encoding="utf-8")
sys.exit(n != 4)
PY
    for block in "$ex"/block*.sh; do
        name=${block##*/}
        want=ReadKey
        if grep -Eq 'credentials qdrant([^-]|$)' "$block"; then want=AdminKey; fi
        printf '%s\n' "$admin=AdminKey" "$ro=ReadKey" >"$ex/real/.env"
        rm -f "$ex/headers" "$ex/urls" "$ex/calls"
        (cd "$ex" && env -i PATH="$ex/stubs:$PATH" B="$ex/bk" bash "$block" >/dev/null 2>&1) || fail "readme $name" 'block failed'
        [[ $(cat "$ex/calls") == call ]] || fail "readme $name" 'expected exactly one request'
        [[ $(cat "$ex/headers") == "header = \"api-key: $want\"" ]] || fail "readme $name" 'wrong or empty key'
        [[ $(cat "$ex/urls") == http://127.0.0.1:6333/collections* ]] || fail "readme $name" 'wrong URL'
        # A failed lookup must stop the block before any request.
        : >"$ex/real/.env"
        rm -f "$ex/headers" "$ex/calls"
        if (cd "$ex" && env -i PATH="$ex/stubs:$PATH" B="$ex/bk" bash "$block" >/dev/null 2>&1); then
            fail "readme $name" 'succeeded without a key'
        fi
        [[ ! -e $ex/calls ]] || fail "readme $name" 'request sent without a key'
        # Equal keys: a block that asks for the read-only key must stop too.
        if [[ $want == ReadKey ]]; then
            printf '%s\n' "$admin=SameKey" "$ro=SameKey" >"$ex/real/.env"
            if (cd "$ex" && env -i PATH="$ex/stubs:$PATH" B="$ex/bk" bash "$block" >/dev/null 2>&1); then
                fail "readme $name" 'succeeded with equal keys'
            fi
            [[ ! -e $ex/calls ]] || fail "readme $name" 'request sent with equal keys'
        fi
    done
}

if [[ $mode == docs ]]; then
    check_readme_keys
    echo 'Docs mode passed'
    exit 0
fi

if [[ $mode != reader ]]; then
    (
        mkdir "$T/stubs" "$T/caller"
        export LOG="$T/calls" PATH="$T/stubs:$PATH"
        for tool in docker curl; do
            printf '%s\n' '#!/bin/sh' 'echo "$0 $*" >>"$LOG"' 'exit 99' >"$T/stubs/$tool"
            chmod +x "$T/stubs/$tool"
        done
        cd "$T/caller"
        printf '%s\n' "$ro=CallerSecret" >.env
        # Relative invocation exposes any CDPATH output captured during root resolution.
        export CDPATH="$PWD"
        for install in first 'second installation'; do
            mkdir -p "$install/bin"
            cp "$root/bin/aetulla" "$install/bin/"
            cp -R "$root/lib" "$install/"
            f=$install/.env
            command_line=("$install/bin/aetulla" credentials)
            token=${install%% *}Secret
            if [[ $mode == exports || $mode == all ]]; then
                custom="-$token._~"
                printf '%s\n' "$ro=$custom" "$admin=AdminSecret" >"$f"
                check_export default 0 "$ro" "$custom"
                check_export explicit 0 "$ro" "$custom" qdrant-ro
                check_export full 0 "$admin" AdminSecret qdrant
                check_export unavailable 1 '' '' mem0
                check_export invalid 2 '' '' --unknown
                check_export conflicting 2 '' '' qdrant qdrant-ro
                printf '%s\n' "$admin=AdminSecret" >"$f"
                check_export missing-ro 1 '' ''
                printf '%s\n' "$ro=$custom" >"$f"
                check_export missing-admin 1 '' '' qdrant
                printf '%s\n' "$admin=$custom" >>"$f"
                check_export identical 1 '' '' qdrant-ro
                [[ ! -e $LOG && ! -e $T/PWNED ]] || fail cli 'stub called or input ran'
                if [[ $mode == exports ]]; then continue; fi
            fi
            printf '%s\n' "touch '$T/PWNED'" "$ro=$token" "$admin=AdminSecret" >"$f"
            check default 0 "$token"
            check explicit 0 "$token" qdrant-ro
            check admin 0 AdminSecret qdrant
            check export 0 "export $ro='$token'" --export
            check export-ro 0 "export $ro='$token'" qdrant-ro --export
            check export-admin 0 "export $admin='AdminSecret'" --export qdrant
            check unavailable 1 '' mem0
            check unknown 2 '' UnknownSecret
            check selectors 2 '' qdrant qdrant-ro
            check flags 2 '' --export --export
            printf '%s\n' "$admin=AdminSecret" >"$f"
            check no-fallback 1 ''
            check no-export-fallback 1 '' qdrant-ro --export
            rm "$f"
            check absent 1 ''
            [[ ! -e $LOG && ! -e $T/PWNED ]] || fail cli 'stub called or input ran'
        done
    )
    if [[ $mode == exports ]]; then
        echo "Credential export tests passed ($shell)"
        exit 0
    fi
    echo 'Credential CLI tests passed'
    if [[ $mode == cli ]]; then exit 0; fi
fi

printf '%s\n' "$ro=ReadSecret" "$ro=ReadSecret" >"$f"
check duplicate-identical 1 '' "$f"
grep -qF 'is repeated' "$T/err" || fail reader 'duplicate: no fix hint'
printf '%s\n' "$admin=OtherSecret" "$admin='ReadSecret'" "$ro=\"ReadSecret\"" >"$f"
check duplicate-admin 1 '' "$f" qdrant
check second-admin-equal 1 '' "$f" qdrant-ro
printf '%s\n' "$admin='ReadSecret'" "$ro=\"ReadSecret\"" >"$f"
check equal 1 '' "$f" qdrant-ro --export
grep -qF 'same as the other key' "$T/err" || fail reader 'equal keys: no fix hint'
check equal-admin 0 ReadSecret "$f" qdrant
for same in 'ReadSecret ' 'ReadSecret # note' '"ReadSecret" # note'; do
    printf '%s\n' "$admin=$same" "$ro=ReadSecret" >"$f"
    check equal-as-compose-reads 1 '' "$f"
done
for line in "export $admin=ReadSecret" "  $admin = ReadSecret"; do
    printf '%s\n' "$line" "$ro=ReadSecret" >"$f"
    check equal-other-spelling 1 '' "$f"
done
rm "$f"
check absent 1 '' "$f" qdrant-ro
grep -qF './setup.sh' "$T/err" || fail reader 'missing .env: no fix hint'
check directory 1 '' "$T/data/../data"
: >"$f"
check empty 1 '' "$f"
printf '%s\n' "$admin=AdminSecret" >"$f"
check no-fallback 1 '' "$f"
grep -qF 'is not set in .env. To create it, run: bin/aetulla up' "$T/err" || fail reader 'missing key: no fix hint'
printf '%s\n' "$ro=''" >"$f"
check quoted-empty 1 '' "$f"
grep -qF 'is not set in .env. To create it, run: bin/aetulla up' "$T/err" || fail reader 'quoted empty key: wrong fix hint'
printf '%s\n' "$ro=b" >"$f"
check missing-admin 1 '' "$f" qdrant
check minimum 0 b "$f" qdrant-ro

readkey=ReadSecret._~-09
printf '%s\n' "touch '$T/PWNED'" "$admin=\"AdminSecret\"" "$ro='$readkey'" >"$f"
chmod 640 "$f"
check default 0 "$readkey" "$f"
check explicit 0 "$readkey" "$f" qdrant-ro
check admin 0 AdminSecret "$f" qdrant
check export 0 "export $ro='$readkey'" "$f" --export
check export-ro 0 "export $ro='$readkey'" "$f" qdrant-ro --export
check export-first 0 "export $ro='$readkey'" "$f" --export qdrant-ro
check export-admin 0 "export $admin='AdminSecret'" "$f" qdrant --export
check unavailable 1 '' "$f" mem0
grep -qF 'mem0 has no API key' "$T/err" || fail reader 'mem0: no explanation'
check no-path 2 ''
check unknown 2 '' "$f" UnknownSecret
grep -qF 'Usage: bin/aetulla credentials ' "$T/err" || fail reader 'usage does not name bin/aetulla'
check empty-selector 2 '' "$f" ''
check selectors 2 '' "$f" qdrant qdrant-ro
check flags 2 '' "$f" --export --export

long=$(printf '%0255d' 0 | tr 0 k)
printf '%s\n' "$admin=$long" "$ro=\"ReadSecret\"" >"$f"
check maximum 0 "$long" "$f" qdrant
check double-quoted 0 ReadSecret "$f"
for bad in '' "''" '""' "${long}k" 'bad Secret' 'Secret;' 'Secreté' '"Secret' "'Secret\"" "\$(touch '$T/PWNED')"; do
    printf '%s\n' "$admin=$bad" "$ro=$bad" >"$f"
    check malformed 1 '' "$f" qdrant
    printf '%s\n' "$ro=$bad" >"$f"
    check malformed-ro 1 '' "$f"
done
[[ ! -e $T/PWNED ]] || fail reader 'hostile input ran'
[[ $(find "$T/data" ! -name data -print) == "$f" ]] || fail reader 'stray files'

# Exercise the original generation path and read both generated values back.
: >"$f"
python3 -I "$keys" "$f" >"$T/out" 2>"$T/err"
printf 'generated: %s, %s\n' "$admin" "$ro" >"$T/expected"
cmp "$T/expected" "$T/out"
[[ ! -s $T/err ]] || fail reader 'stderr'
a=$(grep "^$admin=" "$f" | cut -d= -f2-)
r=$(grep "^$ro=" "$f" | cut -d= -f2-)
[[ $a =~ ^[0-9a-f]{64}$ && $r =~ ^[0-9a-f]{64}$ && $a != "$r" ]] || fail reader 'generated keys'
check generated-admin 0 "$a" "$f" qdrant
check generated-ro 0 "$r" "$f" qdrant-ro
if [[ $mode == all ]]; then check_readme_keys; fi
echo 'Credential reader tests passed'
