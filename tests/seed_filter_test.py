"""Offline test: running setup again keeps a Mem0 filter the user changed, and its settings and on/off state."""
import json
import os
import sqlite3
import sys
import unittest

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(REPO, "lib"))
import owui  # noqa: E402

SEED = os.path.join(REPO, "installer/seed_openwebui.py")
SPEC = json.load(open(os.path.join(REPO, "config/openwebui/functions.json"), encoding="utf-8"))["mem0_memory"]
SHIPPED = open(os.path.join(REPO, SPEC["file"]), encoding="utf-8").read()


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


class Apply(unittest.TestCase):
    def changes(self, live):
        row = {"content": live, "name": "Mem0", "meta": {}, "is_active": True}
        entry = {"mem0_memory": {"file": SPEC["file"]}}
        return owui.plan_functions(lambda method, path, body=None: {} if "valves" in path else dict(row), REPO, {}, entry)

    def test_an_edited_filter_is_left_alone(self):
        self.assertEqual(self.changes(SHIPPED.replace("import requests", "import requests  # mine", 1)), [])

    def test_the_shipped_filter_needs_no_change(self):
        self.assertEqual(self.changes(SHIPPED), [])


if __name__ == "__main__":
    unittest.main()
