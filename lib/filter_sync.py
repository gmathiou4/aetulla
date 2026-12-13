#!/usr/bin/env python3
"""Runs INSIDE the open-webui container: make the stored Mem0 filter send the Qdrant key (Y-161).

Only an Aetulla filter that does not send a key yet is replaced; valves and the active flag are left alone.
Usage: filter_sync.py WEBUI_DB NEW_FILTER.py [--check]
Exit: 0 nothing to do / updated, 3 (--check) update needed, 4 someone else's filter: not touched.
"""
import re
import sqlite3
import sys
import time

MARKER = "_qdrant_headers"


def main(argv):
    check = "--check" in argv
    db, source = [a for a in argv if a != "--check"]
    con = sqlite3.connect(db, timeout=30)
    try:
        row = con.execute("SELECT content FROM function WHERE id='mem0_memory'").fetchone()
        if row is None or MARKER in row[0]:
            return 0
        if not re.search(r"^author:\s*aetulla\s*$", row[0], re.M):
            print("the mem0_memory function is not Aetulla's: add the api-key header to its Qdrant calls yourself")
            return 4
        if check:
            return 3
        with open(source) as f:
            content = f.read()
        with con:
            con.execute("UPDATE function SET content=?, updated_at=? WHERE id='mem0_memory'", (content, int(time.time())))
        print("Mem0 filter updated: it now sends the Qdrant key")
        return 0
    finally:
        con.close()


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
