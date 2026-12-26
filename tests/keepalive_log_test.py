"""Offline test: the keepalive's log lines, from the real script in docker-compose.yml."""
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
STAMP = "2026-01-01T00:00:00+00:00"


class Log(unittest.TestCase):
    def run_script(self, curl_rc: int, locked: bool = False) -> list:
        compose = (REPO / "docker-compose.yml").read_text(encoding="utf-8")
        service = compose.split("\n  ollama-keepalive:\n", 1)[1]
        script = service.split("      - |\n", 1)[1].split("\n\n", 1)[0]
        with tempfile.TemporaryDirectory() as tmp:
            fakes = {"curl": f"exit {curl_rc}",
                     "date": f'[ "$1" = -Iseconds ] && echo {STAMP} || exec /bin/date "$@"'}
            for name, body in fakes.items():
                fake = Path(tmp, name)
                fake.write_text(f"#!/bin/sh\n{body}\n", encoding="utf-8")
                fake.chmod(0o755)
            if locked:
                Path(tmp, "model.lock").touch()
            script = script.replace("$$", "$").replace("sleep 1200", "exit 0").replace("/locks", tmp)
            env = {k: v for k, v in os.environ.items() if k not in ("KEEPALIVE_MODEL", "LLM_MODEL")}
            env["PATH"] = tmp + os.pathsep + env["PATH"]
            done = subprocess.run(["sh", "-c", script], env=env, capture_output=True, text=True, timeout=30)
            return done.stdout.splitlines()

    def test_warmed(self):
        self.assertIn(f"{STAMP} warmed qwen3:8b", self.run_script(0))

    def test_failed(self):
        self.assertIn(f"{STAMP} WARN: keepalive failed", self.run_script(1))

    def test_locked(self):
        self.assertIn(f"{STAMP} model lock held: ping skipped", self.run_script(0, locked=True))


if __name__ == "__main__":
    unittest.main()
