# Contains lines of OpenMemory's main.py (https://github.com/mem0ai/mem0), which this script
# replaces when the mem0 image is built. Licensed under the Apache License, Version 2.0:
# see LICENSE and NOTICE.
#
# Modified by Aetulla (2026):
# - No CORS headers for any origin (upstream allows every origin).
# - Requests are checked for a local Host and Origin (local_guard.py).
"""Applied at image build (Dockerfile.mem0) to OpenMemory's main.py. Fails the build if upstream no longer matches.

Usage: python3 patch_mem0_api.py [MAIN_PY]
"""
import pathlib
import sys

OLD_IMPORT = "from fastapi.middleware.cors import CORSMiddleware\n"
NEW_IMPORT = "from app.local_guard import LocalOnly\n"
OLD_CORS = """app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_credentials=True,
    allow_methods=["*"],
    allow_headers=["*"],
)
"""
NEW_CORS = "app.add_middleware(LocalOnly)\n"
HEADER = ("# Modified by Aetulla (2026): CORS removed; only local Host/Origin accepted (app/local_guard.py).\n"
          "# OpenMemory is licensed under the Apache License, Version 2.0: https://github.com/mem0ai/mem0\n")


def main(argv):
    path = pathlib.Path(argv[0] if argv else "/usr/src/openmemory/main.py")
    text = path.read_text()
    for old, new in ((OLD_IMPORT, NEW_IMPORT), (OLD_CORS, NEW_CORS)):
        if text.count(old) != 1:
            sys.exit(f"patch_mem0_api: {path.name}: expected exactly one match for {old.splitlines()[0]!r}, "
                     f"found {text.count(old)}")
        text = text.replace(old, new)
    if "CORSMiddleware" in text:
        sys.exit(f"patch_mem0_api: {path.name}: another CORSMiddleware use is left")
    path.write_text(HEADER + text)
    print("patch_mem0_api: applied")


if __name__ == "__main__":
    main(sys.argv[1:])
