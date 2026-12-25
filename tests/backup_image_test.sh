#!/usr/bin/env bash
# Y-154: a container saved with docker commit must not carry the variables compose sets. Real lib/, fake docker.
# usage: /bin/bash tests/backup_image_test.sh
set -u
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
R=$T/repo; mkdir -p "$R" "$T/bin" "$T/home"
cp -R "$SRC/lib" "$SRC/docker-compose.yml" "$SRC/versions.lock" "$R/"
: > "$R/.env"
cat > "$T/bin/docker" <<'STUB'
#!/usr/bin/env bash
{ printf '[%s]' "$@"; echo; } >> "$FAKE_LOG"
case "$*" in
    compose*"config --format json"*) [[ ${FAKE_CONFIG_FAIL:-0} == 1 ]] && exit 1
        echo '{"services":{"mem0":{"image":"mem0-patched:local","environment":{"LLM_API_KEY":"old-secret-1","QDRANT_API_KEY":"old-secret-2","MADE_UP_PASSWORD":"old-secret-3","TZ":"UTC"}}}}' ;;
    "inspect -f {{.Image}} "*) echo sha256:old ;;
    "inspect -f {{.Config.Image}} "*) echo local-image ;;
    "image inspect sha256:old") [[ ${FAKE_IMAGE:-0} == 1 ]] ;;
    "image inspect -f {{.Id}} "*) echo sha256:new ;;
    volume*) exit 1 ;;
    *) exit 0 ;;
esac
STUB
chmod +x "$T/bin/docker"
export PATH="$T/bin:$PATH" HOME="$T/home" FAKE_LOG="$T/calls.log"
unset COMPOSE_PROFILES COMPOSE_PROJECT_NAME AETULLA_CTR_PREFIX AETULLA_BACKUP_DIR

pass=0; fail=0
check() { if [[ "$2" == "$3" ]]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL $1: got [$2] want [$3]"; fi; }
tally() { echo "passed=$pass failed=$fail"; }   # running total after each group: the ticket's checks read every one
run() { : > "$FAKE_LOG"; rm -rf "$T/bk"; mkdir "$T/bk"; : > "$T/bk/meta.env"
    ( set +u; export AET_ROOT="$R"; set -o pipefail; source "$R/lib/aetulla.sh"; backup_local_images "$T/bk" ) > "$T/out" 2>&1; rc=$?; }
calls() { grep -c "^\[$1\]" "$FAKE_LOG"; }

# image gone: the container is saved
run
check gone-rc "$rc" 0
tally

for n in LLM_API_KEY QDRANT_API_KEY MADE_UP_PASSWORD TZ; do
    check "blank-$n" "$(grep '^\[commit\]' "$FAKE_LOG" | grep -cF "[--change][ENV $n=]")" 1
done
tally

check no-leak "$(cat "$FAKE_LOG" "$T/out" | grep -c old-secret)" 0
check record "$(cat "$T/bk/local-images.env")" mem0=sha256:new
check tag-listed "$(grep -c ':aetulla-backup-bk$' "$T/bk/image-tags")" 1
tally

# names unreadable: fail, commit nothing
FAKE_CONFIG_FAIL=1 run
check config-fail-rc "$rc" 1
check config-fail-no-commit "$(calls commit)" 0

# image still there: tag only
FAKE_IMAGE=1 run
check kept-rc "$rc" 0
check kept-tag "$(calls tag)" 1
check kept-no-commit "$(calls commit)" 0

tally
[[ $fail -eq 0 ]]
