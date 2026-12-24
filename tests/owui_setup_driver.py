"""Helper of owui_setup_test.sh. Starts no server and contacts nothing.

splice SRC DST SEED  write the real setup.sh without steps 3 and 4 (containers, models, collection) to DST
tty CHECKOUT         run its setup.sh at a pseudo-terminal; the password comes from FAKE_PASSWORD, never from argv
owui CHECKOUT ARGS   run the checkout's real lib/owui.py with an in-process Open WebUI kept in FAKE_SERVER
"""
import json
import os
import pty
import re
import select
import shlex
import signal
import sys

sys.dont_write_bytecode = True


def splice(source: str, target: str, seed: str) -> None:
    with open(source, encoding="utf-8") as f:
        text = f.read()
    start, end = (re.search(rf"^echo .*\[{step}/6\]", text, re.M).start() for step in (3, 5))
    # what the later steps need from the part left out
    between = 'set -a; source .env; set +a\nCTR="${AETULLA_CTR_PREFIX-}"\n'
    tail = text[end:].replace("> /tmp/seed_write.json", "> " + shlex.quote(seed))
    with open(target, "w", encoding="utf-8") as f:
        f.write(text[:start] + between + tail)


def tty(checkout: str) -> int:
    password = os.environ.pop("FAKE_PASSWORD", "").encode()
    pid, fd = pty.fork()
    if pid == 0:
        os.chdir(checkout)
        os.execv("/bin/bash", ["bash", "setup.sh"])
    out, seen = b"", 0
    prompts = re.compile(rb"\]: |Password: |Repeat it: ")
    while True:
        if not select.select([fd], [], [], 60)[0]:
            os.kill(pid, signal.SIGKILL)
            out += b"\nDRIVER: the terminal went silent\n"
            break
        try:
            chunk = os.read(fd, 4096)
        except OSError:
            break
        if not chunk:
            break
        out += chunk
        while True:
            prompt = prompts.search(out, seen)
            if not prompt:
                break
            seen = prompt.end()
            os.write(fd, (b"" if prompt.group() == b"]: " else password) + b"\n")
    status = os.waitpid(pid, 0)[1]
    os.close(fd)
    sys.stdout.buffer.write(out.replace(b"\r", b""))
    return os.waitstatus_to_exitcode(status)


def run_owui(checkout: str, args: list) -> int:
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    sys.path.insert(0, os.path.join(checkout, "lib"))
    import owui                                 # the checkout's copy: imported first, so the fake server uses it too
    from owui_accounts_test import Server

    state = os.environ["FAKE_SERVER"]
    fault = os.environ.get("FAKE_FAULT", "")

    class Persisted(Server):
        """bootstrap and apply are separate processes: the accounts live in a file between them."""

        def __init__(self, base):
            super().__init__()
            self.base = base
            if os.path.exists(state):
                with open(state, encoding="utf-8") as f:
                    self.users = json.load(f)["users"]
            if fault == "signup":
                self.signup_fault = "rejected"

        def call(self, method, path, body=None, token=None):
            if path == "/api/models" and not str(token).startswith("sk-"):      # apply asks with its session, not with a key
                if fault == "apply":
                    raise owui.OwuiError("GET /api/models: HTTP 500", 500)
                return {"data": []}
            try:
                return super().call(method, path, body, token)
            finally:
                with open(state, "w", encoding="utf-8") as f:
                    json.dump({"base": self.base, "users": self.users}, f)

    owui.Client = Persisted
    return owui.main(args)


if __name__ == "__main__":
    mode, rest = sys.argv[1], sys.argv[2:]
    if mode == "splice":
        splice(*rest)
    elif mode == "tty":
        sys.exit(tty(rest[0]))
    elif mode == "owui":
        sys.exit(run_owui(rest[0], rest[1:]))
    else:
        sys.exit(f"unknown mode: {mode}")
