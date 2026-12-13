#!/usr/bin/env python3
"""Fill the local API keys in .env: a missing or empty key gets a new random value. Existing values are never changed.

Used by setup.sh and `aetulla up` / `aetulla update`. Prints key NAMES only, never a value.
Usage: python3 -I lib/keys.py PATH_TO_ENV
"""
import os
import secrets
import sys
import tempfile

KEYS = ("QDRANT_API_KEY", "QDRANT_READ_ONLY_API_KEY")


def fill(path):
    """-> names of the keys that were generated"""
    path = os.path.realpath(path)
    with open(path) as f:
        lines = f.read().splitlines()
    added = []
    for name in KEYS:
        hits = [i for i, line in enumerate(lines) if line.startswith(name + "=")]
        if hits and lines[hits[0]].split("=", 1)[1].strip().strip('"'):      # env_get reads the FIRST line
            continue
        line = f"{name}={secrets.token_hex(32)}"
        if hits:
            lines[hits[0]] = line
        else:
            lines.append(line)
        added.append(name)
    if added:
        fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".env.tmp.")     # mkstemp: mode 600
        with os.fdopen(fd, "w") as f:
            f.write("\n".join(lines) + "\n")
        os.replace(tmp, path)
    return added


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    made = fill(sys.argv[1])
    print("generated: " + ", ".join(made) if made else "local API keys already set")
