"""Offline tests: what the user is told about the first sign-in, by bootstrap and at the end of setup.sh."""
import os
import subprocess
import unittest

import owui_accounts_test as base
import owui

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


class SignIn(unittest.TestCase):
    setUp = base.Accounts.setUp
    run_cli = base.Accounts.run_cli
    scoped = base.Accounts.scoped

    def test_first_run_and_rerun_say_how_to_sign_in(self):
        with open(os.path.join(self.root, ".env"), "w") as f:
            f.write("OPEN_WEBUI_PORT=4321\n")
        server = base.Server()
        for note in ("a random one", "already has"):
            self.assertEqual(self.run_cli(server), 0, self.output)
            email, password = owui.read_admin(self.scoped("owui-admin"))
            for text in ("http://localhost:4321", email, note):
                self.assertIn(text, self.output)
            self.assertNotIn(password, self.output)

    def test_unfinished_sign_in_is_not_announced(self):
        self.assertEqual(self.run_cli(base.Server("old@example.test")), 3, self.output)
        self.assertNotIn("Open WebUI sign-in", self.output)

    def finish_setup(self, bootstrap_rc):
        """Runs the account step and the closing lines of the real setup.sh against a stand-in bin/aetulla."""
        with open(os.path.join(REPO, "setup.sh"), encoding="utf-8") as f:
            text = f.read()
        helpers = text[text.index("RED="):text.index("STATUS_OK=1")]
        account = text[text.index("owui_rc=0\n"):text.index('echo "=== [6/6]')]
        closing = text[text.index('echo "======================================"'):]
        os.makedirs(os.path.join(self.tmp, "bin"), exist_ok=True)
        fake = os.path.join(self.tmp, "bin", "aetulla")
        with open(fake, "w") as f:
            f.write('#!/usr/bin/env bash\n[[ $2 == bootstrap ]] && exit "$BOOT_RC"\nexit 0\n')
        os.chmod(fake, 0o755)
        script = "set -euo pipefail\n" + helpers + "STATUS_OK=1\nN8N_ON=1\n" + account + closing
        env = {"PATH": os.environ["PATH"], "BOOT_RC": str(bootstrap_rc), "OPEN_WEBUI_PORT": "4321"}
        return subprocess.run(["/bin/bash", "-c", script], cwd=self.tmp, env=env, capture_output=True,
                              encoding="utf-8", timeout=30)

    def test_setup_closing_message_follows_the_bootstrap_result(self):
        done = self.finish_setup(0)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("Setup complete", done.stdout)
        self.assertIn("http://localhost:4321", done.stdout)
        self.assertNotIn("owui-admin", done.stdout)

        unfinished = self.finish_setup(3)
        self.assertEqual(unfinished.returncode, 0, unfinished.stderr)
        self.assertNotIn("Setup complete", unfinished.stdout)
        self.assertIn("sign-in is not set up", unfinished.stdout)
        self.assertIn("then run: bin/aetulla owui apply", unfinished.stdout)

        failed = self.finish_setup(1)
        self.assertEqual(failed.returncode, 1, failed.stdout)
        self.assertNotIn("Setup complete", failed.stdout)


if __name__ == "__main__":
    unittest.main()
