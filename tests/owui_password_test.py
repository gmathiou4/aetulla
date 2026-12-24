"""Offline tests: the first admin's password, typed at a real pseudo-terminal."""
import errno
import json
import os
import pty
import select
import signal
import sys
import tempfile
import termios
import traceback
import unittest
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "lib"))
import owui  # noqa: E402
from owui_accounts_test import Server  # noqa: E402

ASK, AGAIN = b"Password: ", b"Repeat it: "
GOOD = "  my pa ss \"'$`\\#!%é  "


def typed(text):
    return text.encode() + b"\n"


class Password(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = tmp.name
        self.home = os.path.join(self.tmp, "home")
        self.admin = os.path.join(self.home, ".aetulla", "instances", "one", "owui-admin")
        self.root = os.path.join(self.tmp, "checkout")
        os.makedirs(os.path.join(self.root, "config/openwebui"))
        with open(os.path.join(self.root, "config/openwebui/admin.json"), "w") as f:
            json.dump({"auth.enable_api_keys": True}, f)

    def child(self, server, result, redirect_stdin, cannot_hide):
        """Runs in the forked process, whose controlling terminal is the pseudo-terminal. Never returns."""
        try:
            signal.signal(signal.SIGINT, signal.default_int_handler)
            if redirect_stdin:
                os.dup2(os.open(os.devnull, os.O_RDONLY), 0)
            sys.stdin = open(0, closefd=False)
            sys.stdout = sys.stderr = open(1, "w", buffering=1, closefd=False)
            env = {"HOME": self.home, "COMPOSE_PROJECT_NAME": "one"}
            with mock.patch.dict(os.environ, env, clear=True), mock.patch.object(owui, "ROOT", self.root), \
                    mock.patch.object(owui, "Client", lambda base: server):
                if cannot_hide:
                    with mock.patch.object(termios, "tcgetattr", side_effect=termios.error("no control")):
                        code = owui.main(["bootstrap"])
                else:
                    code = owui.main(["bootstrap"])
            with open(result, "w") as f:
                json.dump({"code": code, "users": server.users, "signups": server.signups()}, f)
        except BaseException:
            traceback.print_exc()
        finally:
            os._exit(0)

    def read_terminal(self, master, output):
        if not select.select([master], [], [], 30)[0]:
            self.fail(f"the terminal went silent: {output!r}")
        try:
            return os.read(master, 1024)
        except OSError as e:
            if e.errno != errno.EIO:        # Linux reports a closed terminal this way
                raise
            return b""

    def bootstrap(self, server, answers=(), redirect_stdin=False, cannot_hide=False):
        """answers: (prompt to wait for, bytes to type). -> (child's result, everything the terminal showed)"""
        result = os.path.join(self.tmp, "result.json")
        pid, master = pty.fork()
        if pid == 0:
            self.child(server, result, redirect_stdin, cannot_hide)
        output, seen = b"", 0
        try:
            for prompt, answer in answers:
                while prompt not in output[seen:]:
                    chunk = self.read_terminal(master, output)
                    self.assertTrue(chunk, f"ended before {prompt!r}: {output!r}")
                    output += chunk
                seen = output.index(prompt, seen) + len(prompt)
                os.write(master, answer)
            while True:
                chunk = self.read_terminal(master, output)
                if not chunk:
                    break
                output += chunk
        finally:
            os.kill(pid, signal.SIGKILL)
            os.waitpid(pid, 0)
            os.close(master)
        self.assertTrue(os.path.exists(result), output)
        with open(result) as f:
            return json.load(f), output

    def assert_nothing_created(self, got, output):
        self.assertEqual((got["code"], got["signups"]), (1, 0), output)
        self.assertFalse(os.path.exists(self.admin))
        self.assertFalse(os.path.exists(self.admin + ".pending"))
        self.assertIn(b"no account was created. Run ./setup.sh again", output)

    def test_typed_password_is_used_exactly_and_never_shown(self):
        got, output = self.bootstrap(Server(), [(ASK, typed(GOOD)), (AGAIN, typed(GOOD))])
        self.assertEqual(got["code"], 0, output)
        email, password = owui.read_admin(self.admin)
        self.assertEqual(password, GOOD)
        self.assertEqual(got["users"][email]["password"], GOOD)
        self.assertIn(email.encode(), output)
        self.assertIn(b"Nothing appears while you type", output)
        self.assertIn(b"the one you just chose", output)
        self.assertNotIn(b"my pa ss", output)

    def test_unusable_input_is_asked_again(self):
        answers = [(ASK, typed(""))]
        for char in ("\x0b", "\x0c", "\x1d", "\x85", "\u2028"):
            answers.append((ASK, typed(f"hidden{char}split")))
        answers += [(ASK, b"\xff\n"),
                    (ASK, typed("hidden-first")), (AGAIN, typed("hidden-second")),
                    (ASK, typed(GOOD)), (AGAIN, typed(GOOD))]
        got, output = self.bootstrap(Server(), answers)
        self.assertEqual((got["code"], got["signups"]), (0, 1), output)
        self.assertEqual(owui.read_admin(self.admin)[1], GOOD)
        self.assertIn(b"passwords differ", output)
        self.assertNotIn(b"hidden", output)
        self.assertNotIn(b"my pa ss", output)

    def test_end_of_input_and_ctrl_c_create_nothing(self):
        for answers in ([(ASK, b"\x04")], [(ASK, b"\x03")],
                        [(ASK, typed(GOOD)), (AGAIN, b"\x04")], [(ASK, typed(GOOD)), (AGAIN, b"\x03")]):
            got, output = self.bootstrap(Server(), answers)
            self.assert_nothing_created(got, output)
            self.assertNotIn(b"my pa ss", output)

    def test_terminal_that_cannot_hide_input_creates_nothing(self):
        got, output = self.bootstrap(Server(), cannot_hide=True)
        self.assert_nothing_created(got, output)
        self.assertIn(b"cannot hide the password", output)
        self.assertNotIn(ASK, output)

    def test_redirected_stdin_gets_a_random_password_without_a_prompt(self):
        got, output = self.bootstrap(Server(), redirect_stdin=True)
        self.assertEqual(got["code"], 0, output)
        password = owui.read_admin(self.admin)[1]
        self.assertGreaterEqual(len(password), 43)
        self.assertIn(b"a random one", output)
        self.assertNotIn(ASK, output)
        self.assertNotIn(password.encode(), output)

    def test_existing_account_is_not_asked(self):
        got, output = self.bootstrap(Server("old@example.test"))
        self.assertEqual((got["code"], got["signups"]), (3, 0), output)
        self.assertNotIn(ASK, output)
        os.makedirs(os.path.dirname(self.admin), exist_ok=True)
        with open(self.admin, "w") as f:
            f.write("mine@example.test\npw\n")
        os.chmod(self.admin, 0o600)
        got, output = self.bootstrap(Server("mine@example.test", key=None))
        self.assertEqual((got["code"], got["signups"]), (0, 0), output)
        self.assertNotIn(ASK, output)


if __name__ == "__main__":
    unittest.main()
