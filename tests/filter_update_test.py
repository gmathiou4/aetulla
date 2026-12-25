#!/usr/bin/env python3
"""Filter update and health functions of the real lib/aetulla.sh with a fake docker and backup, on a real SQLite file."""

import json
import os
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

PROJECT_ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(PROJECT_ROOT / "lib"))

import filter_sync

FAKE_DOCKER = """
import os, shutil, subprocess, sys
root = os.environ["FAKE_ROOT"]
args = sys.argv[1:]

def mapped(path):
    if path == "/app/backend/data/webui.db":
        return os.path.join(root, "webui.db")
    if path.startswith("/tmp/"):
        return os.path.join(root, "ctr", path[len("/tmp/"):])
    return path

def log(line):
    with open(os.path.join(root, "calls.log"), "a") as f:
        f.write(line + "\\n")

if args[:2] == ["inspect", "-f"] and args[-1] == "open-webui":
    print(os.environ.get("FAKE_RUNNING", "true"))
elif args[:1] == ["cp"]:
    shutil.copyfile(args[1], mapped(args[2].split(":", 1)[1]))
elif args == ["exec", "-i", "open-webui", "python3", "-"]:
    log("recall")
    sys.stdin.read()
    sys.exit(int(os.environ.get("FAKE_RECALL", "0")))
elif args[:4] == ["exec", "open-webui", "python3", "-c"]:
    db = "/app/backend/data/webui.db"
    sys.exit(subprocess.run([sys.executable, "-c", args[4].replace(db, mapped(db))]).returncode)
elif args[:3] == ["exec", "open-webui", "python3"]:
    flags = args[6:]
    check = "--check" in flags
    log(" ".join(["check" if check else "write"] + flags))
    if check and "FAKE_DIGEST" in os.environ:
        print(os.environ["FAKE_DIGEST"])
        sys.exit(3)
    sys.exit(subprocess.run([sys.executable] + [mapped(a) for a in args[3:]]).returncode)
else:
    sys.exit(1)
"""

FAKE_AETULLA = """
import os, sqlite3, sys
root = os.environ["FAKE_ROOT"]
with open(os.path.join(root, "calls.log"), "a") as f:
    f.write(" ".join(sys.argv[1:]) + "\\n")
con = sqlite3.connect(os.path.join(root, "webui.db"))
with con:
    content = con.execute("select content from function").fetchone()[0]
    with open(os.path.join(root, "backup.copy"), "w", encoding="utf-8", newline="") as f:
        f.write(content)
    if os.environ.get("FAKE_BACKUP") == "edit":
        con.execute("update function set content = content || ?", ("\\n# mine",))
con.close()
sys.exit(1 if os.environ.get("FAKE_BACKUP") == "fail" else 0)
"""


def show(spec: str) -> str:
    return subprocess.run(["git", "show", spec], capture_output=True, check=True,
                          encoding="utf-8", cwd=str(PROJECT_ROOT)).stdout


class BackupTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.dir = Path(folder.name)
        self.repo = self.dir / "repo"
        shutil.copytree(PROJECT_ROOT / "lib", self.repo / "lib")
        shutil.copy(PROJECT_ROOT / "versions.lock", self.repo / "versions.lock")
        for sub in (self.dir / "ctr", self.dir / "path", self.dir / "home",
                    self.repo / "bin", self.repo / "openwebui" / "functions"):
            sub.mkdir(parents=True)
        for path, body in ((self.dir / "path" / "docker", FAKE_DOCKER), (self.repo / "bin" / "aetulla", FAKE_AETULLA)):
            path.write_text(f"#!{sys.executable}\n{body}", encoding="utf-8")
            path.chmod(0o755)
        (self.repo / ".env").write_text("", encoding="utf-8")
        self.compose(False)

        self.old = json.loads(show("b38f909:installer/fixtures/mem0_memory_function.json"))["content"]
        self.mid = show("3fdb478:openwebui/functions/mem0_memory.py")
        self.new = self.mid.replace("version: 1.4.2", "version: 1.4.10", 1)
        (self.repo / "openwebui" / "functions" / "mem0_memory.py").write_text(self.new, encoding="utf-8")
        self.sql("CREATE TABLE function (id TEXT PRIMARY KEY, content TEXT, valves TEXT, "
                 "is_active INTEGER, updated_at INTEGER)")
        self.sql("INSERT INTO function VALUES ('mem0_memory', ?, '{\"a\": 1}', 0, 10)", (self.old,))

    def compose(self, auth):
        line = "      QDRANT__SERVICE__API_KEY: x\n" if auth else ""
        (self.repo / "docker-compose.yml").write_text("services:\n" + line, encoding="utf-8")

    def sql(self, query, args=()):
        con = sqlite3.connect(str(self.dir / "webui.db"))
        try:
            with con:
                return con.execute(query, args).fetchall()
        finally:
            con.close()

    def install(self, content):
        self.sql("UPDATE function SET content=?", (content,))

    def content(self):
        return self.sql("SELECT content FROM function")[0][0]

    def env(self, **fake):
        env = {k: v for k, v in os.environ.items()
               if not k.startswith(("AETULLA_", "COMPOSE_", "FAKE_"))}
        env.update(fake, AET_ROOT=str(self.repo), HOME=str(self.dir / "home"), FAKE_ROOT=str(self.dir),
                   PATH=f"{self.dir / 'path'}{os.pathsep}{env['PATH']}")
        return env

    def run_filter(self, *args, **fake):
        log = self.dir / "calls.log"
        log.write_text("", encoding="utf-8")
        env = self.env(**fake)
        done = subprocess.run(
            ["bash", "-c", 'set -o pipefail; source "$AET_ROOT/lib/aetulla.sh"; set -u; local_auth_filter "$@"',
             "bash", *args],
            env=env, capture_output=True, encoding="utf-8", timeout=60)
        return done.returncode, done.stdout + done.stderr, log.read_text(encoding="utf-8").splitlines()

    def test_backup_before_write_and_once(self):
        for auth in (False, True):
            self.compose(auth)
            self.install(self.old)
            code, out, calls = self.run_filter()
            self.assertEqual(code, 0, out)
            self.assertEqual(calls, ["check --upgrade --check", "backup webui",
                                     f"write --upgrade --expected {filter_sync.fingerprint(self.old)}"], out)
            self.assertEqual((self.dir / "backup.copy").read_bytes().decode("utf-8"), self.old)
            self.assertEqual(self.content(), self.new)
            self.assertEqual(self.sql("SELECT valves, is_active FROM function"), [('{"a": 1}', 0)])
            code, out, calls = self.run_filter()
            self.assertEqual((code, calls), (0, ["check --upgrade --check"]), out)

    def test_failed_backup_writes_nothing(self):
        code, out, calls = self.run_filter(FAKE_BACKUP="fail")
        self.assertEqual(code, 1, out)
        self.assertEqual(calls, ["check --upgrade --check", "backup webui"], out)
        self.assertIn("backup failed", out)
        self.assertEqual(self.content(), self.old)

    def test_intervening_edit_is_kept(self):
        code, out, _ = self.run_filter(FAKE_BACKUP="edit")
        self.assertEqual(code, 1, out)
        self.assertIn("changed since it was checked", out)
        self.assertEqual(self.content(), self.old + "\n# mine")

    def test_protected_code_warns_without_backup(self):
        self.install(self.old + "\n# mine")
        code, out, calls = self.run_filter()
        self.assertEqual((code, calls), (0, ["check --upgrade --check"]), out)
        self.assertIn("WARNING", out)
        self.assertIn("left as it is", out)
        self.assertEqual(self.content(), self.old + "\n# mine")

    def test_operational_failures(self):
        code, out, calls = self.run_filter(FAKE_DIGEST="not-a-fingerprint")
        self.assertEqual((code, calls), (1, ["check --upgrade --check"]), out)
        self.assertIn("fingerprint", out)
        self.sql("DROP TABLE function")
        code, out, calls = self.run_filter()
        self.assertEqual((code, calls), (0, ["check --upgrade --check"]), out)
        self.assertIn("nothing to sync", out)
        (self.dir / "webui.db").write_text("not a database" * 100, encoding="utf-8")
        code, out, calls = self.run_filter()
        self.assertEqual((code, calls), (1, ["check --upgrade --check"]), out)
        self.assertIn("ERROR", out)

    def test_stopped_webui_is_left_alone(self):
        code, out, calls = self.run_filter(FAKE_RUNNING="false")
        self.assertEqual((code, calls), (0, []), out)
        self.assertEqual(self.content(), self.old)

    def test_restore_only_adds_authentication(self):
        self.install(self.mid)
        code, out, calls = self.run_filter("--no-backup")
        self.assertEqual((code, calls), (0, []), out)
        self.compose(True)
        code, out, calls = self.run_filter("--no-backup")
        self.assertEqual((code, calls), (0, ["check --check"]), out)
        self.assertEqual(self.content(), self.mid)
        keyless = next(body for body in (self.old, self.mid) if filter_sync.MARKER not in body)
        self.install(keyless)
        code, out, calls = self.run_filter("--no-backup")
        self.assertEqual((code, calls), (0, ["check --check", "write"]), out)
        self.assertEqual(self.content(), self.new)


class StateTests(unittest.TestCase):
    """filter_state, capture_filter_state and hc_filter, and where cmd_up and cmd_update capture."""

    setUp = BackupTests.setUp
    compose = BackupTests.compose
    sql = BackupTests.sql
    env = BackupTests.env

    def shell(self, script, **fake):
        prefix = ('set -o pipefail; source "$AET_ROOT/lib/aetulla.sh"; set -u\n'
                  f'set_active() {{ "{sys.executable}" -c \'import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); '
                  'c.execute("update function set is_active=?", (sys.argv[2],)); c.commit()\' '
                  '"$FAKE_ROOT/webui.db" "$1"; }\n')
        done = subprocess.run(["bash", "-c", prefix + script], env=self.env(**fake),
                              capture_output=True, encoding="utf-8", timeout=60)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        return done.stdout.splitlines(), done.stderr

    def active(self, value):
        self.sql("UPDATE function SET is_active=?", (value,))

    def test_baseline_kept_and_both_transitions_rejected(self):
        for base, other in ((0, 1), (1, 0)):
            self.active(base)
            out, err = self.shell(
                'capture_filter_state; hc_filter; echo "same=$?"\n'
                f'set_active {other}; capture_filter_state\n'
                'rc=0; hc_filter || rc=$?; echo "changed=$rc base=$AET_FILTER_STATE"')
            self.assertEqual(out, ["same=0", f"the Mem0 filter's active flag changed from {base} to {other}",
                                   f"changed=1 base={base}"], err)

    def test_without_baseline_any_valid_state_is_healthy(self):
        for value in (0, 1):
            self.active(value)
            out, err = self.shell('filter_state; hc_filter; echo "rc=$?"')
            self.assertEqual(out, [str(value), "rc=0"], err)

    def check_unusable(self):
        out, err = self.shell(
            'capture_filter_state >/dev/null; echo "capture=$? base=[$AET_FILTER_STATE]"\n'
            'rc=0; s=$(filter_state) || rc=$?; echo "state=$rc [$s]"\n'
            'rc=0; hc_filter || rc=$?; echo "health=$rc"')
        self.assertEqual(out, ["capture=0 base=[]", "state=1 []", "health=1"], err)
        return err

    def test_invalid_flag(self):
        for value in (2, None):
            self.active(value)
            self.assertIn("invalid", self.check_unusable())

    def test_missing_row_is_not_created_and_does_not_fail_sync(self):
        self.sql("DELETE FROM function")
        self.assertIn("missing", self.check_unusable())
        self.shell("local_auth_filter")
        self.assertEqual(self.sql("SELECT count(*) FROM function"), [(0,)])

    def test_unreadable_database(self):
        db = self.dir / "webui.db"
        db.write_text("not a database" * 100, encoding="utf-8")
        self.assertIn("cannot read", self.check_unusable())
        db.unlink()
        self.assertIn("cannot read", self.check_unusable())
        self.assertFalse(db.exists())

    def test_stopped_startup_captures_before_sync(self):
        out, err = self.shell(
            'preflight_light() { :; }; use_effective_lock() { :; }; hw_check() { :; }\n'
            'ctr_check() { :; }; n8n_reconcile() { :; }; local_auth_prepare() { :; }\n'
            'dc() { export FAKE_RUNNING=true; }\n'
            'local_auth_filter() { set_active 1; }\n'
            'cmd_up; echo "base=$AET_FILTER_STATE"', FAKE_RUNNING="false")
        self.assertEqual(out, ["base=0"], err)

    def test_update_captures_before_recreation(self):
        out, err = self.shell(
            'preflight_light() { :; }; use_effective_lock() { :; }; n8n_reconcile() { :; }\n'
            'local_auth_prepare() { AUTH_CHANGED=0; set_active 1; }\n'
            'local_auth_filter() { :; }; update_apply_pins() { :; }\n'
            'AET_CHANNEL=locked; AET_DRYRUN=0; cmd_update; echo "base=$AET_FILTER_STATE"')
        self.assertEqual(out, ["base=0"], err)


class RecallTests(unittest.TestCase):
    """hc_filter_recall: the state query runs on the real database, running the stored filter is only recorded."""

    setUp = BackupTests.setUp
    compose = BackupTests.compose
    sql = BackupTests.sql
    env = BackupTests.env
    shell = StateTests.shell
    active = StateTests.active

    SKIP = "Mem0 filter is disabled: recall check skipped"
    DIRECT = 'rc=0; hc_filter_recall || rc=$?; echo "rc=$rc"'
    # a failing check is retried once: the fake sleep moves the clock past every timeout
    HEALTH = ('sleep() { SECONDS=$((SECONDS + 1000)); }; hc_openwebui() { :; }\n'
              'rc=0; apply_health open-webui || rc=$?; echo "rc=$rc failed=${FAILED[*]-}"')

    def recall(self, script, **fake):
        log = self.dir / "calls.log"
        log.write_text("", encoding="utf-8")
        out, _ = self.shell(script, **fake)
        return out, log.read_text(encoding="utf-8").splitlines()

    def test_health_says_a_disabled_filter_is_off(self):
        status = 'wait_for() { :; }; health_optional() { :; }\nhealth_all; echo "rc=$?"'
        for script in (self.HEALTH, status):
            self.active(0)
            out, _ = self.recall(script)
            self.assertIn("switched off", "\n".join(out))
            self.assertTrue(out[-1].startswith("rc=0"), out)
            self.active(1)
            out, _ = self.recall(script)
            self.assertNotIn("switched off", "\n".join(out))

    def test_disabled_filter_is_never_executed(self):
        for capture in ("", "capture_filter_state\n"):
            out, calls = self.recall(capture + self.DIRECT)
            self.assertEqual((out, calls), ([self.SKIP, "rc=0"], []))
        out, calls = self.recall('FAILED=(); wait_for filter-recall 0 hc_filter_recall; echo "rc=$?"')
        self.assertEqual((out[-1], calls), ("rc=0", []), out)
        out, calls = self.recall('hc_filter_recall >/dev/null 2>&1; echo "rc=$?"')
        self.assertEqual((out, calls), (["rc=0"], []))
        out, calls = self.recall("capture_filter_state\n" + self.HEALTH)
        self.assertEqual((out[-1], calls), ("rc=0 failed=", []), out)

    def test_enabled_filter_runs_and_reports_failure(self):
        self.active(1)
        # 3 = nothing stored yet, which passes
        for result, expected in (("0", "0"), ("3", "0"), ("1", "1")):
            out, calls = self.recall(self.DIRECT, FAKE_RECALL=result)
            self.assertEqual((out, calls), ([f"rc={expected}"], ["recall"]), result)
        out, calls = self.recall(self.HEALTH)
        self.assertEqual((out[-1], calls), ("rc=0 failed=", ["recall"]), out)
        out, calls = self.recall(self.HEALTH, FAKE_RECALL="1")
        self.assertEqual((out[-1], calls), ("rc=1 failed=filter-recall", ["recall", "recall"]), out)

    def test_unexpected_disablement_fails(self):
        for script in (self.DIRECT, self.HEALTH):
            self.active(1)
            out, calls = self.recall("capture_filter_state; set_active 0\n" + script)
            self.assertTrue(out[-1].startswith("rc=1"), out)
            self.assertIn("changed from 1 to 0", "\n".join(out))
            self.assertNotIn(self.SKIP, out)
            self.assertEqual(calls, [])

    def test_missing_row_and_invalid_flag_fail(self):
        for query in ("UPDATE function SET is_active=2", "DELETE FROM function"):
            self.sql(query)
            out, calls = self.recall(self.DIRECT)
            self.assertEqual((out, calls), (["rc=1"], []), query)
            out, calls = self.recall(self.HEALTH)
            self.assertEqual((out[-1], calls), ("rc=1 failed=mem0-filter filter-recall", []), out)


# only what leaves the project or needs a real stack is replaced; the update and filter functions are the real ones
ORDERING_STUBS = r"""set -o pipefail; source "$AET_ROOT/lib/aetulla.sh"; set -u
note() { echo "$*" >> "$FAKE_ROOT/calls.log"; }
sleep() { SECONDS=$((SECONDS + 1000)); }
curl() {
    [[ -z "${FAKE_OFFLINE:-}" ]] || return 7
    case "$*" in */health*) note ready; [[ -z "${FAKE_UNREADY:-}" ]] || return 22; echo '{"status":true}' ;; esac
}
git() {
    case "$*" in
        *"describe --exact-match"*) echo v1 ;;
        *" tag -l "*) echo "${FAKE_LATEST:-v2}" ;;
        *"checkout --quiet v2"*)
            note checkout
            cp "$FAKE_ROOT/next.py" "$AET_ROOT/openwebui/functions/mem0_memory.py"
            [[ -z "${FAKE_NEW_SHELL:-}" ]] || echo 'update_sync_filter() { note new-logic; }' > "$AET_ROOT/lib/aetulla.sh" ;;
    esac
}
dc() { if [[ $1 == up ]]; then note start; export FAKE_RUNNING="${FAKE_AFTER_UP:-true}"; fi; }
preflight_light() { :; }; preflight() { :; }; use_effective_lock() { :; }; hw_check() { :; }
ctr_check() { :; }; n8n_reconcile() { :; }; local_auth_prepare() { :; }
git_mode() { GIT_MODE=release; GIT_REASON=test; }
versions_match_running() { [[ -n "${FAKE_MATCH:-}" ]]; }
check_playwright_pin() { :; }; env_merge() { echo none; }
backup_create() { note backup-all; BK="$FAKE_ROOT/bk"; mkdir -p "$BK"; : > "$BK/meta.env"; : > "$BK/images.prev.yml"; }
ctr_image() { echo img; }; compose_image() { echo img; }
health_all() { note health; FAILED=(); }
do_rollback() { note rollback; }
ollama_advice() { :; }; update_notes() { :; }; health_e2e() { :; }
"""


class OrderingTests(unittest.TestCase):
    """update_apply_pins: checkout, startup, filter synchronization, health."""

    setUp = BackupTests.setUp
    compose = BackupTests.compose
    sql = BackupTests.sql
    env = BackupTests.env
    content = BackupTests.content

    UPDATE = 'rc=0; update_apply_pins || rc=$?; echo "rc=$rc base=$AET_FILTER_STATE"'
    STARTED = ["backup-all", "checkout", "start"]

    def shell(self, script, **fake):
        log = self.dir / "calls.log"
        log.write_text("", encoding="utf-8")
        done = subprocess.run(["bash", "-c", ORDERING_STUBS + script], env=self.env(**fake),
                              capture_output=True, encoding="utf-8", timeout=60)
        out = done.stdout + done.stderr
        self.assertEqual(done.returncode, 0, out)
        return out, log.read_text(encoding="utf-8").splitlines()

    def checkout_brings_new_filter(self):
        (self.repo / "openwebui" / "functions" / "mem0_memory.py").write_text(self.old, encoding="utf-8")
        (self.dir / "next.py").write_text(self.new, encoding="utf-8")

    def synced(self):
        return ["ready", "check --upgrade --check", "backup webui",
                f"write --upgrade --expected {filter_sync.fingerprint(self.old)}"]

    def test_checkout_start_sync_health_and_second_run(self):
        for running in ("true", "false"):
            self.sql("UPDATE function SET content=?", (self.old,))
            self.checkout_brings_new_filter()
            out, calls = self.shell(self.UPDATE, FAKE_RUNNING=running)
            self.assertIn("rc=0 base=0", out)
            self.assertEqual(calls, self.STARTED + self.synced() + ["health"], out)
            self.assertEqual(self.content(), self.new)
            self.assertEqual(self.sql("SELECT valves, is_active FROM function"), [('{"a": 1}', 0)])
        before = self.sql("SELECT * FROM function")
        out, calls = self.shell(self.UPDATE)
        self.assertEqual(calls, self.STARTED + ["ready", "check --upgrade --check", "health"], out)
        self.assertEqual(self.sql("SELECT * FROM function"), before)
        out, calls = self.shell(self.UPDATE, FAKE_MATCH="1", FAKE_LATEST="v1")
        self.assertIn("up to date", out)
        self.assertEqual(calls, [], out)

    def test_sync_failure_rolls_back(self):
        self.checkout_brings_new_filter()
        out, calls = self.shell(self.UPDATE, FAKE_BACKUP="fail")
        self.assertIn("rc=1", out)
        self.assertEqual(calls, self.STARTED + self.synced()[:3] + ["rollback"], out)
        self.assertEqual(self.content(), self.old)

    def test_unavailable_webui_is_a_failure(self):
        for fake, waited in (({"FAKE_AFTER_UP": "false"}, []), ({"FAKE_UNREADY": "1"}, ["ready", "ready"])):
            self.checkout_brings_new_filter()
            out, calls = self.shell(self.UPDATE, **fake)
            self.assertIn("rc=1", out)
            self.assertEqual(calls, self.STARTED + waited + ["rollback"], out)
            self.assertEqual(self.content(), self.old)

    def test_offline_stopped_is_deferred_until_up(self):
        out, calls = self.shell(self.UPDATE, FAKE_OFFLINE="1", FAKE_RUNNING="false")
        self.assertIn("deferred until 'bin/aetulla up'", out)
        self.assertEqual(calls, [], out)
        self.assertEqual(self.content(), self.old)
        out, calls = self.shell(self.UPDATE, FAKE_OFFLINE="1")
        self.assertNotIn("deferred", out)
        out, calls = self.shell("cmd_up", FAKE_RUNNING="false")
        self.assertEqual(calls, ["start"] + self.synced()[1:], out)
        self.assertEqual(self.content(), self.new)

    def test_replaced_shell_file_does_not_change_the_running_update(self):
        self.checkout_brings_new_filter()
        out, calls = self.shell(self.UPDATE + '\nsource "$AET_ROOT/lib/aetulla.sh"; update_sync_filter',
                                FAKE_NEW_SHELL="1")
        # the old functions deliver the new filter file; the new shell logic runs only once it is sourced
        self.assertEqual(calls, self.STARTED + self.synced() + ["health", "new-logic"], out)
        self.assertEqual(self.content(), self.new)


# a stack for the whole CLI: the filter and the backup script really run, on host paths instead of mounts
DISPATCH_DOCKER = """
import os, re, shutil, subprocess, sys
root = os.environ["FAKE_ROOT"]
args = sys.argv[1:]
state = os.path.join(root, "running")

def running():
    with open(state) as f:
        return f.read() == "true"

def mapped(path):
    if path == "/app/backend/data/webui.db":
        return os.path.join(root, "webui.db")
    if path.startswith("/tmp/"):
        return os.path.join(root, "ctr", path[len("/tmp/"):])
    return path

def log(line):
    with open(os.path.join(root, "calls.log"), "a") as f:
        f.write(line + "\\n")

if args == ["info"]:
    pass
elif args[:2] == ["inspect", "-f"] and args[-1] == "open-webui":
    if args[2] == "{{.State.Running}}":
        print("true" if running() else "false")
    else:
        print("img:0")
elif args[:2] == ["volume", "inspect"]:
    sys.exit(0 if args[2].endswith("_open-webui_data") else 1)
elif args[:1] == ["compose"]:
    if "up" in args:
        log("compose " + " ".join(args[args.index("up"):]))
        with open(state, "w") as f:
            f.write("true")
    elif "ps" not in args:
        sys.exit(1)
elif args[:1] == ["cp"]:
    shutil.copyfile(args[1], mapped(args[2].split(":", 1)[1]))
elif args[:4] == ["exec", "open-webui", "python3", "-c"] and running():
    db = "/app/backend/data/webui.db"
    sys.exit(subprocess.run([sys.executable, "-c", args[4].replace(db, mapped(db))]).returncode)
elif args[:3] == ["exec", "open-webui", "python3"] and running():
    if "--check" not in args:
        log("write")
    sys.exit(subprocess.run([sys.executable] + [mapped(a) for a in args[3:]]).returncode)
elif args[:1] == ["run"] and args[-1] == "-":
    mounts, env = {}, {}
    for flag, value in zip(args, args[1:]):
        if flag == "-v":
            source, target = value.split(":")[:2]
            mounts[target] = source if source.startswith("/") else root
        elif flag == "-e":
            key, val = value.split("=", 1)
            env[key] = val
    env["PYTHONPATH"] = os.path.dirname(mounts.pop("/lib/dbfp.py"))
    pattern = "|".join(map(re.escape, mounts))
    script = re.sub(pattern, lambda m: mounts[m.group()], sys.stdin.read())
    sys.exit(subprocess.run([sys.executable, "-"], input=script, encoding="utf-8",
                            env=dict(os.environ, **env)).returncode)
else:
    if args[:1] and args[0] in ("restart", "stop", "start", "kill", "rm"):
        log(" ".join(args))
    sys.exit(1)
"""


class DispatchTests(unittest.TestCase):
    """The real bin/aetulla, offline, delivering the really shipped filter."""

    compose = BackupTests.compose
    sql = BackupTests.sql
    env = BackupTests.env

    UP = ("up",)
    UPDATES = (("update", "--channel", "locked"), ("update", "--channel", "latest"))

    def setUp(self):
        BackupTests.setUp(self)
        shutil.copy(PROJECT_ROOT / "bin" / "aetulla", self.repo / "bin" / "aetulla")
        source = PROJECT_ROOT / "openwebui" / "functions" / "mem0_memory.py"
        shutil.copy(source, self.repo / "openwebui" / "functions" / "mem0_memory.py")
        self.shipped = source.read_text(encoding="utf-8")
        for name, body in (("docker", f"#!{sys.executable}\n{DISPATCH_DOCKER}"), ("curl", "#!/bin/sh\nexit 7\n")):
            path = self.dir / "path" / name
            path.write_text(body, encoding="utf-8")
            path.chmod(0o755)
        self.sql("DROP TABLE function")
        self.sql("CREATE TABLE function (id TEXT PRIMARY KEY, user_id TEXT, name TEXT, type TEXT, "
                 "content TEXT, meta TEXT, valves TEXT, is_active INTEGER, is_global INTEGER, "
                 "updated_at INTEGER, created_at INTEGER)")
        for ident in ("mem0_memory", "other"):
            self.sql("INSERT INTO function VALUES (?, 'system', 'Name', 'filter', 'x', '{\"m\": 1}', "
                     "'{\"user_id\": \"someone\"}', 1, 1, 10, 5)", (ident,))
        self.sql("CREATE TABLE config (key TEXT PRIMARY KEY, value TEXT)")
        self.sql("INSERT INTO config VALUES ('unrelated', 'kept')")

    def reset(self, content, active=1, running=True):
        shutil.rmtree(self.dir / "backups", ignore_errors=True)
        (self.dir / "running").write_text("true" if running else "false", encoding="utf-8")
        self.sql("UPDATE function SET content=?, is_active=?, updated_at=10 WHERE id='mem0_memory'",
                 (content, active))

    def rows(self):
        return (self.sql("SELECT * FROM function ORDER BY id"), self.sql("SELECT * FROM config"))

    def backups(self):
        return sorted((self.dir / "backups").glob("manual-*-webui"))

    def aetulla(self, *args):
        log = self.dir / "calls.log"
        log.write_text("", encoding="utf-8")
        blocked = "http://127.0.0.1:9"    # for anything that does not go through the fake curl
        env = self.env(AETULLA_HOME=str(self.dir / "state"), AETULLA_BACKUP_DIR=str(self.dir / "backups"),
                       http_proxy=blocked, https_proxy=blocked)
        done = subprocess.run(["bash", str(self.repo / "bin" / "aetulla"), *args], env=env,
                              capture_output=True, encoding="utf-8", timeout=120)
        out = done.stdout + done.stderr
        self.assertEqual(done.returncode, 0, out)
        return out, log.read_text(encoding="utf-8").splitlines()

    def assert_no_restart(self, command, calls, out):
        for call in calls:
            self.assertNotIn("--force-recreate", call, out)
            self.assertNotIn(call.split()[0], ("restart", "stop", "start", "kill", "rm"), out)
        if command != self.UP:
            self.assertFalse([c for c in calls if c.startswith("compose")], out)

    def deliver_twice(self, command, installed, active, running):
        self.reset(installed, active, running)
        before = self.rows()
        out, calls = self.aetulla(*command)
        self.assertEqual(calls.count("write"), 1, out)
        self.assertIn("BACKUP OK", out)
        self.assert_no_restart(command, calls, out)
        after = self.rows()
        row, old = after[0][0], before[0][0]
        self.assertEqual(row[4], self.shipped, out)
        self.assertGreater(row[9], 10)
        self.assertEqual(row[:4] + row[5:9] + row[10:], old[:4] + old[5:9] + old[10:])
        self.assertEqual((after[0][1:], after[1]), (before[0][1:], before[1]))

        backups = self.backups()
        self.assertEqual(len(backups), 1, out)
        self.assertFalse((backups[0] / "FAILED").exists(), out)
        con = sqlite3.connect(str(backups[0] / "webui.db"))
        try:
            saved = con.execute("select content from function where id='mem0_memory'").fetchone()[0]
        finally:
            con.close()
        self.assertEqual(saved, installed)

        out, calls = self.aetulla(*command)
        self.assertNotIn("write", calls, out)
        self.assert_no_restart(command, calls, out)
        self.assertEqual(self.rows(), after, out)
        self.assertEqual(self.backups(), backups, out)

    def test_up_on_an_empty_volume(self):
        db = self.dir / "webui.db"
        db.unlink()
        for running in ("false", "true"):
            (self.dir / "running").write_text(running, encoding="utf-8")
            out, calls = self.aetulla(*self.UP)      # also asserts exit code 0
            self.assertIn("nothing to sync", out)
            self.assertNotIn("write", calls, out)
            self.assertFalse(db.exists(), out)
            self.assertEqual(self.backups(), [], out)

    def test_up_and_offline_updates_deliver_once(self):
        for command in (self.UP, *self.UPDATES):
            for installed, active in ((self.mid, 1), (self.old, 0)):
                with self.subTest(command=command, active=active):
                    self.deliver_twice(command, installed, active, True)

    def test_stopped_offline_update_says_deferred(self):
        for command in self.UPDATES:
            with self.subTest(command=command):
                self.reset(self.mid, running=False)
                before = self.rows()
                out, calls = self.aetulla(*command)
                self.assertIn("deferred until 'bin/aetulla up'", out)
                self.assertEqual(calls, [], out)
                self.assertEqual(self.rows(), before, out)

    def test_offline_update_does_not_deny_the_filter_change(self):
        for command in self.UPDATES:
            with self.subTest(command=command):
                self.reset(self.mid)
                out, _ = self.aetulla(*command)
                self.assertIn("Mem0 filter updated", out)
                self.assertIn("No service versions were changed.", out)
                self.assertNotIn("Nothing was changed", out)
                self.assertNotIn("deferred", out)

    def test_stopped_startup_delivers_once(self):
        for installed, active in ((self.mid, 0), (self.old, 1)):
            with self.subTest(active=active):
                self.deliver_twice(self.UP, installed, active, False)

    def test_edited_filter_is_kept_with_a_warning(self):
        for command in (self.UP, *self.UPDATES):
            with self.subTest(command=command):
                self.reset(self.mid + "\n# mine, keeps _qdrant_headers")
                before = self.rows()
                out, calls = self.aetulla(*command)
                self.assertIn("left as it is", out)
                self.assertNotIn("write", calls, out)
                self.assertEqual(self.rows(), before, out)
                self.assertEqual(self.backups(), [], out)

    def test_dry_run_and_targeted_recreate_change_nothing(self):
        dry = tuple(command + ("--dry-run",) for command in self.UPDATES)
        for command in (*dry, ("up", "--recreate", "open-webui")):
            with self.subTest(command=command):
                self.reset(self.mid)
                before = self.rows()
                out, calls = self.aetulla(*command)
                expected = ["compose up -d --force-recreate --no-deps open-webui"] if command[0] == "up" else []
                self.assertEqual(calls, expected, out)
                self.assertEqual(self.rows(), before, out)
                self.assertEqual(self.backups(), [], out)


if __name__ == "__main__":
    unittest.main()
