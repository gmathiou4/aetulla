#!/usr/bin/env python3
"""Automatic test on a throwaway install: bin/install-check.py REF [--project NAME] [--port-base N].

After an interrupted or failed cleanup: bin/install-check.py --remove-leftovers [--project NAME].
Never opens ROOT/.env or the .env of any other install.
"""
import argparse
import fcntl
import json
import os
import re
import secrets
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from dataclasses import dataclass
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

PROJECT_PATTERN = r"[a-z0-9][a-z0-9_-]*"
FOLDER_PATTERN = r"[A-Za-z0-9_./+@][A-Za-z0-9._/+@-]*"
PORT_BASE_MIN = 1024
# A model.lock modified this recently belongs to a running voice/code job.
LOCK_FRESH_S = 180
SETUP_TIMEOUT_S = 2 * 60 * 60
COMMAND_TIMEOUT_S = 20 * 60
# How long setup.sh may take to end after TERM, before KILL.
TERM_WAIT_S = 30
STOP_SIGNALS = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)
PROJECT_LABEL = "com.docker.compose.project"
# Setup never starts the voice services, so setup.sh of REF need not know their ports;
# the compose check still holds them to ours.
VOICE_PORT_KEYS = ("STT_PORT", "TTS_PORT")
# In this order the ports are base+0 .. base+7.
PORT_KEYS = ("OPEN_WEBUI_PORT", "N8N_PORT", "MEM0_PORT", "QDRANT_HTTP_PORT",
             "QDRANT_GRPC_PORT", "LITELLM_PORT") + VOICE_PORT_KEYS
PORT_BASE_MAX = 65536 - len(PORT_KEYS)
CHECK_NAMES = ("setup", "status", "sign-in", "memory", "second setup", "credentials")
# mem0 and Open WebUI may have to load a model before they answer.
SLOW_REQUEST_S = 120
FILTER_PATH = "/api/v1/functions/id/mem0_memory"
FILTER_MARK = "# changed by install-check"
NOT_RUN = "not run: setup did not finish"
# The same characters setup.sh accepts for an API key and for a collection name.
KEY_PATTERN = r"[A-Za-z0-9._~-]{1,255}"
COLLECTION_PATTERN = r"[A-Za-z0-9][A-Za-z0-9._-]*"
MODEL_PATTERN = r"[A-Za-z0-9][A-Za-z0-9._:/-]*"
REPORT_NOTES = ("note: the model download is not covered by this test",
                "note: the Docker build cache stays")


@dataclass
class Names:
    """Everything the throwaway install is allowed to call its own."""
    project: str
    prefix: str
    folder: str
    checkout: str
    aetulla_home: str
    lock_dir: str
    backup_dir: str
    ports: dict


def make_names(project: str, port_base: int, home: str) -> Names:
    folder = os.path.join(home, "." + project)
    state = os.path.join(folder, "state")
    return Names(
        project=project,
        prefix=project + "-",
        folder=folder,
        checkout=os.path.join(folder, project),
        aetulla_home=state,
        lock_dir=os.path.join(state, "locks"),
        backup_dir=os.path.join(folder, "backups"),
        ports={key: port_base + offset for offset, key in enumerate(PORT_KEYS)},
    )


# Environment variables to pass when building a clean env.
_ALLOWED_ENV_VARS = (
    "PATH", "HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "TERM",
    "XDG_RUNTIME_DIR", "DOCKER_HOST", "DOCKER_CONTEXT", "DOCKER_CONFIG",
    "DOCKER_TLS_VERIFY", "DOCKER_CERT_PATH", "OLLAMA_HOST", "OLLAMA_PORT"
)


def build_clean_env(extra: dict, project_prefix: str) -> dict:
    """Build env from empty dict for child processes.

    Copy only the allowed vars when set, then add COMPOSE_PROJECT_NAME,
    AETULLA_CTR_PREFIX, our ports, and the three AETULLA dirs. Do not change HOME.
    """
    env = {}
    # Copy allowed vars if they are set in os.environ.
    for key in _ALLOWED_ENV_VARS:
        val = os.environ.get(key)
        if val is not None:
            env[key] = val
    # Add project-specific overrides (without changing HOME).
    env["COMPOSE_PROJECT_NAME"] = extra.get("COMPOSE_PROJECT_NAME", "")
    env["AETULLA_CTR_PREFIX"] = project_prefix
    # Our ports.
    for key in PORT_KEYS:
        env[key] = str(extra["ports"][key])
    # Three AETULLA directories.
    env["AETULLA_HOME"] = extra.get("aetulla_home", "")
    env["AETULLA_LOCK_DIR"] = extra.get("lock_dir", "")
    env["AETULLA_BACKUP_DIR"] = extra.get("backup_dir", "")
    return env


def install_env(names: Names) -> dict:
    """The clean env of every child process that works for this throwaway install."""
    extra = {"COMPOSE_PROJECT_NAME": names.project, "ports": names.ports,
             "aetulla_home": names.aetulla_home, "lock_dir": names.lock_dir,
             "backup_dir": names.backup_dir}
    return build_clean_env(extra, names.prefix)


def docker_lines(env: dict, reasons: list, *args: str) -> list:
    """Output lines of a read-only docker call; a failure becomes a reason, not "nothing found"."""
    proc = subprocess.run(["docker", *args], env=env, capture_output=True, text=True, timeout=30)
    if proc.returncode != 0:
        reasons.append("docker %s failed (exit %d): %s"
                       % (" ".join(args[:2]), proc.returncode, proc.stderr.strip()))
        return []
    return proc.stdout.splitlines()


def port_in_use(port: int) -> str:
    """Why 127.0.0.1:port can't be used, or "" if it is free."""
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as client:
        client.settimeout(2)
        # A listener on 0.0.0.0 does not make the bind below fail on every system.
        if client.connect_ex(("127.0.0.1", port)) == 0:
            return "something answers on 127.0.0.1"
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as server:
        # Without it a port that was closed a moment ago would count as in use.
        server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            server.bind(("127.0.0.1", port))
        except OSError as error:
            return "it cannot be bound on 127.0.0.1: %s" % error.strerror
    return ""


def publishes(container: dict, port: int) -> bool:
    """Whether the container, running or not, is set to publish this host port."""
    bindings = container["HostConfig"].get("PortBindings") or {}
    for entries in bindings.values():
        for entry in entries or []:
            # HostPort is a string: empty, one port, or a range such as "8000-8005".
            low, _, high = (entry.get("HostPort") or "").partition("-")
            if low and int(low) <= port <= int(high or low):
                return True
    return False


def docker_names_in_use(names: Names, env: dict) -> list:
    """One reason for each use of our names or ports by a container, volume, network or image."""
    reasons = []
    ids = docker_lines(env, reasons, "ps", "-aq")
    if ids:
        inspected = docker_lines(env, reasons, "inspect", *ids)
        for container in json.loads("\n".join(inspected) or "[]"):
            name = container["Name"].lstrip("/")
            labels = container["Config"].get("Labels") or {}
            if (name.startswith(names.prefix)
                    or labels.get("com.docker.compose.project") == names.project):
                reasons.append("container already exists: %r" % name)
            for port in names.ports.values():
                if publishes(container, port):
                    reasons.append("port %d is published by container %r" % (port, name))
    for kind, template, start in (("volume", "{{.Name}}", names.project + "_"),
                                  ("network", "{{.Name}}", names.project + "_"),
                                  ("image", "{{.Repository}}:{{.Tag}}", names.prefix)):
        for name in docker_lines(env, reasons, kind, "ls", "--format", template):
            if name.startswith(start):
                reasons.append("%s already exists: %r" % (kind, name))
    return reasons


def env_models(text: str) -> dict:
    """The two model settings of an .env.example."""
    settings = dict(line.split("=", 1) for line in text.splitlines()
                    if "=" in line and not line.startswith("#"))
    return {key: settings.get(key, "").strip() for key in ("LLM_MODEL", "EMBED_MODEL")}


def tagged(model: str) -> str:
    """The name as Ollama lists it. A ':' before the last '/' is a registry port, not a tag."""
    return model if ":" in model.rsplit("/", 1)[-1] else model + ":latest"


def model_reasons(sha: str, env: dict) -> list:
    """One reason for each model of the commit that Ollama does not have. Never pulls."""
    show = subprocess.run(["git", "-C", str(ROOT), "show", sha + ":.env.example"], env=env,
                          capture_output=True, encoding="utf-8", timeout=30)
    if show.returncode != 0:
        return ["cannot read .env.example of REF (git show: %s)" % show.stderr.strip()]
    try:
        listing = subprocess.run(["ollama", "list"], env=env, capture_output=True,
                                 encoding="utf-8", timeout=30)
    except subprocess.TimeoutExpired:
        return ["ollama list did not answer within 30 s (is Ollama running?)"]
    if listing.returncode != 0:
        return ["ollama list failed (exit %d): %s" % (listing.returncode, listing.stderr.strip())]
    # The first line is the header.
    listed = {line.split()[0] for line in listing.stdout.splitlines()[1:] if line.strip()}
    reasons = []
    for key, model in env_models(show.stdout).items():
        if not model:
            reasons.append("%s is not set in .env.example of REF" % key)
            continue
        if model not in listed and tagged(model) not in listed:
            reasons.append("%s is missing in Ollama: %r (run: ollama pull %s)" % (key, model, model))
    return reasons


def lock_reasons() -> list:
    """A reason if the caller's model lock is held right now."""
    folder = (os.environ.get("AETULLA_LOCK_DIR")
              or os.path.join(os.environ.get("HOME", ""), ".aetulla", "locks"))
    lock = os.path.join(folder, "model.lock")
    try:
        modified = os.stat(lock).st_mtime
    except FileNotFoundError:
        return []
    except OSError as error:
        return ["cannot check the model lock %r: %s" % (lock, error.strerror)]
    if time.time() - modified < LOCK_FRESH_S:
        return ["the model lock is held: %r was modified less than %d s ago (try again when the "
                "voice/code job has ended)" % (lock, LOCK_FRESH_S)]
    return []


def refusals(names: Names, ref: str, port_base: int) -> tuple:
    """All reasons not to start, so the user can fix them in one go.

    Returns (reasons, commit SHA of ref, or "" if it was not resolved).
    """
    reasons = []
    sha = ""
    if not re.fullmatch(PROJECT_PATTERN, names.project):
        reasons.append("project name not valid: %r (lower case letters, digits, '_' and '-'; "
                       "it starts with a letter or digit)" % names.project)
    if not PORT_BASE_MIN <= port_base <= PORT_BASE_MAX:
        reasons.append("port base not valid: %d (allowed %d..%d)"
                       % (port_base, PORT_BASE_MIN, PORT_BASE_MAX))
    else:
        for port in names.ports.values():
            why = port_in_use(port)
            if why:
                reasons.append("port %d is in use: %s" % (port, why))
    # An empty or relative HOME would put the folder below the current directory.
    if not os.path.isabs(names.folder) or not re.fullmatch(FOLDER_PATTERN, names.folder):
        reasons.append("folder not valid: %r (it comes from HOME; an absolute path with letters, "
                       "digits and . _ / + @ - only)" % names.folder)
    # lexists: a dangling link is in the way too.
    if os.path.lexists(names.folder):
        reason = "folder already exists: %r" % names.folder
        if os.path.lexists(os.path.join(names.folder, "created-by-install-check")):
            reason += " (left over from an earlier run: use --remove-leftovers)"
        reasons.append(reason)
    clean_env = install_env(names)
    # A leading '-' would be read as an option by git.
    if ref.startswith("-"):
        reasons.append("REF not valid: %r (it must not start with '-')" % ref)
    elif shutil.which("git") is not None:
        proc = subprocess.run(["git", "-C", str(ROOT), "rev-parse", "--verify", ref + "^{commit}"],
                              env=clean_env, capture_output=True, text=True, timeout=30)
        if proc.returncode == 0:
            sha = proc.stdout.strip()
        else:
            reasons.append("REF not found: %r (git rev-parse: %s)" % (ref, proc.stderr.strip()))
    # Check that git, docker, ollama are on PATH.
    for tool in ("git", "docker", "ollama"):
        found = shutil.which(tool)
        if found is None:
            reasons.append("%s not found on PATH" % tool)
    # If docker exists, check docker info works with clean env.
    if shutil.which("docker") is not None:
        proc = subprocess.run(["docker", "info"], env=clean_env, capture_output=True,
                              text=True, timeout=30)
        if proc.returncode != 0:
            reasons.append("docker info failed (exit %d)" % proc.returncode)
        else:
            reasons += docker_names_in_use(names, clean_env)
    # A missing ollama is already a reason above.
    if sha and shutil.which("ollama") is not None:
        reasons += model_reasons(sha, clean_env)
    reasons += lock_reasons()
    return reasons, sha


def run_child(args: list, env: dict, lock_fd: int, timeout: int,
              cwd: str = None, own_session: bool = False) -> subprocess.CompletedProcess:
    """A child of the run. It inherits the lock, so the lock is held as long as any child lives."""
    return subprocess.run(args, env=env, cwd=cwd, pass_fds=(lock_fd,), capture_output=True,
                          encoding="utf-8", timeout=timeout, start_new_session=own_session)


def make_checkout(names: Names, sha: str, env: dict, lock_fd: int) -> list:
    """Clone ROOT into the throwaway folder at exactly this commit; a reason if git fails."""
    for args, cwd in ((["git", "clone", "-q", "--no-checkout", str(ROOT), names.checkout], None),
                      (["git", "checkout", "-q", "--detach", sha], names.checkout)):
        proc = run_child(args, env, lock_fd, 300, cwd)
        if proc.returncode != 0:
            return ["git %s failed (exit %d): %s" % (args[1], proc.returncode, proc.stderr.strip())]
    return []


def config_reasons(names: Names, config: dict) -> list:
    """One reason for each thing in the compose config that could reach outside the throwaway install."""
    reasons = []
    if config.get("name") != names.project:
        reasons.append("compose project name is %r, not %r" % (config.get("name"), names.project))
    own_ports = {str(port) for port in names.ports.values()}
    own_folder = os.path.realpath(names.folder)
    for service, spec in (config.get("services") or {}).items():
        container = spec.get("container_name")
        if container is not None and not container.startswith(names.prefix):
            reasons.append("service %s: container_name %r does not start with %r"
                           % (service, container, names.prefix))
        image = spec.get("image")
        if "build" in spec and image and not image.startswith(names.prefix):
            reasons.append("service %s: built image %r does not start with %r"
                           % (service, image, names.prefix))
        for port in spec.get("ports") or []:
            if str(port.get("published")) not in own_ports or port.get("host_ip") != "127.0.0.1":
                reasons.append("service %s: port %r on host_ip %r is not one of our eight on 127.0.0.1"
                               % (service, port.get("published"), port.get("host_ip")))
        for volume in spec.get("volumes") or []:
            if volume.get("type") != "bind":
                continue
            source = os.path.realpath(volume.get("source", ""))
            if os.path.commonpath([own_folder, source]) != own_folder:
                reasons.append("service %s: bind source %r is outside %r"
                               % (service, volume.get("source"), names.folder))
    for kind in ("volumes", "networks"):
        for key, spec in (config.get(kind) or {}).items():
            name = (spec or {}).get("name", "")
            if not name.startswith(names.project + "_"):
                reasons.append("%s %s: name %r does not start with %r"
                               % (kind[:-1], key, name, names.project + "_"))
    return reasons


def checkout_reasons(names: Names, env: dict) -> list:
    """A commit that does not know our variables would ignore them and use the live defaults."""
    checkout = Path(names.checkout)
    setup = (checkout / "setup.sh").read_text(encoding="utf-8")
    reasons = ["%s does not appear in setup.sh of REF" % key for key in env
               if key not in _ALLOWED_ENV_VARS + VOICE_PORT_KEYS
               and key != "AETULLA_HOME" and key not in setup]
    if "AETULLA_HOME" not in (checkout / "lib" / "owui.py").read_text(encoding="utf-8"):
        reasons.append("AETULLA_HOME does not appear in lib/owui.py of REF")
    return reasons


def write_new_images(names: Names, config: dict, env: dict, lock_fd: int) -> None:
    """List the service images that are not here yet, so they are known to come from this run."""
    # Compose names a built image without "image:" <project>-<service>.
    images = sorted({spec.get("image") or names.prefix + service
                     for service, spec in (config.get("services") or {}).items()
                     if spec.get("image") or "build" in spec})
    new = []
    for image in images:
        proc = run_child(["docker", "image", "inspect", image], env, lock_fd, 30)
        if proc.returncode == 0:
            continue
        # Only "missing" means new: after any other failure the user's image could be removed.
        if "no such image" not in proc.stderr.lower():
            raise OSError("docker image inspect failed: " + proc.stderr.strip())
        new.append(image)
    Path(names.folder, "new-images").write_text("".join(image + "\n" for image in new),
                                                encoding="utf-8")


def isolation_reasons(names: Names, sha: str, env: dict, lock_fd: int) -> list:
    """Why the commit must not be run; nothing from the checkout is executed here."""
    reasons = make_checkout(names, sha, env, lock_fd)
    if reasons:
        return reasons
    # All profiles: a service that is off by default must be isolated too.
    proc = run_child(["docker", "compose", "--profile", "*", "config", "--format", "json"],
                     env, lock_fd, 60, names.checkout)
    if proc.returncode != 0:
        return ["docker compose config failed (exit %d): %s" % (proc.returncode, proc.stderr.strip())]
    config = json.loads(proc.stdout)
    reasons = config_reasons(names, config) + checkout_reasons(names, env)
    if not reasons:
        write_new_images(names, config, env, lock_fd)
    return reasons


def say(text: str, stream=None) -> None:
    """Print a line; a closed terminal must not stop the cleanup."""
    stream = stream or sys.stdout
    try:
        print("install-check: " + text, file=stream, flush=True)
    except OSError:
        # Point the stream at devnull, or Python fails again when it flushes it at exit.
        try:
            with open(os.devnull, "w", encoding="utf-8") as null:
                os.dup2(null.fileno(), stream.fileno())
        except OSError:
            pass  # nowhere left to report it


class Interrupted(BaseException):
    """A stop signal. Not an Exception, so no error handler swallows it."""


def ignore_signals() -> None:
    for signum in STOP_SIGNALS:
        signal.signal(signum, signal.SIG_IGN)


def interrupt(_signum: int, _frame: object) -> None:
    # Only the first signal raises: a second one must not stop the cleanup.
    ignore_signals()
    raise Interrupted()


def signal_group(pgid: int, signum: int) -> bool:
    """Signal a process group; False when the group is gone."""
    try:
        os.killpg(pgid, signum)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True  # macOS answers this for a group that only has zombies left
    return True


def stop_group(child: subprocess.Popen) -> None:
    """TERM the child's process group, and KILL it if it is still there after TERM_WAIT_S."""
    signal_group(child.pid, signal.SIGTERM)
    deadline = time.monotonic() + TERM_WAIT_S
    while time.monotonic() < deadline:
        child.poll()  # reaps the child, else its zombie keeps the group alive
        if not signal_group(child.pid, 0):
            return
        time.sleep(0.1)
    signal_group(child.pid, signal.SIGKILL)
    child.wait(timeout=30)


def run_setup(names: Names, env: dict, lock_fd: int, log: Path) -> list:
    """Run setup.sh of the checkout, without a terminal and in its own process group."""
    with open(log, "wb") as output:
        child = subprocess.Popen(["/bin/bash", "setup.sh"], cwd=names.checkout, env=env,
                                 stdin=subprocess.DEVNULL, stdout=output, stderr=subprocess.STDOUT,
                                 start_new_session=True, pass_fds=(lock_fd,))
        try:
            code = child.wait(timeout=SETUP_TIMEOUT_S)
        except (Interrupted, subprocess.TimeoutExpired):
            ignore_signals()
            stop_group(child)
            raise
    if code != 0:
        return ["setup.sh failed (exit %d), see %s" % (code, log)]
    return []


def command_result(args: list, env: dict, lock_fd: int) -> subprocess.CompletedProcess:
    """A cleanup command; one that hangs or cannot start is a failed one, so cleanup goes on."""
    try:
        # Its own session: a Ctrl+C at the terminal must not cancel a removal.
        return run_child(args, env, lock_fd, COMMAND_TIMEOUT_S, own_session=True)
    except (OSError, subprocess.TimeoutExpired) as error:
        return subprocess.CompletedProcess(args, 1, "", str(error))


def labelled(names: Names, env: dict, lock_fd: int, problems: list) -> dict:
    """The containers, volumes and networks of the throwaway project."""
    label = "label=%s=%s" % (PROJECT_LABEL, names.project)

    def lines(*args: str) -> list:
        proc = command_result(["docker", *args], env, lock_fd)
        if proc.returncode != 0:
            problems.append("docker %s failed: %s" % (" ".join(args[:2]), proc.stderr.strip()))
            return []
        return proc.stdout.split()

    volumes = lines("volume", "ls", "-q", "--filter", label)
    containers = lines("ps", "-aq", "--filter", label)
    for volume in volumes:
        containers += lines("ps", "-aq", "--filter", "volume=" + volume)
    return {"container": sorted(set(containers)), "volume": volumes,
            "network": lines("network", "ls", "-q", "--filter", label)}


def delete_folder(names: Names) -> bool:
    try:
        shutil.rmtree(names.folder)
    except OSError as error:
        say("could not delete %r, delete it by hand: %s" % (names.folder, error), sys.stderr)
        return False
    return True


def remove_install(names: Names, env: dict, lock_fd: int, models: list, notes: list) -> bool:
    """Remove what the throwaway install made. The folder stays if anything is left."""
    problems = []
    found = labelled(names, env, lock_fd, problems)
    # Containers first: they hold the volumes and networks.
    for kind, command in (("container", ("rm", "-f", "-v")), ("volume", ("volume", "rm")),
                          ("network", ("network", "rm"))):
        for item in found[kind]:
            proc = command_result(["docker", *command, item], env, lock_fd)
            if proc.returncode != 0:
                say("could not remove %s %s: %s" % (kind, item, proc.stderr.strip()), sys.stderr)
    unreadable = []
    images = []
    try:
        images = Path(names.folder, "new-images").read_text(encoding="utf-8").split()
    except FileNotFoundError:
        pass  # the run stopped before any image could be pulled
    except OSError as error:
        unreadable.append("cannot read the list of new images: %s" % error)
    for image in images:
        proc = command_result(["docker", "image", "rm", image], env, lock_fd)
        if proc.returncode != 0 and "no such image" not in proc.stderr.lower():
            problem = "image %s was not removed: %s" % (image, proc.stderr.strip())
            if image.startswith(names.prefix):
                unreadable.append(problem)  # ours alone, and the next run would refuse it
            else:
                notes.append(problem)
                say("note: " + problem, sys.stderr)
    for model in models:
        proc = command_result(["ollama", "stop", model], env, lock_fd)
        if proc.returncode != 0:
            notes.append("ollama stop %s failed: %s" % (model, proc.stderr.strip()))
            say("note: " + notes[-1], sys.stderr)
    # Only this second look decides: what matters is what is left, not which command failed.
    problems = unreadable
    for kind, items in labelled(names, env, lock_fd, problems).items():
        problems += ["%s still exists: %s" % (kind, item) for item in items]
    if problems:
        for problem in problems:
            say(problem, sys.stderr)
        say("kept %r; fix the cause, then run: bin/install-check.py --remove-leftovers --project %s"
            % (names.folder, names.project), sys.stderr)
        return False
    return delete_folder(names)


def other_containers(names: Names, env: dict, reasons: list) -> dict:
    """ID -> (name, start time) of every container that is not of the throwaway project."""
    ids = docker_lines(env, reasons, "ps", "-aq")
    inspected = docker_lines(env, reasons, "inspect", *ids) if ids else []
    record = {}
    for container in json.loads("\n".join(inspected) or "[]"):
        if (container["Config"].get("Labels") or {}).get(PROJECT_LABEL) != names.project:
            record[container["Id"]] = (container["Name"].lstrip("/"),
                                       (container.get("State") or {}).get("StartedAt"))
    return record


def loaded_models(env: dict, reasons: list) -> set:
    """The models Ollama holds in memory right now."""
    proc = subprocess.run(["ollama", "ps"], env=env, capture_output=True, encoding="utf-8",
                          timeout=30)
    if proc.returncode != 0:
        reasons.append("ollama ps failed (exit %d): %s" % (proc.returncode, proc.stderr.strip()))
        return set()
    # The first line is the header.
    return {line.split()[0] for line in proc.stdout.splitlines()[1:] if line.strip()}


def other_changes(names: Names, env: dict, before: dict) -> list:
    """One reason for each other container that is new, gone or restarted."""
    reasons = []
    try:
        after = other_containers(names, env, reasons)
    except (OSError, ValueError, subprocess.TimeoutExpired) as error:
        reasons.append(str(error))
    if reasons:
        return ["cannot compare the other containers: " + reason for reason in reasons]
    return ["another container changed during the run: ID %s, before %r, after %r"
            % (key, before.get(key), after.get(key))
            for key in sorted(set(before) | set(after)) if before.get(key) != after.get(key)]


class NoRedirect(urllib.request.HTTPRedirectHandler):
    """A redirect could lead away from 127.0.0.1, and would take the api-key header along."""

    def redirect_request(self, *args: object) -> None:
        return None


def http_json(port: int, method: str, path: str, body: dict = None,
              headers: dict = None, timeout: int = 30) -> tuple:
    """(status, JSON answer or None) of one request to 127.0.0.1, never through a proxy."""
    request = urllib.request.Request(
        "http://127.0.0.1:%d%s" % (port, path), method=method,
        data=None if body is None else json.dumps(body).encode("utf-8"),
        headers={"Content-Type": "application/json", **(headers or {})})
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())
    try:
        with opener.open(request, timeout=timeout) as response:
            status, raw = response.status, response.read()
    except urllib.error.HTTPError as error:
        with error:
            status, raw = error.code, error.read()
    try:
        return status, json.loads(raw)
    except ValueError:
        return status, None  # Qdrant refuses a key in plain text


def check_setup(failure: list, log: Path) -> tuple:
    if failure:
        return False, failure[0]
    # Exit 0 alone also happens when sign-in is not set up.
    if "Setup complete" not in log.read_text(encoding="utf-8", errors="replace"):
        return False, "setup.sh exited 0, but the log has no 'Setup complete'"
    return True, "exit 0 and 'Setup complete'"


def check_status(names: Names, env: dict, lock_fd: int) -> tuple:
    proc = run_child(["/bin/bash", "bin/aetulla", "status"], env, lock_fd, COMMAND_TIMEOUT_S,
                     names.checkout)
    output = proc.stdout + proc.stderr
    if proc.returncode != 0:
        return False, "bin/aetulla status failed (exit %d)" % proc.returncode
    if "not fully running" in output:
        return False, "bin/aetulla status says 'not fully running'"
    if "chat: SKIPPED" in output:
        return True, "running, but chat was not verified"
    return True, "bin/aetulla status passed"


def owui_sign_in(names: Names, stored: list) -> tuple:
    """Sign in with the two lines of owui-admin: email and password."""
    return http_json(names.ports["OPEN_WEBUI_PORT"], "POST", "/api/v1/auths/signin",
                     {"email": stored[0], "password": stored[1]})


def checkout_env(names: Names) -> dict:
    """The settings in the .env of the checkout; the last line of a key wins, as in setup.sh."""
    settings = {}
    for line in Path(names.checkout, ".env").read_text(encoding="utf-8").splitlines():
        key, found, value = line.partition("=")
        if found:
            settings[key] = value.strip().strip("\"'")
    return settings


def check_sign_in(names: Names, log: Path) -> tuple:
    text = log.read_text(encoding="utf-8", errors="replace")
    shown = [line[len("  email "):].strip() for line in text.splitlines()
             if line.startswith("  email ")]
    if not shown:
        return False, "the setup log has no '  email ' line"
    stored = Path(names.aetulla_home, "owui-admin").read_text(encoding="utf-8").splitlines()
    if len(stored) < 2:
        return False, "owui-admin does not hold two lines"
    if shown[-1] != stored[0]:
        return False, "the email in the setup log is not the one in owui-admin"
    status, data = owui_sign_in(names, stored)
    # The answer holds a token: it never goes into a reason.
    if status != 200:
        return False, "sign-in answered HTTP %d" % status
    if not isinstance(data, dict) or data.get("role") != "admin":
        return False, "the account that signed in is not an admin"
    return True, "the account shown by setup signs in as admin"


def check_credentials(names: Names, env: dict, lock_fd: int) -> tuple:
    proc = run_child(["/bin/bash", "bin/aetulla", "credentials"], env, lock_fd, 60,
                     names.checkout)
    if proc.returncode != 0:
        return False, "bin/aetulla credentials failed (exit %d)" % proc.returncode
    words = proc.stdout.split()
    if len(words) != 1 or not re.fullmatch(KEY_PATTERN, words[0]):
        return False, "bin/aetulla credentials did not print exactly one key"
    collection = checkout_env(names).get("QDRANT_COLLECTION", "")
    if not re.fullmatch(COLLECTION_PATTERN, collection):
        return False, "no usable QDRANT_COLLECTION in the .env of the checkout"
    path = "/collections/" + collection
    key = {"api-key": words[0]}
    vectors = {"vectors": {"size": 4, "distance": "Cosine"}}
    for what, method, target, headers, body, wanted in (
            ("read without a key", "GET", path, None, None, (401,)),
            ("read with the key", "GET", path, key, None, (200,)),
            ("write with the key", "PUT", "/collections/install_check_write", key, vectors,
             (401, 403))):
        status = http_json(names.ports["QDRANT_HTTP_PORT"], method, target, body, headers)[0]
        if status not in wanted:
            return False, "%s: Qdrant answered HTTP %d, expected %s" % (
                what, status, " or ".join(str(code) for code in wanted))
    return True, "the key reads the collection and cannot write"


def written_id(data: object) -> str:
    """The id of the memory in mem0's answer to a write, or "" if it added none."""
    if not isinstance(data, dict) or "error" in data:
        return ""
    if not data.get("id"):
        results = data.get("results")
        first = results[0] if isinstance(results, list) and results else None
        data = first if isinstance(first, dict) else {}
    found = data.get("id")
    return found if isinstance(found, str) else ""


def write_memory(names: Names, user: str) -> tuple:
    """(id of a new memory, "") or ("", why the second try gave none either)."""
    why = ""
    for _ in range(2):
        # New text each time: mem0 adds nothing for a fact it already has.
        text = "I keep my spare key in a box that is named Box%s." % secrets.token_hex(4)
        try:
            status, data = http_json(names.ports["MEM0_PORT"], "POST", "/api/v1/memories/",
                                     {"user_id": user, "text": text, "infer": True},
                                     timeout=SLOW_REQUEST_S)
        except OSError as error:
            why = type(error).__name__
            continue
        ident = written_id(data) if status == 200 else ""
        if ident:
            return ident, ""
        why = "HTTP %d, no memory id" % status
    return "", why


def check_memory(names: Names, env: dict) -> tuple:
    settings = checkout_env(names)
    for key, pattern in (("MEM0_USER_ID", COLLECTION_PATTERN),
                         ("QDRANT_COLLECTION", COLLECTION_PATTERN),
                         ("EMBED_MODEL", MODEL_PATTERN),
                         ("QDRANT_READ_ONLY_API_KEY", KEY_PATTERN)):
        if not re.fullmatch(pattern, settings.get(key, "")):
            return False, "no usable %s in the .env of the checkout" % key
    ollama_port = env.get("OLLAMA_PORT") or "11434"
    if not ollama_port.isdigit():
        return False, "OLLAMA_PORT is not a number"
    ident, why = write_memory(names, settings["MEM0_USER_ID"])
    if not ident:
        return False, "mem0 stored nothing in two writes: %s" % why
    status, data = http_json(int(ollama_port), "POST", "/api/embed",
                             {"model": settings["EMBED_MODEL"], "input": "Where is my spare key?"},
                             timeout=SLOW_REQUEST_S)
    vectors = data.get("embeddings") if isinstance(data, dict) else None
    if status != 200 or not isinstance(vectors, list) or not vectors:
        return False, "Ollama /api/embed gave no vector (HTTP %d)" % status
    status, data = http_json(
        names.ports["QDRANT_HTTP_PORT"], "POST",
        "/collections/%s/points/search" % settings["QDRANT_COLLECTION"],
        {"vector": vectors[0], "limit": 5}, {"api-key": settings["QDRANT_READ_ONLY_API_KEY"]})
    points = data.get("result") if isinstance(data, dict) else None
    if status != 200 or not isinstance(points, list):
        return False, "the Qdrant search failed (HTTP %d)" % status
    if ident not in [str(point.get("id")) for point in points if isinstance(point, dict)]:
        return False, "the new memory is not among the results of the search"
    return True, "a new memory was stored and found by a question"


def read_filter(names: Names, auth: dict) -> tuple:
    """(status, the Mem0 filter as Open WebUI holds it, or {} if it did not send it)."""
    status, data = http_json(names.ports["OPEN_WEBUI_PORT"], "GET", FILTER_PATH, headers=auth)
    if status != 200 or not isinstance(data, dict) or not isinstance(data.get("content"), str):
        return status, {}
    return status, data


def check_second_setup(names: Names, env: dict, lock_fd: int, log: Path) -> tuple:
    """A second setup.sh must keep what the user changed in the Mem0 filter."""
    stored = Path(names.aetulla_home, "owui-admin").read_text(encoding="utf-8").splitlines()
    if len(stored) < 2:
        return False, "owui-admin does not hold two lines"
    status, data = owui_sign_in(names, stored)
    if status != 200 or not isinstance(data, dict) or not data.get("token"):
        return False, "no token from sign-in (HTTP %d)" % status
    auth = {"Authorization": "Bearer %s" % data["token"]}
    status, first = read_filter(names, auth)
    if not first:
        return False, "cannot read the Mem0 filter (HTTP %d)" % status
    if first.get("is_active") is not True:
        return False, "the Mem0 filter is not active after the first setup"
    form = {"id": first.get("id"), "name": first.get("name"), "meta": first.get("meta"),
            "content": first["content"].rstrip("\n") + "\n" + FILTER_MARK + "\n"}
    for action, body in (("update", form), ("toggle", None)):
        status = http_json(names.ports["OPEN_WEBUI_PORT"], "POST", FILTER_PATH + "/" + action,
                           body, auth, SLOW_REQUEST_S)[0]
        if status != 200:
            return False, "%s of the Mem0 filter answered HTTP %d" % (action, status)
    status, changed = read_filter(names, auth)
    if (not changed or FILTER_MARK not in changed["content"].splitlines()
            or changed.get("is_active") is not False):
        return False, "the change of the Mem0 filter did not take effect (HTTP %d)" % status
    again = log.with_name("setup-again.log")
    handlers = {signum: signal.getsignal(signum) for signum in STOP_SIGNALS}
    try:
        failure = run_setup(names, env, lock_fd, again)
    except subprocess.TimeoutExpired:
        # run_setup ignores the signals to stop its child; the run goes on, so Ctrl+C must work.
        for signum, handler in handlers.items():
            signal.signal(signum, handler)
        return False, "the second setup.sh did not end within %d s" % SETUP_TIMEOUT_S
    passed, reason = check_setup(failure, again)
    if not passed:
        return False, "second run: " + reason
    # A recreated container may refuse the old token.
    status, data = owui_sign_in(names, stored)
    if status != 200 or not isinstance(data, dict) or not data.get("token"):
        return False, "no token from sign-in after the second setup (HTTP %d)" % status
    auth = {"Authorization": "Bearer %s" % data["token"]}
    status, after = read_filter(names, auth)
    if not after:
        return False, "cannot read the Mem0 filter after the second setup (HTTP %d)" % status
    if after["content"] != changed["content"]:
        return False, "the second setup changed the content of the Mem0 filter"
    if after.get("is_active") is not False:
        return False, "the second setup switched the Mem0 filter on again"
    return True, "exit 0, and the changed, switched off Mem0 filter was kept"


def run_checks(names: Names, env: dict, lock_fd: int, failure: list, log: Path,
               results: dict) -> None:
    """Fill results in place, so that an interrupted run still reports the finished checks."""
    checks = (lambda: check_setup(failure, log),
              lambda: check_status(names, env, lock_fd),
              lambda: check_sign_in(names, log),
              lambda: check_memory(names, env),
              lambda: check_second_setup(names, env, lock_fd, log),
              lambda: check_credentials(names, env, lock_fd))
    for name, check in zip(CHECK_NAMES, checks):
        if name != "setup" and not results["setup"][0]:
            results[name] = (False, NOT_RUN)
            continue
        try:
            results[name] = check()
        except Exception as error:  # every check gets its line; only the type, never a secret
            results[name] = (False, type(error).__name__)


def report(names: Names, ref: str, sha: str, results: dict, not_run: str, changes: list,
           clean: bool, notes: list, log: Path) -> bool:
    """Print the report and save it next to the setup log; True if every line passed."""
    rows = [(name, *results.get(name, (False, not_run))) for name in CHECK_NAMES]
    rows.append(("other containers unchanged", not changes,
                 "; ".join(changes) or "same containers and start times"))
    done = ("containers, volumes, networks and folder removed; see the notes below" if notes
            else "everything this run made was removed")
    rows.append(("cleanup", clean, done if clean else "something is left, see the messages above"))
    lines = ["REF: %s" % ref, "SHA: %s" % sha, "project: %s" % names.project]
    lines += ["%s %s: %s" % ("PASS" if passed else "FAIL", name, reason)
              for name, passed, reason in rows]
    lines += ["note: " + note for note in notes]
    lines += REPORT_NOTES
    for line in lines:
        say(line)
    if log is not None:
        saved = log.with_name("report.txt")
        try:
            saved.write_text("".join(line + "\n" for line in lines), encoding="utf-8")
            say("report saved: %s" % saved)
        except OSError as error:
            say("could not save the report %s: %s" % (saved, error), sys.stderr)
    return all(passed for _, passed, _ in rows)


def run_install(names: Names, ref: str, sha: str, before: dict, loaded: set) -> int:
    """Make the throwaway folder, install and check the commit in it, and remove everything."""
    env = install_env(names)
    lock = None
    log = None
    reasons = []
    results = {}
    changes = []
    models = []
    notes = []
    started = False
    interrupted = False
    clean = False
    # Keep this next to the big try: a stop signal in between would leave the folder behind.
    try:
        # Fails if it exists: only a folder made here is ever deleted.
        os.mkdir(names.folder, 0o700)
    except OSError as error:
        say("cannot create %r: %s" % (names.folder, error.strerror), sys.stderr)
        return 2
    try:
        lock = open(os.path.join(names.folder, "lock"), "w", encoding="utf-8")
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        Path(names.folder, "created-by-install-check").write_text(names.project + "\n",
                                                                  encoding="utf-8")
        # Outside the throwaway folder: the log and the report are kept after the run.
        log = Path(tempfile.mkdtemp(prefix="aetulla-install-check-"), "setup.log")
        reasons = isolation_reasons(names, sha, env, lock.fileno())
        if not reasons:
            say("isolation passed")
            example = Path(names.checkout, ".env.example").read_text(encoding="utf-8")
            models = [model for model in env_models(example).values()
                      if model and tagged(model) not in loaded]
            say("running setup.sh, output: %s" % log)
            started = True
            reasons = run_setup(names, env, lock.fileno(), log)
            run_checks(names, env, lock.fileno(), reasons, log, results)
        ignore_signals()
    except Interrupted:
        interrupted = True
    except (OSError, ValueError, subprocess.TimeoutExpired) as error:
        reasons = ["the run stopped: %s" % error]
    finally:
        ignore_signals()
        if started:
            clean = remove_install(names, env, lock.fileno(), models, notes)
        else:
            clean = delete_folder(names)
        changes = other_changes(names, env, before)
        if lock is not None:
            lock.close()
    for reason in reasons + changes:
        say(reason, sys.stderr)
    if reasons and "setup" not in results:
        # Setup never ran or never ended: the saved report must say why.
        results["setup"] = (False, "; ".join(reasons))
    passed = report(names, ref, sha, results, "not run: interrupted" if interrupted else NOT_RUN,
                    changes, clean, notes, log)
    if interrupted:
        say("interrupted", sys.stderr)
        return 130
    if reasons or not passed:
        return 1
    say("all checks passed, see the notes above" if notes
        else "all checks passed and everything was removed again")
    return 0


def remove_leftovers(names: Names) -> int:
    """Remove what an earlier run left behind, but only when that run has fully ended."""
    if not re.fullmatch(PROJECT_PATTERN, names.project) or not os.path.isabs(names.folder):
        say("project name or HOME not valid, nothing was removed", sys.stderr)
        return 2
    try:
        owner = Path(names.folder, "created-by-install-check").read_text(encoding="utf-8").strip()
    except OSError as error:
        say("%r was not made by install-check, nothing was removed: %s" % (names.folder, error),
            sys.stderr)
        return 2
    if owner != names.project:
        say("%r belongs to project %r, nothing was removed" % (names.folder, owner), sys.stderr)
        return 2
    try:
        with open(os.path.join(names.folder, "lock"), "a", encoding="utf-8") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            ignore_signals()
            return 0 if remove_install(names, install_env(names), lock.fileno(), [], []) else 1
    except BlockingIOError:
        say("a run or its child is still active, nothing was removed", sys.stderr)
    except OSError as error:
        say("cannot lock %r, nothing was removed: %s" % (names.folder, error), sys.stderr)
    return 2


def main() -> int:
    parser = argparse.ArgumentParser(description="Test REF on a throwaway install.")
    parser.add_argument("ref", metavar="REF", nargs="?", help="git ref to test")
    parser.add_argument("--project", default="aetulla-check", metavar="NAME",
                        help="compose project name (default: %(default)s)")
    parser.add_argument("--port-base", type=int, default=23000, metavar="N",
                        help="first of eight ports (default: %(default)s)")
    parser.add_argument("--remove-leftovers", action="store_true",
                        help="remove what an earlier run left behind (no REF needed)")
    args = parser.parse_args()

    names = make_names(args.project, args.port_base, os.environ.get("HOME", ""))
    if args.remove_leftovers:
        return remove_leftovers(names)
    if args.ref is None:
        parser.error("REF is required")
    # sha: the exact commit under test, so a moving REF can't change it later.
    try:
        reasons, sha = refusals(names, args.ref, args.port_base)
    except subprocess.TimeoutExpired as error:
        say("refused, a command did not answer in time: %s" % error, sys.stderr)
        return 2
    if reasons:
        for reason in reasons:
            say(reason, sys.stderr)
        return 2
    say("all names are free")
    for signum in STOP_SIGNALS:
        signal.signal(signum, interrupt)
    try:
        env = install_env(names)
        try:
            before = other_containers(names, env, reasons)
            loaded = loaded_models(env, reasons)
        except (OSError, ValueError, subprocess.TimeoutExpired) as error:
            reasons.append("cannot record what is running: %s" % error)
        if reasons:
            for reason in reasons:
                say(reason, sys.stderr)
            return 2
        return run_install(names, args.ref, sha, before, loaded)
    except Interrupted:
        return 130


if __name__ == "__main__":
    sys.exit(main())
