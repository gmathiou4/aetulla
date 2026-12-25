#!/usr/bin/env python3
"""Runs INSIDE the open-webui container: update the stored Mem0 filter.

Only an unedited older Aetulla release is replaced; valves and the active flag are left alone.
Exception: a filter from before 1.4.1 that sends no Qdrant key has no fingerprint to compare. It is replaced with a warning.
Without --upgrade, only a filter that does not send the Qdrant key yet is replaced (Y-161).
Usage: filter_sync.py WEBUI_DB NEW_FILTER.py [--upgrade] [--check] [--expected HASH]
  --upgrade --check prints the installed fingerprint; --upgrade writes need it as --expected.
Exit: 0 nothing to do (also: no database or function table yet) / updated, 1 error, 2 wrong arguments, 3 (--check) update needed,
      4 edited or someone else's filter: not touched.
"""
import argparse
import hashlib
import re
import sqlite3
import sys
import time
from pathlib import Path

MARKER = "_qdrant_headers"

# fingerprint() of released filters: only these are known to be unedited and safe to replace
KNOWN_FILTERS = {
    "5426f805be5e4133e6ed06177e91de89ab95edaf06e03f17ec9905e64544b2df",  # 1.4.1
    "28f0252cb409d5ea9a0923c6fe46bf4de121db1859a08811ad180f69fd9f3b79",  # 1.4.2
    "79b7f3f0091b224006aa1c118882747e0de2b4061054c0bd1c7aab947975a0b7",  # 1.4.3
}

# older releases have no fingerprint here, so an edited one cannot be told from the original
FIRST_FINGERPRINTED = (1, 4, 1)

# printed on stderr: the caller reads the fingerprint from stdout
NOT_SET_UP = ("Mem0 filter: nothing to sync, Open WebUI has not set up its database yet. "
              "To install the filter, run ./setup.sh")


def fingerprint(content: str) -> str:
    """SHA-256 of the content with CRLF read as LF."""
    return hashlib.sha256(content.replace("\r\n", "\n").encode("utf-8")).hexdigest()


def _field(content: str, name: str) -> str:
    """A field of the opening metadata block, or ''."""
    block = re.match(r'\s*"""(.*?)"""', content, re.S)
    if not block:
        return ""
    found = re.search(rf"^{name}:[ \t]*(.*?)[ \t\r]*$", block.group(1), re.M)
    return found.group(1) if found else ""


def version(content: str) -> str:
    """The numeric dotted version of the metadata block, or '' if missing or invalid."""
    value = _field(content, "version")
    return value if re.fullmatch(r"\d+(\.\d+)*", value) else ""


def _numbers(dotted: str) -> tuple:
    return tuple(int(part) for part in dotted.split("."))


def decide(installed: "str | None", shipped: str, auth_only: bool = False) -> int:
    """0: missing, equivalent or newer. 3: older release to replace. 4: edited or foreign, do not touch.

    auth_only: a filter that already sends the Qdrant key is never upgraded.
    """
    if _field(shipped, "author") != "aetulla" or not version(shipped):
        raise ValueError("shipped filter has invalid Aetulla metadata")
    if installed is None or (auth_only and MARKER in installed):
        return 0
    digest = fingerprint(installed)
    if digest == fingerprint(shipped):
        return 0
    if _field(installed, "author") != "aetulla" or not version(installed):
        return 4
    old, new = _numbers(version(installed)), _numbers(version(shipped))
    if old > new:
        return 0
    if old == new:
        return 4
    # without the key recall stops, so such a release is replaced although it cannot be verified
    unverifiable = old < FIRST_FINGERPRINTED and MARKER not in installed
    return 3 if digest in KNOWN_FILTERS or unverifiable else 4


def _stored(con: sqlite3.Connection) -> "str | None":
    row = con.execute("SELECT content FROM function WHERE id='mem0_memory'").fetchone()
    if row is None:
        return None
    if not isinstance(row[0], str):
        raise ValueError("the stored mem0_memory content is not text")
    return row[0]


def _sync(con: sqlite3.Connection, content: str, args: argparse.Namespace) -> int:
    # with --expected a filter was there a moment ago: then a missing table is an error
    if args.expected is None and con.execute(
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name='function'").fetchone() is None:
        print(NOT_SET_UP, file=sys.stderr)
        return 0
    installed = _stored(con)
    if args.expected is not None and (installed is None or fingerprint(installed) != args.expected):
        raise ValueError("the filter changed since it was checked")
    action = decide(installed, content, auth_only=not args.upgrade)
    if action == 4:
        hint = "not updated" if args.upgrade else "add the api-key header to its Qdrant calls yourself"
        print(f"WARNING: the mem0_memory function is edited or not Aetulla's: {hint}", file=sys.stderr)
        if args.upgrade and MARKER not in installed:
            print("WARNING: it sends no Qdrant key, so memory recall may not work: "
                  "add the api-key header to its Qdrant calls yourself", file=sys.stderr)
    if action != 3:
        return action
    if args.check:
        if args.upgrade:
            print(fingerprint(installed))
        return 3
    changed = con.execute(
        "UPDATE function SET content=?, updated_at=? WHERE id='mem0_memory' AND content=?",
        (content, int(time.time()), installed),
    ).rowcount
    if changed != 1 or _stored(con) != content:
        raise ValueError("the new filter was not stored as written")
    con.commit()
    if fingerprint(installed) not in KNOWN_FILTERS:
        print(f"WARNING: changes made to the old {version(installed)} filter could not be detected. "
              "If you edited it, your copy is in the backup.", file=sys.stderr)
    print(f"Mem0 filter updated: {version(installed)} -> {version(content)}")
    return 0


def main(argv):
    parser = argparse.ArgumentParser(prog="filter_sync.py")
    parser.add_argument("db")
    parser.add_argument("source")
    parser.add_argument("--check", action="store_true")
    parser.add_argument("--upgrade", action="store_true")
    parser.add_argument("--expected")
    args = parser.parse_args(argv)
    try:
        if args.upgrade and not args.check and args.expected is None:
            raise ValueError("an upgrade needs --expected from --upgrade --check")
        content = Path(args.source).read_text(encoding="utf-8")
        db = Path(args.db).resolve()
        if args.expected is None and not db.exists():
            print(NOT_SET_UP, file=sys.stderr)
            return 0
        # mode=ro/rw: never create a database that is not there
        uri = db.as_uri() + ("?mode=ro" if args.check else "?mode=rw")
        con = sqlite3.connect(uri, uri=True, timeout=30, isolation_level=None)
        try:
            if not args.check:
                con.execute("BEGIN IMMEDIATE")  # no one else can write between our read and our update
            return _sync(con, content, args)
        finally:
            con.rollback()  # does nothing after a commit
            con.close()
    except (OSError, ValueError, sqlite3.Error) as error:
        print(f"ERROR: Mem0 filter not synced: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
