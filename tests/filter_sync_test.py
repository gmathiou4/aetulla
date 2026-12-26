#!/usr/bin/env python3
"""Unit tests for filter_sync.py functions."""

import sys
import unittest
from pathlib import Path

# Determine project root (parent of tests/)
PROJECT_ROOT = Path(__file__).parent.parent
LIB_PATH = PROJECT_ROOT / "lib"

sys.path.insert(0, str(LIB_PATH))

import filter_sync as f


class FingerprintTest(unittest.TestCase):
    """Test fingerprint function."""

    def test_142_matches_known_hash(self):
        """Version 1.4.2 body should have expected SHA-256."""
        body = DecisionTests()._show("3fdb478:openwebui/functions/mem0_memory.py")
        fp = f.fingerprint(body)
        self.assertEqual(fp, "28f0252cb409d5ea9a0923c6fe46bf4de121db1859a08811ad180f69fd9f3b79")

    def test_141_matches_known_hash(self):
        """Version 1.4.1 body should have expected SHA-256."""
        body = DecisionTests()._show("b38f909:openwebui/functions/mem0_memory.py")
        fp = f.fingerprint(body)
        self.assertEqual(fp, "5426f805be5e4133e6ed06177e91de89ab95edaf06e03f17ec9905e64544b2df")

    def test_crlf_normalized(self):
        """CRLF line endings are normalized for fingerprint (trailing \r removed)."""
        # After normalization, both have same trailing \n
        body_lf = "version: 1.0\n"
        body_crlf = "version: 1.0\r\n"
        self.assertEqual(f.fingerprint(body_lf), f.fingerprint(body_crlf))

    def test_empty_returns_hash(self):
        """Empty content returns its SHA-256 hash (not empty string)."""
        # SHA-256 of empty string is well-known
        self.assertEqual(f.fingerprint(""), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")


class VersionTest(unittest.TestCase):
    """Test version function."""

    def test_extract_version(self):
        """Version should be extracted from metadata block."""
        body = '''"""
author: aetulla
version: 1.4.2
description: >
  Test
"""'''
        self.assertEqual(f.version(body), "1.4.2")

    def test_no_version_returns_empty(self):
        """Missing version returns empty string."""
        body = '"""author: aetulla"""'
        self.assertEqual(f.version(body), "")

    def test_whitespace_in_version(self):
        """Version whitespace is stripped."""
        body = '''"""
author: aetulla
version:   1.4.2  
description: Test
"""'''
        self.assertEqual(f.version(body), "1.4.2")


class DecisionTest(unittest.TestCase):
    """Test decide function with authentic historical bodies."""

    def setUp(self):
        """Get authentic filter bodies from Git history."""
        show = DecisionTests()._show
        self.body_141 = show("b38f909:openwebui/functions/mem0_memory.py")
        self.body_142 = show("3fdb478:openwebui/functions/mem0_memory.py")

    def test_older_version_returns_3(self):
        """Older 1.4.1 should get upgrade to 1.4.2."""
        self.assertEqual(f.decide(self.body_141, self.body_142), 3)

    def test_same_version_returns_0(self):
        """Same version (body identical) returns nothing to do."""
        self.assertEqual(f.decide(self.body_142, self.body_142), 0)

    def test_newer_installed_returns_0(self):
        """Newer installed should not be downgraded."""
        newer = self.body_142.replace("version: 1.4.2", "version: 1.5.0")
        self.assertEqual(f.decide(newer, self.body_142), 0)

    def test_edited_returns_4(self):
        """Edited content should not be overwritten."""
        edited = self.body_142 + "\n# comment"
        self.assertEqual(f.decide(edited, self.body_142), 4)

    def test_foreign_author_returns_4(self):
        """Non-Aetulla author returns 4."""
        foreign = '''"""
author: other
version: 1.0
description: Test
"""'''
        self.assertEqual(f.decide(foreign, self.body_142), 4)

    def test_malformed_returns_4(self):
        """Malformed (no version) returns 4."""
        malformed = '"""author: aetulla"""'
        self.assertEqual(f.decide(malformed, self.body_142), 4)

    def test_auth_only_no_upgrade_if_marker_present(self):
        """In auth_only mode, no upgrade if marker already present."""
        edited = self.body_142.replace("requirements: requests",
                                        "_qdrant_headers\nrequirements: requests")
        self.assertEqual(f.decide(edited, self.body_142, auth_only=True), 0)

    def test_auth_only_upgrade_if_no_marker(self):
        """In auth_only mode, upgrade still works if no marker."""
        self.assertEqual(f.decide(self.body_141, self.body_142, auth_only=True), 3)


class DecisionTests(unittest.TestCase):
    """Exercises every outcome including CRLF and edits retaining marker.

    Per the ticket:
      - Older version (1.4.2) vs newer shipped (1.4.10) -> 3 (upgrade needed)
      - Edited same version (1.4.2) vs base (1.4.2) -> 4 (not touched, edited)
      - Newer installed (1.4.10) vs older shipped (1.4.2) -> 0 (nothing to do)
      - auth_only with marker present -> 0
    """

    def test_all_outcomes(self):
        """Test the core tuple from the ticket requirement."""
        import subprocess
        result = subprocess.run(
            ["git", "show", "3fdb478:openwebui/functions/mem0_memory.py"],
            capture_output=True, text=True,
            cwd=str(PROJECT_ROOT)
        )
        s = result.stdout

        # Newer version (1.4.10 > 1.4.2) - this is what shipped could be
        t = s.replace("version: 1.4.2", "version: 1.4.10", 1)

        # Case 1: older installed (1.4.2), newer shipped (1.4.10) -> 3
        case1 = f.decide(s, t)

        # Case 2: edited same version (1.4.2 with "# edit") vs base (1.4.2) -> 4
        # Must compare to SAME version base for "edited" semantics
        edited_body = s + "\n# manual edit"
        case2 = f.decide(edited_body, s)

        # Case 3: newer installed (1.4.10), older shipped (1.4.2) -> 0
        case3 = f.decide(t, s)

        # Case 4: auth_only with marker present -> 0
        s_with_marker = s.replace("requirements: requests", "_qdrant_headers\nrequirements: requests")
        case4 = f.decide(s_with_marker, t, True)

        self.assertEqual((case1, case2, case3, case4), (3, 4, 0, 0))

    def _show(self, spec):
        import subprocess
        return subprocess.run(["git", "show", spec], capture_output=True, check=True,
                              encoding="utf-8", cwd=str(PROJECT_ROOT)).stdout

    def test_installer_fixtures_are_recognized(self):
        import json
        for commit in ("b38f909", "3fdb478"):
            content = json.loads(self._show(commit + ":installer/fixtures/mem0_memory_function.json"))["content"]
            digest = f.fingerprint(content)
            self.assertIn(digest, f.KNOWN_FILTERS, f"fixture at {commit} is not recognized: {digest}")

    def test_crlf_missing_and_edits(self):
        s = self._show("3fdb478:openwebui/functions/mem0_memory.py")
        t = s.replace("version: 1.4.2", "version: 1.4.10", 1)
        self.assertEqual(f.decide(s.replace("\n", "\r\n"), t), 3)
        self.assertEqual(f.decide(s.replace("\n", "\r\n"), s), 0)
        self.assertEqual(f.decide(None, t), 0)
        edited = s + "\n# keeps _qdrant_headers"
        self.assertEqual(f.decide(edited, t), 4)
        self.assertEqual(f.decide(edited, s), 4)

    def test_invalid_shipped_raises(self):
        s = self._show("3fdb478:openwebui/functions/mem0_memory.py")
        for broken in ("", s.replace("author: aetulla", "author: other", 1),
                       s.replace("version: 1.4.2", "version: next", 1)):
            with self.assertRaises(ValueError):
                f.decide(s, broken)


class DatabaseTests(unittest.TestCase):
    """main() against a real SQLite file."""

    def setUp(self):
        import contextlib
        import io
        import json
        import sqlite3
        import tempfile
        self.contextlib, self.io, self.sqlite3 = contextlib, io, sqlite3
        show = DecisionTests()._show
        self.old = json.loads(show("b38f909:installer/fixtures/mem0_memory_function.json"))["content"]
        self.mid = show("3fdb478:openwebui/functions/mem0_memory.py")
        self.new = self.mid.replace("version: 1.4.2", "version: 1.4.10", 1)
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.dir = Path(folder.name)
        self.db = self.dir / "web ui?.db"
        self.source = self.dir / "filter.py"
        self.source.write_text(self.new, encoding="utf-8")
        self.sql("CREATE TABLE function (id TEXT PRIMARY KEY, user_id TEXT, name TEXT, type TEXT, "
                 "content TEXT, meta TEXT, valves TEXT, is_active INTEGER, is_global INTEGER, "
                 "updated_at INTEGER, created_at INTEGER)")
        self.install(self.old)

    def sql(self, query, args=()):
        con = self.sqlite3.connect(str(self.db))
        try:
            with con:
                return con.execute(query, args).fetchall()
        finally:
            con.close()

    def install(self, content, active=1):
        self.sql("DELETE FROM function")
        for ident, body in (("mem0_memory", content), ("other", "unrelated")):
            self.sql("INSERT INTO function VALUES (?,?,?,?,?,?,?,?,?,?,?)",
                     (ident, "system", "Name", "filter", body, '{"custom": 1}',
                      '{"user_id": "someone"}', active, 1, 10, 5))

    def rows(self):
        return self.sql("SELECT * FROM function ORDER BY id")

    def run_main(self, *flags):
        out, err = self.io.StringIO(), self.io.StringIO()
        with self.contextlib.redirect_stdout(out), self.contextlib.redirect_stderr(err):
            code = f.main([str(self.db), str(self.source), *flags])
        return code, out.getvalue(), err.getvalue()

    def checked(self):
        code, out, err = self.run_main("--upgrade", "--check")
        self.assertEqual((code, err), (3, ""))
        self.assertEqual(out, f.fingerprint(self.sql(
            "SELECT content FROM function WHERE id='mem0_memory'")[0][0]) + "\n")
        return out.strip()

    def test_upgrade_keeps_settings_and_runs_once(self):
        for active in (1, 0):
            self.install(self.old, active)
            before = self.rows()
            digest = self.checked()
            self.assertEqual(self.rows(), before)
            code, out, err = self.run_main("--upgrade", "--expected", digest)
            self.assertEqual((code, err), (0, ""))
            self.assertEqual(out, f"Mem0 filter updated: {f.version(self.old)} -> 1.4.10\n")
            after = self.rows()
            self.assertEqual(after[0][4], self.new)
            self.assertEqual(after[0][:4] + after[0][5:9] + after[0][10:],
                             before[0][:4] + before[0][5:9] + before[0][10:])
            self.assertGreater(after[0][9], 10)
            self.assertEqual(after[1], before[1])
            self.assertEqual(self.run_main("--upgrade", "--check"), (0, "", ""))
            self.assertEqual(self.run_main("--upgrade", "--expected", digest)[0], 1)
            self.assertEqual(self.rows(), after)

    def test_write_without_expected_is_rejected(self):
        before = self.rows()
        code, _, err = self.run_main("--upgrade")
        self.assertEqual(code, 1)
        self.assertIn("--expected", err)
        self.assertEqual(self.rows(), before)

    def test_changes_between_check_and_write_are_rejected(self):
        self.assertNotEqual(self.old, self.mid)
        digest = self.checked()
        for content in (self.mid, self.old + "\n# mine", None):
            if content is None:
                self.sql("DELETE FROM function WHERE id='mem0_memory'")
            else:
                self.install(content)
            before = self.rows()
            code, out, err = self.run_main("--upgrade", "--expected", digest)
            self.assertEqual((code, out), (1, ""), content)
            self.assertIn("changed", err)
            self.assertEqual(self.rows(), before)

    def test_hand_edit_is_protected(self):
        edited = self.old + "\n# mine"
        self.install(edited)
        before = self.rows()
        for flags in (("--upgrade", "--check"), ("--upgrade", "--expected", f.fingerprint(edited))):
            code, out, err = self.run_main(*flags)
            self.assertEqual((code, out), (4, ""), flags)
            self.assertIn("WARNING", err)
            self.assertNotIn("# mine", err)
        self.assertEqual(self.rows(), before)

    def test_failed_verification_rolls_back(self):
        self.sql("CREATE TRIGGER mangle AFTER UPDATE OF content ON function BEGIN "
                 "UPDATE function SET content='mangled' WHERE id=NEW.id; END")
        before = self.rows()
        self.assertEqual(self.run_main("--upgrade", "--expected", self.checked())[0], 1)
        self.assertEqual(self.rows(), before)

    def test_missing_row_and_database(self):
        self.sql("DELETE FROM function WHERE id='mem0_memory'")
        self.assertEqual(self.run_main("--upgrade", "--check"), (0, "", ""))
        self.assertEqual(self.run_main(), (0, "", ""))
        self.db.unlink()
        for flags in (("--upgrade", "--check"), ("--check",), ()):
            code, out, err = self.run_main(*flags)
            self.assertEqual((code, out), (0, ""), flags)
            self.assertIn("nothing to sync", err)
        code, _, err = self.run_main("--upgrade", "--expected", "0" * 64)
        self.assertEqual(code, 1)
        self.assertIn("ERROR", err)
        self.assertFalse(self.db.exists())

    def test_empty_database_file_is_left_empty(self):
        self.db.write_bytes(b"")     # Open WebUI has only just created the file
        for flags in (("--upgrade", "--check"), ("--check",), ()):
            code, out, err = self.run_main(*flags)
            self.assertEqual((code, out), (0, ""), flags)
            self.assertIn("nothing to sync", err)
        self.assertEqual(self.run_main("--upgrade", "--expected", "0" * 64)[0], 1)
        self.assertEqual(self.db.stat().st_size, 0)

    def test_invalid_source_and_database_are_errors(self):
        before = self.rows()
        self.source.write_text("broken", encoding="utf-8")
        self.assertEqual(self.run_main("--upgrade", "--check")[0], 1)
        self.source.unlink()
        self.assertEqual(self.run_main()[0], 1)
        self.assertEqual(self.rows(), before)
        self.source.write_text(self.new, encoding="utf-8")
        self.db.write_text("not a database" * 100, encoding="utf-8")
        self.assertEqual(self.run_main("--check")[0], 1)

    def test_protected_keyless_filter_names_the_fix(self):
        keyless = next(body for body in (self.old, self.mid) if f.MARKER not in body)
        self.install(keyless + "\n# mine")
        for flags in (("--upgrade", "--check"), ("--check",)):
            code, _, err = self.run_main(*flags)
            self.assertEqual(code, 4, flags)
            self.assertIn("api-key header", err)

    def test_release_without_fingerprint_is_replaced_with_a_warning(self):
        for number in ("1.0", "1.1.1", "1.3.0", "1.4.0"):
            older = self.old.replace("version: 1.4.1", f"version: {number}", 1)
            self.assertNotEqual(older, self.old)
            for mode in (("--upgrade",), ()):
                self.install(older)
                code, out, _ = self.run_main(*mode, "--check")
                self.assertEqual(code, 3, (number, mode))
                code, _, err = self.run_main(*mode, "--expected", f.fingerprint(older))
                self.assertEqual(code, 0, (number, mode))
                self.assertIn("could not be detected", err)
                self.assertEqual(self.rows()[0][4], self.new)
                self.assertEqual(self.run_main(*mode, "--check"), (0, "", ""))
        # one that already sends the key is not broken, so it stays protected
        keyed = self.mid.replace("version: 1.4.2", "version: 1.3.0", 1)
        self.install(keyed)
        self.assertEqual(self.run_main("--upgrade", "--check")[0], 4)
        self.assertEqual(self.rows()[0][4], keyed)

    def test_legacy_calls_only_add_authentication(self):
        keyless = next(body for body in (self.old, self.mid) if f.MARKER not in body)
        self.install(keyless)
        self.assertEqual(self.run_main("--check"), (3, "", ""))
        self.assertEqual(self.run_main("--expected", f.fingerprint(keyless))[0], 0)
        self.assertEqual(self.rows()[0][4], self.new)
        self.install(keyless)
        self.assertEqual(self.run_main()[0], 0)
        self.assertEqual(self.rows()[0][4], self.new)
        self.install(self.old + "\n# _qdrant_headers")
        before = self.rows()
        self.assertEqual(self.run_main(), (0, "", ""))
        self.assertEqual(self.rows(), before)


class ReleaseTests(unittest.TestCase):
    """The filter this checkout really ships."""

    # Reviewed release metadata. A change to the filter needs a new version and fingerprint here.
    RELEASE = ("1.4.3", "79b7f3f0091b224006aa1c118882747e0de2b4061054c0bd1c7aab947975a0b7")

    def setUp(self):
        self.shipped = (PROJECT_ROOT / "openwebui" / "functions" / "mem0_memory.py").read_bytes().decode("utf-8")

    def test_shipped_is_newer_and_matches_the_fixture(self):
        import json
        fixture = PROJECT_ROOT / "installer" / "fixtures" / "mem0_memory_function.json"
        content = json.loads(fixture.read_text(encoding="utf-8"))["content"]
        self.assertGreater(tuple(map(int, f.version(self.shipped).split("."))), (1, 4, 2))
        self.assertEqual(self.shipped.replace("\r\n", "\n"), content.replace("\r\n", "\n"))

    def test_predecessors_are_upgraded(self):
        import json
        show = DecisionTests()._show
        for commit in ("b38f909", "3fdb478"):
            source = show(commit + ":openwebui/functions/mem0_memory.py")
            fixture = json.loads(show(commit + ":installer/fixtures/mem0_memory_function.json"))["content"]
            for label, installed in (("source", source), ("fixture", fixture)):
                self.assertEqual(f.decide(installed, self.shipped), 3, f"{commit} {label}")

    def test_older_filters_in_history_are_upgraded(self):
        import subprocess
        show = DecisionTests()._show
        path = "openwebui/functions/mem0_memory.py"
        commits = subprocess.run(["git", "log", "--format=%H", "--diff-filter=AM", "--", path],
                                 capture_output=True, check=True, encoding="utf-8",
                                 cwd=str(PROJECT_ROOT)).stdout.split()
        checked = 0
        for commit in commits:
            body = show(f"{commit}:{path}")
            number = f.version(body)
            if (number and tuple(map(int, number.split("."))) < f.FIRST_FINGERPRINTED
                    and f.MARKER not in body and f._field(body, "author") == "aetulla"):
                self.assertEqual(f.decide(body, self.shipped), 3, commit)
                checked += 1
        self.assertGreater(checked, 0, "no older filter found in history")

    def test_update_tests_import_without_pythonpath(self):
        import os
        import subprocess
        env = {k: v for k, v in os.environ.items() if k != "PYTHONPATH"}
        done = subprocess.run([sys.executable, str(PROJECT_ROOT / "tests" / "filter_update_test.py"), "--help"],
                              env=env, capture_output=True, encoding="utf-8", timeout=60)
        self.assertEqual(done.returncode, 0, done.stderr)

    def test_release_is_pinned(self):
        actual = (f.version(self.shipped), f.fingerprint(self.shipped))
        self.assertEqual(actual, self.RELEASE,
                         f"shipped filter is version {actual[0]} sha256 {actual[1]}: after review, set RELEASE "
                         "to these and add the hash to KNOWN_FILTERS in lib/filter_sync.py")
        # without this the next release would take an unedited install of this one for a hand edit
        self.assertIn(actual[1], f.KNOWN_FILTERS)


if __name__ == "__main__":
    unittest.main()
