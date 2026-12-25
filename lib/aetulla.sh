#!/usr/bin/env bash
# Shared logic for bin/aetulla (update / rollback / status / up). Sourced, never run.
#
# Rules this file enforces:
#   * The image tags in docker-compose.yml ARE the tested version set. Nothing floats.
#   * User state = .env + named volumes. Nothing here overwrites either without a backup.
#   * Never a bare `docker compose up`: services are always named (CORE_SERVICES).
#   * Health checks are READ-ONLY (no memory writes). One exception: the chat probe sends ONE short chat
#     through Open WebUI (too short to be stored), and only when its models are already resident.
#   * Ollama is upgraded or restarted only by `update --with-ollama`; otherwise we only report if it is old.
#   * No API keys needed, except the optional Open WebUI key file for the chat probe.
#     Network is optional: offline => say so and exit 0.
#   * bash 3.2 compatible (macOS): no associative arrays, no mapfile.

# --- constants ---------------------------------------------------------------
AET_ROOT="${AET_ROOT:?AET_ROOT must be set by bin/aetulla}"
# shellcheck disable=SC1091
source "$AET_ROOT/lib/profiles.sh"
# else the settings below would silently be empty instead of the stored values or their defaults
[[ ! -e "$AET_ROOT/.env" || -r "$AET_ROOT/.env" ]] || { echo "cannot read $AET_ROOT/.env: check its owner and permissions" >&2; exit 1; }
AET_COMPOSE="$AET_ROOT/docker-compose.yml"
AET_OVERRIDES=()         # compose override files, set during rollback (pins the previous images)
AET_PROJECT="${COMPOSE_PROJECT_NAME:-$(env_get "$AET_ROOT/.env" COMPOSE_PROJECT_NAME "$(basename "$AET_ROOT" | tr '[:upper:]' '[:lower:]' | LC_ALL=C tr -cd 'a-z0-9_-' | sed 's/^[-_]*//')")}"
# Container names = prefix + service name. Callers pass SERVICE names; cn() turns them into container names.
AET_CTR_PREFIX="${AETULLA_CTR_PREFIX-$(env_get "$AET_ROOT/.env" AETULLA_CTR_PREFIX)}"
cn() { echo "${AET_CTR_PREFIX}$1"; }
cns() { local s; for s in "$@"; do cn "$s"; done; }
# Settings: process env wins, then .env, then the default.
AET_BACKUP_ROOT="${AETULLA_BACKUP_DIR:-$(env_get "$AET_ROOT/.env" AETULLA_BACKUP_DIR "$HOME/.aetulla/backups")}"
AET_BACKUP_ROOT="${AET_BACKUP_ROOT/#\~/$HOME}"
AET_BACKUP_KEEP="${AETULLA_BACKUP_KEEP:-$(env_get "$AET_ROOT/.env" AETULLA_BACKUP_KEEP 3)}"
AET_MIN_FREE_KB=$((6 * 1024 * 1024))     # images (~4 GB) + a copy of the DBs
# CORE_SERVICES = everything `up` and `update` touch. voice-profile services (stt, tts) are not here on purpose.
# VERSIONED_SERVICES = the ones whose image comes from a registry.
# OPTIONAL_SERVICES: managed (status, health, `update --channel latest`) ONLY while their container exists and runs; never started or required by `up`, `ensure_stack_up`,
# rollback or versions_match_running.
# litellm is CORE exactly when the user has opted in by setting LITELLM_MASTER_KEY in .env. The aliases in litellm/config.yaml name models setup.sh does not install, so without
# the opt-in the gateway must neither be started by `aetulla up` nor required by health/rollback; with it, it is part of the stack like any other service. Listed BEFORE mem0.
# n8n is CORE exactly when its profile is on (lib/profiles.sh); otherwise it is never named to compose, so never started.
# The browser pair (playwright, web-extractor) is CORE and built exactly when COMPOSE_PROFILES lists playwright.
set_services() {
    CORE_SERVICES=(mem0_store ollama-keepalive)
    VERSIONED_SERVICES=(open-webui mem0_store ollama-keepalive)
    OPTIONAL_SERVICES=()
    if [[ -n "$(env_get "$AET_ROOT/.env" LITELLM_MASTER_KEY)" ]]; then
        CORE_SERVICES+=(litellm); VERSIONED_SERVICES+=(litellm)
    else
        OPTIONAL_SERVICES=(litellm)
    fi
    LOCAL_BUILDS=(mem0)                                   # images built here from this repo
    BROWSER_ON=0
    if in_profiles "$AET_ROOT/.env" playwright; then
        BROWSER_ON=1; CORE_SERVICES+=(playwright web-extractor); LOCAL_BUILDS+=(web-extractor playwright)
    fi
    CORE_SERVICES+=(mem0 open-webui)
    N8N_ON=0
    if n8n_enabled "$AET_ROOT/.env" "$AET_PROJECT"; then N8N_ON=1; CORE_SERVICES+=(n8n); VERSIONED_SERVICES+=(n8n); fi
}
set_services

if [[ -t 1 ]]; then C_R=$'\033[0;31m'; C_G=$'\033[0;32m'; C_Y=$'\033[1;33m'; C_0=$'\033[0m'; else C_R=; C_G=; C_Y=; C_0=; fi
ok()   { echo "${C_G}✓${C_0} $*"; }
bad()  { echo "${C_R}✗${C_0} $*"; }
warn() { echo "${C_Y}!${C_0} $*"; }
info() { echo "  $*"; }
die()  { bad "$*"; exit 1; }

# --- helpers (never eval, never print env values) ----------------------------
# The model-lock directory is bind-mounted into litellm and ollama-keepalive: it must exist BEFORE compose runs, or Docker creates it root-owned.
ensure_lock_dir() {
    local d="${AETULLA_LOCK_DIR:-$(env_get "$AET_ROOT/.env" AETULLA_LOCK_DIR "$HOME/.aetulla/locks")}"
    mkdir -p "${d/#\~/$HOME}" 2>/dev/null     # a ~ read from .env is still literal here
}
dc() {
    ensure_lock_dir
    local f args=(-f "$AET_COMPOSE")
    for f in "${AET_OVERRIDES[@]}"; do args+=(-f "$f"); done
    # channel latest: the working lockfile is an extra env file (later wins, so it overrides the
    # ${VAR:-default}s in compose). .env must then be listed explicitly: --env-file turns off auto-load.
    local envf=(); [[ -n "${AET_LOCKFILE:-}" ]] && envf=(--env-file "$AET_ROOT/.env" --env-file "$AET_LOCKFILE")
    docker compose --project-directory "$AET_ROOT" "${envf[@]}" "${args[@]}" "$@"
}
vol() { echo "${AET_PROJECT}_$1"; }
# URL for host-side calls to Ollama (containers use host.docker.internal; the host cannot resolve it).
ollama_url() { env_get "$AET_ROOT/.env" OLLAMA_BASE_URL "http://127.0.0.1:11434" | sed 's/host\.docker\.internal/127.0.0.1/'; }
net_ok() { curl -fsS -m 5 -o /dev/null "${AETULLA_CHECK_URL:-https://github.com}" 2>/dev/null; }
is_running() { [[ "$(docker inspect -f '{{.State.Running}}' "$(cn "$1")" 2>/dev/null)" == "true" ]]; }
fmt_size() { du -sh "$1" 2>/dev/null | cut -f1; }
latest_backup() { find "$AET_BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d -name '2*' 2>/dev/null | sort | tail -1; }

# --- version bookkeeping: the compose file is the source of truth --------------
# Resolved compose model as JSON. Only ever piped into extractors; it contains secrets.
# --profile replaces COMPOSE_PROFILES, so every optional profile is listed here. This only lists services, it starts nothing.
cfg_json() { dc --profile voice --profile playwright --profile n8n config --format json 2>/dev/null; }
compose_image() { # compose_image SERVICE -> image reference the tree wants
    cfg_json | S="$1" python3 -I -c 'import json,os,sys;print(json.load(sys.stdin)["services"][os.environ["S"]].get("image",""))'
}
compose_env_names() { # compose_env_names SERVICE -> names (never values) of the variables compose sets
    cfg_json | S="$1" python3 -I -c 'import json,os,sys;print("\n".join(json.load(sys.stdin)["services"][os.environ["S"]].get("environment") or {}))'
}
# docker prints an empty line for a missing container: print nothing then, so `ctr_image X || ...` stays clean
ctr_image() { local i; i=$(docker inspect -f '{{.Config.Image}}' "$(cn "$1")" 2>/dev/null) && echo "$i"; }
tag_of() { local i=${1%%@*}; echo "${i##*:}" | sed -e 's/^v//' -e 's/-noble$//'; }   # tag@sha256:... -> the tag
img_digest() { case $1 in *@sha256:*) echo "sha256:${1##*@sha256:}" ;; esac; }          # the pinned digest of an image reference, if any
optional_running() { docker inspect "$(cn "$1")" >/dev/null 2>&1 && is_running "$1"; }          # an OPTIONAL service that exists AND runs
# Name of the locally built image of a service (explicit `image:`, else compose's <project>-<service>).
local_image_name() { local i; i=$(compose_image "$1"); echo "${i:-${AET_PROJECT}-$1}"; }
# PLAYWRIGHT_VERSION baked into a container's image (Dockerfile ENV); empty if unknown.
ctr_pw_version() { docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$(cn "$1")" 2>/dev/null | sed -n 's/^PLAYWRIGHT_VERSION=//p'; }

# Playwright server and web-extractor client are built from the same build arg (reads compose JSON
# on stdin). Prints: server-arg client-arg. Fails if either is missing or the server still uses npx.
pins_from_json() {
    python3 -I -c '
import json, sys
s = json.load(sys.stdin)["services"]
cmd = s["playwright"].get("command") or ""
cmd = " ".join(cmd) if isinstance(cmd, list) else cmd
if "npx" in cmd: sys.exit("playwright command must not use npx (version would live outside the image)")
print(s["playwright"]["build"]["args"]["PLAYWRIGHT_VERSION"], s["web-extractor"]["build"]["args"]["PLAYWRIGHT_VERSION"])'
}

# Write what is installed right now: an override file that pins the old images (rollback target).
snapshot_images() { # snapshot_images OUT.yml
    local out=$1 s img
    { echo "services:"
      for s in "${VERSIONED_SERVICES[@]}"; do
          img=$(ctr_image "$s"); [[ -n "$img" ]] && printf '  %s:\n    image: %s\n' "$s" "$img"
      done
      # Legacy install (before playwright was a local build): registry image + npx command.
      # restore_local_images does not cover it; do_rollback adds the matching command.
      img=$(ctr_image playwright)
      [[ "$img" == mcr.microsoft.com/playwright:* ]] && printf '  playwright:\n    image: %s\n' "$img"; } > "$out"
}
versions_match_running() { # 0 if every core container runs the images/versions the tree pins
    local c want
    for c in "${CORE_SERVICES[@]}"; do is_running "$c" || return 1; done
    for c in "${VERSIONED_SERVICES[@]}"; do
        [[ "$(ctr_image "$c")" == "$(compose_image "$c")" ]] || return 1
    done
    (( BROWSER_ON )) || return 0
    want=$(cfg_json | pins_from_json | cut -d' ' -f1)
    for c in playwright web-extractor; do [[ "$(ctr_pw_version "$c")" == "$want" ]] || return 1; done
}

# --- git guard (dev checkouts never move) ----------------------------------
# Sets GIT_MODE=release|dev and GIT_REASON.
git_mode() {
    local tag
    if ! git -C "$AET_ROOT" rev-parse --git-dir >/dev/null 2>&1; then GIT_MODE=dev; GIT_REASON="not a git checkout"; return; fi
    if ! tag=$(git -C "$AET_ROOT" describe --exact-match --tags HEAD 2>/dev/null); then
        GIT_MODE=dev; GIT_REASON="not on a release tag (HEAD $(git -C "$AET_ROOT" rev-parse --short HEAD))"; return
    fi
    if [[ -n "$(git -C "$AET_ROOT" status --porcelain --untracked-files=no)" ]]; then
        GIT_MODE=dev; GIT_REASON="uncommitted changes on $tag"; return
    fi
    GIT_MODE=release; GIT_REASON="on release tag $tag"
}

# --- preflight ------------------------------------------------------------
check_ollama() { curl -fsS -m 5 "$(ollama_url)/api/version" >/dev/null 2>&1; }

check_playwright_pin() {
    local server client img have
    read -r server client < <(cfg_json | pins_from_json) || { bad "cannot read Playwright pins from docker-compose.yml"; return 1; }
    [[ -n "$server" && "$server" == "$client" ]] || { bad "Playwright build args disagree: server=$server web-extractor=$client"; return 1; }
    img=$(compose_image open-webui)
    docker image inspect "$img" >/dev/null 2>&1 || docker pull -q "$img" >/dev/null 2>&1 \
        || { bad "cannot get $img to verify its Playwright version"; return 1; }
    have=$(docker run --rm --network none --entrypoint python3 "$img" \
        -c 'import importlib.metadata as m;print(m.version("playwright"))' 2>/dev/null)
    if [[ "$have" != "$server" ]]; then
        bad "Playwright mismatch: compose builds $server, $img bundles ${have:-?}"; return 1
    fi
    ok "Playwright $server: server image, web-extractor client and Open WebUI's bundled client agree"
}

preflight_light() {
    docker info >/dev/null 2>&1 || die "Docker daemon is not reachable (start Docker / Docker Desktop)"
    [[ -f "$AET_ROOT/.env" ]] || die ".env missing — run setup.sh first"
}
preflight() {
    preflight_light
    check_ollama || die "Ollama not reachable at $(ollama_url) (start it: open the Ollama app, or on Linux: sudo systemctl start ollama)"
    mkdir -p "$AET_BACKUP_ROOT" && chmod 700 "$AET_BACKUP_ROOT" 2>/dev/null
    local free; free=$(df -Pk "$AET_BACKUP_ROOT" | awk 'NR==2{print $4}')
    (( free >= AET_MIN_FREE_KB )) || die "need >= 6 GB free in $AET_BACKUP_ROOT (have $((free/1024/1024)) GB)"
    ok "preflight: docker up, Ollama reachable, $((free/1024/1024)) GB free"
}

# --- .env merge: add keys new in .env.example, never touch existing ones --
env_merge() {
    [[ -f "$AET_ROOT/.env.example" ]] || { echo "no .env.example"; return 0; }
    LIB="$AET_ROOT/lib" ENV="$AET_ROOT/.env" EX="$AET_ROOT/.env.example" python3 -I - <<'PY'
import os, sys, datetime
sys.path.insert(0, os.environ["LIB"])
import envfile
have = {name for _, name, _ in envfile.assignments(envfile.load(os.environ["ENV"]))}
example = envfile.load(os.environ["EX"])
new = [(index, name) for index, name, _ in envfile.assignments(example) if name not in have]
if new:
    with open(os.environ["ENV"], "a", encoding="utf-8", errors="surrogateescape") as f:
        f.write(f"\n# added by aetulla update {datetime.date.today()}\n")
        f.writelines(example[index] + "\n" for index, _ in new)
    print("added keys: " + ", ".join(name for _, name in new))
else:
    print("no new keys")
PY
}

# --- locally built images in backups ---------------------------------------
# A rebuild moves the image name; Docker (containerd image store) then deletes the old image even while a container
# runs from it. So every backup holds its images under its own tag, listed in BK/image-tags.
img_repo() { local i=${1%%@*}; [[ ${i##*/} != *:* ]] || i=${i%:*}; echo "$i"; }
keep_image() { # keep_image SERVICE IMAGE_ID BK
    local tag; tag="$(img_repo "$(local_image_name "$1")"):aetulla-backup-$(basename "$3")"
    docker tag "$2" "$tag" && echo "$tag" >> "$3/image-tags"
}
backup_local_images() { # backup_local_images BK : record what each locally built service RUNS; any failure fails the backup
    local BK=$1 s c id tag n names blank
    : > "$BK/local-images.env"
    for s in "${LOCAL_BUILDS[@]}"; do
        c=$(cn "$s")
        docker inspect "$c" >/dev/null 2>&1 || { warn "$s: no container — its image is not in this backup"; continue; }
        [[ "$(ctr_image "$s")" != mcr.microsoft.com/playwright:* ]] || continue     # legacy registry image: images.prev.yml has it
        id=$(docker inspect -f '{{.Image}}' "$c") || { bad "$s: cannot read the running image"; return 1; }
        if docker image inspect "$id" >/dev/null 2>&1; then
            keep_image "$s" "$id" "$BK" || { bad "$s: could not tag the running image"; return 1; }
        else   # already rebuilt since this container started: the only copy left is the container itself
            tag="$(img_repo "$(local_image_name "$s")"):aetulla-backup-$(basename "$BK")"
            # commit copies the container's environment, secrets included: blank all that compose sets again at start
            names=$(compose_env_names "$s") && [[ -n "$names" ]] || { bad "$s: cannot read its variable names from compose, container not saved"; return 1; }
            blank=(); for n in $names; do blank+=(--change "ENV $n="); done
            docker commit "${blank[@]}" "$c" "$tag" >/dev/null && echo "$tag" >> "$BK/image-tags" &&
                id=$(docker image inspect -f '{{.Id}}' "$tag") || { bad "$s: the running image is gone and the container could not be saved"; return 1; }
            warn "container $c: its image no longer exists (rebuilt since it started) — saved the container itself with docker commit"
        fi
        echo "$s=$id" >> "$BK/local-images.env"
        # rollback restores this image: record whether it has the Y-161 Host/Origin guard (and sends the Qdrant key)
        if [[ $s == mem0 ]] && docker run --rm --network none --entrypoint test "$id" -f /usr/src/openmemory/app/local_guard.py 2>/dev/null; then
            echo "MEM0_GUARD=1" >> "$BK/meta.env"
        fi
    done
    echo "LOCAL_IMAGES=1" >> "$BK/meta.env"
}
drop_backup_images() { # drop_backup_images BK : before a pruned backup is deleted
    local t s
    if [[ -f "$1/image-tags" ]]; then
        while read -r t; do docker image rm "$t" >/dev/null 2>&1 || warn "could not remove image tag $t"; done < "$1/image-tags"
    fi
    for s in mem0 web-extractor playwright; do docker image rm "aetulla-rollback/$s:$(basename "$1")" >/dev/null 2>&1; done   # tags of earlier releases
    return 0
}
local_images_usable() { # local_images_usable BK : refuse BEFORE anything is stopped
    local s id
    grep -q '^LOCAL_IMAGES=1' "$1/meta.env" 2>/dev/null || warn "this backup has no full image record: locally built images may NOT be restored"
    [[ -f "$1/local-images.env" ]] || return 0
    while IFS='=' read -r s id; do
        [[ -z "$s" ]] || docker image inspect "$id" >/dev/null 2>&1 || { bad "the $s image recorded in this backup no longer exists"; return 1; }
    done < "$1/local-images.env"
}
verify_local_images() { # verify_local_images BK [SERVICE...] : the containers run the recorded image ids
    local bk=$1 s id have rc=0; shift
    [[ -f "$bk/local-images.env" ]] || return 0
    while IFS='=' read -r s id; do
        [[ -n "$s" ]] || continue
        [[ $# -eq 0 || " $* " == *" $s "* ]] || continue
        have=$(docker inspect -f '{{.Image}}' "$(cn "$s")" 2>/dev/null)
        [[ "$have" == "$id" ]] || { bad "$s runs ${have:0:19}, the backup recorded ${id:0:19}"; rc=1; }
    done < "$bk/local-images.env"
    return $rc
}

# --- backup ---------------------------------------------------------------
helper_image() { ctr_image open-webui || compose_image open-webui; }
vol_exists() { docker volume inspect "$(vol "$1")" >/dev/null 2>&1; }

backup_dbs() { # backup_dbs DIR ["webui mem0 n8n"]  (empty list = whatever exists) -> manifest.json, DB copies, file tgz
    local BK=$1 only=${2:-} helper cold=() mounts=() n
    helper=$(helper_image)
    for n in open-webui:webui mem0:mem0 n8n:n8n; do
        is_running "${n%%:*}" || cold+=("${n##*:}")
    done
    vol_exists open-webui_data && mounts+=(-v "$(vol open-webui_data):/v/webui")
    vol_exists mem0_data       && mounts+=(-v "$(vol mem0_data):/v/mem0")
    # a disabled n8n is skipped; `backup n8n` by name still copies its data (nothing is started)
    if (( N8N_ON )) || [[ " $only " == *" n8n "* ]]; then vol_exists n8n_data && mounts+=(-v "$(vol n8n_data):/v/n8n"); fi
    # Always the sqlite3 backup API (lib/dbfp.py): one self-contained file per DB, no WAL.
    # Running service => backed up through its live file; stopped => from a private copy.
    docker run --rm -i --network none --user 0 --entrypoint python3 "${mounts[@]}" -v "$BK:/out" \
        -v "$AET_ROOT/lib/dbfp.py:/lib/dbfp.py:ro" -e PYTHONPATH=/lib \
        -e COLD="$(IFS=,; echo "${cold[*]}")" -e ONLY="$only" -e OWNER="$(id -u):$(id -g)" "$helper" - <<'PY' || return 1
import os, json, tarfile
import dbfp
cold = set(filter(None, os.environ["COLD"].split(",")))
jobs = [("webui", "/v/webui/webui.db"), ("mem0", "/v/mem0/openmemory.db"), ("n8n", "/v/n8n/database.sqlite")]
only = set(os.environ.get("ONLY", "").split())
man = {}
for name, src in jobs:
    if only and name not in only:
        continue
    if not os.path.exists(src):
        if only:
            raise SystemExit(f"{name}: database not found")       # asked for by name: missing is a failure
        continue
    dst = f"/out/{name}.db"
    dbfp.backup_db(src, dst, live=name not in cold)
    fp = dbfp.fingerprint(dst)
    fp["bytes"] = os.path.getsize(dst)
    man[name] = fp
files = {}
if os.path.isdir("/v/webui") and (not only or "webui" in only):
    with tarfile.open("/out/webui-files.tgz", "w:gz") as t:
        for d in ("uploads", "vector_db"):
            p = f"/v/webui/{d}"
            if os.path.isdir(p):
                t.add(p, arcname=d)
                files[d] = sum(os.path.getsize(os.path.join(r, f)) for r, _, fs in os.walk(p) for f in fs)
man["_files_bytes"] = files
# n8n: everything in its volume except the DB, notably `config` (the encryptionKey). Mode 600, names/sizes only.
man["_n8n_files"] = (dbfp.backup_files_except("/v/n8n", "/out/n8n-files.tgz")
                     if os.path.isdir("/v/n8n") and (not only or "n8n" in only) else {})
json.dump(man, open("/out/manifest.json", "w"), indent=1)
for r, ds, fs in os.walk("/out"):
    for x in ds + fs: os.chown(os.path.join(r, x), *map(int, os.environ["OWNER"].split(":")))
bad = [n for n, v in man.items() if not n.startswith("_") and v["integrity"] != "ok"]
raise SystemExit(f"integrity_check failed: {bad}" if bad else 0)
PY
}

# Qdrant API keys (Y-161). A key is never on a command line and never printed: curl reads it from a file descriptor.
qd_key() { env_get "$AET_ROOT/.env" QDRANT_API_KEY; }                  # admin: snapshots, restore
qd_ro_key() { env_get "$AET_ROOT/.env" QDRANT_READ_ONLY_API_KEY; }     # everything that only reads
qd_curl() { curl -K <(printf 'header = "api-key: %s"\n' "$(qd_key)") "$@"; }

backup_qdrant() { # backup_qdrant DIR -> one snapshot per collection (running) or a volume tar (stopped)
    local BK=$1 helper
    helper=$(helper_image)
    # Qdrant is part of EVERY backup: while running, one API snapshot per collection (consistent, no
    # downtime) plus qdrant.state (collection / exact point count / vector config) so a restore can be
    # verified; a stopped store is tarred instead. The server-side snapshot is deleted once downloaded.
    local q snap cl before
    q="http://127.0.0.1:$(env_get "$AET_ROOT/.env" QDRANT_HTTP_PORT 6333)"
    if is_running mem0_store; then
        local t=0
        until qd_ready; do
            sleep 2; t=$((t + 2))
            [[ $t -lt 60 ]] || { bad "qdrant is running but not ready after ${t}s — not copying a live volume"; return 1; }
        done
        mkdir -p "$BK/qdrant"
        before=$(qd_state) || { bad "qdrant: cannot read collections"; return 1; }
        for cl in $(printf '%s\n' "$before" | cut -d' ' -f1); do
            if snap=$(qd_curl -fsS -m 300 -X POST "$q/collections/$cl/snapshots" | python3 -I -c 'import sys,json;print(json.load(sys.stdin)["result"]["name"])') &&
               qd_curl -fsS -m 600 -o "$BK/qdrant/$cl.snapshot" "$q/collections/$cl/snapshots/$snap"; then
                qd_curl -fsS -m 30 -X DELETE "$q/collections/$cl/snapshots/$snap" >/dev/null 2>&1
            else
                bad "qdrant snapshot of collection '$cl' failed"; return 1
            fi
        done
        # the state is the restore's yardstick: it must be readable and match what was there when the snapshots began
        qd_state > "$BK/qdrant.state" && [[ "$(cat "$BK/qdrant.state")" == "$before" ]] ||
            { bad "qdrant became unreadable or changed during the backup — run it again"; return 1; }
        echo "snapshot" > "$BK/qdrant.mode"
    elif vol_exists qdrant_data; then
        if docker run --rm --network none --user 0 --entrypoint sh -v "$(vol qdrant_data):/v:ro" -v "$BK:/out" "$helper" \
            -c "tar czf /out/qdrant_data.tgz -C /v . && chown $(id -u):$(id -g) /out/qdrant_data.tgz"; then
            echo "tar" > "$BK/qdrant.mode"
        else
            bad "qdrant volume tar failed"; return 1
        fi
    fi
}

backup_create() { # sets BK; writes meta.env, manifest.json, DB copies, files tgz, qdrant, images.prev.yml
    BK="$AET_BACKUP_ROOT/$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$BK" && chmod 700 "$BK"
    { backup_dbs "$BK" && backup_qdrant "$BK"; } ||
        { mv "$BK" "$AET_BACKUP_ROOT/failed-$(basename "$BK")"; return 1; }
    local coll
    coll=$(env_get "$AET_ROOT/.env" QDRANT_COLLECTION openmemory_default)
    { echo "TS=$(basename "$BK")"; echo "GIT_MODE=$GIT_MODE"; echo "PREV_GIT_REF=$(git -C "$AET_ROOT" rev-parse HEAD 2>/dev/null)"
      echo "QDRANT_COLLECTION=$coll"; echo "PREV_QDRANT_IMAGE=$(ctr_image mem0_store)"; echo "PREV_PLAYWRIGHT=$(ctr_pw_version playwright)"; } > "$BK/meta.env"
    cp -p "$AET_ROOT/.env" "$BK/.env.bak"; chmod 600 "$BK/.env.bak"   # never in the repo root
    # keep the images local builds were running, so rollback needs no rebuild/network
    # the lock that belongs to these images; releases before Y-151 also read the .src file
    { cp "$(eff_lock)" "$BK/versions.prev.lock" && eff_lock > "$BK/versions.prev.lock.src" && backup_local_images "$BK"; } ||
        { drop_backup_images "$BK"; mv "$BK" "$AET_BACKUP_ROOT/failed-$(basename "$BK")"; return 1; }
    snapshot_images "$BK/images.prev.yml"
    # retention: newest N survive (portable: no GNU head -n -N)
    find "$AET_BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d -name '2*' | sort -r | tail -n +$((AET_BACKUP_KEEP + 1)) | while read -r old; do drop_backup_images "$old"; rm -rf "$old"; done
    ok "backup $BK ($(fmt_size "$BK"))"
    python3 -I - "$BK/manifest.json" <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))
for k, v in m.items():
    if k == "_files_bytes":
        print("    open-webui files: " + (", ".join(f"{d}={b/1e6:.1f} MB" for d, b in v.items()) or "none"))
    elif k == "_n8n_files":
        print("    n8n files (excl. DB, mode 600): " + (", ".join(f"{n} {b/1e3:.1f} kB" for n, b in v.items()) or "none"))
        if v and "config" not in v:
            print("    ! n8n volume has no 'config' file: the key then only exists in N8N_ENCRYPTION_KEY (.env)")
    else:
        print(f"    {k}.db  {v['bytes']/1e6:6.1f} MB  logical {v['logical'][:12]}  integrity {v['integrity']}  schema {v['version']}  tables {len(v['tables'])}")
PY
    # Qdrant: what is in this backup, with sizes and the counts a restore must reproduce
    local f c
    if [[ -d "$BK/qdrant" ]]; then
        for f in "$BK"/qdrant/*.snapshot; do
            [[ -e "$f" ]] || continue
            c=$(basename "$f" .snapshot)
            printf '    qdrant/%s  %s  %s\n' "$c" "$(fmt_size "$f")" "$(grep "^$c " "$BK/qdrant.state" 2>/dev/null | cut -d' ' -f2- | cut -c1-90)"
        done
        [[ -s "$BK/qdrant.state" ]] || warn "qdrant.state is empty (no collections yet?)"
    elif [[ -f "$BK/qdrant_data.tgz" ]]; then
        printf '    qdrant volume tar  %s\n' "$(fmt_size "$BK/qdrant_data.tgz")"
    else
        warn "NO Qdrant data in this backup (store not running and no qdrant_data volume)"
    fi
}

# --- `aetulla backup <target>`: THE way to back up before any change --------------------------------
# backup AND verify in one command; exit 0 only if every requested part exists, is non-empty and reads back.
# Writes manual-<time>-<target>/ : never rotated by update's retention, never picked up by `rollback`.
backup_verify() { # backup_verify DIR TARGET...
    local dir=$1; shift
    python3 -I - "$dir" "$@" <<'PY'
import json, os, sqlite3, sys, tarfile
d, targets = sys.argv[1], sys.argv[2:]
def need(name):
    p = os.path.join(d, name)
    if not (os.path.isfile(p) and os.path.getsize(p) > 0):
        sys.exit(f"missing or empty: {name}")
    return p
def readable_tar(p):
    try:
        with tarfile.open(p) as t:
            t.getmembers()
    except (tarfile.TarError, OSError, EOFError):
        sys.exit(f"not readable: {os.path.basename(p)}")
for t in targets:
    if t == "qdrant":
        mode = open(need("qdrant.mode")).read().strip()
        files = [need("qdrant_data.tgz")] if mode == "tar" else [
            need(os.path.join("qdrant", f)) for f in sorted(os.listdir(os.path.join(d, "qdrant"))) if f.endswith(".snapshot")]
        if not files:
            sys.exit("qdrant: no collection snapshot")
        for f in files:
            readable_tar(f)
        print(f"  qdrant: {len(files)} archive(s) readable")
    else:
        db = need(f"{t}.db")
        r = sqlite3.connect(f"file:{db}?mode=ro&immutable=1", uri=True).execute("pragma integrity_check").fetchone()[0]
        if r != "ok":
            sys.exit(f"{t}: integrity_check {r}")
        extra = {"webui": "webui-files.tgz", "n8n": "n8n-files.tgz"}.get(t)
        if extra:
            readable_tar(need(extra))
        print(f"  {t}: integrity ok, {os.path.getsize(db) / 1e6:.1f} MB" + (f", {extra} readable" if extra else ""))
PY
}
cmd_backup() {
    local targets=() dbs=() t dir
    case "${1:-}" in
        webui|mem0|qdrant|n8n) targets=("$1") ;;
        all) targets=(webui mem0 qdrant)
             if (( N8N_ON )); then targets+=(n8n); else info "n8n: disabled — skipped (bin/aetulla backup n8n copies its data anyway)"; fi ;;
        *) echo "usage: aetulla backup <webui|mem0|qdrant|n8n|all>"; return 2 ;;
    esac
    [[ $# -eq 1 ]] || { echo "usage: aetulla backup <webui|mem0|qdrant|n8n|all>"; return 2; }
    preflight_light
    use_effective_lock     # container missing: the helper image must be the installed one, not the compose default
    umask 077
    dir="$AET_BACKUP_ROOT/manual-$(date +%Y%m%d-%H%M%S)-$1"
    mkdir -p "$AET_BACKUP_ROOT" && mkdir "$dir" || { bad "cannot create $dir"; return 1; }
    for t in "${targets[@]}"; do [[ $t == qdrant ]] || dbs+=("$t"); done
    # one failed part must not stop the others, and every unsaved part is named
    local rc=0 missed=
    (( ${#dbs[@]} == 0 )) || backup_dbs "$dir" "${dbs[*]}" || rc=1
    if [[ " ${targets[*]} " == *" qdrant "* ]]; then backup_qdrant "$dir" || missed=" qdrant"; fi
    for t in "${targets[@]}"; do
        [[ " $missed " == *" $t "* ]] || backup_verify "$dir" "$t" || missed="$missed $t"
    done
    if (( rc == 0 )) && [[ -z "$missed" ]]; then
        ok "BACKUP OK $dir"
    else
        : > "$dir/FAILED"; bad "BACKUP FAILED, not saved:${missed:- (see the error above)} (kept for inspection: $dir) — do not make the change"; return 1
    fi
}

# --- restore (used by rollback) --------------------------------------------
# Put the locally built images (mem0, web-extractor, playwright) back under their compose names.
restore_local_images() { # restore_local_images BK
    local s id img rc=0
    [[ -f "$1/local-images.env" ]] || return 0
    while IFS='=' read -r s id; do
        [[ -n "$s" ]] || continue
        img=$(local_image_name "$s")
        docker tag "$id" "$img" || { bad "could not retag the $s image as $img"; rc=1; }
    done < "$1/local-images.env"
    return $rc
}
restore_lock() { # restore_lock BK : the next `up` must start the versions that belong to the restored data
    local prev="$1/versions.prev.lock"
    if [[ -f "$prev" ]]; then
        if [[ "$(cat "$prev")" == "$(cat "$AET_LOCK_COMMITTED")" ]]; then
            rm -f "$AET_LOCK_RESOLVED" || return 1        # versions.lock already says the same
        else
            mkdir -p "$AET_STATE" && cp "$prev" "$AET_LOCK_RESOLVED.tmp" && chmod 600 "$AET_LOCK_RESOLVED.tmp" &&
                mv "$AET_LOCK_RESOLVED.tmp" "$AET_LOCK_RESOLVED" || return 1
        fi
    fi
    use_effective_lock
    hw_bump "$(eff_lock)" reset      # the DBs were restored too: the high-water mark follows the restored lock
}
restore_data() { # restore_data BK  (stack must be stopped). Hard gate: logical hash == manifest BEFORE start.
    local bk=$1 helper mounts=()
    helper=$(helper_image)
    vol_exists open-webui_data && mounts+=(-v "$(vol open-webui_data):/v/webui")
    vol_exists mem0_data       && mounts+=(-v "$(vol mem0_data):/v/mem0")
    (( N8N_ON )) && vol_exists n8n_data && mounts+=(-v "$(vol n8n_data):/v/n8n")
    docker run --rm -i --network none --user 0 --entrypoint python3 "${mounts[@]}" -v "$bk:/bk:ro" \
        -v "$AET_ROOT/lib/dbfp.py:/lib/dbfp.py:ro" -e PYTHONPATH=/lib -e ONLY="${RESTORE_ONLY:-}" -e N8N_ON="$N8N_ON" "$helper" - <<'PY'
import os, json, shutil, tarfile
import dbfp
man = json.load(open("/bk/manifest.json"))
dest = {"webui": "/v/webui/webui.db", "mem0": "/v/mem0/openmemory.db", "n8n": "/v/n8n/database.sqlite"}
only = set(filter(None, os.environ.get("ONLY", "").split(",")))   # RESTORE_ONLY=webui: touch that service's data only
rc = 0
for name, v in man.items():
    if name not in dest or (only and name not in only): continue
    if name == "n8n" and os.environ["N8N_ON"] != "1":
        print("    n8n: disabled — its data is left as it is"); continue
    d = dest[name]
    def drop_journals():
        for sfx in ("-wal", "-shm"):                  # stale journals from the failed run
            if os.path.exists(d + sfx): os.remove(d + sfx)
    drop_journals()
    shutil.copyfile(f"/bk/{name}.db", d)
    drop_journals()
    ok, fp = dbfp.check_restored(d, v)
    rc |= (not ok)
    print(f"    {name}.db restored: logical {fp['logical'][:12]} {'== manifest' if ok else '!= MANIFEST ' + v['logical'][:12]}  integrity {fp['integrity']}")
if os.path.exists("/bk/webui-files.tgz") and (not only or "webui" in only):
    for sub in ("uploads", "vector_db"):             # move aside, extract, drop aside only on success
        p = f"/v/webui/{sub}"
        if os.path.exists(p): os.rename(p, p + ".aside")
    with tarfile.open("/bk/webui-files.tgz") as t: t.extractall("/v/webui")
    for sub in ("uploads", "vector_db"):
        if os.path.exists(f"/v/webui/{sub}.aside"): shutil.rmtree(f"/v/webui/{sub}.aside")
if os.path.exists("/bk/n8n-files.tgz") and os.environ["N8N_ON"] == "1" and (not only or "n8n" in only):
    print("    n8n files restored: " + ", ".join(dbfp.restore_files("/bk/n8n-files.tgz", "/v/n8n")))
raise SystemExit(rc)
PY
}

# Hard gate once services are healthy (read-only mounts, temp copies): integrity ok, same schema
# version, no table with fewer rows than the backup. The logical hash is informational: any
# service may write on boot, so "changed since restore" is reported, never a failure.
verify_after_health() { # verify_after_health BK
    local bk=$1 helper mounts=() i rc=1
    helper=$(helper_image)
    vol_exists open-webui_data && mounts+=(-v "$(vol open-webui_data):/v/webui:ro")
    vol_exists mem0_data       && mounts+=(-v "$(vol mem0_data):/v/mem0:ro")
    (( N8N_ON )) && vol_exists n8n_data && mounts+=(-v "$(vol n8n_data):/v/n8n:ro")
    for i in 1 2 3; do      # a copy taken while a service writes can be torn: retry before failing
        docker run --rm -i --network none --user 0 --entrypoint python3 "${mounts[@]}" -v "$bk:/bk:ro" \
            -v "$AET_ROOT/lib/dbfp.py:/lib/dbfp.py:ro" -e PYTHONPATH=/lib -e N8N_ON="$N8N_ON" "$helper" - <<'PY'
import json, os
import dbfp
man = json.load(open("/bk/manifest.json"))
live = {"webui": "/v/webui/webui.db", "mem0": "/v/mem0/openmemory.db", "n8n": "/v/n8n/database.sqlite"}
rc = 0
for name, v in man.items():
    if name not in live or (name == "n8n" and os.environ["N8N_ON"] != "1"): continue
    problems, changed, fp = dbfp.check_after_healthy(live[name], v)
    rc |= bool(problems)
    print(f"    {name}.db: integrity {fp['integrity']}, schema {fp['version']} (backup {v['version']}), "
          f"{'FAIL: ' + '; '.join(problems) if problems else 'no table lost rows'}; changed since restore: {'yes' if changed else 'no'}")
raise SystemExit(rc)
PY
        rc=$?; [[ $rc -eq 0 ]] && break; sleep 2
    done
    return $rc
}

# Qdrant restore (rollback). Every step is checked: a failure names what failed and reaches the exit code.
qd_backup_usable() { # qd_backup_usable BK : refuse BEFORE anything is stopped or deleted
    local bk=$1 c rest f
    [[ -s "$bk/images.prev.yml" ]] || { bad "$bk has no images.prev.yml: not an update backup"; return 1; }
    case $(cat "$bk/qdrant.mode" 2>/dev/null) in
        tar) tar tzf "$bk/qdrant_data.tgz" >/dev/null 2>&1 || { bad "qdrant: qdrant_data.tgz is missing or unreadable"; return 1; } ;;
        snapshot)
            [[ -f "$bk/qdrant.state" ]] || { bad "qdrant: the backup has no qdrant.state"; return 1; }
            while read -r c rest; do
                [[ -s "$bk/qdrant/$c.snapshot" ]] || { bad "qdrant: no snapshot of collection '$c' in the backup"; return 1; }
            done < "$bk/qdrant.state"
            for f in "$bk"/qdrant/*.snapshot; do
                [[ -e "$f" ]] || continue
                c=$(basename "$f" .snapshot)
                grep -q "^$c " "$bk/qdrant.state" || { bad "qdrant: collection '$c' is missing from qdrant.state"; return 1; }
            done ;;
        *) bad "qdrant: this backup holds no Qdrant data"; return 1 ;;
    esac
}

QD_SPACE_MARGIN_KB=$((1024 * 1024))
qd_space_ok() { # qd_space_ok BK : room for the safety copy (worst case: uncompressed) before anything is stopped
    local bk=$1 used free
    vol_exists qdrant_data || return 0
    used=$(docker run --rm --network none --user 0 --entrypoint du -v "$(vol qdrant_data):/v:ro" "$(helper_image)" -sk /v | cut -f1)
    free=$(df -Pk "$bk" | awk 'NR==2 {print $4}')
    [[ $used =~ ^[0-9]+$ && $free =~ ^[0-9]+$ ]] || { bad "qdrant: cannot measure the data size or the free disk space"; return 1; }
    (( free >= used + QD_SPACE_MARGIN_KB )) ||
        { bad "qdrant: not enough disk space for the safety copy: need $(( (used + QD_SPACE_MARGIN_KB) / 1024 )) MB free for $bk, have $(( free / 1024 )) MB"; return 1; }
}

# Stack stopped on entry. On success Qdrant runs the backup's image (AET_OVERRIDES) with exactly the backup's data.
# The storage is emptied first: an older Qdrant can not read storage a newer one has migrated. A copy is kept.
restore_qdrant() { # restore_qdrant BK
    local BK=$1 mode keep want have c rest code body now t=0    # BK is what qd_tar/qd_untar read
    mode=$(cat "$BK/qdrant.mode")
    ! is_running mem0_store || { bad "qdrant: still running — not touching its data"; return 1; }
    if vol_exists qdrant_data; then
        keep="qdrant_before_rollback-$(date +%Y%m%d-%H%M%S).tgz"
        qd_tar "$keep" && tar tzf "$BK/$keep" >/dev/null 2>&1 ||
            { bad "qdrant: could not save the current data first — nothing deleted"; return 1; }
    fi
    if [[ $mode == tar ]]; then
        qd_untar qdrant_data.tgz || { bad "qdrant: unpacking qdrant_data.tgz failed"; return 1; }
    elif vol_exists qdrant_data; then
        docker run --rm --network none --user 0 --entrypoint sh -v "$(vol qdrant_data):/v" "$(helper_image)" \
            -c 'find /v -mindepth 1 -delete' || { bad "qdrant: could not empty the storage"; return 1; }
    fi
    dc up -d --no-deps --no-build mem0_store >/dev/null 2>&1 || { bad "qdrant: could not start the previous version"; return 1; }
    until qd_ready; do
        sleep 2; t=$((t + 2))
        [[ $t -lt 120 ]] || { bad "qdrant: not ready after ${t}s"; return 1; }
    done
    want=$(env_get "$BK/meta.env" PREV_QDRANT_IMAGE); have=$(ctr_image mem0_store)
    [[ -z "$want" || "$have" == "$want" ]] || { bad "qdrant: started $have, the backup was made with $want"; return 1; }
    [[ $mode == snapshot ]] || return 0
    body=$(mktemp)
    while read -r c rest <&3; do
        code=$(qd_curl -sS -m 600 -o "$body" -w '%{http_code}' -X POST -F "snapshot=@$BK/qdrant/$c.snapshot" \
            "$(qd_url)/collections/$c/snapshots/upload?priority=snapshot&wait=true") && [[ $code == 200 ]] ||
            { bad "qdrant: restoring collection '$c' failed (HTTP ${code:-none}) $(head -c 300 "$body")"; rm -f "$body"; return 1; }
    done 3< "$BK/qdrant.state"
    rm -f "$body"
    now=$(qd_state) || { bad "qdrant: cannot read collections after the restore"; return 1; }
    if [[ "$now" != "$(cat "$BK/qdrant.state")" ]]; then
        while read -r c rest <&3; do
            have=$(printf '%s\n' "$now" | grep "^$c " || echo "$c missing")
            [[ "$have" == "$c $rest" ]] || bad "qdrant: collection '$c' differs — backup: $rest  now: ${have#* }"
        done 3< "$BK/qdrant.state"
        bad "qdrant: restored collections do not match the backup"; return 1
    fi
    info "qdrant restored and verified: $(sed 's/ vectors=.*//' "$BK/qdrant.state" | tr '\n' ';')"
}

# --- health checks (READ-ONLY) -------------------------------------------
FAILED=()
DEGRADED=()              # optional services that run but are not healthy: only `status` reports them (exit 2)
forced() { [[ ",${HEALTH_FORCE_FAIL:-}," == *",$1,"* ]]; }

wait_for() { # wait_for NAME TIMEOUT_S CMD...   -> prints one result line, records failures
    local name=$1 t=$2 start=$SECONDS out; shift 2
    if forced "$name"; then bad "$name: forced failure (HEALTH_FORCE_FAIL)"; FAILED+=("$name"); return 1; fi
    # keep the check's own output: when it fails, WHY it failed is the only useful evidence
    # (checks print counts/names/verdicts only, never row data or secrets)
    until out=$("$@" 2>&1); do
        if (( SECONDS - start >= t )); then
            bad "$name: not healthy after ${t}s"
            if [[ -n "$out" ]]; then
                info "last output of the check: $(printf '%s' "$out" | tail -n 4 | cut -c1-220 | tr '\n' '|')"
                printf '%s: last output of the check:\n%s\n' "$name" "$out" >> "${AET_LOG:-/dev/null}"
            fi
            FAILED+=("$name"); return 1
        fi
        sleep 3
    done
    ok "$name healthy ($((SECONDS - start))s)"
}
http200() { curl -fsS -m 5 -o /dev/null "$1"; }
hc_openwebui() { curl -fsS -m 5 "http://127.0.0.1:$(env_get "$AET_ROOT/.env" OPEN_WEBUI_PORT 3000)/health" | grep -q '"status":true'; }
hc_extractor() { docker exec "$(cn web-extractor)" python3 -c 'import json,urllib.request,sys;sys.exit(0 if json.load(urllib.request.urlopen("http://localhost:8000/health",timeout=3)).get("browser_connected") else 1)'; }
hc_playwright() { # server version == client version AND a real browser connect from web-extractor
    local client server
    client=$(docker exec "$(cn web-extractor)" python3 -c 'import importlib.metadata as m;print(m.version("playwright"))' 2>/dev/null)
    server=$(docker exec "$(cn playwright)" playwright --version 2>&1 | sed -n 's/^Version \([0-9][0-9.]*\)$/\1/p')   # `Version 1.60.0`; error text must not match
    # Legacy image (pre local build) has no global CLI: its version is in the `npx playwright@X` process.
    [[ -n "$server" ]] || server=$(docker exec "$(cn playwright)" sh -c 'cat /proc/[0-9]*/cmdline 2>/dev/null | tr "\0" " "' 2>/dev/null \
        | grep -o 'playwright@[0-9][0-9.]*' | head -1 | cut -d@ -f2)
    [[ -n "$client" && "$client" == "$server" ]] || return 1
    docker exec "$(cn web-extractor)" python3 -c '
import asyncio
from playwright.async_api import async_playwright
async def main():
    async with async_playwright() as p:
        b = await p.chromium.connect("ws://playwright:3000/", timeout=10000)
        await b.close()
asyncio.run(main())'
}
filter_state() { # prints the Mem0 filter's active flag (0 or 1); fails if missing, invalid or unreadable (read-only open)
    docker exec "$(cn open-webui)" python3 -c '
import sqlite3, sys
try:
    r = sqlite3.connect("file:/app/backend/data/webui.db?mode=ro", uri=True).execute("select is_active from function where id=?", ("mem0_memory",)).fetchone()
except sqlite3.Error as e:
    sys.exit(f"cannot read the Mem0 filter in webui.db: {e}")
if r is None or r[0] not in (0, 1):
    sys.exit("the mem0_memory function is missing or its active flag is invalid")
print(int(r[0]))'
}
AET_FILTER_STATE=""       # the flag before this run changed anything; empty = unknown
# Call directly, never inside $(...): the variable must survive. The first value wins, so a nested cmd_up keeps it.
capture_filter_state() {
    [[ -z "$AET_FILTER_STATE" ]] || return 0
    is_running open-webui || return 0
    local s
    # not fatal: a missing row must not stop `up` or `update`, and hc_filter reports it afterwards
    if s=$(filter_state); then AET_FILTER_STATE=$s
    else warn "the Mem0 filter's on/off state is unknown: a change to it cannot be detected"; fi
}
hc_filter() { # hc_filter [STATE] : a filter the user switched off is healthy; one that changed during this run is not
    local s=${1:-}
    [[ -n "$s" ]] || s=$(filter_state) || return 1
    [[ -z "$AET_FILTER_STATE" || "$s" == "$AET_FILTER_STATE" ]] ||
        { echo "the Mem0 filter's active flag changed from $AET_FILTER_STATE to $s"; return 1; }
}
filter_off_notice() { # a switched-off filter is healthy, but wait_for hides a passing check's output: say it here
    local s
    # safe to drop the error: hc_filter already reports a missing or unreadable filter
    s=$(filter_state 2>/dev/null) || return 0
    [[ "$s" != 0 ]] || warn "the Mem0 filter is switched off: chats do not recall or store memories"
}
hc_recall() { # embed fixed string -> Qdrant points/search -> HTTP 200 and 768-dim vector
    local o coll q
    o=$(ollama_url); coll=$(env_get "$AET_ROOT/.env" QDRANT_COLLECTION openmemory_default)
    q="http://127.0.0.1:$(env_get "$AET_ROOT/.env" QDRANT_HTTP_PORT 6333)"
    O="$o" C="$coll" Q="$q" K="$(qd_ro_key)" M="$(env_get "$AET_ROOT/.env" EMBED_MODEL nomic-embed-text)" D="$(env_get "$AET_ROOT/.env" EMBED_DIMS 768)" python3 -I - <<'PY'
import json, os, urllib.request
def post(url, body, key=""):
    head = {"Content-Type": "application/json", **({"api-key": key} if key else {})}
    r = urllib.request.urlopen(urllib.request.Request(url, json.dumps(body).encode(), head), timeout=60)
    return r.status, json.load(r)
_, e = post(os.environ["O"] + "/api/embed", {"model": os.environ["M"], "input": "aetulla health check"})
vec = e["embeddings"][0]
assert len(vec) == int(os.environ["D"]), f"embedding dim {len(vec)}"
st, _ = post(f'{os.environ["Q"]}/collections/{os.environ["C"]}/points/search', {"vector": vec, "limit": 1}, os.environ["K"])
assert st == 200, st
PY
}

# Does this compose file protect Qdrant with a key? (a rollback in release mode can check out one that does not)
qd_auth_declared() { grep -q 'QDRANT__SERVICE__API_KEY' "$AET_COMPOSE"; }
qd_anon_code() { curl -sS -m 5 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$(env_get "$AET_ROOT/.env" QDRANT_HTTP_PORT 6333)/collections"; }
hc_qdrant_auth() { local c; c=$(qd_anon_code); [[ $c == 401 ]] || { echo "Qdrant answered HTTP $c without a key: run bin/aetulla up"; return 1; }; }

# mem0 has its guard and reaches Qdrant with its key. Read-only: no memory is written.
hc_mem0_secure() {
    local c
    c=$(curl -sS -m 5 -o /dev/null -w '%{http_code}' -H 'Host: evil.example' "http://127.0.0.1:$(env_get "$AET_ROOT/.env" MEM0_PORT 8765)/docs")
    [[ $c == 403 ]] || { echo "mem0 answered HTTP $c to a foreign Host: its Host/Origin guard is missing"; return 1; }
    docker exec "$(cn mem0)" python3 -W ignore -c '
import sys
try:
    from app.utils.memory import qdrant_connection
    from qdrant_client import QdrantClient
    QdrantClient(**qdrant_connection(), check_compatibility=False).get_collections()
except Exception as e:
    print("mem0 cannot reach Qdrant with its key:", type(e).__name__)
    sys.exit(1)'
}

# Installs made before Y-161: generate the keys, rebuild mem0, after a verified backup. No-op once done.
local_auth_prepare() { # sets AUTH_CHANGED=1 when the memory services must be recreated
    AUTH_CHANGED=0
    qd_auth_declared || return 0
    if [[ -n "$(qd_key)" && -n "$(qd_ro_key)" ]]; then
        is_running mem0_store || return 0
        [[ "$(qd_anon_code)" == 200 ]] || return 0                 # keys set and enforced
    fi
    warn "securing the local memory APIs (Qdrant API key, mem0 Host/Origin check): backup first"
    git_mode                      # recorded in the backup: a rollback on a release install also goes back in git
    backup_create || die "backup failed — nothing was changed"
    info "that backup is a safety copy of your data: 'aetulla rollback' refuses it, it predates the guard"
    info ".env: $(python3 -I "$AET_ROOT/lib/keys.py" "$AET_ROOT/.env")"
    [[ -n "$(qd_key)" && -n "$(qd_ro_key)" ]] || die "could not write the API keys to .env"
    dc build -q mem0 >/dev/null || die "mem0 image build failed — the running containers were not changed"
    AUTH_CHANGED=1
}

# The Mem0 filter lives in webui.db, so a newer release has to be written there.
local_auth_filter() { # local_auth_filter [--no-backup]   (--no-backup: only for do_rollback, right after a restore)
    local restore=0 mode=(--upgrade)
    if [[ "${1:-}" == --no-backup ]]; then
        # restored data stays as it was, except that an old filter must send the Qdrant key
        qd_auth_declared || return 0
        restore=1; mode=()
    fi
    is_running open-webui || return 0
    local c rc=0 digest run; c=$(cn open-webui)
    docker cp "$AET_ROOT/lib/filter_sync.py" "$c:/tmp/filter_sync.py" >/dev/null &&
        docker cp "$AET_ROOT/openwebui/functions/mem0_memory.py" "$c:/tmp/mem0_memory.py" >/dev/null || { bad "cannot copy the filter into open-webui"; return 1; }
    # ${mode[@]+...}: bash 3.2 with set -u rejects an empty array
    run=(docker exec "$c" python3 /tmp/filter_sync.py /app/backend/data/webui.db /tmp/mem0_memory.py ${mode[@]+"${mode[@]}"})
    digest=$("${run[@]}" --check) || rc=$?
    case $rc in
        0) return 0 ;;
        4) warn "your Mem0 filter was left as it is: see the warning above"; return 0 ;;
        3) ;;
        *) bad "cannot read the Mem0 filter in webui.db"; return 1 ;;
    esac
    if (( ! restore )); then
        [[ $digest =~ ^[0-9a-f]{64}$ ]] || { bad "no valid fingerprint of the Mem0 filter — filter not changed"; return 1; }
        "$AET_ROOT/bin/aetulla" backup webui || { bad "backup failed — filter not changed"; return 1; }
        run+=(--expected "$digest")
    fi
    "${run[@]}" || { bad "the Mem0 filter was not updated"; return 1; }
}

hc_litellm() { http200 "http://127.0.0.1:$(env_get "$AET_ROOT/.env" LITELLM_PORT 4000)/health/liveliness"; }
health_optional() { # informational only: an optional service must never fail the CORE health result
    DEGRADED=()
    local s; for s in "${OPTIONAL_SERVICES[@]}"; do
        optional_running "$s" || continue
        if "hc_$s"; then ok "$s (optional) healthy"
        else warn "$s (optional) is running but NOT healthy"; DEGRADED+=("$s"); fi
    done
}

health_all() { # sets FAILED
    FAILED=()
    wait_for mem0_store       60  http200 "http://127.0.0.1:$(env_get "$AET_ROOT/.env" QDRANT_HTTP_PORT 6333)/readyz"
    ! qd_auth_declared || wait_for qdrant-auth 15 hc_qdrant_auth
    wait_for mem0             90  http200 "http://127.0.0.1:$(env_get "$AET_ROOT/.env" MEM0_PORT 8765)/docs"
    ! qd_auth_declared || wait_for mem0-secure 30 hc_mem0_secure
    if (( BROWSER_ON )); then
        wait_for playwright       60  hc_playwright
        wait_for web-extractor    60  hc_extractor
    fi
    wait_for ollama-keepalive 20  is_running ollama-keepalive
    [[ " ${CORE_SERVICES[*]} " == *" litellm "* ]] && wait_for litellm 60 hc_litellm
    wait_for open-webui      240  hc_openwebui
    if (( N8N_ON )); then wait_for n8n 120 http200 "$(n8n_url)/healthz"
    else info "n8n: disabled (optional; turn on with bin/aetulla enable n8n)"; fi
    wait_for mem0-filter      30  hc_filter
    filter_off_notice
    wait_for memory-recall    90  hc_recall
    health_optional
    [[ ${#FAILED[@]} -eq 0 ]]
}

# Every active custom model must name its base model EXACTLY (with the tag). Open WebUI lists a model whose base
# is `name` while Ollama serves `name:latest`, but every chat with it then fails with "Model not found".
hc_model_ids() {
    local tags
    tags=$(curl -fsS -m 10 "$(ollama_url)/api/tags" | python3 -I -c 'import sys,json;print(" ".join(m["name"] for m in json.load(sys.stdin)["models"]))') || return 1
    docker exec -e TAGS="$tags" "$(cn open-webui)" python3 -c '
import os, sqlite3
tags = set(os.environ["TAGS"].split())
db = sqlite3.connect("file:/app/backend/data/webui.db?mode=ro", uri=True)
bad = [f"{i} -> {b}" for i, b in db.execute("select id, base_model_id from model where is_active=1 and base_model_id is not null")
       if b not in tags and b + ":latest" in tags]
print("base model id lacks its tag: " + "; ".join(bad) if bad else "base model ids ok")
raise SystemExit(1 if bad else 0)'
}

# --- end-to-end chat probe: the same path a user takes (Open WebUI API -> filter -> Ollama) ----
chat_key_file() { python3 -I "$AET_ROOT/lib/owui.py" key-file; }     # same lookup as bin/egress-check.sh
# The probe must NEVER load (and so never evict) a model. It runs only while every model the request touches is
# already resident: the chat model's base AND the embedder the memory filter calls on each chat.
chat_model() { env_get "$AET_ROOT/.env" AETULLA_CHAT_MODEL qwen-25-memory; }
chat_base_model() { # the Ollama model behind the chat model (the id itself when it has no base)
    docker exec -e M="$(chat_model)" "$(cn open-webui)" python3 -c '
import os, sqlite3
m = os.environ["M"]
r = sqlite3.connect("file:/app/backend/data/webui.db?mode=ro", uri=True).execute("select base_model_id from model where id=?", (m,)).fetchone()
print(r[0] if r and r[0] else m)'
}
resident_models() { curl -fsS -m 10 "$(ollama_url)/api/ps" | python3 -I -c 'import sys,json;print("\n".join(m["name"] for m in json.load(sys.stdin)["models"]))'; }
# rc 0 = the probe may run; rc 3 = skip (reason on stdout). Untagged names mean :latest, so a base id that lost its
# tag is still probed (and fails) instead of being skipped.
chat_precheck() {
    local base loaded m key_file
    key_file=$(chat_key_file) || { echo "cannot determine the Open WebUI API key file"; return 3; }
    [[ -s "$key_file" ]] || { echo "no Open WebUI API key in $key_file (run: bin/aetulla owui bootstrap)"; return 3; }
    base=$(chat_base_model) && [[ -n "$base" ]] || { echo "cannot read the base model of $(chat_model)"; return 3; }
    loaded=$(resident_models) || { echo "cannot list resident models"; return 3; }
    for m in "$base" "$(env_get "$AET_ROOT/.env" EMBED_MODEL nomic-embed-text)"; do
        [[ "$m" == *:* ]] || m="$m:latest"
        grep -qxF "$m" <<< "$loaded" || { echo "$m is not resident (the probe never loads a model)"; return 3; }
    done
}
chat_check() { # chat_check TIMEOUT_S : a skip is a loud warning, only a real failure lands in FAILED
    local why
    why=$(chat_precheck) || { warn "chat: SKIPPED, NOT VERIFIED — $why"; return 0; }
    wait_for chat "$1" hc_chat
}
# Taken BEFORE Open WebUI is replaced: a rollback is justified only if chat worked then and fails afterwards.
AET_CHAT_BASELINE=""      # ok | broken | skip
chat_baseline() {
    local why
    if ! why=$(chat_precheck); then AET_CHAT_BASELINE=skip; warn "chat baseline: SKIPPED ($why) — a chat failure will not trigger a rollback"
    elif why=$(hc_chat 2>&1); then AET_CHAT_BASELINE=ok; ok "chat baseline: works before the update"
    else AET_CHAT_BASELINE=broken; warn "chat baseline: ALREADY BROKEN before the update ($why) — no rollback for it"; fi
    return 0
}

# The prompt MUST stay shorter than the memory filter's min_chars_to_store (24), so nothing is ever stored.
CHAT_PROBE_PROMPT="Reply: ok"
hc_chat() {
    local key model port
    key=$(head -n1 "$(chat_key_file)" | tr -d '[:space:]')
    model=$(chat_model)
    port=$(env_get "$AET_ROOT/.env" OPEN_WEBUI_PORT 3000)
    # the key goes through a curl config on a file descriptor: never on a command line, never in a log
    curl -sS -m "${AETULLA_CHAT_TIMEOUT:-300}" -K <(printf 'header = "Authorization: Bearer %s"\n' "$key") \
        -H 'Content-Type: application/json' -w '\n%{http_code}' \
        -d "{\"model\":\"$model\",\"stream\":false,\"messages\":[{\"role\":\"user\",\"content\":\"$CHAT_PROBE_PROMPT\"}],\"params\":{\"max_tokens\":16,\"think\":false}}" \
        "http://127.0.0.1:$port/api/chat/completions" | MODEL="$model" python3 -I -c '
import json, os, sys
body, _, code = sys.stdin.read().rpartition("\n")
m = os.environ["MODEL"]
try:
    d = json.loads(body)
except ValueError:
    d = {}
reply = ""
if code == "200" and d.get("choices"):
    reply = (d["choices"][0].get("message") or {}).get("content") or ""
if reply.strip():
    print(f"{m}: reply received"); raise SystemExit(0)
why = d.get("detail") or d.get("error") or "empty reply"
print(f"{m}: HTTP {code}: {str(why)[:160]}"); raise SystemExit(1)'
}
# Not part of health_all: it must not block `update` from starting (the update may be the fix). It is reported
# loudly and makes the command exit non-zero. Rollback is decided separately, against chat_baseline.
health_e2e() {
    FAILED=()
    wait_for model-ids 0 hc_model_ids
    chat_check 0                         # 0 = one attempt, no retries
    [[ ${#FAILED[@]} -eq 0 ]] || { bad "END-TO-END CHAT CHECK FAILED: ${FAILED[*]} — users cannot chat"; return 1; }
}

# Printed after every update. $1 = 1 when Open WebUI changed version during this run.
update_notes() {
    [[ "${1:-0}" == 1 ]] && warn "Open WebUI changed version: hard-refresh open browser tabs (Ctrl+Shift+R)"
    [[ "$(docker info --format '{{.OperatingSystem}}' 2>/dev/null)" == "Docker Desktop" ]] \
        && warn "Docker Desktop auto-update should be OFF (it can restart the engine mid-update)"
    return 0
}

# n8n: a failed migration is not worth a full rollback if a fresh volume works.
n8n_recover() {
    local old ts helper; ts=$(date +%Y%m%d-%H%M%S); old="$(vol n8n_data)_old_$ts"; helper=$(helper_image)
    warn "n8n unhealthy after upgrade — trying a fresh n8n_data (old data kept in volume $old)"
    docker stop "$(cn n8n)" >/dev/null 2>&1
    docker volume create "$old" >/dev/null &&
    docker run --rm --network none --user 0 --entrypoint sh -v "$(vol n8n_data):/from:ro" -v "$old:/to" "$helper" -c 'cp -a /from/. /to/' &&
    docker run --rm --network none --user 0 --entrypoint sh -v "$(vol n8n_data):/v" "$helper" -c 'find /v -mindepth 1 -delete' || return 1
    dc up -d n8n >/dev/null 2>&1
    FAILED=()
    if wait_for n8n 120 http200 "http://127.0.0.1:$(env_get "$AET_ROOT/.env" N8N_PORT 5678)/healthz"; then
        N8N_RESET="old data kept in docker volume $old"; return 0
    fi
    return 1
}

# --- rollback ---------------------------------------------------------------
do_rollback() { # do_rollback BK
    local bk=$1 pw legacy=
    local HEALTH_FORCE_FAIL=          # a forced failure must not poison the rollback's own checks
    # A mem0 image from before Y-161 has no guard and sends no Qdrant key: restoring it would open mem0 and break writes.
    if qd_auth_declared && [[ "$(env_get "$bk/meta.env" MEM0_GUARD)" != 1 ]]; then
        bad "rollback refused: $bk holds no mem0 image with the Host/Origin guard (it predates it)."
        info "Restoring it would open mem0 to websites and stop memory writes. Nothing was changed."
        return 2
    fi
    echo; warn "ROLLBACK from $bk"
    { qd_backup_usable "$bk" && qd_space_ok "$bk" && local_images_usable "$bk"; } || { bad "rollback not started, nothing was restored. Backup: $bk"; return 1; }
    local s running=()
    for s in "${CORE_SERVICES[@]}"; do is_running "$s" && running+=("$(cn "$s")"); done
    if (( ${#running[@]} )) && ! docker stop "${running[@]}" >/dev/null 2>&1; then
        docker start "${running[@]}" >/dev/null 2>&1 || warn "could not restart every container: check 'docker ps'"
        bad "could not stop the stack — nothing was restored. Backup: $bk"
        return 1
    fi
    restore_data "$bk" || { bad "data restore FAILED — stack left stopped. Backup: $bk"; return 1; }
    AET_OVERRIDES=("$bk/images.prev.yml")      # pins the exact images that were running before
    if ! restore_qdrant "$bk"; then
        docker stop "$(cn mem0_store)" >/dev/null 2>&1
        AET_OVERRIDES=()
        bad "Qdrant restore FAILED — stack left stopped (do not run 'aetulla up'). Retry: bin/aetulla rollback $bk"
        return 1
    fi
    if [[ "$(env_get "$bk/meta.env" GIT_MODE)" == release ]]; then
        git -C "$AET_ROOT" checkout --quiet "$(env_get "$bk/meta.env" PREV_GIT_REF)" ||
            { AET_OVERRIDES=(); bad "git checkout of the previous release FAILED — stack left stopped. Retry: bin/aetulla rollback $bk"; return 1; }
        info "git: back to previous release"
    fi
    restore_local_images "$bk" ||
        { AET_OVERRIDES=(); bad "image restore FAILED — stack left stopped. Retry: bin/aetulla rollback $bk"; return 1; }
    # before the start and the checks: if those fail, the lock must already match the restored data
    restore_lock "$bk" ||
        { AET_OVERRIDES=(); bad "lock restore FAILED — stack left stopped (do not run 'aetulla up'). Retry: bin/aetulla rollback $bk"; return 1; }
    # Backups of a legacy install carry the registry Playwright image, whose version lived in an
    # `npx -y playwright@X` run command: restore that command too (one-time migration shim).
    pw=$(sed -n 's|^    image: mcr.microsoft.com/playwright:v\([0-9.]*\)-noble$|\1|p' "$bk/images.prev.yml")
    if [[ -n "$pw" ]]; then
        legacy=$(mktemp)
        printf 'services:\n  playwright:\n    command: ["/bin/sh","-c","npx -y playwright@%s run-server --port 3000 --host 0.0.0.0"]\n' "$pw" > "$legacy"
        AET_OVERRIDES+=("$legacy")
    fi
    # compose keeps a container whose content looks unchanged: recreate the local builds so they run the recorded ids
    local locals; locals=$(cut -d= -f1 "$bk/local-images.env" 2>/dev/null)
    # shellcheck disable=SC2086  # service names, split on purpose
    { [[ -z "$locals" ]] || dc up -d --no-build --no-deps --force-recreate $locals >/dev/null 2>&1; } &&
        dc up -d --no-build "${CORE_SERVICES[@]}" >/dev/null 2>&1 || { bad "could not start previous versions"; AET_OVERRIDES=(); return 1; }
    local_auth_filter --no-backup || warn "Mem0 filter not updated: memory recall may not work"
    health_all
    local rc=$?
    echo "  data check after healthy (integrity, schema version, no lost rows):"
    verify_after_health "$bk" || { bad "data check after healthy FAILED"; rc=1; }
    verify_local_images "$bk" || { bad "image check FAILED"; rc=1; }
    AET_OVERRIDES=()
    [[ -n "${legacy:-}" ]] && rm -f "$legacy"
    return $rc
}

# --- Ollama advisory: report only, never upgrade ---------------------------
ollama_advice() {
    local cur latest
    cur=$(curl -fsS -m 5 "$(ollama_url)/api/version" 2>/dev/null | python3 -I -c 'import sys,json;print(json.load(sys.stdin)["version"])' 2>/dev/null)
    [[ -n "$cur" ]] || { info "Ollama: version unknown"; return; }
    latest=$(curl -fsS -m 5 https://api.github.com/repos/ollama/ollama/releases/latest 2>/dev/null | python3 -I -c 'import sys,json;print(json.load(sys.stdin)["tag_name"].lstrip("v"))' 2>/dev/null)
    if [[ -z "$latest" ]]; then info "Ollama $cur (latest unknown)"
    elif [[ "$cur" != "$latest" && "$(printf '%s\n%s\n' "$cur" "$latest" | sort -V | head -1)" == "$cur" ]]; then
        warn "Ollama $cur is older than $latest — upgrade yourself: curl -fsSL https://ollama.com/install.sh | sh"
    else ok "Ollama $cur is current"; fi
}

# version resolution + the --dry-run report (read-only)
# shellcheck disable=SC1091  # path is computed from AET_ROOT
source "$AET_ROOT/lib/resolve.sh"
# shellcheck disable=SC1091
source "$AET_ROOT/lib/apply.sh"

# --- commands -----------------------------------------------------------
# --- effective lock: every start path must resolve what is INSTALLED, not the compose defaults --------
# dc() only passes a lock when AET_LOCKFILE is set. Commands that do not go through apply_init (up, status,
# rollback, --dry-run) used to leave it empty, so compose fell back to its ${VAR:-default}s (older than the
# migrated DBs after an update). They all call this first. resolved.lock if present, else versions.lock.
use_effective_lock() { AET_LOCKFILE="$(eff_lock)"; }

# High-water mark of versions whose DB migrations/storage format have run (open-webui, n8n, qdrant can not
# be downgraded in place). Written whenever a lock is established; cmd_up refuses to start anything older.
# Lives next to resolved.lock (never in the repo). A deliberate rollback restores the DBs too and resets it.
HW_KEYS=(OPENWEBUI_VERSION N8N_VERSION QDRANT_VERSION)
hw_file() { echo "$AET_STATE/highwater.lock"; }
ver_lt() { [[ "$1" != "$2" && "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -1)" == "$1" ]]; }   # 1 < 2 ?
hw_bump() { # hw_bump LOCKFILE [reset]  raise (or, with reset, set) the marks to the versions in LOCKFILE
    local hw k v old; hw=$(hw_file); mkdir -p "$AET_STATE"; touch "$hw"; chmod 600 "$hw"
    for k in "${HW_KEYS[@]}"; do
        v=$(env_get "$1" "$k"); [[ -n "$v" ]] || continue
        old=$(env_get "$hw" "$k")
        if [[ "${2:-}" == reset || -z "$old" ]] || ver_lt "$old" "$v"; then
            { grep -v "^$k=" "$hw"; echo "$k=$v"; } > "$hw.tmp" && chmod 600 "$hw.tmp" && mv "$hw.tmp" "$hw"
        fi
    done
}
hw_set() { # hw_set KEY VALUE [reset]  one mark; non-HW keys are ignored
    [[ " ${HW_KEYS[*]} " == *" $1 "* && -n "$2" ]] || return 0
    local t; t=$(mktemp); echo "$1=$2" > "$t"; hw_bump "$t" "${3:-}"; rm -f "$t"
}
# An existing container (running OR stopped) newer than the lock means the lock is stale (interrupted update):
# recreating it from the lock would run old code on a migrated DB.
# ctr_check [exact]: `exact` (setup.sh) also stops on a container OLDER than resolved.lock: that lock is shared by all
# installs on this machine, and setup must not upgrade data without a backup.
ctr_check() {
    local pair c k have eff
    for pair in open-webui:OPENWEBUI_VERSION n8n:N8N_VERSION mem0_store:QDRANT_VERSION; do
        c=${pair%%:*}; k=${pair#*:}
        [[ $c != n8n ]] || (( N8N_ON )) || continue
        have=$(ctr_image "$c"); [[ -n "$have" ]] || continue
        have=$(tag_of "$have"); eff=$(lock_val_eff "$k")
        if [[ -n "$eff" ]] && ver_lt "$eff" "$have"; then
            die "refusing to start: $c exists at $have but the lock says $k=$eff (interrupted update?). Set $k=$have in $(eff_lock), or 'aetulla rollback'."
        fi
        if [[ "${1:-}" == exact && -f "$AET_LOCK_RESOLVED" && -n "$eff" ]] && ver_lt "$have" "$eff"; then
            die "refusing to start: $c is at $have but $AET_LOCK_RESOLVED says $k=$eff. Run these one at a time: 1) bin/aetulla backup all  2) docker start $(cns "${CORE_SERVICES[@]}" | tr '\n' ' ') 3) bin/aetulla update  4) ./setup.sh"
        fi
    done
}
hw_check() { # die if the effective lock is older than a version that already migrated the data
    local hw k eff old; hw=$(hw_file)
    [[ -f "$hw" ]] || { [[ -f "$AET_LOCK_RESOLVED" ]] && hw_bump "$AET_LOCK_RESOLVED"; return 0; }   # first run: trust resolved.lock
    for k in "${HW_KEYS[@]}"; do
        eff=$(lock_val_eff "$k"); old=$(env_get "$hw" "$k")
        if [[ -n "$eff" && -n "$old" ]] && ver_lt "$eff" "$old"; then
            die "refusing to start: $k would be $eff but the data was already migrated by $old (lock: $(eff_lock)). Fix the lock, or 'aetulla rollback' to restore the DBs."
        fi
    done
}

n8n_url() { echo "http://127.0.0.1:$(env_get "$AET_ROOT/.env" N8N_PORT 5678)"; }
n8n_owner_warning() { warn "open $(n8n_url) NOW and create the owner account: until then any website you visit could claim this n8n"; }
# Make .env and the containers agree with the n8n choice. Run by `up` and `update`.
n8n_reconcile() {
    if (( N8N_ON )); then
        n8n_decided "$AET_ROOT/.env" && return 0
        local listed=0; n8n_in_profiles "$AET_ROOT/.env" && listed=1
        n8n_record "$AET_ROOT/.env" on || die "could not write .env — nothing was changed"
        if (( ! listed )); then warn "n8n stays enabled: this install has n8n data. No owner account yet? Create it now at $(n8n_url)"; fi
    elif [[ -n "$(dc --profile n8n ps -aq n8n 2>/dev/null)" ]]; then
        warn "n8n is disabled in .env: removing its container (its data is kept)"
        dc --profile n8n rm -sf n8n >/dev/null 2>&1 || die "could not stop the disabled n8n"
    fi
}
browser_reconcile() { # off: remove the containers (they hold no data); the images stay
    (( ! BROWSER_ON )) || return 0
    [[ -n "$(dc --profile playwright ps -aq playwright web-extractor 2>/dev/null)" ]] || return 0
    info "playwright and web-extractor are off: removing their containers"
    dc --profile playwright rm -sf playwright web-extractor >/dev/null 2>&1 || warn "could not remove playwright / web-extractor"
}
browser_refresh() { # the image tags stay the same when PLAYWRIGHT_VERSION moves, and `up` only builds a missing image
    local want s img have
    want=$(cfg_json | pins_from_json 2>/dev/null | cut -d' ' -f1) || want=
    [[ -n $want ]] || { warn "cannot read the Playwright version: page extractor images not checked"; return 0; }
    for s in playwright web-extractor; do
        img=$(local_image_name "$s")
        have=$(docker image inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$img" 2>/dev/null) || continue   # not built: up builds it
        have=$(sed -n 's/^PLAYWRIGHT_VERSION=//p' <<< "$have")
        [[ $have == "$want" ]] && continue
        info "$s: building it for Playwright $want"
        dc --profile playwright build -q "$s" >/dev/null ||
            warn "could not rebuild $s for Playwright $want (needs internet): it still has ${have:-an unknown version}. Run bin/aetulla up again when online"
    done
}
cmd_enable() {
    [[ $# -eq 1 && $1 == n8n ]] || die "usage: aetulla enable n8n"
    preflight_light
    use_effective_lock
    hw_check
    n8n_record "$AET_ROOT/.env" on || die "could not write .env — nothing was changed"
    set_services
    ctr_check
    dc up -d --no-deps n8n || die "could not start n8n"
    wait_for n8n 180 http200 "$(n8n_url)/healthz" || die "n8n started but is not healthy"
    n8n_owner_warning
}
cmd_disable() {
    [[ $# -eq 1 && $1 == n8n ]] || die "usage: aetulla disable n8n"
    preflight_light
    use_effective_lock
    n8n_record "$AET_ROOT/.env" off || die "could not write .env — nothing was changed"
    set_services
    (( ! N8N_ON )) || die "n8n is still listed in COMPOSE_PROFILES (your shell environment or '*'): remove it there"
    dc --profile n8n rm -sf n8n >/dev/null || die "could not stop n8n"
    ok "n8n is disabled and its container removed; its data is kept"
}

# Start the core services with the effective lock (named services only, never a bare `compose up`).
# `--recreate SERVICE...` (egress-check) force-recreates exactly those, behind the same lock and guards.
cmd_up() {
    local recreate=0 setup=0
    case "${1:-}" in
        "") ;;
        --setup) setup=1; [[ $# -eq 1 ]] || die "usage: aetulla up [--recreate SERVICE...]" ;;   # internal: setup.sh
        --recreate) recreate=1; shift; [[ $# -gt 0 ]] || die "usage: aetulla up --recreate SERVICE..." ;;
        *) die "usage: aetulla up [--recreate SERVICE...]" ;;
    esac
    preflight_light
    python3 -I "$AET_ROOT/lib/keys.py" --check "$AET_ROOT/.env" || exit 1
    use_effective_lock
    hw_check
    if (( setup )); then ctr_check exact; else ctr_check; fi
    n8n_reconcile
    if (( recreate )); then
        local s svcs=()
        for s in "$@"; do
            if [[ $s == n8n ]] && (( ! N8N_ON )); then info "n8n: disabled — not recreated"; else svcs+=("$s"); fi
        done
        (( ${#svcs[@]} )) || return 0                  # an empty list would recreate EVERY service
        [[ " ${svcs[*]} " != *" playwright "* && " ${svcs[*]} " != *" web-extractor "* ]] || browser_refresh
        dc up -d --force-recreate --no-deps "${svcs[@]}"
    elif (( setup )); then      # setup.sh waits for Open WebUI and seeds the filter itself: webui.db may not exist yet
        browser_reconcile
        dc up -d --build "${CORE_SERVICES[@]}"
    else
        capture_filter_state      # a running WebUI: before it can be recreated
        browser_reconcile
        local_auth_prepare
        (( ! BROWSER_ON )) || browser_refresh
        dc up -d "${CORE_SERVICES[@]}" && capture_filter_state && local_auth_filter && dc ps
    fi
}

# update on a stopped stack (reboot, `docker system prune`): bring it up on the locked versions first and require it
# healthy, instead of failing later with "pre-state unreadable". No-op when everything already runs.
ensure_stack_up() {
    local c down=()
    for c in "${CORE_SERVICES[@]}"; do is_running "$c" || down+=("$c"); done
    (( ${#down[@]} )) || return 0
    warn "stack not fully running (${down[*]}) — starting it on the locked versions first"
    local keep=${AET_LOCKFILE:-}     # update's working lock must survive: cmd_up points AET_LOCKFILE at the effective lock
    cmd_up >/dev/null || die "could not start the stack with $(eff_lock)"
    AET_LOCKFILE=$keep
    health_all || die "stack started but is not healthy (${FAILED[*]}) — fix that before updating"
    ok "stack is up and healthy"
}

# aetulla lock --promote: after a fully healthy run, make the repo's pins equal what is installed
# (versions.lock + the compose ${VAR:-default}s), so a bare `docker compose up` can never start older versions.
lock_promote() {
    preflight_light
    [[ -f "$AET_LOCK_RESOLVED" ]] || die "no $AET_LOCK_RESOLVED — nothing to promote"
    use_effective_lock
    local c k key tag
    for c in "${CORE_SERVICES[@]}"; do is_running "$c" || die "$c is not running — promote only after a healthy run"; done
    health_all || die "health check failed (${FAILED[*]}) — not promoting"
    hc_filter_recall >/dev/null 2>&1; k=$?; [[ $k == 0 || $k == 3 ]] || die "filter-recall failed — not promoting"
    health_e2e || die "chat check failed — not promoting"
    # what runs must be what the lock says (else we would pin a version nobody tested)
    for c in "open-webui:OPENWEBUI_VERSION" "n8n:N8N_VERSION" "mem0_store:QDRANT_VERSION" "ollama-keepalive:CURL_VERSION"; do
        [[ ${c%%:*} != n8n ]] || (( N8N_ON )) || continue
        key=${c#*:}; tag=$(tag_of "$(ctr_image "${c%%:*}")")
        [[ "$tag" == "$(lock_val "$AET_LOCK_RESOLVED" "$key")" ]] || die "${c%%:*} runs $tag but resolved.lock has $key=$(lock_val "$AET_LOCK_RESOLVED" "$key")"
    done
    python3 -I "$AET_ROOT/lib/promote.py" "$AET_LOCK_RESOLVED" "$AET_LOCK_COMMITTED" "$AET_COMPOSE" || die "promote failed"
    hw_bump "$AET_LOCK_RESOLVED"
    # proof: plain compose (no lock, no env file magic) now resolves the installed images
    local drift_test="$AET_ROOT/tests/lock_defaults_test.sh"
    if [[ ! -f "$drift_test" ]]; then info "drift check skipped: this checkout has no lock-defaults test"
    elif bash "$drift_test" >/dev/null 2>&1; then ok "compose defaults == versions.lock"
    else warn "the lock-defaults test reports drift"
    fi
    info "review with: git diff versions.lock docker-compose.yml   (commit by name, never git add -A)"
}

cmd_lock() {
    case "${1:-}" in
        --promote) lock_promote ;;
        *) die "usage: aetulla lock --promote" ;;
    esac
}

# Exit code (scripts and apps read it): 0 healthy, 1 down or unhealthy, 2 degraded = only an optional service is unhealthy.
# The 2 is made here and not in health_all: rollback reads a 2 as "refused".
cmd_status() {
    preflight_light
    use_effective_lock
    local c want have shown
    echo "Aetulla status  (pins from $(eff_lock | sed "s|^$HOME|~|"))"
    for c in "${CORE_SERVICES[@]}"; do
        local run="stopped"; is_running "$c" && run="running"
        have=$(ctr_image "$c"); want=$(compose_image "$c")
        shown=$(tag_of "${have:-none}")
        case "$c" in playwright|web-extractor) shown="playwright $(ctr_pw_version "$c")"; [[ "$shown" != "playwright " ]] || shown="$(tag_of "${have:-none}") (legacy image)";; esac   # local builds: baked version
        printf '  %-18s %-8s %s\n' "$c" "$run" "$shown$([[ -n "$want" && "$have" != "$want" && "$c" != playwright ]] && echo "  (pinned $(tag_of "$want"))")"
    done
    (( N8N_ON )) || printf '  %-18s %s\n' n8n "disabled (optional)"
    (( BROWSER_ON )) || printf '  %-18s %s\n' web-extractor "disabled (optional)"
    for c in "${OPTIONAL_SERVICES[@]}"; do   # optional: shown only when installed; running but unhealthy means exit 2
        docker inspect "$(cn "$c")" >/dev/null 2>&1 || continue
        printf '  %-18s %-8s %s\n' "$c" "$(is_running "$c" && echo running || echo stopped)" "$(tag_of "$(ctr_image "$c")") (optional)"
    done
    for c in "${CORE_SERVICES[@]}"; do
        is_running "$c" || { warn "stack is not fully running — health checks skipped"; ollama_advice; echo "  last backup: $(latest_backup)"; return 1; }
    done
    health_all
    local rc=$?
    health_e2e || rc=1
    if (( rc == 0 && ${#DEGRADED[@]} > 0 )); then rc=2; fi
    ollama_advice
    echo "  last backup: $(latest_backup)"
    return $rc
}

cmd_rollback() {
    preflight_light
    use_effective_lock
    local bk=${1:-$(latest_backup)}
    [[ -d "$bk" ]] || die "no backup found (looked in $AET_BACKUP_ROOT)"
    # the lockfile that matches those images: compose must resolve the SAME versions as the pinned images
    if [[ -f "$bk/versions.prev.lock" ]]; then AET_LOCKFILE="$bk/versions.prev.lock"; fi
    local rc=0
    do_rollback "$bk" || rc=$?
    [[ $rc -ne 2 ]] || exit 1        # refused: the message is above, nothing was touched
    [[ $rc -eq 0 ]] || die "rollback did not finish cleanly"
    ok "rolled back to $(basename "$bk")"
}

cmd_update() {
    while [[ $# -gt 0 ]]; do
        case $1 in
            --channel)      AET_CHANNEL=${2:-}; shift 2 ;;
            --channel=*)    AET_CHANNEL=${1#*=}; shift ;;
            --dry-run)      AET_DRYRUN=1; shift ;;
            --with-ollama)  AET_WITH_OLLAMA=1; shift ;;
            --no-models)    AET_MODELS=0; shift ;;
            --yes)          AET_YES=1; shift ;;
            --yes-big)      AET_YES_BIG=1; shift ;;
            --qdrant-to)    AET_QDRANT_TO=${2:-}; shift 2 ;;
            --qdrant-to=*)  AET_QDRANT_TO=${1#*=}; shift ;;
            --only)         AET_ONLY=${2:-}; shift 2 ;;
            --only=*)       AET_ONLY=${1#*=}; shift ;;
            *) die "unknown option for update: $1" ;;
        esac
    done
    [[ $AET_CHANNEL == latest || $AET_CHANNEL == locked ]] || die "--channel must be 'latest' or 'locked'"
    use_effective_lock     # --dry-run and the pins path must compare against what is installed, not compose defaults
    if (( AET_DRYRUN )); then update_dry_run; return; fi
    preflight_light
    python3 -I "$AET_ROOT/lib/keys.py" --check "$AET_ROOT/.env" || exit 1
    n8n_reconcile
    capture_filter_state
    browser_reconcile
    local_auth_prepare
    if (( AUTH_CHANGED )); then
        dc up -d --no-deps mem0_store mem0 open-webui >/dev/null || die "could not recreate the memory services — run bin/aetulla up"
    fi
    local_auth_filter || die "the Mem0 filter was not updated — nothing else was changed"
    if [[ $AET_CHANNEL == latest ]]; then update_apply_latest; else update_apply_pins; fi
}

filter_deferred_notice() { # offline update: a stopped WebUI was skipped, say so
    is_running open-webui || warn "open-webui is stopped: local Mem0 filter synchronization is deferred until 'bin/aetulla up'"
}

# After the new containers start: write the checked-out release's filter, before the health checks.
# Here a stopped or unready WebUI is a failure: local_auth_filter alone would skip it and look successful.
update_sync_filter() {
    is_running open-webui || { bad "open-webui is not running — the Mem0 filter was not synchronized"; return 1; }
    FAILED=()
    wait_for open-webui 240 hc_openwebui || return 1
    capture_filter_state      # a stack that was stopped has no baseline yet
    local_auth_filter
}

# without these containers the backup holds no images, and a failed update could not be rolled back
require_rollback_containers() {
    local s
    for s in open-webui mem0 mem0_store; do
        [[ -n "$(ctr_image "$s")" ]] || die "$s has no container, so this update could not be rolled back. Run bin/aetulla up first, then update again. Nothing was changed."
    done
}

# Legacy apply path = channel locked: install exactly what docker-compose.yml / versions.lock pin.
update_apply_pins() {
    echo "Aetulla update (channel: locked)"
    preflight_light
    if ! net_ok; then
        ok "offline — update check skipped. No service versions were changed."
        filter_deferred_notice
        return 0
    fi
    preflight
    git_mode
    local target_ref="" cur_tag="" latest
    if [[ "$GIT_MODE" == release ]]; then
        git -C "$AET_ROOT" fetch --tags -q 2>/dev/null
        cur_tag=$(git -C "$AET_ROOT" describe --exact-match --tags HEAD)
        latest=$(git -C "$AET_ROOT" tag -l 'v[0-9]*' --sort=-v:refname | head -1)
        [[ -n "$latest" && "$latest" != "$cur_tag" ]] && target_ref=$latest
    else
        info "dev checkout ($GIT_REASON): git step skipped, applying docker-compose.yml pins only"
    fi
    if [[ -z "$target_ref" ]] && versions_match_running; then
        ok "up to date — all services run the pinned versions"
        ollama_advice
        return 0
    fi
    require_rollback_containers || return 1
    check_playwright_pin || return 1
    backup_create || die "backup failed — nothing was changed"
    local bk=$BK
    if [[ -n "$target_ref" ]]; then
        git -C "$AET_ROOT" checkout --quiet "$target_ref" || { bad "git checkout $target_ref failed"; return 1; }
        info "git: $cur_tag -> $target_ref"
        if ! check_playwright_pin; then git -C "$AET_ROOT" checkout --quiet "$(env_get "$bk/meta.env" PREV_GIT_REF)"; return 1; fi
    fi
    info ".env: $(env_merge)"
    if ! dc pull -q --ignore-buildable "${CORE_SERVICES[@]}" >/dev/null 2>&1; then
        bad "image pull failed — nothing was started"
        [[ -n "$target_ref" ]] && git -C "$AET_ROOT" checkout --quiet "$(env_get "$bk/meta.env" PREV_GIT_REF)"
        return 1
    fi
    dc build -q "${LOCAL_BUILDS[@]}" >/dev/null 2>&1 || { bad "image build failed"; do_rollback "$bk"; return 1; }
    local owui_new=0
    [[ "$(ctr_image open-webui)" == "$(compose_image open-webui)" ]] || { owui_new=1; chat_baseline; }
    dc up -d "${CORE_SERVICES[@]}" >/dev/null 2>&1 || { bad "compose up failed"; do_rollback "$bk"; return 1; }
    update_sync_filter || { bad "Mem0 filter synchronization failed"; do_rollback "$bk"; return 1; }
    N8N_RESET=""
    health_all
    if [[ $owui_new == 1 && $AET_CHAT_BASELINE == ok ]]; then chat_check 60; fi
    # n8n alone failing is recoverable (fresh volume); anything else means rollback
    if [[ ${#FAILED[@]} -eq 1 && "${FAILED[0]}" == n8n ]]; then n8n_recover && FAILED=(); fi
    if [[ ${#FAILED[@]} -gt 0 ]]; then
        bad "failed: ${FAILED[*]}"
        if do_rollback "$bk"; then
            echo; bad "UPDATE FAILED and was rolled back. Previous versions are running again."
        else
            echo; bad "UPDATE FAILED and rollback needs attention. Backup: $bk"
        fi
        return 1
    fi
    echo; echo "━━━ Aetulla update: OK ━━━"
    local name prev
    for name in "${VERSIONED_SERVICES[@]}"; do
        prev=$(grep -A1 "^  $name:" "$bk/images.prev.yml" | sed -n 's/^    image: //p')
        printf '  %-18s %s -> %s\n' "$name" "$(tag_of "${prev:-none}")" "$(tag_of "$(ctr_image "$name")")"
    done
    if (( BROWSER_ON )); then
        prev=$(sed -n 's|^    image: mcr.microsoft.com/playwright:v\([0-9.]*\)-noble$|\1|p' "$bk/images.prev.yml")
        printf '  %-18s %s -> %s\n' playwright "${prev:-$(env_get "$bk/meta.env" PREV_PLAYWRIGHT unknown)}" "$(ctr_pw_version playwright)"
    fi
    if [[ "$GIT_MODE" == dev ]]; then echo "  git: skipped ($GIT_REASON)"; fi
    if [[ -n "${N8N_RESET:-}" ]]; then warn "n8n was reset (migration failed): $N8N_RESET"; fi
    echo "  backup: $bk"
    local owui_changed=0
    [[ "$(grep -A1 '^  open-webui:' "$bk/images.prev.yml" | sed -n 's/^    image: //p')" == "$(ctr_image open-webui)" ]] || owui_changed=1
    update_notes "$owui_changed"
    ollama_advice
    health_e2e
}
