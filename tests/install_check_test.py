"""Tests of bin/install-check.py: the real script, run in a throwaway repo and HOME."""
import contextlib
import fcntl
import http.server
import importlib.util
import io
import json
import signal
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock

SCRIPT = Path(__file__).resolve().parent.parent / "bin" / "install-check.py"
# The docker calls that change nothing; `inspect <ids>` is one too.
READ_ONLY_CALLS = ("info", "ps -aq", "volume ls --format {{.Name}}",
                   "network ls --format {{.Name}}", "image ls --format {{.Repository}}:{{.Tag}}",
                   "compose --profile * config --format json")
# Every variable the script adds, as a setup.sh of a usable commit names them.
SETUP_NAMES = ("COMPOSE_PROJECT_NAME AETULLA_CTR_PREFIX OPEN_WEBUI_PORT N8N_PORT MEM0_PORT "
               "QDRANT_HTTP_PORT QDRANT_GRPC_PORT LITELLM_PORT AETULLA_LOCK_DIR AETULLA_BACKUP_DIR")


# The fake docker's answers for the cleanup: filtered listings and removals.
FAKE_REMOVALS = '''\
elif args[:3] == ["ps", "-aq", "--filter"]:
    key, _, value = args[3].partition("=")
    label, _, wanted = value.partition("=")
    for c in containers:
        if ((c["Config"]["Labels"] or {}).get(label) == wanted if key == "label"
                else value in c.get("Volumes", [])):
            print(c["Id"])
elif args[1:4] == ["ls", "-q", "--filter"]:
    for n in data.get(args[0] + "s", []):
        if data.get("labels", {}).get(n) == args[4].rsplit("=", 1)[1]:
            print(n)
elif args[:3] == ["rm", "-f", "-v"]:
    data["containers"] = [c for c in containers if c["Id"] != args[3]]
    state_file.write_text(json.dumps(data))
elif args[:2] in (["volume", "rm"], ["network", "rm"], ["image", "rm"]):
    if args[2] in data.get("stuck", []):
        sys.exit("resource is in use")
    if args[2] not in data.get(args[0] + "s", []):
        sys.exit("Error: No such %s: %s" % (args[0], args[2]))
    data[args[0] + "s"].remove(args[2])
    data.get("labels", {}).pop(args[2], None)
    state_file.write_text(json.dumps(data))
'''

# What a fake setup.sh creates. One container has no label and only uses the project's volume.
FAKE_INSTALL = '''\
import json, os, pathlib, sys
docker, ollama = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
name, prefix = os.environ["COMPOSE_PROJECT_NAME"], os.environ["AETULLA_CTR_PREFIX"]
data = json.loads(docker.read_text())
for ident, ctr, labels in (("new1", prefix + "web", {"com.docker.compose.project": name}),
                           ("new2", "helper", {})):
    data["containers"].append({"Id": ident, "Name": "/" + ctr, "Config": {"Labels": labels},
                               "HostConfig": {}, "State": {"StartedAt": "t1"},
                               "Volumes": [name + "_data"]})
for kind, made in (("volumes", name + "_data"), ("networks", name + "_default")):
    data[kind].append(made)
    data["labels"][made] = name
if sys.argv[3] == "pull":
    data["images"].append("web:1")
docker.write_text(json.dumps(data))
models = json.loads(ollama.read_text())
models["loaded"].append("nomic-embed-text:latest")
ollama.write_text(json.dumps(models))
'''


class CheckBase(unittest.TestCase):
    """Shared setup; no test methods here."""

    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        # The caller's own model lock must not decide a test; the environment is restored after it.
        environ = mock.patch.dict(os.environ)
        environ.start()
        self.addCleanup(environ.stop)
        os.environ.pop("AETULLA_LOCK_DIR", None)
        # The kept setup logs are removed together with the test folder.
        os.environ["TMPDIR"] = str(self.tmp)
        self.home = self.tmp / "home"
        self.home.mkdir()
        self.repo = self.tmp / "repo"
        (self.repo / "bin").mkdir(parents=True)
        self.script = self.repo / "bin" / "install-check.py"
        shutil.copy(SCRIPT, self.script)
        (self.repo / ".env.example").write_text(
            "LLM_MODEL=qwen3:8b\nEMBED_MODEL=nomic-embed-text\n", encoding="utf-8")
        # A setup.sh that leaves a trace if anything ever runs it.
        (self.repo / "setup.sh").write_text(
            '#!/bin/sh\n# %s\n: > "%s"\n' % (SETUP_NAMES, self.tmp / "setup-ran"), encoding="utf-8")
        (self.repo / "setup.sh").chmod(0o755)
        (self.repo / "lib").mkdir()
        (self.repo / "lib" / "owui.py").write_text("# reads AETULLA_HOME\n", encoding="utf-8")

        # Create fake docker and ollama programs on PATH first.
        self.fake_bin = self.tmp / "fakebin"
        self.fake_bin.mkdir()
        self.fake_docker = self.fake_bin / "docker"
        self.fake_ollama = self.fake_bin / "ollama"
        # Fake docker: answers `info` and the listing calls from docker.json, unknown calls exit 97.
        self.fake_docker.write_text(
            '#!/usr/bin/env python3\n'
            'import fcntl, json, os, subprocess, sys, pathlib\n'
            'sys.argv[0] = os.path.realpath(sys.argv[0])\n'
            'state_file = pathlib.Path(sys.argv[0]).with_suffix(".json")\n'
            'call_log = pathlib.Path(sys.argv[0]).with_name(pathlib.Path(sys.argv[0]).name + ".log")\n'
            'env_path = call_log.with_suffix(".env")\n'
            'args = sys.argv[1:]\n'
            'with open(call_log, "a", encoding="utf-8") as f:\n'
            '    f.write(" ".join(args) + "\\n")\n'
            'with open(env_path, "w", encoding="utf-8") as f:\n'
            '    for k, v in os.environ.items():\n'
            '        f.write(f"{k}={v}\\n")\n'
            'if args[0:1] == ["info"]:\n'
            '    data = json.loads(state_file.read_text() if state_file.exists() else "{}")\n'
            '    code = data.pop("info_return", 0)\n'
            '    state_file.write_text(json.dumps(data), encoding="utf-8")\n'
            '    sys.exit(code)\n'
            'data = json.loads(state_file.read_text() if state_file.exists() else "{}")\n'
            'containers = data.get("containers", [])\n'
            'formats = {"volume": "{{.Name}}", "network": "{{.Name}}",\n'
            '           "image": "{{.Repository}}:{{.Tag}}"}\n'
            'if args[:1] == [data.get("fail")]:\n'
            '    sys.exit("daemon gone")\n'
            'if args == ["ps", "-aq"]:\n'
            '    print("".join(c["Id"] + "\\n" for c in containers), end="")\n'
            'elif args[:1] == ["inspect"]:\n'
            '    print(json.dumps([c for c in containers if c["Id"] in args[1:]], indent=4))\n'
            'elif args[1:] == ["ls", "--format", formats.get(args[0])]:\n'
            '    print("".join(n + "\\n" for n in data.get(args[0] + "s", [])), end="")\n'
            'elif args[:2] == ["image", "inspect"]:\n'
            '    sys.exit(0 if args[2] in data.get("have", []) else "Error: No such image: " + args[2])\n'
            'elif args == ["compose", "--profile", "*", "config", "--format", "json"]:\n'
            '    case, env = data.get("case"), os.environ\n'
            '    if case == "compose_fails":\n'
            '        sys.exit("bad compose file")\n'
            '    folder = pathlib.Path.cwd().parent\n'
            '    lock = os.stat(folder / "lock")\n'
            '    inherited = False\n'
            '    for fd in range(3, 256):\n'
            '        try:\n'
            '            found = os.fstat(fd)\n'
            '        except OSError:\n'
            '            continue\n'
            '        inherited = inherited or (found.st_dev, found.st_ino) == (lock.st_dev, lock.st_ino)\n'
            '    with open(folder / "lock") as other:\n'
            '        try:\n'
            '            fcntl.flock(other, fcntl.LOCK_EX | fcntl.LOCK_NB)\n'
            '            held = False\n'
            '        except BlockingIOError:\n'
            '            held = True\n'
            '    seen = {"inherited": inherited, "held": held, "mode": folder.stat().st_mode & 0o777,\n'
            '            "marker": (folder / "created-by-install-check").read_text(),\n'
            '            "head": subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip()}\n'
            '    state_file.with_name("seen.json").write_text(json.dumps(seen))\n'
            '    name = env["COMPOSE_PROJECT_NAME"]\n'
            '    web = {"container_name": env["AETULLA_CTR_PREFIX"] + "web", "image": "web:1",\n'
            '           "ports": [{"host_ip": "127.0.0.1", "published": env["OPEN_WEBUI_PORT"]}],\n'
            '           "volumes": [{"type": "bind", "source": env["AETULLA_LOCK_DIR"]},\n'
            '                       {"type": "bind", "source": os.getcwd() + "/config"},\n'
            '                       {"type": "volume", "source": "data"}]}\n'
            '    config = {"name": name, "services": {"web": web},\n'
            '              "volumes": {"data": {"name": name + "_data"}},\n'
            '              "networks": {"default": {"name": name + "_default"}}}\n'
            '    if case == "project":\n'
            '        config["name"] = "aetulla"\n'
            '    elif case == "fixed_name":\n'
            '        web["container_name"] = "aetulla-mem0"\n'
            '    elif case == "no_host_ip":\n'
            '        del web["ports"][0]["host_ip"]\n'
            '    elif case == "other_port":\n'
            '        web["ports"][0]["published"] = "3000"\n'
            '    elif case == "outside":\n'
            '        web["volumes"][0]["source"] = env["HOME"]\n'
            '    elif case == "volume_name":\n'
            '        config["volumes"]["data"]["name"] = "aetulla_data"\n'
            '    elif case == "network_name":\n'
            '        config["networks"]["default"]["name"] = "aetulla_default"\n'
            '    elif case == "built_image":\n'
            '        web["build"] = {"context": "."}\n'
            '    print(json.dumps(config))\n'
            + FAKE_REMOVALS +
            'else:\n'
            '    sys.exit(97)\n', encoding="utf-8")
        self.fake_docker.chmod(0o755)
        # Fake ollama: `list` prints header + qwen3:8b and nomic-embed-text:latest.
        self.fake_ollama.write_text(
            '#!/usr/bin/env python3\n'
            'import os, sys, pathlib\n'
            'sys.argv[0] = os.path.realpath(sys.argv[0])\n'
            'call_log = pathlib.Path(sys.argv[0]).with_name(pathlib.Path(sys.argv[0]).name + ".log")\n'
            'env_path = call_log.with_suffix(".env")\n'
            'args = sys.argv[1:]\n'
            'with open(call_log, "a", encoding="utf-8") as f:\n'
            '    f.write(" ".join(args) + "\\n")\n'
            'with open(env_path, "w", encoding="utf-8") as f:\n'
            '    for k, v in os.environ.items():\n'
            '        f.write(f"{k}={v}\\n")\n'
            'if args[0:1] == ["list"]:\n'
            '    print("NAME                                SIZE")\n'
            '    print("qwen3:8b                            2.4 GB")\n'
            '    print("nomic-embed-text:latest           512 MB")\n'
            'elif args[0:1] in (["ps"], ["stop"]):\n'
            '    import json\n'
            '    state = pathlib.Path(sys.argv[0]).with_suffix(".json")\n'
            '    data = json.loads(state.read_text()) if state.exists() else {"loaded": []}\n'
            '    if args[0] == "ps":\n'
            '        print("\\n".join(["NAME  ID"] + [m + "  abc" for m in data["loaded"]]))\n'
            '    else:\n'
            '        data["loaded"] = [m for m in data["loaded"] if m.split(":latest")[0] != args[1]]\n'
            '        state.write_text(json.dumps(data))\n'
            'else:\n'
            '    sys.exit(97)\n', encoding="utf-8")
        self.fake_ollama.chmod(0o755)

        # The real git and python3, so that a test with PATH=fake_bin can still run them.
        (self.fake_bin / "git").symlink_to(shutil.which("git"))
        (self.fake_bin / "python3").symlink_to(sys.executable)

        # Set PATH so fakes are first.
        self._orig_path = os.environ.get("PATH", "")
        os.environ["PATH"] = str(self.fake_bin) + ":" + self._orig_path

        self.git("init", "-q")
        self.git("add", "bin", "lib", "setup.sh", ".env.example")
        self.git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "base")
        # A pipe nobody writes to: a script that opens it hangs and hits the timeout.
        os.mkfifo(self.repo / ".env")

    def tearDown(self) -> None:
        os.environ["PATH"] = self._orig_path
        # Clean up docker state file.
        (self.fake_bin / "docker.json").unlink(missing_ok=True)

    def git(self, *args: str) -> None:
        subprocess.run(["git", *args], cwd=self.repo, env=dict(os.environ, HOME=str(self.home)),
                       check=True, capture_output=True, timeout=30)

    def docker_calls(self) -> list:
        log = self.fake_bin / "docker.log"
        return log.read_text(encoding="utf-8").splitlines() if log.exists() else []

    def assert_ran(self, result: subprocess.CompletedProcess) -> None:
        """Not refused: setup.sh ran. It installs nothing here, so the report fails it."""
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("the log has no 'Setup complete'", result.stdout)
        self.assertIn("PASS cleanup: ", result.stdout)

    def assert_read_only(self, *allowed: str) -> None:
        self.assertEqual([call for call in self.docker_calls()
                          if call not in READ_ONLY_CALLS + allowed
                          and not call.startswith(("inspect ", "image inspect ", "ps -aq --filter ",
                                                   "volume ls -q --filter ",
                                                   "network ls -q --filter "))], [])

    def run_check(self, *args: str, home: Path = None) -> subprocess.CompletedProcess:
        env = dict(os.environ, HOME=str(home or self.home))
        result = subprocess.run([sys.executable, str(self.script), *args], cwd=self.repo, env=env,
                              capture_output=True, text=True, timeout=30)
        return result


class Cleanup(CheckBase):
    """The fake docker also holds a live stack, which every case must leave as it was."""

    def setUp(self) -> None:
        super().setUp()
        self.docker_state = self.fake_bin / "docker.json"
        self.ollama_state = self.fake_bin / "ollama.json"
        self.live = {
            "containers": [{"Id": "live1", "Name": "/aetulla-mem0",
                            "Config": {"Labels": {"com.docker.compose.project": "aetulla"}},
                            "HostConfig": {}, "State": {"StartedAt": "t0"},
                            "Volumes": ["aetulla_mem0_data"]}],
            "volumes": ["aetulla_mem0_data"], "networks": ["aetulla_default"],
            "images": ["mem0:live"],
            "labels": {"aetulla_mem0_data": "aetulla", "aetulla_default": "aetulla"}}
        self.docker_state.write_text(json.dumps(self.live), encoding="utf-8")
        # One model is loaded before the run: it must stay loaded.
        self.models = {"loaded": ["qwen3:8b"]}
        self.ollama_state.write_text(json.dumps(self.models), encoding="utf-8")
        self.folder = self.home / ".aetulla-check"
        self.installer = self.tmp / "install.py"
        self.installer.write_text(FAKE_INSTALL, encoding="utf-8")

    def commit_setup(self, end: str = "exit 0", pull: str = "pull") -> None:
        (self.repo / "setup.sh").write_text(
            '#!/bin/bash\n# %s\npython3 "%s" "%s" "%s" %s || exit 9\n: > "%s"\n%s\n'
            % (SETUP_NAMES, self.installer, self.docker_state, self.ollama_state, pull,
               self.tmp / "installed", end), encoding="utf-8")
        self.git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-am", "setup")

    def start(self) -> subprocess.Popen:
        proc = subprocess.Popen([sys.executable, str(self.script), "HEAD"], cwd=self.repo,
                                env=dict(os.environ, HOME=str(self.home)),
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.addCleanup(proc.kill)
        return proc

    def finish(self, proc: subprocess.Popen, code: int) -> str:
        out, err = proc.communicate(timeout=90)
        self.assertEqual(proc.returncode, code, out + err)
        return out + err

    def assert_restored(self) -> None:
        self.assertTrue((self.tmp / "installed").exists(), "setup.sh did not run")
        self.assertEqual(json.loads(self.docker_state.read_text(encoding="utf-8")), self.live)
        self.assertEqual(json.loads(self.ollama_state.read_text(encoding="utf-8")), self.models)
        self.assertFalse(self.folder.exists())

    def interrupt_setup(self, signum: int, end: str) -> None:
        self.commit_setup(end)
        proc = self.start()
        deadline = time.monotonic() + 30
        while not (self.tmp / "ready").exists():
            self.assertLess(time.monotonic(), deadline, "setup.sh did not start")
            time.sleep(0.05)
        proc.send_signal(signum)
        self.finish(proc, 130)
        self.assert_restored()

    def test_success(self) -> None:
        self.commit_setup()
        output = self.finish(self.start(), 1)  # this install passes no check
        self.assertIn("PASS cleanup: ", output)
        self.assertIn("PASS other containers unchanged: ", output)
        self.assert_restored()

    def test_failing_setup(self) -> None:
        self.commit_setup("exit 3")
        self.assertIn("setup.sh failed (exit 3)", self.finish(self.start(), 1))
        self.assert_restored()

    def test_sigint(self) -> None:
        self.interrupt_setup(signal.SIGINT, ': > "%s"\nsleep 60' % (self.tmp / "ready"))

    def test_sigterm(self) -> None:
        self.interrupt_setup(signal.SIGTERM, ': > "%s"\nsleep 60' % (self.tmp / "ready"))

    def test_setup_that_ignores_term_is_killed(self) -> None:
        source = self.script.read_text(encoding="utf-8")
        self.assertIn("TERM_WAIT_S = 30\n", source)
        # Only the clock is faked.
        self.script.write_text(source.replace("TERM_WAIT_S = 30\n", "TERM_WAIT_S = 1\n"),
                               encoding="utf-8")
        survived = self.tmp / "survived"
        self.interrupt_setup(signal.SIGTERM, 'trap "" TERM\n: > "%s"\nsleep 4\n: > "%s"'
                             % (self.tmp / "ready", survived))
        time.sleep(5)
        self.assertFalse(survived.exists())

    def test_never_pulled_image(self) -> None:
        self.commit_setup(pull="no-pull")
        self.assertIn("PASS cleanup: ", self.finish(self.start(), 1))
        self.assertIn("image rm web:1", self.docker_calls())
        self.assert_restored()

    def test_closed_stdout(self) -> None:
        self.commit_setup("exit 3")
        proc = self.start()
        proc.stdout.close()
        proc.stderr.close()
        self.assertEqual(proc.wait(timeout=90), 1)
        self.assert_restored()

    def test_volume_that_cannot_be_removed_keeps_the_folder(self) -> None:
        self.live["stuck"] = ["aetulla-check_data"]
        self.docker_state.write_text(json.dumps(self.live), encoding="utf-8")
        self.commit_setup()
        self.assertIn("volume still exists: aetulla-check_data", self.finish(self.start(), 1))
        self.assertTrue((self.folder / "created-by-install-check").exists())

    def test_image_that_cannot_be_removed_is_named(self) -> None:
        self.live["stuck"] = ["web:1"]
        self.docker_state.write_text(json.dumps(self.live), encoding="utf-8")
        self.commit_setup()
        output = self.finish(self.start(), 1)
        self.assertIn("see the notes below", output)
        self.assertIn("note: image web:1 was not removed", output)

    def test_own_image_that_cannot_be_removed_keeps_the_folder(self) -> None:
        left = self.make_leftovers(marker=True)
        left["stuck"] = ["aetulla-check-x"]
        self.docker_state.write_text(json.dumps(left), encoding="utf-8")
        (self.folder / "new-images").write_text("aetulla-check-x\n", encoding="utf-8")
        result = self.run_check("--remove-leftovers")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("image aetulla-check-x was not removed", result.stderr)
        self.assertTrue(self.folder.exists())

    def make_leftovers(self, marker: bool) -> dict:
        self.folder.mkdir()
        if marker:
            (self.folder / "created-by-install-check").write_text("aetulla-check\n",
                                                                  encoding="utf-8")
        (self.folder / "new-images").write_text("web:1\n", encoding="utf-8")
        env = dict(os.environ, COMPOSE_PROJECT_NAME="aetulla-check",
                   AETULLA_CTR_PREFIX="aetulla-check-")
        subprocess.run([sys.executable, str(self.installer), str(self.docker_state),
                        str(self.ollama_state), "pull"], env=env, check=True, timeout=30)
        return json.loads(self.docker_state.read_text(encoding="utf-8"))

    def test_remove_leftovers_without_marker(self) -> None:
        left = self.make_leftovers(marker=False)
        result = self.run_check("--remove-leftovers")
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        self.assertEqual(json.loads(self.docker_state.read_text(encoding="utf-8")), left)
        self.assertTrue(self.folder.exists())

    def test_remove_leftovers_waits_for_the_lock(self) -> None:
        left = self.make_leftovers(marker=True)
        with open(self.folder / "lock", "w", encoding="utf-8") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            result = self.run_check("--remove-leftovers")
            self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
            self.assertIn("still active", result.stderr)
            self.assertEqual(json.loads(self.docker_state.read_text(encoding="utf-8")), left)
        result = self.run_check("--remove-leftovers")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(json.loads(self.docker_state.read_text(encoding="utf-8")), self.live)
        self.assertFalse(self.folder.exists())

    def test_remove_leftovers_after_kill_waits_for_setup(self) -> None:
        ready = self.tmp / "ready"
        self.commit_setup('echo $$ > "%s.tmp"\nmv "%s.tmp" "%s"\nsleep 60' % (ready, ready, ready))
        proc = self.start()
        deadline = time.monotonic() + 30
        while not ready.exists():
            self.assertLess(time.monotonic(), deadline, "setup.sh did not start")
            time.sleep(0.05)
        group = int(ready.read_text(encoding="utf-8"))

        def stop() -> None:
            with contextlib.suppress(ProcessLookupError):
                os.killpg(group, signal.SIGKILL)

        self.addCleanup(stop)
        proc.kill()
        proc.wait(timeout=30)
        proc.stdout.close()
        proc.stderr.close()
        result = self.run_check("--remove-leftovers")
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        self.assertIn("still active", result.stderr)
        stop()
        with open(self.folder / "lock", "a", encoding="utf-8") as lock:
            while True:
                try:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    break
                except BlockingIOError:
                    self.assertLess(time.monotonic(), deadline, "the lock was not released")
                    time.sleep(0.05)
        result = self.run_check("--remove-leftovers")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(json.loads(self.docker_state.read_text(encoding="utf-8")), self.live)
        self.assertFalse(self.folder.exists())


class Basics(CheckBase):
    def assert_refused(self, result: subprocess.CompletedProcess, *reasons: str) -> None:
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        for reason in reasons:
            self.assertIn(reason, result.stderr)
        self.assertEqual(os.listdir(self.home), [])

    def test_bad_project_name(self) -> None:
        for name in ("Bad.Name", "_first", "newline\n"):
            with self.subTest(name=name):
                self.assert_refused(self.run_check("HEAD", "--project", name),
                                    "project name not valid")

    def test_port_base_too_low(self) -> None:
        self.assert_refused(self.run_check("HEAD", "--port-base", "1023"), "port base not valid")

    def test_port_base_too_high(self) -> None:
        self.assert_refused(self.run_check("HEAD", "--port-base", "65529"), "port base not valid")

    def test_home_with_space(self) -> None:
        home = self.tmp / "a home"
        home.mkdir()
        self.assert_refused(self.run_check("HEAD", home=home), "folder not valid")
        self.assertEqual(os.listdir(home), [])

    def test_two_reasons_are_both_printed(self) -> None:
        self.assert_refused(self.run_check("HEAD", "--project", "Bad", "--port-base", "80"),
                            "project name not valid", "port base not valid")

    def test_nothing_wrong(self) -> None:
        for args in ((), ("--port-base", "1024"), ("--port-base", "65528")):
            with self.subTest(args=args):
                result = self.run_check("HEAD", *args)
                self.assert_ran(result)
                self.assertIn("all names are free", result.stdout)
                self.assertEqual(os.listdir(self.home), [])


class Tools(CheckBase):
    """Tests for missing tools and docker info failure."""

    def setUp(self) -> None:
        super().setUp()
        # Ensure docker.json is fresh for each test.
        (self.fake_bin / "docker.json").unlink(missing_ok=True)

    def test_git_missing(self) -> None:
        # Remove git from PATH (only docker/ollama remain).
        (self.fake_bin / "git").unlink()
        env = dict(os.environ, HOME=str(self.home), PATH=str(self.fake_bin))
        result = subprocess.run([sys.executable, str(self.script), "HEAD"], cwd=self.repo, env=env,
                              capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 2, "Expected return code 2 but got:\nstdout: %s\nstderr: %s" % (result.stdout, result.stderr))
        # Only git should be missing (docker/ollama still work via fakes).
        self.assertIn("git not found on PATH", result.stderr)

    def test_docker_missing(self) -> None:
        # Remove docker from PATH (only git/ollama remain).
        (self.fake_bin / "docker").unlink()
        env = dict(os.environ, HOME=str(self.home), PATH=str(self.fake_bin))
        result = subprocess.run([sys.executable, str(self.script), "HEAD"], cwd=self.repo, env=env,
                              capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 2, "Expected return code 2 but got:\nstdout: %s\nstderr: %s" % (result.stdout, result.stderr))
        self.assertIn("docker not found on PATH", result.stderr)
        self.assertEqual(os.listdir(self.home), [])

    def test_ollama_missing(self) -> None:
        # Remove ollama from PATH (only git/docker remain).
        (self.fake_bin / "ollama").unlink()
        env = dict(os.environ, HOME=str(self.home), PATH=str(self.fake_bin))
        result = subprocess.run([sys.executable, str(self.script), "HEAD"], cwd=self.repo, env=env,
                              capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 2, "Expected return code 2 but got:\nstdout: %s\nstderr: %s" % (result.stdout, result.stderr))
        self.assertIn("ollama not found on PATH", result.stderr)
        self.assertEqual(os.listdir(self.home), [])

    def test_docker_info_fails(self) -> None:
        # Set docker to fail `info`.
        state_file = self.fake_bin / "docker.json"
        state_file.write_text('{"info_return": 123}', encoding="utf-8")
        env = dict(os.environ, HOME=str(self.home), COMPOSE_FILE="x", QDRANT_API_KEY="x", PATH=str(self.fake_bin))
        result = subprocess.run([sys.executable, str(self.script), "HEAD", "--project", "aetulla-check"], cwd=self.repo, env=env,
                              capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 2, "Expected return code 2 but got:\nstdout: %s\nstderr: %s" % (result.stdout, result.stderr))
        self.assertIn("docker info failed (exit 123)", result.stderr)
        self.assertEqual(os.listdir(self.home), [])

    def test_env_vars_passed_correctly(self) -> None:
        # Test with COMPOSE_FILE=x, QDRANT_API_KEY=x and COMPOSE_PROJECT_NAME=aetulla.
        # The logged env of docker info should have no COMPOSE_FILE/QDRANT_API_KEY,
        # but have COMPOSE_PROJECT_NAME=aetulla-check, AETULLA_CTR_PREFIX=aetulla-check-,
        # the eight ports, AETULLA_HOME/LOCK_DIR/BACKUP_DIR inside D, and unchanged HOME.
        (self.fake_bin / "docker").write_text(
            '#!/usr/bin/env python3\nimport os, sys, pathlib\n'
            'sys.argv[0] = os.path.realpath(sys.argv[0])\n'
            'call_log = pathlib.Path(sys.argv[0]).with_name(pathlib.Path(sys.argv[0]).name + ".log")\n'
            'env_path = call_log.with_suffix(".env")\n'
            'args = sys.argv[1:]\n'
            'with open(call_log, "a", encoding="utf-8") as f:\n'
            '    f.write(" ".join(args) + "\\n")\n'
            'with open(env_path, "w", encoding="utf-8") as f:\n'
            '    for k, v in os.environ.items():\n'
            '        f.write(f"{k}={v}\\n")\n'
            'if args[0:1] == ["compose"]:\n'
            '    print(\'{"name": "%s"}\' % os.environ["COMPOSE_PROJECT_NAME"])\n'
            'elif args[0:1] in (["info"], ["ps"]) or args[1:2] == ["ls"]:\n'
            '    sys.exit(0)\n'
            'else:\n'
            '    sys.exit(97)\n', encoding="utf-8")
        (self.fake_bin / "docker").chmod(0o755)
        # Ensure docker info succeeds (no leftover state from other tests).
        state_file = self.fake_bin / "docker.json"
        state_file.write_text('{"info_return": 0}', encoding="utf-8")
        os.environ["PATH"] = str(self.fake_bin) + ":" + self._orig_path
        os.environ["COMPOSE_FILE"] = "x"
        os.environ["QDRANT_API_KEY"] = "x"
        home_dir = self.tmp / "home"
        result = self.run_check("HEAD", "--project", "aetulla-check", home=home_dir)
        self.assert_ran(result)
        # The env file is docker.env (call_log = docker.log, env = .with_suffix(".env") -> docker.env).
        env_path = self.fake_bin / "docker.env"
        env_lines = {}
        if env_path.exists():
            for line in env_path.read_text(encoding="utf-8").strip().split("\n"):
                if "=" in line:
                    key, val = line.split("=", 1)
                    env_lines[key] = val
        # Check no COMPOSE_FILE/QDRANT_API_KEY.
        self.assertNotIn("COMPOSE_FILE", env_lines)
        self.assertNotIn("QDRANT_API_KEY", env_lines)
        # Check COMPOSE_PROJECT_NAME and prefix.
        self.assertEqual(env_lines.get("COMPOSE_PROJECT_NAME"), "aetulla-check")
        self.assertEqual(env_lines.get("AETULLA_CTR_PREFIX"), "aetulla-check-")
        # Check ports are base+0..base+7.
        port_keys = ("OPEN_WEBUI_PORT", "N8N_PORT", "MEM0_PORT", "QDRANT_HTTP_PORT",
                     "QDRANT_GRPC_PORT", "LITELLM_PORT", "STT_PORT", "TTS_PORT")
        for i, key in enumerate(port_keys):
            self.assertEqual(env_lines.get(key), str(23000 + i))
        # HOME is unchanged and the three folders are inside the throwaway folder.
        self.assertEqual(env_lines.get("HOME"), str(home_dir))
        folder = home_dir / ".aetulla-check"
        for key, path in (("AETULLA_HOME", folder / "state"),
                          ("AETULLA_LOCK_DIR", folder / "state" / "locks"),
                          ("AETULLA_BACKUP_DIR", folder / "backups")):
            self.assertEqual(env_lines.get(key), str(path))


class RefAndFolder(CheckBase):
    """A bad REF or an existing folder is refused and nothing is touched."""

    def snapshot(self, folder: Path) -> list:
        return [(str(path.relative_to(folder)), path.stat().st_mtime_ns,
                 path.read_bytes() if path.is_file() else None)
                for path in [folder, *sorted(folder.rglob("*"))]]

    def refused_folder(self, *files: str) -> str:
        folder = self.home / ".aetulla-check"
        folder.mkdir()
        for name in files:
            (folder / name).write_text("keep me\n", encoding="utf-8")
        before = self.snapshot(folder)
        result = self.run_check("HEAD")
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        self.assertIn("folder already exists", result.stderr)
        self.assertEqual(self.snapshot(folder), before)
        self.assert_read_only()
        return result.stderr

    def test_bad_ref(self) -> None:
        for args, reason in ((("no-such-ref",), "REF not found"),
                             (("--", "-x"), "REF not valid")):
            with self.subTest(args=args):
                result = self.run_check(*args)
                self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
                self.assertIn(reason, result.stderr)
                self.assertEqual(os.listdir(self.home), [])
                self.assert_read_only()

    def test_folder_without_marker(self) -> None:
        self.assertNotIn("--remove-leftovers", self.refused_folder("data"))

    def test_folder_with_marker(self) -> None:
        self.assertIn("--remove-leftovers",
                      self.refused_folder("data", "created-by-install-check"))

    def test_existing_tag(self) -> None:
        self.git("tag", "v1")
        result = self.run_check("v1")
        self.assert_ran(result)
        self.assertEqual(os.listdir(self.home), [])


def container(ident: str, name: str, labels: dict = None, running: bool = True,
              bindings: dict = None) -> dict:
    """One entry as `docker inspect` shows it."""
    return {"Id": ident, "Name": "/" + name, "State": {"Running": running},
            "Config": {"Labels": labels}, "HostConfig": {"PortBindings": bindings}}


def free_port_base() -> int:
    """First of eight free ports, below the range the system hands out by itself."""
    for base in range(24000, 30000, 8):
        sockets = []
        try:
            for port in range(base, base + 8):
                sockets.append(socket.socket())
                sockets[-1].bind(("127.0.0.1", port))
            return base
        except OSError:
            continue
        finally:
            for sock in sockets:
                sock.close()
    raise AssertionError("no eight free ports in a row")


class Ports(CheckBase):
    """A port that is taken, now or by a stopped container, is refused."""

    def setUp(self) -> None:
        super().setUp()
        self.base = free_port_base()

    def check(self, *allowed: str) -> subprocess.CompletedProcess:
        result = self.run_check("HEAD", "--port-base", str(self.base))
        self.assertEqual(os.listdir(self.home), [])
        self.assert_read_only(*allowed)
        return result

    def assert_port_refused(self, reason: str) -> None:
        result = self.check()
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        self.assertIn(reason, result.stderr)
        self.assertEqual(len(result.stderr.splitlines()), 1, result.stderr)

    def test_listening_socket(self) -> None:
        with socket.socket() as server:
            server.bind(("127.0.0.1", self.base + 2))
            server.listen()
            self.assert_port_refused("port %d is in use: something answers" % (self.base + 2))

    def test_bound_socket_that_does_not_listen(self) -> None:
        with socket.socket() as server:
            server.bind(("127.0.0.1", self.base + 5))
            self.assert_port_refused("port %d is in use: it cannot be bound" % (self.base + 5))

    def test_stopped_container_holds_a_port(self) -> None:
        port = self.base + 1
        for host_port in (str(port), "%d-%d" % (self.base - 2, port - 1 + 1)):
            with self.subTest(host_port=host_port):
                bindings = {"80/tcp": None,
                            "81/tcp": [{"HostIp": "", "HostPort": ""}],
                            "82/tcp": [{"HostIp": "127.0.0.1", "HostPort": host_port}]}
                state = {"containers": [container("a1", "other-web", running=False,
                                                  bindings=bindings)]}
                (self.fake_bin / "docker.json").write_text(json.dumps(state), encoding="utf-8")
                if "-" in host_port:
                    result = self.check()
                    self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
                else:
                    self.assert_port_refused("port %d is published by container 'other-web'" % port)
                    continue
                for taken in (self.base, port):
                    self.assertIn("port %d is published by container 'other-web'" % taken,
                                  result.stderr)
                self.assertNotIn("port %d " % (port + 1), result.stderr)

    def test_free_ports_and_null_bindings(self) -> None:
        state = {"containers": [container("a1", "no-bindings", running=False),
                                container("b2", "null-value", bindings={"80/tcp": None})]}
        (self.fake_bin / "docker.json").write_text(json.dumps(state), encoding="utf-8")
        result = self.check("image rm web:1")
        self.assert_ran(result)
        self.assertIn("inspect a1 b2", self.docker_calls())


class DockerNames(CheckBase):
    """Containers, volumes, networks and images with our names are refused."""

    def set_docker(self, **state) -> None:
        (self.fake_bin / "docker.json").write_text(json.dumps(state), encoding="utf-8")

    def assert_name_refused(self, reason: str) -> None:
        result = self.run_check("HEAD")
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        self.assertIn(reason, result.stderr)
        self.assertEqual(os.listdir(self.home), [])
        self.assert_read_only()

    def test_running_container_with_prefix(self) -> None:
        self.set_docker(containers=[container("a1", "aetulla-check-mem0")])
        self.assert_name_refused("container already exists: 'aetulla-check-mem0'")

    def test_stopped_container_with_project_label(self) -> None:
        labels = {"com.docker.compose.project": "aetulla-check"}
        self.set_docker(containers=[container("a1", "other-web", labels, running=False)])
        self.assert_name_refused("container already exists: 'other-web'")

    def test_volume(self) -> None:
        self.set_docker(volumes=["aetulla-check_mem0_data"])
        self.assert_name_refused("volume already exists: 'aetulla-check_mem0_data'")

    def test_network(self) -> None:
        self.set_docker(networks=["aetulla-check_default"])
        self.assert_name_refused("network already exists: 'aetulla-check_default'")

    def test_image(self) -> None:
        self.set_docker(images=["aetulla-check-mem0-patched:local"])
        self.assert_name_refused("image already exists: 'aetulla-check-mem0-patched:local'")

    def test_listing_fails(self) -> None:
        for command in ("ps", "volume", "network", "image"):
            with self.subTest(command=command):
                self.set_docker(fail=command)
                self.assert_name_refused("docker %s " % command)

    def test_live_stack_is_no_reason(self) -> None:
        labels = {"com.docker.compose.project": "aetulla"}
        self.set_docker(containers=[container("a1", "aetulla-mem0", labels),
                                    container("b2", "unrelated")],
                        volumes=["aetulla_mem0_data"], networks=["aetulla_default"],
                        images=["aetulla-mem0-patched:local"])
        result = self.run_check("HEAD")
        self.assert_ran(result)
        self.assertIn("inspect a1 b2", self.docker_calls())
        self.assert_read_only("image rm web:1")


class Models(CheckBase):
    """Missing models and a held model lock are refused; nothing is pulled."""

    def set_ollama(self, *models: str, code: int = 0) -> None:
        output = "".join("%s    1 GB\n" % name for name in ("NAME", *models))
        self.fake_ollama.write_text(
            "#!/usr/bin/env python3\n"
            "import sys\n"
            "with open(%r, 'a', encoding='utf-8') as f:\n"
            "    f.write(' '.join(sys.argv[1:]) + '\\n')\n"
            "if sys.argv[1:2] in (['ps'], ['stop']):\n"
            "    sys.exit(0)\n"
            "if sys.argv[1:] != ['list']:\n"
            "    sys.exit(97)\n"
            "if %d:\n"
            "    print('could not connect to ollama', file=sys.stderr)\n"
            "    sys.exit(%d)\n"
            "print(%r, end='')\n" % (str(self.fake_bin / "ollama.log"), code, code, output),
            encoding="utf-8")

    def ollama_calls(self) -> list:
        log = self.fake_bin / "ollama.log"
        return log.read_text(encoding="utf-8").splitlines() if log.exists() else []

    def make_lock(self, folder: Path, age: int = 0) -> None:
        folder.mkdir(parents=True)
        lock = folder / "model.lock"
        lock.write_text("", encoding="utf-8")
        then = time.time() - age
        os.utime(lock, (then, then))

    def check(self, code: int) -> str:
        result = self.run_check("HEAD")
        self.assertEqual(result.returncode, code, result.stdout + result.stderr)
        self.assertFalse((self.home / ".aetulla-check").exists())
        self.assertEqual([call for call in self.ollama_calls() if "pull" in call], [])
        if code == 1:
            self.assert_ran(result)
        self.assert_read_only(*(("image rm web:1",) if code == 1 else ()))
        return result.stderr

    def test_llm_model_missing(self) -> None:
        self.set_ollama("qwen3:4b", "nomic-embed-text:latest")
        stderr = self.check(2)
        self.assertIn("ollama pull qwen3:8b", stderr)
        self.assertNotIn("ollama pull nomic-embed-text", stderr)

    def test_embed_model_missing(self) -> None:
        self.set_ollama("qwen3:8b", "nomic-embed-text:v1.5")
        stderr = self.check(2)
        self.assertIn("ollama pull nomic-embed-text", stderr)
        self.assertNotIn("ollama pull qwen3:8b", stderr)

    def test_ollama_list_fails(self) -> None:
        self.set_ollama(code=1)
        self.assertIn("ollama list failed (exit 1): could not connect to ollama", self.check(2))

    def test_untagged_name_matches_latest(self) -> None:
        self.set_ollama("qwen3:8b", "nomic-embed-text:latest")
        self.check(1)
        self.assertEqual(self.ollama_calls(),
                         ["list", "ps", "stop qwen3:8b", "stop nomic-embed-text"])

    def test_models_come_from_the_commit(self) -> None:
        self.set_ollama("qwen3:8b", "nomic-embed-text:latest")
        (self.repo / ".env.example").write_text("LLM_MODEL=not-committed\n", encoding="utf-8")
        self.check(1)

    def test_fresh_lock_in_default_folder(self) -> None:
        self.make_lock(self.home / ".aetulla" / "locks")
        self.assertIn("the model lock is held", self.check(2))

    def test_fresh_lock_in_lock_dir(self) -> None:
        folder = self.tmp / "locks"
        self.make_lock(folder)
        os.environ["AETULLA_LOCK_DIR"] = str(folder)
        self.assertIn(str(folder / "model.lock"), self.check(2))

    def test_old_lock(self) -> None:
        self.make_lock(self.home / ".aetulla" / "locks", age=200)
        self.check(1)


class Isolation(CheckBase):
    """The commit is cloned and its compose config checked before anything of it runs."""

    def commit(self, name: str, text: str) -> None:
        (self.repo / name).write_text(text, encoding="utf-8")
        self.git("add", name)
        self.git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "change")

    def run_case(self, case: str = None, ref: str = "HEAD",
                 ran: bool = False) -> subprocess.CompletedProcess:
        (self.fake_bin / "docker.json").write_text(json.dumps({"case": case}), encoding="utf-8")
        result = self.run_check(ref)
        self.assertEqual(os.listdir(self.home), [], result.stderr)
        self.assertEqual((self.tmp / "setup-ran").exists(), ran)
        self.assert_read_only(*(("image rm web:1",) if ran else ()))
        return result

    def assert_failed(self, result: subprocess.CompletedProcess, reason: str) -> None:
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn(reason, result.stderr)
        self.assertNotIn("isolation passed", result.stdout)
        # The report, which is also saved, gives the same reason.
        self.assertIn("FAIL setup: ", result.stdout)
        self.assertIn(reason, result.stdout)

    def test_good_config(self) -> None:
        self.git("tag", "v1")
        wanted = subprocess.run(["git", "rev-parse", "v1"], cwd=self.repo, check=True,
                                capture_output=True, text=True, timeout=30).stdout.strip()
        self.commit("later", "not under test\n")
        result = self.run_case(ref="v1", ran=True)
        self.assert_ran(result)
        self.assertIn("isolation passed", result.stdout)
        seen = json.loads((self.fake_bin / "seen.json").read_text(encoding="utf-8"))
        self.assertEqual(seen, {"inherited": True, "held": True, "mode": 0o700,
                                "marker": "aetulla-check\n", "head": wanted})
        self.assertIn("image inspect web:1", self.docker_calls())

    def test_bad_config(self) -> None:
        for case, reason in (
                ("project", "compose project name is 'aetulla'"),
                ("fixed_name", "container_name 'aetulla-mem0' does not start with"),
                ("no_host_ip", "on host_ip None is not one of our eight"),
                ("other_port", "port '3000' on host_ip '127.0.0.1' is not one of our eight"),
                ("outside", "bind source %r is outside" % str(self.home)),
                ("volume_name", "volume data: name 'aetulla_data'"),
                ("network_name", "network default: name 'aetulla_default'"),
                ("built_image", "built image 'web:1' does not start with"),
                ("compose_fails", "docker compose config failed (exit 1): bad compose file")):
            with self.subTest(case=case):
                self.assert_failed(self.run_case(case), reason)
                self.assertNotIn("image inspect web:1", self.docker_calls())

    def test_owui_without_aetulla_home(self) -> None:
        self.commit("lib/owui.py", "# fixed folder\n")
        self.assert_failed(self.run_case(), "AETULLA_HOME does not appear in lib/owui.py")

    def test_setup_without_a_variable(self) -> None:
        self.commit("setup.sh", "# %s\n" % SETUP_NAMES.replace("LITELLM_PORT", ""))
        self.assert_failed(self.run_case(), "LITELLM_PORT does not appear in setup.sh")

    @unittest.skipIf(os.geteuid() == 0, "root can write into a read-only folder")
    def test_folder_cannot_be_made(self) -> None:
        self.home.chmod(0o500)
        self.addCleanup(self.home.chmod, 0o700)
        result = self.run_case()
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        self.assertIn("cannot create", result.stderr)

    def test_new_images_are_the_missing_ones(self) -> None:
        spec = importlib.util.spec_from_file_location("install_check", self.script)
        module = importlib.util.module_from_spec(spec)
        with mock.patch.dict(sys.modules, {spec.name: module}):
            spec.loader.exec_module(module)
        (self.fake_bin / "docker.json").write_text('{"have": ["here:1"]}', encoding="utf-8")
        names = module.make_names("aetulla-check", 23000, str(self.home))
        os.mkdir(names.folder)
        config = {"services": {"a": {"image": "here:1"}, "b": {"image": "new:2"},
                               "c": {"image": "new:2"}, "d": {}, "e": {"build": {}}}}
        with open(self.tmp / "lock", "w", encoding="utf-8") as lock:
            module.write_new_images(names, config, dict(os.environ), lock.fileno())
        self.assertEqual(Path(names.folder, "new-images").read_text(encoding="utf-8"),
                         "aetulla-check-e\nnew:2\n")
        # A daemon error is not "missing": nothing may be listed for removal.
        (self.fake_bin / "docker.json").write_text('{"fail": "image"}', encoding="utf-8")
        Path(names.folder, "new-images").unlink()
        with open(self.tmp / "lock", "w", encoding="utf-8") as lock:
            with self.assertRaisesRegex(OSError, "daemon gone"):
                module.write_new_images(names, config, dict(os.environ), lock.fileno())
        self.assertFalse(Path(names.folder, "new-images").exists())


EMAIL = "admin-1@aetulla.local"
PASSWORD = "secret-password-7f3a"
KEY = "secretkey91c4"
TOKEN = "secret-token-5b2e"


FUNCTION = {"id": "mem0_memory", "name": "Mem0 Memory", "meta": {"description": "d"},
            "content": "old = 1\n", "is_active": True}


class FakeStack(http.server.BaseHTTPRequestHandler):
    """Open WebUI, mem0, Ollama and Qdrant in one; server.answers steers what they say."""

    def token(self) -> str:
        # Like a recreated Open WebUI with a new secret key: older tokens are refused.
        return TOKEN + "-new" if self.server.marker.exists() else TOKEN

    def function(self, body: dict) -> tuple:
        if self.headers.get("Authorization") != "Bearer " + self.token():
            return 401, {}
        state = self.server.function
        # What the second setup did to the filter, once it has run.
        if self.server.marker.exists():
            state.update(self.server.answers["after"])
        action = self.path[len("/api/v1/functions/id/mem0_memory"):]
        if (action == "/update" and self.command == "POST"
                and sorted(body) == ["content", "id", "meta", "name"]
                and all(body[key] == state[key] for key in ("id", "name", "meta"))):
            state["content"] = body["content"]
        elif action == "/toggle" and self.command == "POST":
            state["is_active"] = not state["is_active"]
        elif action or self.command != "GET":
            return 400, {}
        return 200, dict(state)

    def reply(self) -> None:
        answers = self.server.answers
        length = int(self.headers.get("Content-Length") or 0)
        body = json.loads(self.rfile.read(length)) if length else None
        data = {}
        if self.path == "/api/v1/auths/signin":
            right = body == {"email": EMAIL, "password": PASSWORD}
            code = answers["signin"] if right else 400
            if self.server.marker.exists():
                code = answers.get("signin_again", code)
            data = {"role": answers["role"], "token": self.token()}
        elif self.path == "/api/v1/memories/":
            self.server.writes.append(body)
            right = (body["user_id"] == "admin" and body["infer"] is True and re.fullmatch(
                r"I keep my spare key in a box that is named Box[0-9a-f]+\.", body["text"]))
            writes = answers["writes"]
            code = 200 if right else 404
            data = writes[min(len(self.server.writes), len(writes)) - 1]
        elif self.path == "/api/embed":
            right = body == {"model": "nomic-embed-text", "input": "Where is my spare key?"}
            code = 200 if right else 400
            data = {"embeddings": [[0.5, 0.25]]}
        elif self.path.startswith("/api/v1/functions/id/mem0_memory"):
            code, data = self.function(body)
        elif self.headers.get("api-key") != KEY:
            code = answers["anonymous"]
        elif self.path == "/collections/openmemory_admin/points/search":
            code = 200 if body == {"vector": [0.5, 0.25], "limit": 5} else 400
            data = {"result": [{"id": ident, "score": 0.5} for ident in answers["found"]]}
        elif self.command == "GET":
            code = answers["read"] if self.path == "/collections/openmemory_admin" else 404
        else:
            right = (self.path == "/collections/install_check_write"
                     and body == {"vectors": {"size": 4, "distance": "Cosine"}})
            code = answers["write"] if right else 400
        raw = json.dumps(data).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    do_GET = do_POST = do_PUT = reply

    def log_message(self, *args: object) -> None:
        pass


class ChecksBase(CheckBase):
    """A fake install and a local fake HTTP server; no test methods here."""

    GOOD = {"signin": 200, "role": "admin", "anonymous": 401, "read": 200, "write": 403,
            "writes": ({"id": "m1"},), "found": ("m0", "m1"), "after": {}}

    def setUp(self) -> None:
        super().setUp()
        # A proxy that does not exist: a request that used it would fail.
        os.environ["http_proxy"] = "http://127.0.0.1:9"
        os.environ.pop("no_proxy", None)
        os.environ.pop("NO_PROXY", None)
        spec = importlib.util.spec_from_file_location("install_check", self.script)
        self.module = importlib.util.module_from_spec(spec)
        with mock.patch.dict(sys.modules, {spec.name: self.module}):
            spec.loader.exec_module(self.module)
        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), FakeStack)
        self.server.answers = dict(self.GOOD)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)
        self.names = self.module.make_names("aetulla-check", 23000, str(self.home))
        for key in ("OPEN_WEBUI_PORT", "MEM0_PORT", "QDRANT_HTTP_PORT"):
            self.names.ports[key] = self.server.server_address[1]
        os.environ["OLLAMA_PORT"] = str(self.server.server_address[1])
        self.server.writes = []
        self.server.function = dict(FUNCTION)
        self.server.marker = Path(self.names.checkout, "setup-again-ran")
        lock = open(self.tmp / "checks-lock", "w", encoding="utf-8")
        self.addCleanup(lock.close)
        self.fd = lock.fileno()
        self.env = dict(os.environ)
        self.log = self.tmp / "setup.log"

    def make_install(self) -> None:
        checkout = Path(self.names.checkout)
        (checkout / "bin").mkdir(parents=True, exist_ok=True)
        (checkout / "bin" / "aetulla").write_text(
            'case "$1" in\n'
            '    status) cat status.out; exit "$(cat status.code)" ;;\n'
            '    credentials) cat credentials.out; exit "$(cat credentials.code)" ;;\n'
            'esac\n', encoding="utf-8")
        for name, text in (("status.out", "all good\n"), ("status.code", "0"),
                           ("credentials.out", KEY + "\n"), ("credentials.code", "0"),
                           (".env", "MEM0_USER_ID=admin\nQDRANT_COLLECTION=openmemory_admin\n"
                                    "EMBED_MODEL=nomic-embed-text\n"
                                    "QDRANT_READ_ONLY_API_KEY=%s\n" % KEY),
                           (".env.example", "MEM0_USER_ID=default_user\n"
                                            "QDRANT_COLLECTION=openmemory_default\n"),
                           ("setup.sh", 'echo "Setup complete."\necho second run\n: > setup-again-ran\n'
                                        'exit "$(cat setup.code)"\n'), ("setup.code", "0")):
            (checkout / name).write_text(text, encoding="utf-8")
        self.server.marker.unlink(missing_ok=True)
        self.server.writes = []
        self.server.function = dict(FUNCTION)
        Path(self.names.aetulla_home).mkdir(parents=True, exist_ok=True)
        self.write_admin(EMAIL, PASSWORD)
        self.log.write_text("  email %s\nSetup complete.\n" % EMAIL, encoding="utf-8")
        self.server.answers = dict(self.GOOD)

    def write_admin(self, email: str, password: str) -> None:
        Path(self.names.aetulla_home, "owui-admin").write_text(
            "%s\n%s\n" % (email, password), encoding="utf-8")

    def assert_result(self, result: tuple, passed: bool, reason: str) -> None:
        self.assertEqual(result[0], passed, result[1])
        self.assertIn(reason, result[1])
        for secret in (PASSWORD, KEY, TOKEN):
            self.assertNotIn(secret, result[1])


class Checks(ChecksBase):
    """The checks and the report."""

    def test_setup(self) -> None:
        self.make_install()
        check = self.module.check_setup
        self.assert_result(check([], self.log), True, "Setup complete")
        self.assert_result(check(["setup.sh failed (exit 3)"], self.log), False, "exit 3")
        self.log.write_text("Setup finished, but sign-in is not set up\n", encoding="utf-8")
        self.assert_result(check([], self.log), False, "no 'Setup complete'")

    def test_status(self) -> None:
        for output, code, passed, reason in (
                ("all good", "0", True, "status passed"),
                ("chat: SKIPPED", "0", True, "chat was not verified"),
                ("stack is not fully running", "0", False, "not fully running"),
                ("broken", "1", False, "exit 1")):
            with self.subTest(output=output):
                self.make_install()
                Path(self.names.checkout, "status.out").write_text(output, encoding="utf-8")
                Path(self.names.checkout, "status.code").write_text(code, encoding="utf-8")
                self.assert_result(self.module.check_status(self.names, self.env, self.fd),
                                   passed, reason)

    def test_sign_in(self) -> None:
        def check() -> tuple:
            return self.module.check_sign_in(self.names, self.log)

        self.make_install()
        self.assert_result(check(), True, "signs in as admin")
        self.server.answers["role"] = "user"
        self.assert_result(check(), False, "not an admin")
        self.make_install()
        self.write_admin(EMAIL, "wrong")
        self.assert_result(check(), False, "HTTP 400")
        self.write_admin("other@aetulla.local", PASSWORD)
        self.assert_result(check(), False, "is not the one in owui-admin")
        self.log.write_text("Setup complete.\n", encoding="utf-8")
        self.assert_result(check(), False, "no '  email ' line")

    def test_credentials(self) -> None:
        def check() -> tuple:
            return self.module.check_credentials(self.names, self.env, self.fd)

        self.make_install()
        self.assert_result(check(), True, "cannot write")
        for answer, code, reason in (("anonymous", 200, "read without a key"),
                                     ("read", 401, "read with the key"),
                                     ("write", 200, "write with the key")):
            with self.subTest(answer=answer):
                self.make_install()
                self.server.answers[answer] = code
                self.assert_result(check(), False, reason)
        for name, text, reason in (("credentials.out", "", "exactly one key"),
                                   ("credentials.out", KEY + "\n" + KEY, "exactly one key"),
                                   ("credentials.code", "1", "exit 1"),
                                   (".env", "TZ=UTC\n", "no usable QDRANT_COLLECTION")):
            with self.subTest(name=name, text=text):
                self.make_install()
                Path(self.names.checkout, name).write_text(text, encoding="utf-8")
                self.assert_result(check(), False, reason)

    def test_stop_signal_before_the_guarded_part_leaves_no_folder(self) -> None:
        with mock.patch.object(self.module, "install_env", side_effect=self.module.Interrupted):
            with self.assertRaises(self.module.Interrupted):
                self.module.run_install(self.names, "HEAD", "", {}, set())
        self.assertFalse(Path(self.names.folder).exists())

    def test_cleanup_commands_get_their_own_process_group(self) -> None:
        args = [sys.executable, "-c", "import os; print(os.getpgrp())"]
        cleanup = self.module.command_result(args, self.env, self.fd)
        child = self.module.run_child(args, self.env, self.fd, 30)
        self.assertNotEqual(int(cleanup.stdout), os.getpgrp())
        self.assertEqual(int(child.stdout), os.getpgrp())

    def test_exception_is_a_fail_with_its_type(self) -> None:
        self.make_install()
        Path(self.names.aetulla_home, "owui-admin").unlink()
        results = {}
        self.module.run_checks(self.names, self.env, self.fd, [], self.log, results)
        self.assertEqual(results["sign-in"], (False, "FileNotFoundError"))
        self.assertTrue(results["credentials"][0], results["credentials"][1])

    def whole_run(self, end: int, code: int) -> str:
        """run_install with a committed fake install; returns the saved report."""
        (self.repo / "bin" / "aetulla").write_text(
            'case "$1" in\n    status) echo good ;;\n    credentials) echo %s ;;\nesac\n' % KEY,
            encoding="utf-8")
        (self.repo / "setup.sh").write_text(
            '#!/bin/bash\n# %s\nmkdir -p "$AETULLA_HOME"\n'
            'printf "%%s\\n" "%s" "%s" > "$AETULLA_HOME/owui-admin"\n'
            'printf "%%s\\n" MEM0_USER_ID=admin QDRANT_COLLECTION=openmemory_admin '
            'EMBED_MODEL=nomic-embed-text QDRANT_READ_ONLY_API_KEY=%s > .env\n'
            'echo "  email %s"\necho "Setup complete."\nexit %d\n'
            % (SETUP_NAMES, EMAIL, PASSWORD, KEY, EMAIL, end), encoding="utf-8")
        self.git("add", "bin/aetulla", "setup.sh")
        self.git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "install")
        sha = subprocess.run(["git", "rev-parse", "HEAD"], cwd=self.repo, check=True,
                             capture_output=True, text=True, timeout=30).stdout.strip()
        for signum in self.module.STOP_SIGNALS:
            self.addCleanup(signal.signal, signum, signal.getsignal(signum))
        output = io.StringIO()
        with mock.patch.object(tempfile, "tempdir", str(self.tmp)), \
                contextlib.redirect_stdout(output), contextlib.redirect_stderr(output):
            result = self.module.run_install(self.names, "HEAD", sha, {}, set())
        text = output.getvalue()
        self.assertEqual(result, code, text)
        self.assertFalse(Path(self.names.folder).exists())
        folder, = self.tmp.glob("aetulla-install-check-*")
        saved = (folder / "report.txt").read_text(encoding="utf-8")
        everything = text + "".join(path.read_text(encoding="utf-8") for path in folder.iterdir())
        for secret in (PASSWORD, KEY, TOKEN):
            self.assertNotIn(secret, everything)
        for line in ("REF: HEAD", "SHA: " + sha, "project: aetulla-check",
                     "model download is not covered", "Docker build cache stays",
                     "PASS other containers unchanged: ", "PASS cleanup: "):
            self.assertIn(line, saved)
            self.assertIn(line, text)
        return saved

    def test_whole_run_passes(self) -> None:
        saved = self.whole_run(end=0, code=0)
        for name in ("setup", "status", "sign-in", "memory", "second setup", "credentials"):
            self.assertIn("PASS %s: " % name, saved)

    def test_whole_run_with_a_failed_check(self) -> None:
        self.server.answers["role"] = "user"
        saved = self.whole_run(end=0, code=1)
        self.assertIn("FAIL sign-in: ", saved)
        self.assertIn("PASS credentials: ", saved)

    def test_whole_run_with_a_failed_setup(self) -> None:
        saved = self.whole_run(end=3, code=1)
        self.assertIn("FAIL setup: setup.sh failed (exit 3)", saved)
        for name in ("status", "sign-in", "memory", "second setup", "credentials"):
            self.assertIn("FAIL %s: not run: setup did not finish" % name, saved)


class Memory(ChecksBase):
    """The memory check and the second setup."""

    def setUp(self) -> None:
        super().setUp()
        self.make_install()

    def memory(self) -> tuple:
        return self.module.check_memory(self.names, self.env)

    def second(self) -> tuple:
        return self.module.check_second_setup(self.names, self.env, self.fd, self.log)

    def test_pass(self) -> None:
        first_log = self.log.read_text(encoding="utf-8")
        results = {}
        self.module.run_checks(self.names, self.env, self.fd, [], self.log, results)
        self.assert_result(results["memory"], True, "stored and found")
        self.assert_result(results["second setup"], True, "was kept")
        self.assertEqual(len(self.server.writes), 1)
        self.assertEqual(self.server.function["content"], "old = 1\n# changed by install-check\n")
        self.assertFalse(self.server.function["is_active"])
        self.assertIn("second run", (self.tmp / "setup-again.log").read_text(encoding="utf-8"))
        self.assertEqual(self.log.read_text(encoding="utf-8"), first_log)

    def test_second_write_with_new_text(self) -> None:
        self.server.answers["writes"] = (None, {"results": [{"id": "m1"}]})
        self.assert_result(self.memory(), True, "stored and found")
        first, second = (body["text"] for body in self.server.writes)
        self.assertNotEqual(first, second)

    def test_id_not_found(self) -> None:
        self.server.answers["found"] = ("m0",)
        self.assert_result(self.memory(), False, "not among the results")

    def test_both_writes_empty(self) -> None:
        for answer in (None, {"results": []}, {"error": "no"}):
            with self.subTest(answer=answer):
                self.make_install()
                self.server.answers["writes"] = (answer,)
                self.assert_result(self.memory(), False, "no memory id")
                self.assertEqual(len(self.server.writes), 2)

    def test_settings_come_from_the_env_of_the_checkout(self) -> None:
        # The fake accepts only admin and openmemory_admin; .env.example names others.
        self.assert_result(self.memory(), True, "stored and found")
        Path(self.names.checkout, ".env").write_text("TZ=UTC\n", encoding="utf-8")
        self.assert_result(self.memory(), False, "no usable MEM0_USER_ID")

    def test_sign_in_fails_after_the_second_setup(self) -> None:
        self.server.answers["signin_again"] = 401
        self.assert_result(self.second(), False, "after the second setup (HTTP 401)")

    def test_content_overwritten(self) -> None:
        self.server.answers["after"] = {"content": "old = 1\n"}
        self.assert_result(self.second(), False, "changed the content")

    def test_filter_switched_on_again(self) -> None:
        self.server.answers["after"] = {"is_active": True}
        self.assert_result(self.second(), False, "switched the Mem0 filter on again")

    def test_second_setup_fails(self) -> None:
        Path(self.names.checkout, "setup.code").write_text("1", encoding="utf-8")
        self.assert_result(self.second(), False, "setup.sh failed (exit 1)")

    def test_second_setup_that_hangs(self) -> None:
        for signum in self.module.STOP_SIGNALS:
            self.addCleanup(signal.signal, signum, signal.getsignal(signum))
        handler = signal.getsignal(signal.SIGINT)
        Path(self.names.checkout, "setup.sh").write_text("sleep 60\n", encoding="utf-8")
        with mock.patch.object(self.module, "SETUP_TIMEOUT_S", 1):
            self.assert_result(self.second(), False, "did not end within 1 s")
        self.assertEqual(signal.getsignal(signal.SIGINT), handler)

    def test_second_setup_that_did_not_complete(self) -> None:
        Path(self.names.checkout, "setup.sh").write_text("exit 0\n", encoding="utf-8")
        self.assert_result(self.second(), False, "no 'Setup complete'")


class Guard(unittest.TestCase):
    """The real project files must still honour what keeps the throwaway install apart."""

    def setUp(self) -> None:
        self.root = SCRIPT.parent.parent
        spec = importlib.util.spec_from_file_location("install_check", SCRIPT)
        self.module = importlib.util.module_from_spec(spec)
        with mock.patch.dict(sys.modules, {spec.name: self.module}), \
                mock.patch.object(sys, "dont_write_bytecode", True):
            spec.loader.exec_module(self.module)
        self.compose = (self.root / "docker-compose.yml").read_text(encoding="utf-8")

    def test_setup_keeps_every_variable(self) -> None:
        setup = (self.root / "setup.sh").read_text(encoding="utf-8")
        # Comments may hold names or brackets that are not part of the list.
        setup = re.sub(r"(?m)(^|\s)#.*$", r"\1", setup)
        found = re.search(r"""(?ms)^\s*(?:readonly\s+)?SETTING_KEYS=(\(.*?\)|"[^"]*"|'[^']*')""",
                          setup)
        self.assertIsNotNone(found, "SETTING_KEYS not found in setup.sh")
        kept = set(re.findall(r"[A-Z][A-Z0-9_]*", found.group(1)))
        # With an empty environment, everything in the child env was added by the script.
        with mock.patch.dict(os.environ, clear=True):
            added = set(self.module.install_env(
                self.module.make_names("aetulla-check", 23000, "/home/user")))
        self.assertIn("COMPOSE_PROJECT_NAME", added)
        # Setup never starts the voice services, so it has no ports of theirs to keep.
        unkept = {"AETULLA_HOME", *self.module.VOICE_PORT_KEYS}
        self.assertEqual(sorted(added - kept - unkept), [])

    def test_every_container_name_has_the_prefix(self) -> None:
        names = re.findall(r"(?m)^\s*container_name:\s*(\S+)", self.compose)
        self.assertTrue(names, "no container_name found")
        self.assertEqual([name for name in names
                          if not name.startswith("${AETULLA_CTR_PREFIX:-}")], [])

    def test_default_ports_are_local_and_movable(self) -> None:
        services = re.search(r"(?ms)^services:\n(.*?)^volumes:", self.compose).group(1)
        # [text before the first service, name, block, name, block, ...]
        parts = re.split(r"(?m)^  ([A-Za-z0-9_-]+):[ \t]*\n", services)
        used = []
        for service, block in zip(parts[1::2], parts[2::2]):
            # The script reads the config of all profiles, so every service counts.
            if re.search(r"(?m)^    build:", block):
                image = re.search(r"(?m)^    image:\s*[\"']?([^\s\"']+)", block)
                if image:
                    self.assertTrue(image.group(1).startswith("${AETULLA_CTR_PREFIX:-}"), service)
            inside = False
            for line in block.splitlines():
                text = line.strip()
                if not text or text.startswith("#"):
                    continue
                if re.match(r"    \S", line):
                    inside = text.startswith("ports:")
                    if inside:
                        self.assertEqual(text.split("#")[0].strip(), "ports:", service)
                    continue
                if not inside:
                    continue
                port = re.match(r'- "127\.0\.0\.1:\$\{([A-Z0-9_]+)', text)
                self.assertIsNotNone(port, "%s: %s" % (service, text))
                self.assertIn(port.group(1), self.module.PORT_KEYS, service)
                used.append(port.group(1))
        self.assertIn("OPEN_WEBUI_PORT", used)
        self.assertIn("STT_PORT", used)


class Readme(unittest.TestCase):
    """What the README says about install-check.py matches its help."""

    def test_both_setup_logs_are_named(self) -> None:
        readme = (SCRIPT.parent.parent / "README.md").read_text(encoding="utf-8")
        for name in ("`setup.log`", "`setup-again.log`"):
            self.assertIn(name, readme)

    def test_options(self) -> None:
        help_run = subprocess.run([sys.executable, str(SCRIPT), "--help"], capture_output=True,
                                  text=True, timeout=30)
        self.assertEqual(help_run.returncode, 0, help_run.stderr)
        known = set(re.findall(r"--[a-z][a-z-]*", help_run.stdout))
        readme = (SCRIPT.parent.parent / "README.md").read_text(encoding="utf-8")
        named = set()
        for paragraph in readme.split("\n\n"):
            if "install-check.py" in paragraph:
                named.update(re.findall(r"--[a-z][a-z-]*", paragraph))
        self.assertEqual(sorted(named - known), [])
        self.assertEqual(sorted({"--project", "--port-base", "--remove-leftovers"} - named), [])


if __name__ == "__main__":
    unittest.main()
