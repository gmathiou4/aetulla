#!/usr/bin/env python3
"""Open WebUI settings as code:  aetulla owui apply [--dry-run] [--only auth,tasks,functions,models]

`aetulla owui bootstrap` (installer): on a first boot create the admin and write ~/.aetulla/owui-admin; turn on
restricted API keys; write the admin's API key to ~/.aetulla/owui-api-key. Existing files are NEVER overwritten
and an existing API key is reused (Open WebUI keeps one per user; creating another would revoke it).

Files in config/openwebui/: admin.json (API-key + task settings), functions.json (function code from the repo),
models.json (default model; models to HIDE - never disable: a disabled base model breaks the models built on it).

Auth: ~/.aetulla/owui-admin (line 1 email, line 2 password, mode 600). Never printed, never on a command line.
  1. POST /api/v1/auths/signin    -> a normal sign-in token. Used for ONE call (step 2) and dropped.
  2. POST /api/v1/auths/sessions  -> a 15-minute access token tied to a server-side session.
  3. DELETE /api/v1/auths/sessions/{id} when done, which revokes it.
Limit (Open WebUI 0.13.5): the step-1 token lives for JWT_EXPIRES_IN and cannot be revoked without Redis. It
only ever exists in this process's memory.
API-key endpoint restrictions apply to `sk-` keys only (utils/auth.py get_current_user), not to session tokens.

Fails closed: any unexpected answer stops the run. A change is preceded by `aetulla backup webui`.
"""
import contextlib
import json
import os
import re
import secrets
import stat
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# config/openwebui/admin.json uses Open WebUI's config keys; the admin API uses these form fields.
ADMIN_FIELDS = {
    "auth.enable_api_keys": "ENABLE_API_KEYS",
    "auth.api_key.endpoint_restrictions": "ENABLE_API_KEYS_ENDPOINT_RESTRICTIONS",
    "auth.api_key.allowed_endpoints": "API_KEYS_ALLOWED_ENDPOINTS",
}
TASK_FIELDS = {
    "task.title.enable": "ENABLE_TITLE_GENERATION",
    "task.tags.enable": "ENABLE_TAGS_GENERATION",
    "task.follow_up.enable": "ENABLE_FOLLOW_UP_GENERATION",
    "task.query.search.enable": "ENABLE_SEARCH_QUERY_GENERATION",
    "task.query.retrieval.enable": "ENABLE_RETRIEVAL_QUERY_GENERATION",
}
SECTIONS = ("auth", "tasks", "functions", "models")
# Left out of the POST on purpose: Open WebUI only touches these when sent, and changing them can revoke sessions.
NEVER_SEND = ("ENABLE_MFA", "MFA_ALLOW_OAUTH_BYPASS", "MFA_ALLOW_TRUSTED_HEADER_BYPASS", "sessions_revoked")


class OwuiError(Exception):
    def __init__(self, message, code=None):
        super().__init__(message)
        self.code = code


def dotenv(path):
    out = {}
    if os.path.exists(path):
        with open(path) as f:
            for line in f:
                m = re.match(r"([A-Za-z_]\w*)=(.*)$", line.rstrip("\n"))
                if m:
                    out.setdefault(m.group(1), m.group(2).strip().strip('"'))
    return out


def expand(value, env):
    """${NAME} and ${NAME:-default}; the process environment wins over .env."""
    if not isinstance(value, str):
        return value

    def sub(m):
        got = os.environ.get(m.group(1)) or env.get(m.group(1)) or m.group(3)
        if got is None:
            raise OwuiError(f"config needs ${{{m.group(1)}}} and it is not set")
        return got

    return re.sub(r"\$\{([A-Za-z_]\w*)(:-([^}]*))?\}", sub, value)


# Valves that decide WHICH memory is read and written: apply never silently moves an install to another store.
IDENTITY_VALVES = ("user_id", "collection")


def settings_env(root, state):
    """.env, overridden by the personal overlay ~/.aetulla/overlay.env (process environment wins over both)."""
    env = dotenv(os.path.join(root, ".env"))
    env.update(dotenv(os.path.join(state, "overlay.env")))
    return env


def load_config(root, env, name):
    with open(os.path.join(root, "config/openwebui", name)) as f:
        raw = json.load(f)
    return {k: expand(v, env) for k, v in raw.items()}


def desired_settings(root, env):
    """-> (auth fields, task fields) from admin.json"""
    raw = load_config(root, env, "admin.json")
    unknown = sorted(set(raw) - set(ADMIN_FIELDS) - set(TASK_FIELDS))
    if unknown:
        raise OwuiError(f"admin.json: unsupported keys {unknown}")
    return ({ADMIN_FIELDS[k]: v for k, v in raw.items() if k in ADMIN_FIELDS},
            {TASK_FIELDS[k]: v for k, v in raw.items() if k in TASK_FIELDS})


def base_url(env):
    url = os.environ.get("AETULLA_OWUI_URL") or f"http://127.0.0.1:{env.get('OPEN_WEBUI_PORT') or 3000}"
    if urllib.parse.urlsplit(url).hostname not in ("127.0.0.1", "localhost", "::1"):
        raise OwuiError("refusing to send admin credentials to a non-local address")
    return url


def read_admin(path):
    try:
        mode = stat.S_IMODE(os.stat(path).st_mode)
    except FileNotFoundError:
        raise OwuiError(f"{path} is missing (line 1 email, line 2 password, chmod 600)") from None
    if mode & 0o077:
        raise OwuiError(f"{path} is mode {mode:o}; it must be 600")
    with open(path) as f:
        lines = f.read().splitlines()
    if len(lines) < 2 or not lines[0].strip() or not lines[1]:
        raise OwuiError(f"{path} needs the email on line 1 and the password on line 2")
    return lines[0].strip(), lines[1]


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a, **k):
        return None


class Client:
    def __init__(self, base):
        self.base = base
        # no proxies and no redirects: credentials go to this address or nowhere
        self.opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), _NoRedirect())

    def call(self, method, path, body=None, token=None):
        headers = {"Content-Type": "application/json"}
        if token:
            headers["Authorization"] = "Bearer " + token
        req = urllib.request.Request(self.base + path, None if body is None else json.dumps(body).encode(), headers,
                                     method=method)
        try:
            with self.opener.open(req, timeout=60) as r:
                return json.load(r)
        except urllib.error.HTTPError as e:
            detail = ""
            if not path.startswith("/api/v1/auths/s"):      # sign-in and session answers are never echoed
                detail = " " + e.read()[:200].decode(errors="replace")
            raise OwuiError(f"{method} {path}: HTTP {e.code}{detail}", e.code) from None
        except (urllib.error.URLError, ValueError) as e:
            raise OwuiError(f"{method} {path}: {type(e).__name__}") from None


@contextlib.contextmanager
def admin_session(client, email, password):
    """Yields call(method, path, body) bound to a 15-minute session, revoked on the way out."""
    signin = client.call("POST", "/api/v1/auths/signin", {"email": email, "password": password})
    if signin.get("role") != "admin" or not signin.get("token"):
        raise OwuiError("sign-in did not return an admin session (wrong account, or MFA is on)")
    session = client.call("POST", "/api/v1/auths/sessions", {"name": "aetulla-cli"}, token=signin["token"])
    del signin
    token, sid = session["token"], session["session_id"]
    try:
        yield lambda method, path, body=None: client.call(method, path, body, token=token)
    finally:
        try:
            client.call("DELETE", f"/api/v1/auths/sessions/{urllib.parse.quote(sid)}", token=token)
        except OwuiError as e:
            print(f"! could not revoke the CLI session ({e}); it expires within 15 minutes", file=sys.stderr)


def backup_webui(root):
    if subprocess.call([os.path.join(root, "bin/aetulla"), "backup", "webui"]) != 0:
        raise OwuiError("backup failed: nothing was changed")


class Change:
    def __init__(self, text, run, check):
        self.text, self.run, self.check = text, run, check      # check() -> None, or what is wrong


def plan_settings(api, label, get_path, post_path, fields, want, skip=()):
    """One settings form: send the current values with ours merged in; nothing else may change."""
    current = api("GET", get_path)
    missing = sorted(set(want) - set(current))
    if missing:
        raise OwuiError(f"this Open WebUI version does not report {missing}")
    changed = {k: v for k, v in want.items() if current[k] != v}
    if not changed:
        return []
    text = [f"{label} {key}: {current[f]!r} -> {changed[f]!r}" for key, f in fields.items() if f in changed]

    def run():
        body = {k: v for k, v in current.items() if k not in skip and not (k == "I18N" and v is None)}
        body.update(want)
        api("POST", post_path, body)

    def check():
        after = api("GET", get_path)
        wrong = sorted(k for k, v in want.items() if after.get(k) != v)
        collateral = sorted(k for k in current if k not in want and k not in skip and after.get(k) != current[k])
        return f"{label}: not set {wrong}; unexpectedly changed {collateral}" if wrong or collateral else None

    return [Change(text, run, check)]


def plan_valves(api, env, fid, spec):
    path = f"/api/v1/functions/id/{urllib.parse.quote(fid)}/valves"
    live = api("GET", path) or {}
    want = {k: expand(v, env) for k, v in spec.items()}
    moved = [f"{k}: live {live[k]!r}, config {want[k]!r}" for k in IDENTITY_VALVES
             if k in want and live.get(k) and live[k] != want[k]]
    if moved:
        raise OwuiError(f"function {fid} would switch to another memory store ({'; '.join(moved)}). Nothing was changed. "
                        "Put MEM0_USER_ID / QDRANT_COLLECTION matching your data in ~/.aetulla/overlay.env or .env.")
    changed = {k: v for k, v in want.items() if live.get(k) != v}
    if not changed:
        return []
    merged = {**live, **want}

    def run():
        api("POST", path + "/update", merged)

    def check():
        after = api("GET", path) or {}
        return None if all(after.get(k) == v for k, v in merged.items()) else f"function {fid}: valves not as intended"

    return [Change([f"function {fid} valve {k}: {live.get(k)!r} -> {v!r}" for k, v in changed.items()], run, check)]


def plan_functions(api, root, env, spec):
    changes = []
    for fid, entry in spec.items():
        changes += plan_valves(api, env, fid, entry.get("valves", {}))     # valves first, then the code
        with open(os.path.join(root, entry["file"])) as f:
            content = f.read()
        path = f"/api/v1/functions/id/{urllib.parse.quote(fid)}"
        live = api("GET", path)
        if live["content"].rstrip() == content.rstrip():
            continue
        version = lambda text: (re.search(r"^version:\s*(\S+)", text, re.M) or [None, "?"])[1]

        def run(path=path, fid=fid, live=live, content=content):
            api("POST", path + "/update", {"id": fid, "name": live["name"], "content": content, "meta": live["meta"],
                                           "commit_message": "aetulla owui apply"})

        def check(path=path, fid=fid, live=live, content=content):
            after = api("GET", path)
            if after["content"].rstrip() != content.rstrip() or after["is_active"] != live["is_active"]:
                return f"function {fid}: content or active state is not as intended"
            return None

        changes.append(Change([f"function {fid}: code {version(live['content'])} -> {version(content)}"
                               + ("" if version(live["content"]) != version(content) else " (content differs)")], run, check))
    return changes


def model_row(api, mid):
    try:
        return api("GET", "/api/v1/models/model?id=" + urllib.parse.quote(mid, safe=""))
    except OwuiError as e:
        if e.code in (401, 404):        # Open WebUI answers 401 "not found" for a model without a row
            return None
        raise


def plan_models(api, spec):
    changes = []
    registry = {m["id"] for m in api("GET", "/api/models")["data"]}
    for mid in spec.get("hidden", []):
        if mid not in registry:
            continue                    # the public kit does not have every model
        row = model_row(api, mid)
        if row and (row.get("meta") or {}).get("hidden"):
            continue
        if row and not row.get("write_access"):
            raise OwuiError(f"model {mid}: no write access, its settings would be read incompletely")

        def run(mid=mid, row=row):
            if row:
                api("POST", "/api/v1/models/model/update", {
                    "id": mid, "base_model_id": row["base_model_id"], "name": row["name"], "params": row["params"],
                    "meta": {**row["meta"], "hidden": True}, "is_active": row["is_active"]})
            else:
                api("POST", "/api/v1/models/create", {"id": mid, "base_model_id": None, "name": mid,
                                                      "meta": {"hidden": True}, "params": {}, "is_active": True})

        def check(mid=mid, row=row):
            after = model_row(api, mid)
            if not after or not after["meta"].get("hidden") or not after["is_active"]:
                return f"model {mid}: not hidden-and-active"
            if row and (after["params"] != row["params"] or after["base_model_id"] != row["base_model_id"]):
                return f"model {mid}: params or base changed"
            if mid not in {m["id"] for m in api("GET", "/api/models")["data"]}:
                return f"model {mid}: disappeared from the registry"
            return None

        changes.append(Change([f"model {mid}: hide"], run, check))
    default = spec.get("default_model")
    if default:
        if default not in registry:
            raise OwuiError(f"default model {default} is not available")
        changes += plan_settings(api, "models", "/api/v1/configs/models", "/api/v1/configs/models",
                                 {"ui.default_models": "DEFAULT_MODELS"}, {"DEFAULT_MODELS": default})
    return changes


def build_plan(api, root, env, only):
    auth, tasks = desired_settings(root, env)
    plan = []
    if "auth" in only and auth:
        plan += plan_settings(api, "admin", "/api/v1/auths/admin/config", "/api/v1/auths/admin/config",
                              ADMIN_FIELDS, auth, skip=NEVER_SEND)
    if "tasks" in only and tasks:
        plan += plan_settings(api, "tasks", "/api/v1/tasks/config", "/api/v1/tasks/config/update", TASK_FIELDS, tasks)
    if "functions" in only:
        with open(os.path.join(root, "config/openwebui/functions.json")) as f:
            plan += plan_functions(api, root, env, json.load(f))
    if "models" in only:
        with open(os.path.join(root, "config/openwebui/models.json")) as f:
            spec = json.load(f)
        spec["default_model"] = expand(spec.get("default_model"), env)
        plan += plan_models(api, spec)
    return plan


def apply_plan(plan, dry_run, backup):
    for change in plan:
        for line in change.text:
            print("  " + line)
    if not plan:
        print("✓ Open WebUI already matches config/openwebui/")
        return False
    if dry_run:
        print("  dry run: nothing changed")
        return False
    backup()
    for change in plan:
        change.run()
        problem = change.check()
        if problem:
            raise OwuiError(f"{problem} (stopped here; backup taken above)")
    print(f"✓ applied and verified ({len(plan)} change(s))")
    return True


def write_new(path, text):
    """Create `path` with mode 600. Never overwrites: raises FileExistsError."""
    os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "w") as f:
        f.write(text)


def ensure_admin(client, path, email):
    """-> True if usable credentials are in `path` (existing file, or a first admin created now)."""
    if os.path.exists(path):
        print(f"✓ admin file exists, left as is: {path}")
        return True
    if not client.call("GET", "/api/config").get("onboarding"):
        print(f"! Open WebUI already has users and {path} is missing. Nothing was created. To finish, put your admin\n"
              f"  email (line 1) and password (line 2) in that file (chmod 600) and run: aetulla owui bootstrap")
        return False
    password = secrets.token_urlsafe(32)
    write_new(path, f"{email}\n{password}\n")           # saved BEFORE the account exists: it can never be lost
    try:
        made = client.call("POST", "/api/v1/auths/signup", {"name": "Admin", "email": email, "password": password})
    except OwuiError:
        os.remove(path)                                   # our own file from a moment ago; no account was made
        raise
    if made.get("role") != "admin":
        os.remove(path)
        raise OwuiError("sign-up did not produce an admin account")
    print(f"✓ first admin created; sign-in details are in {path} (mode 600)")
    return True


def ensure_api_key(api, path):
    if os.path.exists(path):
        print(f"✓ API key file exists, left as is: {path}")
        return
    try:
        key = api("GET", "/api/v1/auths/api_key")["api_key"]
        how = "existing key reused"
    except OwuiError as e:
        if e.code != 404:
            raise
        key = api("POST", "/api/v1/auths/api_key")["api_key"]
        how = "new key created"
    write_new(path, key + "\n")
    print(f"✓ API key written to {path} (mode 600, {how})")


def bootstrap(client, root, env, state, backup):
    admin_file = os.path.join(state, "owui-admin")
    key_file = os.environ.get("AETULLA_OWUI_KEY_FILE") or os.path.join(state, "owui-api-key")
    email = env.get("AETULLA_ADMIN_EMAIL") or "admin@aetulla.local"
    if not ensure_admin(client, admin_file, email):
        return 3
    with admin_session(client, *read_admin(admin_file)) as api:
        apply_plan(build_plan(api, root, env, ("auth",)), False, backup)    # keys on AND restricted, before any key
        ensure_api_key(api, key_file)
    return 0


def main(argv):
    usage = "usage: aetulla owui apply [--dry-run] [--only auth,tasks,functions,models] | aetulla owui bootstrap"
    if argv == ["bootstrap"]:
        try:
            state = os.environ.get("AETULLA_HOME") or os.path.expanduser("~/.aetulla")
            env = settings_env(ROOT, state)
            desired_settings(ROOT, env)
            return bootstrap(Client(base_url(env)), ROOT, env, state, lambda: backup_webui(ROOT))
        except OwuiError as e:
            print(f"✗ {e}", file=sys.stderr)
            return 1
    if argv[:1] != ["apply"]:
        print(usage, file=sys.stderr)
        return 2
    dry_run, only, rest = False, SECTIONS, argv[1:]
    while rest:
        arg = rest.pop(0)
        if arg == "--dry-run":
            dry_run = True
        elif arg == "--only" and rest and set(rest[0].split(",")) <= set(SECTIONS):
            only = tuple(rest.pop(0).split(","))
        else:
            print(usage, file=sys.stderr)
            return 2
    try:
        state = os.environ.get("AETULLA_HOME") or os.path.expanduser("~/.aetulla")
        env = settings_env(ROOT, state)
        desired_settings(ROOT, env)                             # fail on bad config before signing in
        client = Client(base_url(env))
        email, password = read_admin(os.path.join(state, "owui-admin"))
        with admin_session(client, email, password) as api:
            apply_plan(build_plan(api, ROOT, env, only), dry_run, lambda: backup_webui(ROOT))
    except OwuiError as e:
        print(f"✗ {e}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
