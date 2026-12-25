"""Offline test: running setup again keeps a Mem0 filter the user changed, and its settings and on/off state."""
import json
import os
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(REPO, "lib"))
import owui  # noqa: E402
import filter_sync  # noqa: E402

SEED = os.path.join(REPO, "installer/seed_openwebui.py")
SPEC = json.loads(Path(REPO, "config/openwebui/functions.json").read_text(encoding="utf-8"))["mem0_memory"]
SHIPPED = Path(REPO, SPEC["file"]).read_text(encoding="utf-8")


def seeder():
    import importlib.util
    spec = importlib.util.spec_from_file_location("seed_openwebui", SEED)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class Seed(unittest.TestCase):
    def setUp(self):
        self.seed = seeder()
        self.db = sqlite3.connect(":memory:")
        self.addCleanup(self.db.close)
        self.db.execute("CREATE TABLE function (id TEXT PRIMARY KEY, user_id, name, type, content, meta, valves, is_active, is_global, updated_at, created_at)")
        self.fixture = self.seed.load_fixture("mem0_memory_function.json")

    def run_seed(self, **valves):
        self.seed.seed_function(self.db, self.fixture, valves)
        return self.db.execute("SELECT content, valves, is_active FROM function").fetchone()

    def test_new_install_gets_the_filter_switched_on(self):
        content, valves, active = self.run_seed(user_id="anna")
        self.assertEqual((content, json.loads(valves), active), (self.fixture["content"], {"user_id": "anna"}, 1))

    def test_a_second_setup_keeps_code_settings_and_off_state(self):
        self.run_seed(user_id="anna")
        self.db.execute("UPDATE function SET content='my own code', valves=?, is_active=0", (json.dumps({"user_id": "old", "top_k": 7}),))
        content, valves, active = self.run_seed(user_id="anna")
        self.assertEqual((content, json.loads(valves), active), ("my own code", {"user_id": "anna", "top_k": 7}, 0))

    def test_fixture_metadata_comes_from_source_header(self):
        self.run_seed()
        meta = json.loads(self.db.execute("SELECT meta FROM function").fetchone()[0])
        manifest = meta["manifest"]
        self.assertEqual(manifest["version"], filter_sync.version(SHIPPED))
        self.assertEqual(manifest["author"], "aetulla")
        self.assertEqual(set(manifest), {"title", "author", "version", "description", "requirements"})
        self.assertEqual(meta["description"], "Ambient long-term memory via local OpenMemory + Qdrant + Ollama.")
        self.assertEqual(manifest["description"], meta["description"])

    def test_metadata_follows_the_code(self):
        self.fixture["content"] = self.fixture["content"].replace("\nversion: ", "\nversion: 9.", 1)
        self.run_seed()
        meta = json.loads(self.db.execute("SELECT meta FROM function").fetchone()[0])
        self.assertEqual(meta["manifest"]["version"], "9." + filter_sync.version(SHIPPED))

    def test_second_seed_preserves_user_meta(self):
        self.run_seed()
        self.db.execute("UPDATE function SET meta='{\"mine\": 1}'")
        self.run_seed()
        meta = json.loads(self.db.execute("SELECT meta FROM function").fetchone()[0])
        self.assertDictEqual(meta, {"mine": 1})

    def test_docker_cp_replaces_on_second_run(self):
        """Test: docker cp installer/fixtures/. replaces files instead of nesting on re-run."""
        import shutil

        # Get the line that starts with 'docker cp installer/fixtures'
        setup_content = Path(REPO, "setup.sh").read_text(encoding="utf-8")
        lines = setup_content.split('\n')
        fixture_line = next(l for l in lines if l.startswith("docker cp installer/fixtures"))

        # Create temp folder with its own installer/fixtures holding one file
        tmpdir = Path(tempfile.mkdtemp())
        self.addCleanup(lambda: shutil.rmtree(tmpdir))
        (tmpdir / "installer" / "fixtures").mkdir(parents=True)
        test_file = tmpdir / "installer" / "fixtures" / "a"
        test_file.write_text("1")

        # Run with bash, cwd = that folder: 'CTR=; docker(){ cp -R "$2" out; }' followed by newline and the line
        script = 'CTR=; docker(){ cp -R "$2" out; }\n' + fixture_line
        result1 = subprocess.run(["bash", "-c", script], cwd=tmpdir, check=True)
        self.assertEqual(result1.returncode, 0)

        # Change the file and run again
        test_file.write_text("2")
        result2 = subprocess.run(["bash", "-c", script], cwd=tmpdir, check=True)
        self.assertEqual(result2.returncode, 0)

        # Assert out/<file> has the new text and out/fixtures does not exist
        self.assertEqual((tmpdir / "out" / "a").read_text(), "2")
        self.assertFalse((tmpdir / "out" / "fixtures").exists())


class Apply(unittest.TestCase):
    def changes(self, live):
        row = {"content": live, "name": "Mem0", "meta": {}, "is_active": True}
        entry = {"mem0_memory": {"file": SPEC["file"]}}
        return owui.plan_functions(lambda method, path, body=None: {} if "valves" in path else dict(row), REPO, {}, entry)

    def test_an_edited_filter_is_left_alone(self):
        self.assertEqual(self.changes(SHIPPED.replace("import requests", "import requests  # mine", 1)), [])

    def test_the_shipped_filter_needs_no_change(self):
        self.assertEqual(self.changes(SHIPPED), [])


class ModelVision(unittest.TestCase):
    """Test that model fixture has vision false and filterIds is ['mem0_memory']."""

    def test_model_fixture_vision_false(self):
        import shutil

        # Create temp folder
        tmpdir = Path(tempfile.mkdtemp())
        self.addCleanup(lambda: shutil.rmtree(tmpdir))

        # Copy seed script and fixtures
        seed_path = Path(SEED)
        shutil.copy2(seed_path, tmpdir / "seed_openwebui.py")

        fixtures_src = Path(REPO) / "installer/fixtures"
        fixtures_dst = tmpdir / "fixtures"
        fixtures_dst.mkdir()
        for f in fixtures_src.iterdir():
            shutil.copy2(f, fixtures_dst / f.name)

        # Create SQLite with required tables
        db_path = tmpdir / "webui.db"
        con = sqlite3.connect(str(db_path))
        try:
            con.execute(
                """
                CREATE TABLE function (
                    id TEXT PRIMARY KEY, user_id, name, type, content, meta,
                    valves, is_active, is_global, updated_at, created_at
                )
                """
            )
            con.execute(
                """
                CREATE TABLE model (
                    id TEXT PRIMARY KEY, user_id, base_model_id, name, params,
                    meta, is_active, updated_at, created_at
                )
                """
            )

            # Run seed twice, both must exit 0
            for _ in range(2):
                result = subprocess.run(
                    [sys.executable, "seed_openwebui.py", "--db", str(db_path), "--llm-model", "qwen3:8b"],
                    cwd=tmpdir,
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(result.returncode, 0, "seed failed on run {}: stdout={}, stderr={}".format(_, result.stdout, result.stderr))

            # One row in each table
            func_row = con.execute("SELECT COUNT(*) FROM function").fetchone()[0]
            model_row = con.execute("SELECT COUNT(*) FROM model").fetchone()[0]
            self.assertEqual(func_row, 1)
            self.assertEqual(model_row, 1)

            # Model meta: capabilities.vision false and filterIds == ['mem0_memory']
            meta_json = con.execute("SELECT meta FROM model").fetchone()[0]
            meta = json.loads(meta_json)
            self.assertFalse(meta["capabilities"]["vision"])
            self.assertEqual(meta["filterIds"], ["mem0_memory"])
        finally:
            con.close()


if __name__ == "__main__":
    unittest.main()
