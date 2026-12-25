"""Read .env by the same rules as env_get in lib/profiles.sh: no $ expansion, no backslash escapes, no multi-line values."""
from __future__ import annotations

import re

PREFIX_RE = re.compile(r"[ \t]*(?:export[ \t]+)?")
ASSIGNMENT_RE = re.compile(r"([A-Za-z_][A-Za-z0-9_]*)[ \t]*=[ \t]*(.*)")


def load(path: str) -> list[str]:
    # surrogateescape: bytes that are not UTF-8 survive a rewrite unchanged
    with open(path, encoding="utf-8", errors="surrogateescape") as f:
        return f.read().splitlines()


def assignments(lines: list[str]) -> list[tuple[int, str, str]]:
    """-> (line index, name, value) for every assignment, in file order"""
    found = []
    for index, line in enumerate(lines):
        line = line.rstrip("\r")
        if index == 0:
            line = line.lstrip("\ufeff")      # a UTF-8 BOM, as some Windows editors write it
        match = ASSIGNMENT_RE.fullmatch(line[PREFIX_RE.match(line).end():])
        if not match:
            continue
        name, value = match.groups()
        if value[:1] in ('"', "'"):
            end = value.find(value[0], 1)
            if end != -1:
                value = value[1:end]
        else:
            value = value.split(" #", 1)[0].rstrip(" \t")
        found.append((index, name, value))
    return found


def read(path: str) -> dict[str, str]:
    """The last assignment wins, as in compose."""
    return {name: value for _, name, value in assignments(load(path))}
