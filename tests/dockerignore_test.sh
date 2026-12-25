#!/usr/bin/env bash
# Every build context has an allowlist .dockerignore that names exactly what its Dockerfile copies.
set -u
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd) || exit 1

python3 -I - "$ROOT" <<'PY' || exit 1
import os, re, sys
root = sys.argv[1]
compose = open(os.path.join(root, "docker-compose.yml"), encoding="utf-8").read()
pairs = re.findall(r"^\s*context:\s*(\S+)\s*\n\s*dockerfile:\s*(\S+)", compose, re.M)
builds = len(re.findall(r"^\s*build:\s*$", compose, re.M))
if not pairs or len(pairs) != builds:
    sys.exit(f"FAIL: {builds} build blocks, {len(pairs)} context/dockerfile pairs")
failed = []
for context, dockerfile in pairs:
    folder = os.path.join(root, context)
    copied, bad = [], []
    for line in open(os.path.join(folder, dockerfile), encoding="utf-8"):
        if line.startswith(("ADD ", "COPY --")):
            bad.append("unexpected line: " + line.strip())
        elif line.startswith("COPY "):
            copied += line.split()[1:-1]
    path = os.path.join(folder, ".dockerignore")
    rules = []
    if os.path.isfile(path):
        rules = [l.strip() for l in open(path, encoding="utf-8") if l.strip() and not l.startswith("#")]
    if rules[:1] != ["*"] or not all(r.startswith("!") for r in rules[1:]):
        bad.append(".dockerignore is missing or is not an allowlist")
    elif sorted(r[1:] for r in rules[1:]) != sorted(copied):
        bad.append(f".dockerignore allows {[r[1:] for r in rules[1:]]}, {dockerfile} copies {copied}")
    for msg in bad:
        print(f"FAIL {context}: {msg}")
    failed += bad
sys.exit(1 if failed else 0)
PY
if git -C "$ROOT" rev-parse --git-dir >/dev/null 2>&1; then
    if git -C "$ROOT" check-ignore -q --no-index .dockerignore; then
        echo "FAIL: .gitignore ignores the root .dockerignore"; exit 1
    fi
else
    echo "not a git checkout: .gitignore check skipped"
fi
echo "dockerignore: OK"
