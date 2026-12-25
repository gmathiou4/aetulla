#!/usr/bin/env bash
# Builds a copy of a build context with decoy secrets: only the allowlisted files may reach Docker.
set -u
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd) || exit 1
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
printf 'FROM scratch\nCOPY . /\n' > "$T/probe.Dockerfile"

check_context() { # check_context FOLDER (relative to the repo root)
    local src="$ROOT/$1" ctx out name want got
    ctx=$(mktemp -d "$T/ctx.XXXXXX") || return 1
    out="$ctx.out"
    cp "$src/.dockerignore" "$ctx/" || return 1
    want=$(sed -n 's/^!//p' "$src/.dockerignore")
    for name in $want; do
        case $name in .env*) echo "FAIL $1: the allowlist names $name"; return 1 ;; esac   # never copy a real secret
        cp "$src/$name" "$ctx/" || return 1
    done
    # probe.txt keeps a context with nothing to copy from being empty
    printf '\n!probe.txt\n' >> "$ctx/.dockerignore"
    mkdir "$ctx/sub"
    for name in probe.txt .env .env.bak.1 other.txt sub/.env; do echo dummy > "$ctx/$name"; done
    DOCKER_BUILDKIT=1 docker build -q -o "$out" -f "$T/probe.Dockerfile" "$ctx" >/dev/null || { echo "FAIL $1: probe build failed"; return 1; }
    want=$(printf '%s\n' $want probe.txt | LC_ALL=C sort)
    got=$(cd "$out" && find . -type f | sed 's|^\./||' | LC_ALL=C sort)
    [[ "$got" == "$want" ]] || { echo "FAIL $1: context holds: $(echo $got)"; return 1; }
}

# the allowlists must match the Dockerfiles before any file is copied
bash "$ROOT/tests/dockerignore_test.sh" || exit 1
if ! { docker info >/dev/null 2>&1 && docker buildx version >/dev/null 2>&1; }; then
    echo "SKIPPED: real build context not checked (no Docker with BuildKit)"
    exit 0
fi
rc=0
for context in $(sed -n 's/^ *context: *//p' "$ROOT/docker-compose.yml"); do
    check_context "$context" || rc=1
done
[[ $rc == 0 ]] && echo "dockerignore context: OK"
exit $rc
