"""Offline tests: which account bootstrap and apply use, and that old credential files are never changed."""
import contextlib
import http.client
import io
import json
import os
import re
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(REPO, "lib"))
import owui  # noqa: E402


class Server:
    """An in-process Open WebUI: only the endpoints used here, no HTTP."""

    def __init__(self, email=None, password="pw", role="admin", key="sk-old"):
        self.users = {email: {"password": password, "role": role, "key": key}} if email else {}
        self.calls = []
        self.signin_error = None
        self.signup_fault = None

    def signups(self):
        return self.calls.count(("POST", "/api/v1/auths/signup"))

    def call(self, method, path, body=None, token=None):
        self.calls.append((method, path))
        if path == "/api/config":
            return {} if self.users else {"onboarding": True}
        if path == "/api/v1/auths/signup":
            assert not self.users, "signup on a populated server"
            if self.signup_fault == "rejected":
                raise owui.OwuiError("signup refused", 403)
            if self.signup_fault == "lost_request":
                raise owui.OwuiError("no answer")
            self.users[body["email"]] = {"password": body["password"], "role": "admin", "key": None}
            if self.signup_fault == "lost_response":
                raise owui.OwuiError("no answer")
            return {"role": "admin"}
        if path == "/api/v1/auths/signin":
            if self.signin_error:
                raise owui.OwuiError("signin failed", self.signin_error)
            user = self.users.get(body["email"])
            if not user or user["password"] != body["password"]:
                raise owui.OwuiError("signin failed", 400)
            return {"role": user["role"], "token": body["email"]}
        if path == "/api/v1/auths/sessions":
            return {"token": token, "session_id": "s"}
        if path == "/api/models":                # with an API key: only a key of this server is accepted
            if token not in [u["key"] for u in self.users.values() if u["key"]]:
                raise owui.OwuiError("not authenticated", 401)
            return {"data": []}
        if path.startswith("/api/v1/auths/sessions/"):
            return {}
        if path == "/api/v1/auths/admin/config":
            return {"ENABLE_API_KEYS": True}
        if path == "/api/v1/auths/api_key":
            user = self.users[token]
            if method == "POST":
                user["key"] = "sk-new-" + token
            if not user["key"]:
                raise owui.OwuiError("no key", 404)
            return {"api_key": user["key"]}
        raise AssertionError(f"unexpected call {method} {path}")


class Accounts(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = tmp.name
        self.home = os.path.join(self.tmp, "home")
        self.state = os.path.join(self.home, ".aetulla")
        self.root = os.path.join(self.tmp, "checkout")
        os.makedirs(os.path.join(self.root, "config/openwebui"))
        with open(os.path.join(self.root, "config/openwebui/admin.json"), "w") as f:
            json.dump({"auth.enable_api_keys": True}, f)

    def run_cli(self, server, command="bootstrap", project="one", **environ):
        args = {"bootstrap": ["bootstrap"], "key-file": ["key-file"]}.get(command, ["apply", "--only", "auth"])
        env = {"HOME": self.home, "COMPOSE_PROJECT_NAME": project, **environ}
        out = io.StringIO()
        with mock.patch.dict(os.environ, env, clear=True), mock.patch.object(owui, "ROOT", self.root), \
                mock.patch.object(owui, "Client", lambda base: server), \
                mock.patch.object(sys, "stdin", io.StringIO()), \
                contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
            code = owui.main(args)
        self.output = out.getvalue()
        self.assertNotRegex(self.output, r"(?<!bin/)aetulla owui", "a printed command does not run as typed")
        return code

    def scoped(self, name, project="one"):
        return os.path.join(self.state, "instances", project, name)

    def shared(self, name):
        return os.path.join(self.state, name)

    def put(self, path, text):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as f:
            f.write(text)
        os.chmod(path, 0o600)

    def read(self, path):
        with open(path, "rb") as f:
            return f.read()

    def old_files(self, key="sk-old"):
        self.put(self.shared("owui-admin"), "old@example.test\npw\n")
        self.put(self.shared("owui-api-key"), key + "\n")
        return self.snapshot()

    def snapshot(self):
        return self.read(self.shared("owui-admin")), self.read(self.shared("owui-api-key"))

    def assert_fresh(self, server, project):
        email, password = owui.read_admin(self.scoped("owui-admin", project))
        self.assertEqual(server.users[email]["password"], password)
        self.assertEqual(self.read(self.scoped("owui-api-key", project)).decode().strip(), server.users[email]["key"])
        self.assertFalse(os.path.exists(self.scoped("owui-legacy", project)))

    def test_unique_email_per_install_and_stable_reruns(self):
        emails = []
        for name in ("home-a", "home-b"):
            home = os.path.join(self.tmp, name)
            admin = os.path.join(home, ".aetulla", "instances", "one", "owui-admin")
            server = Server()
            self.assertEqual(self.run_cli(server, HOME=home), 0, self.output)
            before = self.read(admin)
            self.assertEqual(self.run_cli(server, HOME=home), 0, self.output)
            self.assertEqual(self.read(admin), before)
            self.assertEqual(server.signups(), 1)
            email, password = owui.read_admin(admin)
            self.assertRegex(email, re.compile(r"\Aadmin@aetulla-[0-9a-f]+\.local\Z"))
            self.assertGreaterEqual(len(password), 43)
            emails.append(email)
        self.assertNotEqual(emails[0], emails[1])

    def test_explicit_email_is_used_exactly(self):
        with open(os.path.join(self.root, ".env"), "w") as f:
            f.write("AETULLA_ADMIN_EMAIL=Me.Person@Example.test\n")
        server = Server()
        self.assertEqual(self.run_cli(server), 0, self.output)
        self.assertEqual(list(server.users), ["Me.Person@Example.test"])
        self.assertEqual(owui.read_admin(self.scoped("owui-admin"))[0], "Me.Person@Example.test")

    def test_rejected_signup_keeps_nothing_and_can_be_retried(self):
        server = Server()
        server.signup_fault = "rejected"
        self.assertEqual(self.run_cli(server), 1, self.output)
        self.assertIn("refused the sign-up", self.output)
        self.assertIn("shorter password", self.output)
        self.assertIn("Then run ./setup.sh again", self.output)
        self.assertFalse(os.path.exists(self.scoped("owui-admin")))
        self.assertFalse(os.path.exists(self.scoped("owui-admin.pending")))
        server.signup_fault = None
        self.assertEqual(self.run_cli(server), 0, self.output)
        self.assert_fresh(server, "one")

    def test_lost_response_is_recovered_without_a_second_signup(self):
        server = Server()
        server.signup_fault = "lost_response"
        self.assertEqual(self.run_cli(server), 1, self.output)
        self.assertIn("When that succeeds, run: bin/aetulla owui apply", self.output)
        pending = self.scoped("owui-admin.pending")
        kept = self.read(pending)
        self.assertEqual(stat.S_IMODE(os.stat(pending).st_mode), 0o600)
        self.assertFalse(os.path.exists(self.scoped("owui-admin")))
        self.assertNotIn(owui.read_admin(pending)[1], self.output)
        self.assertEqual(self.run_cli(server), 0, self.output)
        self.assertEqual(server.signups(), 1)
        self.assertEqual(self.read(self.scoped("owui-admin")), kept)
        self.assertFalse(os.path.exists(pending))
        self.assert_fresh(server, "one")

    def test_ambiguous_signup_stops_and_is_never_repeated(self):
        server = Server()
        server.signup_fault = "lost_request"
        self.assertEqual(self.run_cli(server), 1, self.output)
        pending = self.scoped("owui-admin.pending")
        kept = self.read(pending)
        server.signup_fault = None
        for users in ({}, {"other@example.test": {"password": "x", "role": "admin", "key": None}}):
            server.users = users
            for command in ("bootstrap", "apply"):
                self.assertEqual(self.run_cli(server, command), 3, self.output)
                self.assertNotIn(owui.read_admin(pending)[1], self.output)
                self.assertEqual("after a few minutes" in self.output, command == "bootstrap" and not users,
                                 self.output)
            self.assertEqual(server.signups(), 1)
            self.assertEqual(self.read(pending), kept)
            self.assertFalse(os.path.exists(self.scoped("owui-admin")))

    def test_lost_response_from_the_real_client_is_an_owui_error(self):
        for error in (http.client.RemoteDisconnected("closed"), TimeoutError(), http.client.IncompleteRead(b"")):
            client = owui.Client("http://127.0.0.1:1")
            with mock.patch.object(client.opener, "open", side_effect=error):
                with self.assertRaises(owui.OwuiError) as caught:
                    client.call("POST", "/api/v1/auths/signup", {})
            self.assertIsNone(caught.exception.code)

    def test_empty_server_gets_scoped_pair_despite_shared_files(self):
        before = self.old_files()
        server = Server()
        self.assertEqual(self.run_cli(server), 0, self.output)
        self.assert_fresh(server, "one")
        self.assertEqual(self.snapshot(), before)

    def test_old_install_then_new_install(self):
        before = self.old_files()
        old, new = Server("old@example.test"), Server()
        self.assertEqual(self.run_cli(old, project="old"), 0, self.output)
        self.assertEqual(self.run_cli(new, project="new"), 0, self.output)
        self.assert_fresh(new, "new")
        self.assertEqual(self.run_cli(old, project="old"), 0, self.output)
        self.assertTrue(os.path.exists(self.scoped("owui-legacy", "old")))
        self.assertEqual(self.snapshot(), before)

    def test_new_install_then_old_install(self):
        new = Server()
        self.assertEqual(self.run_cli(new, project="new"), 0, self.output)
        before = self.old_files()
        self.assertEqual(self.run_cli(Server("old@example.test"), project="old"), 0, self.output)
        self.assertEqual(self.run_cli(new, project="new"), 0, self.output)
        self.assert_fresh(new, "new")
        self.assertEqual(self.snapshot(), before)

    def test_verified_legacy_pair_is_recorded_without_touching_the_key(self):
        before = self.old_files()
        server = Server("old@example.test")
        self.assertEqual(self.run_cli(server), 0, self.output)
        self.assertEqual(self.read(self.scoped("owui-legacy")), b"legacy\n")
        self.assertNotIn(("POST", "/api/v1/auths/api_key"), server.calls)
        self.assertEqual(self.snapshot(), before)

    def test_updated_install_finds_its_key_without_bootstrap(self):
        before = self.old_files()
        server = Server("old@example.test")
        self.assertEqual(self.run_cli(server, "key-file"), 0, self.output)
        self.assertEqual(self.output.strip(), self.shared("owui-api-key"))
        self.assertNotIn(("POST", "/api/v1/auths/signup"), server.calls)
        self.assertNotIn(("POST", "/api/v1/auths/api_key"), server.calls)
        self.assertEqual(self.snapshot(), before)
        server.calls.clear()
        self.assertEqual(self.run_cli(server, "key-file"), 0, self.output)
        self.assertEqual(self.output.strip(), self.shared("owui-api-key"))
        self.assertEqual(server.calls, [])

    def test_key_file_reports_shared_files_that_do_not_fit(self):
        before = self.old_files()
        for server in (Server("old@example.test", key="sk-other"), Server("old@example.test", password="other", key="sk-other"),
                       Server()):
            self.assertEqual(self.run_cli(server, "key-file"), 0, self.output)
            self.assertIn("older sign-in files not verified", self.output)
            self.assertIn(self.scoped("owui-api-key"), self.output)
            self.assertFalse(os.path.exists(self.scoped("owui-legacy")))
            self.assertEqual(self.snapshot(), before)

    def test_old_key_that_works_is_used_without_the_old_password(self):
        before = self.old_files()                  # the password was changed in the browser since
        self.assertEqual(self.run_cli(Server("old@example.test", password="changed"), "key-file"), 0, self.output)
        self.assertEqual(self.output.strip(), self.shared("owui-api-key"))
        self.assertEqual(self.snapshot(), before)

    def test_old_key_without_a_sign_in_file(self):
        self.put(self.shared("owui-api-key"), "sk-old\n")
        self.assertEqual(self.run_cli(Server("old@example.test"), "key-file"), 0, self.output)
        self.assertEqual(self.output.strip(), self.shared("owui-api-key"))
        self.assertEqual(self.run_cli(Server("new@example.test", key="sk-other"), "key-file", project="two"), 0, self.output)
        self.assertIn("older sign-in files not verified", self.output)
        self.assertIn(self.scoped("owui-api-key", "two"), self.output)

    def test_only_a_proven_mismatch_drops_a_verified_marker(self):
        self.old_files()
        server = Server("old@example.test")
        user = server.users["old@example.test"]
        marker = self.scoped("owui-legacy")
        self.assertEqual(self.run_cli(server), 0, self.output)
        server.signin_error = 500
        self.assertEqual(self.run_cli(server), 1, self.output)
        self.assertTrue(os.path.exists(marker))
        server.signin_error = None
        for field, wrong in (("key", "sk-other"), ("password", "other")):
            right, user[field] = user[field], wrong
            self.assertEqual(self.run_cli(server), 3, self.output)
            self.assertFalse(os.path.exists(marker), field)
            user[field] = right
            self.assertEqual(self.run_cli(server), 0, self.output)
            self.assertTrue(os.path.exists(marker), field)

    def test_sign_in_file_without_any_account_says_to_move_it(self):
        self.put(self.scoped("owui-admin"), "mine@example.test\npw\n")
        kept = self.read(self.scoped("owui-admin"))
        for command in ("bootstrap", "apply"):
            server = Server()
            self.assertEqual(self.run_cli(server, command), 3, self.output)
            self.assertIn("has no account yet. Move " + self.scoped("owui-admin"), self.output)
            self.assertEqual(server.signups(), 0)
            self.assertEqual(self.read(self.scoped("owui-admin")), kept)

    def test_legacy_pair_that_does_not_fit_returns_3(self):
        cases = {"wrong password": Server("old@example.test", password="other"),
                 "not admin": Server("old@example.test", role="user"),
                 "other key": Server("old@example.test", key="sk-other"),
                 "account without key": Server("old@example.test", key=None)}
        before = self.old_files()
        for name, server in cases.items():
            self.assertEqual(self.run_cli(server), 3, name)
            self.assertIn(self.scoped("owui-admin"), self.output, name)
            self.assertNotIn(("POST", "/api/v1/auths/signup"), server.calls, name)
            self.assertNotIn(("POST", "/api/v1/auths/api_key"), server.calls, name)
            self.assertFalse(os.path.exists(self.scoped("owui-legacy")), name)
            self.assertEqual(self.snapshot(), before, name)

    def test_populated_server_without_admin_file_never_adopts_a_key(self):
        self.put(self.shared("owui-api-key"), "sk-old\n")
        for command in ("bootstrap", "apply"):
            server = Server("old@example.test")
            self.assertEqual(self.run_cli(server, command), 3, command)
            self.assertEqual(server.calls, [("GET", "/api/config")], command)
            self.assertIn(self.scoped("owui-admin"), self.output)
            self.assertIn("mkdir -p " + os.path.dirname(self.scoped("owui-admin")), self.output)
        self.assertFalse(os.path.exists(self.scoped("owui-legacy")))

    def test_orphaned_key_on_empty_server(self):
        self.put(self.scoped("owui-api-key"), "sk-orphan\n")
        server = Server()
        self.assertEqual(self.run_cli(server), 3, self.output)
        self.assertFalse(server.users)
        self.assertEqual(self.read(self.scoped("owui-api-key")), b"sk-orphan\n")

    def test_scoped_admin_wins_and_missing_key_is_completed(self):
        before = self.old_files()
        self.put(self.scoped("owui-admin"), "mine@example.test\npw\n")
        server = Server("mine@example.test", key=None)
        self.assertEqual(self.run_cli(server), 0, self.output)
        self.assertEqual(self.read(self.scoped("owui-api-key")), b"sk-new-mine@example.test\n")
        self.assertEqual(self.run_cli(server, "apply"), 0, self.output)
        self.assertEqual(self.snapshot(), before)

    def test_a_foreign_scoped_key_says_how_to_finish(self):
        self.put(self.scoped("owui-admin"), "mine@example.test\npw\n")
        self.put(self.scoped("owui-api-key"), "sk-other\n")
        self.assertEqual(self.run_cli(Server("mine@example.test")), 3, self.output)
        self.assertIn("Move it away and run: bin/aetulla owui bootstrap", self.output)

    def test_readme_uninstall_removes_the_files_of_this_install_only(self):
        with open(os.path.join(REPO, "README.md"), encoding="utf-8") as f:
            blocks = re.findall(r"```bash\n(.*?)```", f.read(), re.S)
        snippet, = [b for b in blocks if "owui-admin.pending" in b]
        cases = (("My.App", None, {}),
                 ("quoted", 'COMPOSE_PROJECT_NAME="named"\n', {}),
                 ("other", None, {"COMPOSE_PROJECT_NAME": "fromenv"}),
                 ("...", None, {}),
                 ("flat", None, {"AETULLA_HOME": os.path.join(self.tmp, "custom")}))
        kept = [self.shared("owui-admin"), self.shared("owui-api-key"), self.scoped("owui-admin", "neighbour")]
        for folder, dotenv, extra in cases:
            root = os.path.join(self.tmp, "cases", folder)
            os.makedirs(root)
            if dotenv:
                self.put(os.path.join(root, ".env"), dotenv)
            env = {"PATH": os.environ["PATH"], "HOME": self.home, **extra}
            own_folder = os.path.dirname(owui.credential_paths(root, env)["scoped"][0])
            own = [os.path.join(own_folder, name)
                   for name in ("owui-admin", "owui-admin.pending", "owui-api-key", "owui-legacy")]
            for path in own + kept:
                self.put(path, "x\n")
            done = subprocess.run(["/bin/bash", "-c", snippet], cwd=root, env=env, capture_output=True, timeout=30)
            self.assertEqual(done.returncode, 0, (folder, done.stderr))
            self.assertEqual([p for p in own if os.path.exists(p)], [], folder)
            self.assertEqual([p for p in kept if not os.path.exists(p)], [], folder)

    def test_legacy_admin_without_key_is_completed(self):
        self.put(self.shared("owui-admin"), "old@example.test\npw\n")
        self.assertEqual(self.run_cli(Server("old@example.test")), 0, self.output)
        self.assertEqual(self.read(self.shared("owui-api-key")), b"sk-old\n")
        self.assertTrue(os.path.exists(self.scoped("owui-legacy")))

    def test_apply_on_its_own(self):
        before = self.old_files()
        self.assertEqual(self.run_cli(Server("old@example.test"), "apply"), 0, self.output)
        self.assertEqual(self.run_cli(Server("old@example.test", password="other"), "apply"), 3, self.output)
        empty = Server()
        self.assertEqual(self.run_cli(empty, "apply"), 3, self.output)
        self.assertNotIn(("POST", "/api/v1/auths/signin"), empty.calls)
        self.assertEqual(self.snapshot(), before)
        self.assertFalse(os.path.exists(os.path.join(self.state, "instances")))

    def test_server_failure_is_an_error_not_a_missing_account(self):
        self.old_files()
        server = Server("old@example.test")
        server.signin_error = 500
        for command in ("bootstrap", "apply"):
            self.assertEqual(self.run_cli(server, command), 1, self.output)

    def test_explicit_overrides(self):
        before = self.old_files()
        custom = os.path.join(self.tmp, "custom")
        key = os.path.join(self.tmp, "my-key")
        server = Server()
        self.assertEqual(self.run_cli(server, AETULLA_HOME=custom, AETULLA_OWUI_KEY_FILE=key), 0, self.output)
        email, _ = owui.read_admin(os.path.join(custom, "owui-admin"))
        self.assertEqual(self.read(key).decode().strip(), server.users[email]["key"])
        self.assertEqual(self.run_cli(server, "apply", AETULLA_HOME=custom), 0, self.output)
        self.assertEqual(self.snapshot(), before)


if __name__ == "__main__":
    unittest.main()
