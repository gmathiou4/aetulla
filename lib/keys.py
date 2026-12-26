#!/usr/bin/env python3
"""Local API keys in .env: fill missing ones, or print one for the user's own tools.

Filling (setup.sh, `aetulla up` / `aetulla update`) gives a missing or empty key a new random value, never changes an
existing one and prints key NAMES only. `aetulla credentials` prints one key VALUE and writes nothing.
Usage: python3 -I lib/keys.py PATH_TO_ENV
       python3 -I lib/keys.py credentials PATH_TO_ENV [qdrant|qdrant-ro|mem0] [--export]
       python3 -I lib/keys.py --check PATH_TO_ENV   (exit 1 if the two Qdrant keys are equal; writes nothing)
"""
import os
import re
import secrets
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))     # python3 -I leaves the script folder out
import envfile  # noqa: E402

KEYS = ("QDRANT_API_KEY", "QDRANT_READ_ONLY_API_KEY")
TOKEN_RE = re.compile(r"[A-Za-z0-9._~-]{1,255}")
USAGE = "Usage: bin/aetulla credentials [qdrant|qdrant-ro|mem0] [--export]"


def fill(path):
    """-> names of the keys that were generated"""
    path = os.path.realpath(path)
    lines = envfile.load(path)
    last = {name: (index, value) for index, name, value in envfile.assignments(lines)}
    added = []
    for name in KEYS:
        index, value = last.get(name, (None, ""))
        if value:
            continue
        line = f"{name}={secrets.token_hex(32)}"
        if index is None:
            lines.append(line)
        else:
            lines[index] = line
        added.append(name)
    if added:
        fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".env.tmp.")     # mkstemp: mode 600
        with os.fdopen(fd, "w", encoding="utf-8", errors="surrogateescape") as f:
            f.write("\n".join(lines) + "\n")
        os.replace(tmp, path)
    return added


def cmd_credentials(path, args):
    export = "--export" in args
    selectors = [arg for arg in args if arg != "--export"]
    selector = selectors[0] if selectors else "qdrant-ro"
    if (not path or path.startswith("-") or args.count("--export") > 1
            or len(selectors) > 1 or selector not in ("qdrant", "qdrant-ro", "mem0")):
        print(USAGE, file=sys.stderr)
        return 2
    if selector == "mem0":
        print("mem0 has no API key: call it without one. See 'Connecting your own tools' in README.md.", file=sys.stderr)
        return 1

    try:
        lines = envfile.load(path)
    except (OSError, UnicodeError):
        print("Cannot read .env in the aetulla folder. Not installed yet? Run ./setup.sh. "
              "Otherwise restore .env or check its permissions.", file=sys.stderr)
        return 1

    values = {name: [] for name in KEYS}      # every assignment: a repeated key is refused below
    for _, key, value in envfile.assignments(lines):
        if key in values:
            values[key].append(value)

    admin, read_only = KEYS
    name = admin if selector == "qdrant" else read_only
    matches = values[name]
    if not any(matches):
        print(f"{name} is not set in .env. To create it, run: bin/aetulla up", file=sys.stderr)
        return 1
    admin_tokens = values[admin]
    if (len(matches) != 1 or not TOKEN_RE.fullmatch(matches[0])
            or (name == read_only and matches[0] in admin_tokens)):
        print(f"{name} in .env is repeated, is not a plain token, or is the same as the other key. "
              f"Keep one line {name}=KEY with its own key (to make one: openssl rand -hex 32), "
              "then run: bin/aetulla up", file=sys.stderr)
        return 1
    token = matches[0]
    print(f"export {name}='{token}'" if export else token)
    return 0


SAME_KEYS = ("QDRANT_API_KEY and QDRANT_READ_ONLY_API_KEY have the same value, so the read-only key can also change and delete memories. Nothing was changed.\n"
             "Fix: give QDRANT_API_KEY a new value (make one with: openssl rand -hex 32) in every .env line that sets it, or in your shell if you set it there.\n"
             "Then run bin/aetulla up (on a first install: ./setup.sh). Programs that write to Qdrant need the new key.")


def same_keys(path: str) -> bool:
    try:
        stored = envfile.read(path)
    except FileNotFoundError:
        stored = {}
    admin, read_only = (os.environ.get(name) or stored.get(name, "") for name in KEYS)
    return bool(admin) and admin == read_only


if __name__ == "__main__":
    if sys.argv[1:2] == ["credentials"]:
        sys.exit(cmd_credentials(sys.argv[2] if len(sys.argv) > 2 else None, sys.argv[3:]))
    if len(sys.argv) == 3 and sys.argv[1] == "--check":
        if same_keys(sys.argv[2]):
            sys.exit(SAME_KEYS)
    elif len(sys.argv) == 2:
        made = fill(sys.argv[1])
        print("generated: " + ", ".join(made) if made else "local API keys already set")
    else:
        sys.exit(__doc__)
