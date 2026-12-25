"""Offline tests for the credential paths in lib/owui.py."""
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "lib"))
import owui  # noqa: E402


class CredentialPaths(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = tmp.name
        self.home = os.path.join(self.tmp, "home")
        self.state = os.path.join(self.home, ".aetulla")
        self.root = self.checkout("Aetulla.Test")

    def checkout(self, folder, dotenv=None):
        root = os.path.join(self.tmp, folder)
        os.makedirs(root, exist_ok=True)
        if dotenv is not None:
            with open(os.path.join(root, ".env"), "w") as f:
                f.write(dotenv)
        return root

    def paths(self, root=None, **environ):
        return owui.credential_paths(root or self.root, {"HOME": self.home, **environ})

    def pair(self, *folder):
        return os.path.join(*folder, "owui-admin"), os.path.join(*folder, "owui-api-key")

    def test_default_state_gives_scoped_and_legacy_pairs(self):
        for project in ("aetulla", "second"):
            got = self.paths(COMPOSE_PROJECT_NAME=project)
            self.assertEqual(got["project"], project)
            self.assertEqual(got["scoped"], self.pair(self.state, "instances", project))
            self.assertEqual(got["legacy"], self.pair(self.state))
        self.assertFalse(os.path.exists(self.state), "the resolver must not create anything")

    def test_existing_legacy_files_do_not_change_the_answer(self):
        os.makedirs(self.state)
        for path in self.pair(self.state):
            with open(path, "w") as f:
                f.write("x\n")
        got = self.paths(COMPOSE_PROJECT_NAME="aetulla")
        self.assertEqual(got["scoped"], self.pair(self.state, "instances", "aetulla"))

    def test_project_precedence(self):
        root = self.checkout("Some.Dir", "# c\nCOMPOSE_PROJECT_NAME=\"first\"\nCOMPOSE_PROJECT_NAME=later\n")
        self.assertEqual(self.paths(root, COMPOSE_PROJECT_NAME="fromenv")["project"], "fromenv")
        self.assertEqual(self.paths(root)["project"], "later")          # the last line wins, as in compose
        self.assertEqual(self.paths(root, COMPOSE_PROJECT_NAME="")["project"], "later")
        root = self.checkout("Quoted", "COMPOSE_PROJECT_NAME='single'\n")
        self.assertEqual(self.paths(root)["project"], "single")

    def test_project_from_folder_name(self):
        for folder, project in (("Aetulla.Test", "aetullatest"), ("-_My App_2", "myapp_2"), ("...", "aetulla")):
            root = os.path.join(self.tmp, "cases", folder) if folder == "..." else self.checkout(folder)
            if folder == "...":
                os.makedirs(root)
            self.assertEqual(self.paths(root)["project"], project)
        root = self.checkout("Empty.Value", "COMPOSE_PROJECT_NAME=\n")
        self.assertEqual(self.paths(root + os.sep)["project"], "emptyvalue")

    def test_invalid_project_is_refused(self):
        for bad in ("../x", "Upper", "-x", "a b", "a/b", "a\n"):
            with self.assertRaises(owui.OwuiError, msg=repr(bad)):
                self.paths(COMPOSE_PROJECT_NAME=bad)
        with self.assertRaises(owui.OwuiError):
            self.paths(self.checkout("bad", "COMPOSE_PROJECT_NAME=../../x\n"))

    def test_nondefault_home_keeps_flat_files(self):
        custom = os.path.join(self.tmp, "custom")
        got = self.paths(AETULLA_HOME=custom)
        self.assertEqual(got["scoped"], self.pair(custom))
        self.assertIsNone(got["legacy"])

    def test_default_home_set_explicitly_is_still_default(self):
        got = self.paths(AETULLA_HOME=self.state + os.sep, COMPOSE_PROJECT_NAME="aetulla")
        self.assertEqual(got["scoped"], self.pair(self.state, "instances", "aetulla"))
        self.assertIsNotNone(got["legacy"])

    def test_probe_key_file_needs_a_verified_marker_for_the_shared_key(self):
        scoped = self.pair(self.state, "instances", "second")
        shared = self.pair(self.state)
        marker = os.path.join(self.state, "instances", "second", "owui-legacy")

        def found(**environ):
            return owui.api_key_file(self.root, {"HOME": self.home, "COMPOSE_PROJECT_NAME": "second", **environ})

        os.makedirs(os.path.dirname(marker))
        open(shared[1], "w").close()
        self.assertEqual(found(), scoped[1])
        open(marker, "w").close()
        self.assertEqual(found(), shared[1])
        open(scoped[0], "w").close()
        self.assertEqual(found(), scoped[1])
        key = os.path.join(self.tmp, "my-key")
        self.assertEqual(found(AETULLA_OWUI_KEY_FILE=key), key)
        custom = os.path.join(self.tmp, "custom")
        self.assertEqual(found(AETULLA_HOME=custom), self.pair(custom)[1])

    def test_key_file_override_is_kept(self):
        key = os.path.join(self.tmp, "my-key")
        got = self.paths(AETULLA_OWUI_KEY_FILE=key)
        self.assertEqual((got["scoped"][1], got["legacy"][1]), (key, key))
        self.assertEqual(got["legacy"][0], self.pair(self.state)[0])
        got = self.paths(AETULLA_OWUI_KEY_FILE=key, AETULLA_HOME=os.path.join(self.tmp, "custom"))
        self.assertEqual(got["scoped"][1], key)


if __name__ == "__main__":
    unittest.main()
