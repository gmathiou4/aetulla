#!/usr/bin/env bash
# Y-183: the stack's containers are removed. Real lib/ from a temp copy against a fake docker.
set -u
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T=$(mktemp -d) || exit 1; trap 'rm -rf "$T"' EXIT
R=$T/repo; mkdir -p "$R" "$T/bin" "$T/home"
cp -R "$SRC/lib" "$SRC/bin" "$SRC/docker-compose.yml" "$SRC/versions.lock" "$R/"
echo AETULLA_N8N_DECIDED=1 > "$R/.env"
export FAKE_LOG="$T/calls.log"
cat > "$T/bin/docker" <<'STUB'
#!/usr/bin/env bash
case "$1" in
    inspect) [[ ${FAKE_UP:-0} != 1 ]] || { echo "img-$4"; exit 0; }
             echo; exit 1 ;;   # real docker prints an empty line for a missing container
    compose)
        f=; p=
        for a in "$@"; do [[ $p != --env-file ]] || f=$a; p=$a; done
        v=default; [[ -z $f ]] || v=$(sed -n 's/^OPENWEBUI_VERSION=//p' "$f")
        printf '{"services":{"open-webui":{"image":"owui:%s"}}}\n' "$v" ;;

    *)
        case "$1" in
            run)
                ep=; p=
                for a in "$@"; do
                    [[ $a != $'\n'* ]] || { echo "invalid reference format"; exit 125; }
                    [[ $p != --entrypoint ]] || ep=$a
                    p=$a
                done
                echo "$*" | tr '\n' ' ' >> "$FAKE_LOG" 2>&1; echo >> "$FAKE_LOG" 2>&1
                [[ ${FAKE_FAIL:-} != "$ep" ]] || exit 1
                out=; only=
                for a in "$@"; do
                    [[ $a != *:/out ]] || out=${a%:/out}
                    [[ $a != ONLY=* ]] || only=${a#ONLY=}
                done
                if [[ $ep == sh ]]; then tar czf "$out/qdrant_data.tgz" -T /dev/null; exit; fi
                for n in ${only:-webui mem0}; do
                    python3 -c 'import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); c.execute("create table t(x)"); c.commit()' "$out/$n.db"
                    [[ $n == mem0 ]] || tar czf "$out/$n-files.tgz" -T /dev/null
                done
                echo '{}' > "$out/manifest.json" ;;
            volume)
                # docker volume inspect - fake: all volumes exist
                echo '{"Name":"'$4'","Driver":"local"}' && exit 0
                ;;
        esac
        exit 0 ;;
esac
STUB
chmod +x "$T/bin/docker"
export PATH="$T/bin:$PATH" HOME="$T/home" AETULLA_HOME="$T/home/.aetulla"
unset COMPOSE_PROFILES COMPOSE_PROJECT_NAME AETULLA_CTR_PREFIX AETULLA_BACKUP_DIR
pass=0; fail=0
check() { if [[ "$2" == "$3" ]]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL $1: got [$2] want [$3]"; fi; }
aet() { ( set +u; export AET_ROOT="$R"; set -o pipefail; source "$R/lib/aetulla.sh"; "$@" ) 2>&1; }

out=$(aet require_rollback_containers); check guard-down "$? $(grep -c 'bin/aetulla up' <<< "$out")" "1 1"
out=$(FAKE_UP=1 aet require_rollback_containers); check guard-up "$?" 0

upd() {
    net_ok() { :; }; preflight() { :; }; preflight_light() { :; }; git_mode() { GIT_MODE=dev; GIT_REASON=test; }
    check_playwright_pin() { :; }; backup_create() { echo BACKUP-CALLED; return 1; }
    update_apply_pins
}
out=$(aet upd)
check update-down-refused "$(grep -c 'bin/aetulla up' <<< "$out") $(grep -c BACKUP-CALLED <<< "$out")" "1 0"
out=$(FAKE_UP=1 aet upd)
check update-with-containers "$(grep -c BACKUP-CALLED <<< "$out")" 1

check helper-image-down "$(aet helper_image)" "owui:default"

B=$HOME/.aetulla/backups
reset() { rm -rf "$B"; : > "$FAKE_LOG"; }
newest() { find "$B" -mindepth 1 -maxdepth 1 -type d -name 'manual-*' | head -1; }
v=$(sed -n 's/^OPENWEBUI_VERSION=//p' "$R/versions.lock")
reset; aet cmd_backup all >/dev/null
check down-committed-image "$(grep -c . "$FAKE_LOG") $(grep -vc "owui:$v" "$FAKE_LOG")" "2 0"
mkdir -p "$AETULLA_HOME"; echo OPENWEBUI_VERSION=9.9.9 > "$AETULLA_HOME/resolved.lock"
reset; aet cmd_backup all >/dev/null
check down-installed-image "$(grep -c . "$FAKE_LOG") $(grep -vc 'owui:9.9.9' "$FAKE_LOG")" "2 0"
rm -f "$AETULLA_HOME/resolved.lock"

reset; out=$(aet cmd_backup all); rc=$?; d=$(newest)
check down-all "$rc $(grep -c 'BACKUP OK' <<< "$out")" "0 1"
check down-files "$([[ -f "$d/webui.db" && -f "$d/mem0.db" && -f "$d/qdrant_data.tgz" ]] && echo yes) $(cat "$d/qdrant.mode")" "yes tar"
echo COMPOSE_PROFILES=n8n >> "$R/.env"
reset; aet cmd_backup all >/dev/null; rc=$?; d=$(newest)
check down-n8n "$rc $([[ -f "$d/n8n.db" && -f "$d/n8n-files.tgz" ]] && echo yes)" "0 yes"
echo AETULLA_N8N_DECIDED=1 > "$R/.env"
echo "ran down-all"

# a failed manual backup keeps its name, gets a FAILED file and names what was not saved
failed_line() { grep 'BACKUP FAILED' <<< "$out"; }

reset; export FAKE_FAIL=python3; out=$(aet cmd_backup all); rc=$?; d=$(newest)
check db-failure "$rc $([[ -f "$d/FAILED" && -f "$d/qdrant_data.tgz" ]] && echo yes)" "1 yes"
check db-failure-named "$(failed_line | grep -c 'not saved: webui mem0 (')" "1"
check db-failure-path "$(failed_line | grep -cF "$d)")" "1"

reset; export FAKE_FAIL=sh; out=$(aet cmd_backup all); rc=$?; d=$(newest)
check qdrant-failure "$rc $([[ -f "$d/FAILED" && -f "$d/webui.db" && -f "$d/mem0.db" ]] && echo yes)" "1 yes"
check qdrant-failure-named "$(failed_line | grep -c 'not saved: qdrant (')" "1"

# a failed update backup is renamed, so rollback and retention ignore it
for step in python3 sh; do
    reset; export FAKE_FAIL=$step; aet backup_create >/dev/null; rc=$?
    check "create-failure-$step" "$rc $(find "$B" -mindepth 1 -maxdepth 1 -name '2*' | grep -c .) $(find "$B" -mindepth 1 -maxdepth 1 -name 'failed-2*' | grep -c .)" "1 0 1"
done
unset FAKE_FAIL
echo "ran failures tests"
echo "passed=$pass failed=$fail"
[[ $fail -eq 0 ]]
