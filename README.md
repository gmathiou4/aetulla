<img src="assets/logo.svg" alt="Aetulla logo" width="96" />

# Aetulla

Local-first AI stack: Open WebUI + Mem0/OpenMemory (long-term memory)
+ Qdrant (vector store), with n8n (automation) as an
[optional add-on](#n8n-optional).
Chat/embedding models run on a **native host Ollama install** — not
containerized.

Chats, memories and model inference stay on your machine. Installing needs
internet: the first run downloads container images and the Ollama models. See
[Privacy](#privacy) for what can still go out after that.

## Aetulla in plain words

Aetulla is a private AI assistant that runs on your own computer. You chat with
it in your web browser, and your conversations stay on your machine. It is free
and open source (Apache-2.0). Some programs it uses have their own terms: see
[Third-party components](#third-party-components).

**What it can do**

- Chat with you in your web browser.
- Remember things you tell it, and use them in later chats.
- Answer without sending your messages to an AI company.
- Run automations with n8n, if you [turn it on](#n8n-optional). It is off by
  default.

**What you need**

- A Mac, a Windows PC (using WSL2, a Linux system inside Windows) or a Linux PC.
  The author runs this stack daily on Windows 11 + WSL2 (NVIDIA GPU); the full
  `setup.sh` run was also tested on an 8 GB M1 Mac. Plain Linux is untested.
- 16 GB of memory (RAM) or more. With less, use the smaller model in step 3.
- About 25 GB of free disk space.
- Internet for the first setup, which downloads about 10 GB.

**Install**

1. Install [Docker Desktop](https://www.docker.com/products/docker-desktop/)
   (it runs the app's parts) and [Ollama](https://ollama.com/download) (it runs
   the AI model). Open both once.
   On Windows, first run `wsl --install` in PowerShell, turn on WSL integration
   in Docker Desktop, and install Ollama inside Ubuntu (the Linux system).
2. Open the Terminal, a window where you type commands. On a Mac: press
   Command+Space, type `Terminal`, press Enter. On Windows: open **Ubuntu** from
   the Start menu.
3. Copy these lines, paste them into the Terminal and press Enter:
   ```bash
   git clone https://github.com/gmathiou4/aetulla.git
   cd aetulla
   ./setup.sh
   ```
   With less than 16 GB of memory, type this as the last line instead:
   `LLM_MODEL=qwen2.5:3b-instruct ./setup.sh`
   Also set Docker Desktop → Settings → Resources → Memory to about 3 GB.
   If a Mac offers to install "command line developer tools", accept, then run
   the lines again.
4. It asks for a short name for your memories (lowercase letters, digits, `_`
   or `-`, no spaces). Press Enter to accept the suggestion.
5. It asks for your timezone. Press Enter, or type yours if the suggestion is
   wrong.
6. Wait. The first time often takes 30 minutes or more, depending on your
   internet speed. While it waits for Open WebUI, the script prints a line
   about every 30 seconds. If it gives up after 45 minutes, wait until
   `docker ps` shows Open WebUI as healthy and run `./setup.sh` again.
   Do not create an account in the browser while setup is running.
7. Setup then shows your sign-in email and asks you to choose a password. Type
   it, press Enter, then type it again. Nothing appears while you type: that is
   normal. The email looks like `admin@aetulla-….local`. It is only your
   sign-in name on this computer: it needs no inbox, and no mail is sent to it.
   If you stop here by mistake, run `./setup.sh` again.

**Start using it**

1. When setup ends, look above for **Open WebUI sign-in**. It shows the
   address and the email.
2. Open that address in your browser (normally <http://localhost:3000>).
3. Enter that email and the password you chose. If your browser offers saved
   sign-ins, pick only the one with exactly this email. If none matches, type
   both yourself.
4. The model **Aetulla (Memory)** is already selected. Type and start chatting.

If setup says the sign-in is not set up, follow the message it printed. For a
forgotten password, see [Sign-in and credentials](#sign-in-and-credentials). If
something else goes wrong, see the technical [Install](#install) and
[Troubleshooting](#troubleshooting) sections.

## Prerequisites

- Docker + Docker Compose v2 (`docker compose version`)
- [Ollama](https://ollama.com) installed natively on the host (WSL2, Linux, or macOS) and running
- `git`, `python3`, `curl` and `openssl` on the host
- NVIDIA GPU + drivers recommended for the `qwen3:8b` chat + memory model; CPU-only works but is slow
- ~10GB disk for models, ~15GB for container images and volumes
- **≥16GB RAM recommended.** On an 8GB machine the model competes with Docker
  Desktop's own VM, which can cause heavy swapping and stall memory writes:
  lower Docker Desktop's memory allocation (Settings → Resources → Memory) to
  about 3GB and use a smaller model (see below).

## Install

```bash
git clone https://github.com/gmathiou4/aetulla.git
cd aetulla
./setup.sh
```

`setup.sh` asks for a memory username and a timezone, later for a password for
a new Open WebUI account, and does the
rest: detects the Ollama URL, writes `.env` with a fresh `N8N_ENCRYPTION_KEY`,
pulls the models (`qwen3:8b` and `nomic-embed-text`), builds and starts the
stack, creates the Open WebUI admin account, applies the settings in
`config/openwebui/`, and runs a memory check. The first run builds the patched
`mem0` image and downloads several GB, so give it time. It waits up to 45
minutes for Open WebUI's first start; change that with
`AETULLA_SETUP_WAIT_SECONDS`.

When it finishes, open the address shown under **Open WebUI sign-in** and sign
in with the email shown there (see
[Sign-in and credentials](#sign-in-and-credentials)).

**Smaller chat model.** Set `LLM_MODEL` for the run:

```bash
LLM_MODEL=qwen2.5:3b-instruct ./setup.sh
```

On an 8GB M1 Mac (Docker Desktop VM at 3GB), an earlier test of this model
brought the stack up and stored an ordinary personal fact. A model can still
extract nothing from a given sentence, so this is no guarantee.

**The memory check.** It is the same for every chat model. `setup.sh` writes a
personal-style test fact with a random marker for the configured memory user,
and the fact stays in your memories. It then reads that user's memories through
`POST /api/v1/memories/filter`, up to three times, 2 seconds apart. The check
passes if the memory count grew, or if the marker of this run is in the text of
a memory. Neither your username nor the exact wording has to appear.

If the check fails, the message says where:

- `no ADD returned` or `empty results list`: mem0 answered but added nothing,
  for example because the model extracted no fact or the fact was a duplicate.
- `readiness timeout`, `could not connect`, `timed out` or `no valid baseline`:
  mem0 was not reachable, did not answer in time or gave an unusable answer.
  Check `docker compose logs mem0`.
- `HTTP error`, `error object`, `not valid JSON`, `unexpected response body`,
  `seed write failed` or `recall check failed`: mem0 failed the write or the new
  memory did not show up. Check `docker compose logs mem0`.

**Re-running `setup.sh`** keeps your Open WebUI account and password, your
`N8N_ENCRYPTION_KEY`, memory username,
profiles (`COMPOSE_PROFILES`) and instance settings (project name, ports, chat
model, embedding model and its size). If it finds n8n data from an earlier install, n8n stays enabled. It asks
for the timezone again, detects the Ollama URL again, and rewrites the rest of `.env` from the
template, so **other edits you made there are lost**. The old file is kept as
`.env.bak.<timestamp>`. If `.env` itself is missing, a new key is generated and
n8n cannot use its existing data: restore `.env` first. A Mem0 filter you edited
in Open WebUI, its other settings and its on/off switch stay as they are. If
mem0 does not start in time, setup still creates your account, skips the memory
check and ends with an error: run it again. To just start an installed stack,
use `bin/aetulla up` and skip `setup.sh`.
After `bin/aetulla update`, a re-run starts the versions the update installed
(`~/.aetulla/resolved.lock`), not older ones. If that file and the containers of
this folder do not match, setup stops before it starts a container and says what
to do.

## Sign-in and credentials

**Where they are stored.** In `~/.aetulla/instances/<project>/`, where
`<project>` is the Compose project name (`COMPOSE_PROJECT_NAME`, or else the
folder name):

| File | Content |
|---|---|
| `owui-admin` | line 1 email, line 2 password |
| `owui-api-key` | the API key the chat and egress checks use |
| `owui-admin.pending` | only while a sign-up is not confirmed; `bin/aetulla owui bootstrap` settles it |
| `owui-legacy` | only on an older install that uses the shared files (below) |

**The password is stored as plain text**, in a file only your user account can
read (mode 600). `setup.sh` and `bin/aetulla owui apply` sign in with it to set
up Open WebUI, so do not reuse a password from another service. If you forget
it, open `owui-admin` in a text editor and read line 2. If you change the
password in Open WebUI, change line 2 too, or those commands cannot sign in.

**The email.** A new account gets a random `admin@aetulla-….local` address, so
two installs do not share one. To choose your own for a new account, run
`AETULLA_ADMIN_EMAIL=you@example.local ./setup.sh`.

**Without a terminal** (an unattended run), the password is random. It is line 2
of `owui-admin`.

**Older installs** have `owui-admin` and `owui-api-key` directly in
`~/.aetulla/`. `bin/aetulla owui bootstrap` uses them only after it has signed
in to this Open WebUI with them, and does not change them. `bin/aetulla status`
and `update` do the same check before they use the key. A new install does not
use them.

**Overrides**, set in the environment (not in `.env`) every time you run
`setup.sh` or `bin/aetulla`:

- `AETULLA_HOME` set to another folder than `~/.aetulla`: the files are
  directly in that folder.
- `AETULLA_OWUI_KEY_FILE`: another path for the API key file.

**To start over** for one install, see **Remove everything** under
[Stop, start, uninstall](#stop-start-uninstall).

## n8n (optional)

n8n is not installed or started by default. To turn it on (run in the `aetulla`
folder):

```bash
bin/aetulla enable n8n
```

**Open n8n at <http://localhost:5678> and create the owner account IMMEDIATELY.
Until you do, any website you visit could claim it and run code inside the
stack.**

`bin/aetulla disable n8n` stops and removes the container; your workflows stay
in its Docker volume. An install that already has n8n data keeps n8n enabled
after an update (`bin/aetulla up`). While n8n is disabled, `update`,
`backup all` and `rollback` leave its data alone; `bin/aetulla backup n8n`
still copies it.

## Page extractor (optional)

The page extractor is off by default. To turn it on, set
`COMPOSE_PROFILES=playwright` in `.env` (comma-separated with other profiles)
and run `bin/aetulla up`. The first start needs internet to build the images.
To switch it off, remove `playwright` from that setting and run
`bin/aetulla up` again. Open WebUI is not connected to it.

## Port map

| Service    | Host address (default)           | Purpose                                      |
|------------|----------------------------------|----------------------------------------------|
| open-webui | `127.0.0.1:3000`                 | Chat UI                                      |
| n8n        | `127.0.0.1:5678`                 | Workflow automation; optional, off by default |
| mem0       | `127.0.0.1:8765`                 | OpenMemory REST API                          |
| mem0_store | `127.0.0.1:6333` / `127.0.0.1:6334` | Qdrant HTTP / gRPC                        |
| litellm    | `127.0.0.1:4000`                 | Model gateway; only with `LITELLM_MASTER_KEY` set |
| stt        | `127.0.0.1:8010`                 | Speech-to-text; `voice` profile, experimental |
| tts        | `127.0.0.1:8020`                 | Text-to-speech; `voice` profile, experimental |

Every published port binds to `127.0.0.1`, so nothing is reachable from the
LAN. The `*_PORT` variables in `.env` change the port numbers, not the bind
address. `mem0` has no authentication: put an authenticated proxy in front of it,
or of `mem0_store`, before exposing either anywhere (see
[Local API security](#local-api-security)). `playwright` and
`web-extractor` publish no host port.

The LiteLLM aliases in `litellm/config.yaml` point at models `setup.sh` does
not install. Edit that file before you set `LITELLM_MASTER_KEY`.

## Connecting your own tools

Scripts, other tools and n8n need an API key to call Qdrant. Get it with
`bin/aetulla credentials`; your tools never need to read `.env`.

```bash
bin/aetulla credentials
```

This prints the read-only key (same as `bin/aetulla credentials qdrant-ro`).
Use `bin/aetulla credentials qdrant`, which prints the full-access key, only for
tools that must write or delete.
The key is sent in the `api-key` header. The read-only key can read every
collection: there is no per-user isolation. Run these in the `aetulla` folder.

List the collections with curl (the key stays out of curl's arguments):

```bash
KEY=$(bin/aetulla credentials qdrant-ro) \
  && curl -fsS -K <(printf 'header = "api-key: %s"\n' "$KEY") "http://127.0.0.1:6333/collections"
```

To give a script the key as `QDRANT_READ_ONLY_API_KEY` (bash or zsh), use a
subshell so it does not stay in your terminal. Replace `./my-tool.sh`:

```bash
(
  stmt=$(bin/aetulla credentials qdrant-ro --export) || exit 1
  eval "$stmt"
  ./my-tool.sh
)
```

- **Scripts and other tools:** put the printed value in the tool's own secret
  setting. Do not write it into source files, and fetch it again if it changes.
- **n8n (inside this stack):** use the URL `http://mem0_store:6333` (always `6333`
  here). Store the key in an n8n credential, not in the workflow: the Qdrant
  node's own credential, or Header Auth with the name `api-key` for the HTTP
  Request node.
- **Other ports (tools on this computer):** if you set `QDRANT_HTTP_PORT` in `.env`,
  use that number instead of `6333`.
- **Memory API:** the Qdrant key gives raw access to the stored vectors. To work
  with memories, a tool can use the mem0 REST API on `http://127.0.0.1:8765` (or
  your `MEM0_PORT`) instead. It has no authentication, so it needs no key and
  any caller can also write and delete. `bin/aetulla credentials mem0` exits with
  an error. Aetulla does not support connecting over MCP.
- **Keep the key private:** do not use these commands with shell tracing
  (`set -x`) on, and do not export the key from your shell profile.

## First-run checklist

`setup.sh` already seeds the memory user, the Mem0 filter and the chat model.
These steps confirm it.

1. **Check the stack:**
   ```bash
   docker compose ps
   bin/aetulla status
   ```
   Expect 4 services (one more with n8n, one more with the LiteLLM gateway, two more with the page extractor), with `open-webui` and `mem0` showing `(healthy)`.
   `status` also runs the health checks and the chat probe (see
   [Updating](#updating)).

2. **Check the Qdrant collection.** It is named after the memory username,
   `openmemory_<username>`. Read the name from `.env` (run this in the
   `aetulla` folder; change `6333` in both commands if you set
   `QDRANT_HTTP_PORT`):
   ```bash
   COL=$(grep -m1 '^QDRANT_COLLECTION=' .env | cut -d= -f2)
   COL=${COL:-openmemory_default}
   KEY=$(bin/aetulla credentials qdrant-ro) \
     && curl -s -K <(printf 'header = "api-key: %s"\n' "$KEY") "http://127.0.0.1:6333/collections/$COL" | python3 -m json.tool | grep -A2 '"vectors"'
   ```
   Expect `"size": 768` (or whatever `EMBED_DIMS` you set). If you see no
   number, or `setup.sh` says that Qdrant did not answer, refused the key or has
   no collection yet, the size is **not** wrong: delete nothing. Follow
   the message instead.

   If it shows a **different number**, look at `EMBED_MODEL` and `EMBED_DIMS` in
   `.env` first. If you had set other values (an older copy is in
   `.env.bak.<timestamp>`), put them back, run `bin/aetulla up` and delete
   nothing. Otherwise your embedder model changed after the collection already
   existed: mem0 does not re-dimension an existing collection, so it must be
   deleted and created again. Mem0 creates it only when its client starts, so
   the last command restarts mem0. To get the old vectors back from the backup,
   see [Restoring a manual backup](#restoring-a-manual-backup).

   > **Warning: the next command deletes ALL your stored memories.** Run it only
   > if the command above showed a different number. It makes a backup first and
   > stops if that fails.

   ```bash
   bin/aetulla backup all \
     && KEY=$(bin/aetulla credentials qdrant) \
     && curl -fsS -K <(printf 'header = "api-key: %s"\n' "$KEY") \
          -X DELETE "http://127.0.0.1:6333/collections/$COL" \
     && docker compose restart mem0
   ```

3. **Store and read back a memory.** The username must be the one in `.env`
   (an unknown one returns 404 "User not found"):
   ```bash
   USER_ID=$(grep -m1 '^MEM0_USER_ID=' .env | cut -d= -f2)
   USER_ID=${USER_ID:-default_user}
   curl -sS -X POST http://127.0.0.1:8765/api/v1/memories/ \
     -H "Content-Type: application/json" \
     -d "{\"user_id\":\"$USER_ID\",\"text\":\"My favourite editor is vim.\",\"infer\":true}"
   curl -sS -X POST http://127.0.0.1:8765/api/v1/memories/filter \
     -H "Content-Type: application/json" \
     -d "{\"user_id\":\"$USER_ID\",\"page\":1,\"size\":20}"
   ```
   This stores a real memory, so use a fact you are happy to keep. The second
   call should list it. If it does not, the chat model extracted nothing: try
   another sentence or a larger model.

4. **Chat with memory.** Pick **Aetulla (Memory)** in Open WebUI. It has the
   Mem0 filter attached and Open WebUI's built-in memory
   turned off. To add memory to another model, attach the filter under
   `Workspace → Models → [model] → Filters` and turn off that model's built-in
   Memory.

## Updating

External tools that call Qdrant need an `api-key` header. Run
`bin/aetulla credentials qdrant-ro` for read-only access. See
[Connecting your own tools](#connecting-your-own-tools).

```bash
bin/aetulla update --dry-run            # show current -> target, change nothing
bin/aetulla update                      # newest upstream versions (channel: latest)
bin/aetulla update --channel locked     # pinned versions, no upstream lookup (see below)
```

`locked` installs the set in `versions.lock`, until a `latest` update has
succeeded for at least one component on this machine. From then on
`~/.aetulla/resolved.lock` exists and takes precedence: `locked` stays on the
versions recorded there, even where this repo's `versions.lock` differs
(`--dry-run --channel locked` still lists the `versions.lock` targets).
`latest` resolves newer upstream
releases that this repo has not tested together, and also updates your Ollama
models except the embedding model (skip that with `--no-models`). An update:

1. **Backs up** the Open WebUI, Mem0 and (if enabled) n8n databases, their files, every
   Qdrant collection and `.env` to `~/.aetulla/backups`, and keeps the images
   built on your machine under backup tags (the newest 3 backups are kept; older
   ones are deleted with their tags). If the backup fails, nothing is changed. Backups contain your
   secrets and memories, so treat that folder as private.
2. **Applies** the new versions. `latest` goes one component at a time, with
   Qdrant last.
3. **Checks health**: every service that is on, the Mem0 filter and a vector
   search; the Playwright version match is checked only with the page extractor on.
4. **Rolls back automatically** if a health check fails: `latest` restores the
   failed component, `locked` restores the whole stack. If only n8n fails under
   `locked`, it is restarted on an empty volume and the old data is kept in a
   separate Docker volume.

After an update from v0.0.1, run `bin/aetulla up` once to remove the two old page extractor containers.

`bin/aetulla rollback` restores the newest update backup by hand, including
its data: anything written since that backup is lost. It first checks the backup
and the free disk space, and changes nothing if that fails. If a database or a Qdrant
collection cannot be restored and checked, the rollback exits with an error and
leaves the stack stopped: fix the cause and run the command it prints. A copy of
the replaced Qdrant data is kept in the backup folder. `docker image prune -a`
deletes the images kept for rollback, and rollback then refuses to run. The Ollama program itself
is left alone unless you pass `--with-ollama` (Linux with systemd only).

**Mem0 filter.** `up` and `update` install a newer Mem0 filter from your
checkout. Its settings and on/off state are kept, and Open WebUI is backed up
first. A filter you edited is left as it is, with a warning. One exception: a
filter older than 1.4.1 that sends no Qdrant key cannot be checked for edits, so
it is replaced, and your copy is in that backup. If you update from a release
with Mem0 filter 1.4.2 or older on the locked channel, run `bin/aetulla up` once
afterwards to install the new filter.

**Chat probe.** `status` and `update` finish by sending one short message
through Open WebUI, the same path a user takes. It is too short to be stored as
a memory. The probe never loads a model: if the chat or embedding model is not
already in memory, or the API key file
(`~/.aetulla/instances/<project>/owui-api-key`, see
[Sign-in and credentials](#sign-in-and-credentials)) is missing, it prints
`SKIPPED, NOT VERIFIED` instead of passing.

### Other commands

| Command | What it does |
|---|---|
| `bin/aetulla status` | shows versions, health, the last backup and an Ollama advisory. Exit code of `status`: 0 healthy, 1 down or unhealthy, 2 degraded (only an optional service that is running is unhealthy) |
| `bin/aetulla up` | starts the core services by name, on the installed versions |
| `bin/aetulla enable n8n` / `disable n8n` | turns the [optional n8n](#n8n-optional) on or off; its data is kept |
| `bin/aetulla backup all` | backs up and verifies everything (or one of `webui`, `mem0`, `qdrant`, `n8n`). `rollback` cannot use these folders: [restore them by hand](#restoring-a-manual-backup) |
| `bin/aetulla owui bootstrap` | creates the first Open WebUI admin and a restricted API key; never overwrites existing sign-in or key files. `setup.sh` runs it |
| `bin/aetulla owui apply --dry-run` | shows how Open WebUI differs from `config/openwebui/*.json` |
| `bin/aetulla owui apply` | backs up Open WebUI, then applies those settings, the filter code and the model list |
| `bin/aetulla credentials [qdrant\|qdrant-ro\|mem0] [--export]` | prints a Qdrant API key (default: read-only); see [Connecting your own tools](#connecting-your-own-tools) |

Use `bin/aetulla up` rather than a bare `docker compose up`: the bare command
also starts `litellm`, which cannot run without `LITELLM_MASTER_KEY`.

### Restoring a manual backup

`bin/aetulla backup` writes `manual-<time>-<target>` folders under
`~/.aetulla/backups`. `bin/aetulla rollback` cannot use them (they hold no copy
of the container images), so restore them by hand, on the Aetulla versions they were made with. What was written after the
backup is lost in each part you restore. The folders do not contain `.env`.

Run these in the `aetulla` folder, in one terminal. First pick the folder, save
the current state and stop the two apps. Go on only if this ends with
`BACKUP OK` and no error:

```bash
B="$HOME/.aetulla/backups/manual-YYYYMMDD-HHMMSS-all"
LOCK="${AETULLA_HOME:-$HOME/.aetulla}/resolved.lock"; [ -f "$LOCK" ] || LOCK=versions.lock
dc() { docker compose --env-file .env --env-file "$LOCK" "$@"; }
bin/aetulla backup all && dc stop open-webui mem0
```

Then run the parts that your folder holds. Open WebUI (`webui.db`):

```bash
dc run --rm --no-deps -T --user 0 -v "${B}:/bk:ro" --entrypoint sh open-webui -c '
  cd /app/backend/data && test -s /bk/webui.db && tar tzf /bk/webui-files.tgz >/dev/null &&
  rm -rf webui.db-wal webui.db-shm uploads vector_db &&
  cp /bk/webui.db webui.db && tar xzf /bk/webui-files.tgz && echo restored'
```

Mem0 (`mem0.db`):

```bash
dc run --rm --no-deps -T --user 0 -v "${B}:/bk:ro" --entrypoint sh mem0 -c '
  test -s /bk/mem0.db && rm -f /data/openmemory.db-wal /data/openmemory.db-shm &&
  cp /bk/mem0.db /data/openmemory.db && echo restored'
```

Memory vectors (the `qdrant` folder). Each collection in the backup replaces the
current one. Change `6333` if you set `QDRANT_HTTP_PORT`:

```bash
KEY=$(bin/aetulla credentials qdrant) &&
for f in "$B"/qdrant/*.snapshot; do
  c=$(basename "$f" .snapshot)
  curl -fsS -K <(printf 'header = "api-key: %s"\n' "$KEY") -X POST -F "snapshot=@$f" \
    "http://127.0.0.1:6333/collections/$c/snapshots/upload?priority=snapshot&wait=true" && echo " $c restored" || echo "FAILED: $c"
done
```

No `qdrant` folder, but a `qdrant_data.tgz` file? Then the backup was made while the stack was stopped, and holds the
whole Qdrant volume instead of snapshots. Restore it like this (it replaces everything in Qdrant). Next time, start the
stack before `backup all` and you get the snapshot files above:

```bash
dc stop mem0_store
dc run --rm --no-deps -T --user 0 -v "${B}:/bk:ro" --entrypoint sh mem0_store -c '
  test -s /bk/qdrant_data.tgz && tar tzf /bk/qdrant_data.tgz >/dev/null &&
  find /qdrant/storage -mindepth 1 -delete && tar xzf /bk/qdrant_data.tgz -C /qdrant/storage && echo restored'
```

n8n (`n8n.db`; `.env` must still hold the same `N8N_ENCRYPTION_KEY`):

```bash
dc stop n8n
dc run --rm --no-deps -T --user 0 -v "${B}:/bk:ro" --entrypoint sh n8n -c '
  cd /home/node/.n8n && test -s /bk/n8n.db && tar tzf /bk/n8n-files.tgz >/dev/null &&
  rm -f database.sqlite-wal database.sqlite-shm &&
  cp /bk/n8n.db database.sqlite && chown node:node database.sqlite &&
  tar xzf /bk/n8n-files.tgz && echo restored'
```

Finally start everything again and check it:

```bash
bin/aetulla up
bin/aetulla status
```

## Stop, start, uninstall

Run these in the `aetulla` folder.

**Stop.** Your data is kept, and the services stay stopped after a restart of
the computer. Ollama is a separate program and keeps running.

```bash
docker compose --profile '*' stop
```

**Start again.**

```bash
bin/aetulla up
```

**Remove everything.**

> **Warning: this deletes all chats, memories and n8n workflows. It cannot be
> undone.** Back up first with `bin/aetulla backup all` (add
> `bin/aetulla backup n8n` if you turned n8n off), and copy `.env` somewhere
> safe: it holds the key for your n8n credentials and is not in those backups.

```bash
docker compose --profile '*' down -v
```

This removes the containers, the network and the volumes. Add `--rmi all` to
delete the images too. Then delete the sign-in files of this install only. If
they stay, a reinstall finds them, believes the admin exists, and creates none.
Run this in the same folder:

```bash
P=${COMPOSE_PROJECT_NAME:-$(grep -m1 '^COMPOSE_PROJECT_NAME=' .env | cut -d= -f2 | tr -d "\"'")}
[ -n "$P" ] || P=$(basename "$PWD" | tr '[:upper:]' '[:lower:]' | LC_ALL=C tr -cd 'a-z0-9_-' | sed 's/^[-_]*//')
P=${P:-aetulla}
H=${AETULLA_HOME:-$HOME/.aetulla}; H=${H%/}
if [ "$H" != "$HOME/.aetulla" ]; then D=$H; else D=$H/instances/$P; fi
rm -f "$D/owui-admin" "$D/owui-admin.pending" "$D/owui-api-key" "$D/owui-legacy"
```

If you set `AETULLA_OWUI_KEY_FILE`, delete that file too. Leave the shared
`owui-admin` and `owui-api-key` of an older install in `~/.aetulla/`: another
install may use them.

`--rmi all` does not remove the copies of your images that every update/rollback backup
keeps for `rollback` (tags starting with `aetulla-backup-`). To delete them too, run this in
the same folder. It asks compose for this instance's own image names and removes only the
backup tags of exactly those images, so another Aetulla on this machine keeps its own:

```bash
docker compose --profile '*' config --images 2>/dev/null | sed 's/@.*//; s/:[^:/]*$//' | sort -u |
  while read -r r; do
    docker image ls --format '{{.Tag}}' "$r" | grep '^aetulla-backup-' |
      while read -r t; do docker image rm "$r:$t"; done
  done
```

Three things stay: the rest of `~/.aetulla` (your backups, which contain your
secrets and memories), the `aetulla` folder, and the Ollama models (`ollama list`,
`ollama rm <model>`). Delete them yourself if you no longer want them.

## Voice (experimental, optional)

Speech-to-text (faster-whisper) and text-to-speech (Piper, English and Greek)
sit behind the `voice` profile. They are HTTP services only: not connected to
the chat UI, not started by `setup.sh`, and not health-checked by
`bin/aetulla`.

```bash
docker compose --profile voice up -d --no-deps stt tts
```

`stt` needs an NVIDIA GPU available to Docker, so it does not run on a Mac.
`tts` runs on the CPU. Both download their models on first start.

## Mem0 patches

**OpenMemory is discontinued upstream.** Mem0 removed it from
[`mem0ai/mem0`](https://github.com/mem0ai/mem0) in July 2026
([#6530](https://github.com/mem0ai/mem0/pull/6530),
[commit](https://github.com/mem0ai/mem0/commit/ea2ee0758635a9230bd60855c3fe339170f6cd18)); the current
`mem0ai/openmemory` repository is a different tool. Aetulla still runs the last
published `mem0/openmemory-mcp` image, pinned by digest. Do not expect upstream
fixes, including security fixes.

`Dockerfile.mem0` applies six patches to that image at build time: four
replaced files and two scripts, one of which wires in `local_guard.py` (see
the file headers for details).

1. **Vector store and model defaults** (`memory.py.patched`). Upstream
   hardcodes OpenAI's 1536-dim embedder assumptions; patched to read
   `EMBED_DIMS`/`QDRANT_HOST`/`QDRANT_PORT`/`QDRANT_COLLECTION` from env.
2. **Config API defaults** (`config.py.patched`). `memory.py.patched`
   (`get_default_memory_config()`, the mem0-client itself) and this file
   (`get_default_configuration()`, the `/config` API's DB-seed defaults) are
   independent functions — the `/config` API serves from the database, not
   the file, so the file only seeds an *empty* database. Both are patched to
   read the same `LLM_MODEL`/`EMBED_MODEL` env vars.
3. **Categorization hardcoded to OpenAI's gpt-4o-mini**
   (`categorization.py.patched`). Every inferred write triggered a non-fatal
   error, because a bare `OpenAI()` client always called real OpenAI with a
   dummy key. Repointed at the local Ollama model.
4. **Delete left the vector behind** (`memories.py.patched`). Upstream only
   marked the memory as deleted in SQL; `DELETE /api/v1/memories/` now also
   removes it from Qdrant.
5. **Ollama provider** (`patch_mem0_ollama.py`). Upstream pulled every model
   on each client start, so memory could not start offline; models already
   present are no longer pulled. It also turns thinking off, because a
   thinking model returned unparsable JSON. The build aborts if the upstream
   code no longer matches.
6. **Local callers only** (`patch_mem0_api.py`, `local_guard.py`). The API has
   no authentication, so CORS is removed and a request with a non-local `Host`
   or `Origin` is refused (see [Local API security](#local-api-security)).

`memory.py.patched` also appends a rule to Mem0's default fact-extraction
prompt; the built-in rule only keeps negations and names no language.
`MEM0_EXTRACTION_RULES` in `.env` replaces it, and `setup.sh` keeps your value
when you run it again. To have Greeklish 'den/dn' read as "not", use the example
line from `.env.example`.

`DATABASE_URL` uses a **4-slash** `sqlite:////data/openmemory.db` path
(`sqlite:///relative` vs `sqlite:////absolute` — three vs four slashes
matters) backed by a **named volume on a directory** — WSL2/Docker Desktop
single-file bind-mounts are broken at the runc level and silently wipe the
DB on container recreate. Never bind-mount the DB file directly.

## Privacy

Aetulla is local-first. The services it ships with would otherwise phone home, so every telemetry and update-check
switch is **off by default in `docker-compose.yml`**. You do not edit `.env` to get this; each flag can be overridden
there if you want it back (`.env.example` lists the names).

### Telemetry and update checks (off)

| Flag (default in compose) | Service | What it stops |
|---|---|---|
| `QDRANT__TELEMETRY_DISABLED=true` | Qdrant | usage reports to `telemetry.qdrant.io` |
| `MEM0_TELEMETRY=False` | Mem0 | PostHog events to `us.i.posthog.com` (not anonymous) |
| `N8N_DIAGNOSTICS_ENABLED=false` | n8n | PostHog (`ph.n8n.io`) and `telemetry.n8n.io` |
| `N8N_VERSION_NOTIFICATIONS_ENABLED=false` | n8n | version check against `api.n8n.io` |
| `N8N_VERSION_NOTIFICATIONS_WHATS_NEW_ENABLED=false` | n8n | "what's new" fetch from `api.n8n.io` |
| `N8N_TEMPLATES_ENABLED=false` | n8n | template library fetch from `api.n8n.io` |
| `N8N_VERIFIED_PACKAGES_ENABLED=false` | n8n | fetch of the vetted community-nodes list from `api.n8n.io` |
| `N8N_DISABLED_MODULES=mcp-registry` | n8n | the MCP-server catalogue module, which fetches `api.n8n.io/api/mcp-servers` at every start |
| `N8N_DYNAMIC_BANNERS_ENABLED=false` | n8n | banner fetch from `api.n8n.io` |
| `ENABLE_VERSION_UPDATE_CHECK=false` | Open WebUI | release check against `api.github.com` |
| `PIP_DISABLE_PIP_VERSION_CHECK=1` | Open WebUI | `pip` asking `pypi.org` for a newer `pip` (it runs for a function's frontmatter requirements) |
| `HF_HUB_OFFLINE=1` | Open WebUI | model checks and downloads from `huggingface.co` (see Known exceptions). An `.env` written by an earlier `setup.sh` says `0`. |
| `ENABLE_OPENAI_API=false` | Open WebUI | the default OpenAI connection (`api.openai.com`); Aetulla uses Ollama only. A persistent setting: it applies on a fresh database; on an existing install change it in the admin UI. |
| `LITELLM_TELEMETRY_DISABLED=true` | LiteLLM | LiteLLM's opt-in usage reporting (the old name `LITELLM_TELEMETRY` was never read in 1.111.1) |
| `LITELLM_LOCAL_MODEL_COST_MAP=True` | LiteLLM | startup fetch of the model price map from `raw.githubusercontent.com` |
| `LITELLM_LOCAL_BLOG_POSTS=True` | LiteLLM | blog feed fetch from `docs.litellm.ai` |
| `LITELLM_LOCAL_ANTHROPIC_BETA_HEADERS=True` | LiteLLM | header-map fetch from `raw.githubusercontent.com` |
| `HF_HUB_DISABLE_TELEMETRY=1` | stt (voice profile) | Hugging Face usage ping |

Already off inside the Open WebUI image, so not repeated: `SCARF_NO_ANALYTICS`, `DO_NOT_TRACK`, `ANONYMIZED_TELEMETRY`.

### UI hardening (off; not network telemetry in the pinned versions)

| Flag | Service | What it does |
|---|---|---|
| `ENABLE_COMMUNITY_SHARING=false` | Open WebUI | hides sharing to openwebui.com. A persistent setting: it applies on a fresh database; on an existing install change it in the admin UI. |
| `N8N_PERSONALIZATION_ENABLED=false` | n8n | no onboarding survey |

### Known exceptions

- **Models that are not in the Open WebUI image.** The image ships its embedding model and Whisper `base`, so Open WebUI runs with `HF_HUB_OFFLINE=1`. Set `HF_HUB_OFFLINE=0` in `.env` and run `bin/aetulla up` before you use any of these, because each needs a download: another embedding model, a reranking model, a Whisper size other than `base`, the local Transformers (SpeechT5) text-to-speech, or a token text splitter with its own Hugging Face tokenizer.
- **Voice models.** `stt` and `tts` fetch their models on first start. That is a download, not telemetry; `HF_HUB_OFFLINE` does not apply to them.
- **Web search.** If you use Open WebUI's web search, the queries and the pages fetched go to the internet. That is your action.
- **LiteLLM admin UI.** Opening the autorouter page makes LiteLLM fetch presets from GitHub. LiteLLM listens on `127.0.0.1` only and nothing in the stack opens that page.
- **Ollama** runs on the host, outside this compose file, with its own settings.
- **Image pulls** (`docker pull`) contact the registries; that is Docker, not the services.
- **The `aetulla` command.** `bin/aetulla status` asks `api.github.com` for the newest Ollama version, and `bin/aetulla update` contacts GitHub and the image and model registries. Both run on the host, only when you call them.
- **Voice services.** `stt` and `tts` (optional, experimental `voice` profile) are not exercised by `egress-check` yet. `HF_HUB_DISABLE_TELEMETRY` on `stt` is set but not capture-verified.

### Local API security

To give your own tools a key, see [Connecting your own tools](#connecting-your-own-tools).

`mem0` and Qdrant listen on `127.0.0.1` only, but a web page you visit runs in your browser and can reach that
address too. What stops it:

- **Qdrant** asks for an API key on every data request, and sends no CORS headers. `setup.sh` (and `bin/aetulla up`
  on an older install) writes two keys to `.env`: `QDRANT_API_KEY` (mem0, backup, restore) and
  `QDRANT_READ_ONLY_API_KEY` (memory recall, checks). The Qdrant dashboard asks for one of them. Your own tools and
  n8n workflows that call Qdrant need the `api-key` header. The two keys must differ: `setup.sh`, `bin/aetulla up`
  and `bin/aetulla update` stop if they are equal.
- **mem0** sends no CORS headers and refuses a request whose `Host` is not a local name, or that carries an `Origin`
  other than its own. To call it by another name, add it to `MEM0_ALLOWED_HOSTS` in `.env`.

`bin/aetulla status` checks both. `bin/aetulla rollback` refuses a backup whose mem0 image predates this protection.

**Not covered:** `mem0` has **no authentication**, so any program on this computer, and any container in this stack,
can read and delete memories. Keys travel over plain HTTP on this computer only. Open WebUI, n8n and the `voice`
services do not check the `Host` header. n8n is off by default for that reason: if you turn it on, create its owner
account immediately. Do not expose any of these ports to a network.

### Verify

```bash
bin/egress-check.sh --minutes 30
```

It takes a verified backup, starts a packet capture on the Docker VM's network, recreates the running stack under capture (on the installed versions, with the same downgrade guards as `bin/aetulla up`),
drives chats (one that writes a memory, then a recall question) and a headless browser load of Open WebUI (plus an n8n
page and browser load when n8n is enabled), then prints every DNS name and outbound connection made by a container, classified as telemetry / update-check / model-download / infra / other. Traffic that comes from Docker Desktop itself is listed separately and does not count.
Exit code 0 means zero telemetry, zero update checks and nothing unexplained; 1 means findings; 2 means the check could not run.
It deletes the test memory it creates. It runs with the bash 3.2 that ships with macOS.

The check starts the page extractor temporarily if it is off; the first time may need internet.

## Troubleshooting

**`docker compose logs mem0` shows `AttributeError: 'Completions' object has no
attribute ...` or similar on writes.** You're running the unpatched upstream
image. Rebuild it on your installed versions, then recreate the container (run
in the `aetulla` folder):
```bash
LOCK="${AETULLA_HOME:-$HOME/.aetulla}/resolved.lock"; [ -f "$LOCK" ] || LOCK=versions.lock
docker compose --env-file .env --env-file "$LOCK" build --no-cache mem0 \
  && bin/aetulla up --recreate mem0
```

**Qdrant collection has the wrong vector size / writes silently fail to
embed.** Go to "First-run checklist" step 2 above. Delete the collection only if
`setup.sh` prints `dims mismatch` or that step shows a different number. The
delete removes all stored memories, so read its warning first.

**`open-webui` can't reach `mem0`/`qdrant`/`ollama`.** The
containers that call Ollama reach the host via `host.docker.internal` + `extra_hosts: host.docker.internal:host-gateway`
(for WSL2/Docker Desktop, and Docker Engine ≥20.10 on Linux; plain Linux is
untested). Verify from
inside the container:
```bash
docker compose exec open-webui getent hosts host.docker.internal
docker compose exec open-webui python3 -c "import urllib.request; print(urllib.request.urlopen('http://mem0:8765/api/v1/config/mem0/llm', timeout=5).read())"
```

**Web search / page extraction returns `428 Precondition Required`.** This
applies only with the page extractor on. The
`playwright` container's version must exactly match the version
bundled inside Open WebUI (currently `1.60.0`). Never bump one
without checking the other; `bin/aetulla update` checks this for you.

**Memory isn't recalled/stored in chat despite the backend working via
curl.** Check the Mem0 filter function is toggled **on** in
`Workspace → Functions` — a function newly created via script/API defaults
to disabled, and binding it to a model via `filterIds` does not implicitly
enable it. This is a distinct step from the model binding.

**Web search is off on a new install.** To turn it on, open `Admin Panel →
Settings → Web Search`, enable it and choose DuckDuckGo (no extra service
needed). The `RAG_WEB_SEARCH_*` variables do not turn it on: the pinned Open
WebUI version does not read them.

**SearXNG.** Disabled (a WSL2 bind-mount issue at the runc level); use
DuckDuckGo.

**Open WebUI RAG/web-search settings don't match what's in `.env`.** These
settings are DB-authoritative (`webui.db`) once configured via the UI — env
vars only seed first-boot defaults, they don't override an existing DB value.

**`GET /api/v1/memories/?user_id=...` returns `Internal Server Error`.** This
is a known bug in the upstream `mem0/openmemory-mcp` image itself
(`list_memories`). This Kit's patched copy of that file (`memories.py.patched`)
only changes deletion, so the bug is still there: the endpoint outer-joins `App`/`Category` for filtering
but never maps the join results onto the `app_name`/`categories` fields the
`MemoryResponse` schema expects, so Pydantic serialization fails on every
call. Writes (`POST /api/v1/memories/`) and Qdrant reads are unaffected —
memory storage and the Open WebUI chat filter's recall path both work; only
this specific list/pagination endpoint is broken.

**Workaround:** use `POST /api/v1/memories/filter` instead — it builds each
`MemoryResponse` manually via an explicit transformer (mapping `app_name`/
`categories` as strings itself) rather than relying on the same broken
auto-serialization, so it doesn't hit the bug:
```bash
USER_ID=$(grep -m1 '^MEM0_USER_ID=' .env | cut -d= -f2)
USER_ID=${USER_ID:-default_user}
curl -sS -X POST http://127.0.0.1:8765/api/v1/memories/filter \
  -H "Content-Type: application/json" \
  -d "{\"user_id\":\"$USER_ID\",\"page\":1,\"size\":20}"
```
`setup.sh` uses this endpoint for its
own memory check (see **The memory check** under [Install](#install)).

## Release acceptance walkthrough

Do this by hand before a release, on Linux, WSL2 and macOS. The automated tests
use a fake Open WebUI and do not replace it. Use someone who was not involved in
the change, and only the beginner section above. Record each platform as passed,
failed or not tested.

1. **First install.** On a machine without an earlier Aetulla, follow the
   beginner section. The browser sign-in must succeed on the first submission.
   Save the password in the browser.
2. **Second install.** Clone the same release into another folder and run:
   ```bash
   COMPOSE_PROJECT_NAME=second OPEN_WEBUI_PORT=3001 N8N_PORT=5679 MEM0_PORT=8766 \
     QDRANT_HTTP_PORT=6433 QDRANT_GRPC_PORT=6434 ./setup.sh
   ```
   Both installs use the versions pinned in the release, or those in
   `~/.aetulla/resolved.lock` if an update on this machine wrote that file.
   In the **same browser
   profile**, sign in to the second one. It must succeed on the first
   submission, with an email that differs from the first. Then sign out of the
   first install and sign in again.
3. **Reruns.** Run `./setup.sh` again in both folders. It must not ask for a
   password. Sign-in email, password, memory username, ports, chats and
   memories must be the same as before.
4. **Offline.** Disconnect the network. In both installs, sign out, sign in,
   chat with **Aetulla (Memory)**, and run `bin/aetulla owui bootstrap` in each
   folder. All must work.

### Automatic test on a throwaway install

`bin/install-check.py REF` installs one commit of this clone (a tag, branch or
commit) next to your own stack, checks it and removes it again. It does not
replace the steps above: it uses no browser and does not disconnect the network.

```bash
bin/install-check.py HEAD
bin/install-check.py HEAD --project my-check --port-base 24000
bin/install-check.py --remove-leftovers --project my-check
```

- `--project NAME` is the Compose project name of the throwaway install
  (default `aetulla-check`). It works in the folder `~/.NAME`.
- `--port-base N` is the first of eight ports in a row (default `23000`).
- `--remove-leftovers` removes what an earlier run of that project could not
  remove. It needs no `REF`, and does nothing while that run is still active.

**Before it starts** it refuses, and says why, if its ports, folder, container,
volume, network or image names are in use, if `git`, `docker` or `ollama` is
missing, or if Docker does not answer.

**Ollama and models.** It uses the same Ollama as your own stack, so chats may
be slow while it runs, and it refuses to start during a voice or code job. The
chat and embedding models of `REF` must already be pulled: the model download is
not tested.

**What it checks**, each with a pass or fail line and a reason:

- `setup`: `setup.sh` exits 0 and reports `Setup complete`.
- `status`: `bin/aetulla status` passes in the throwaway install. The line says
  if chat was not verified.
- `sign-in`: the account that setup shows signs in as admin.
- `memory`: a new memory is stored and found again by a question.
- `second setup`: running `setup.sh` again keeps a Mem0 filter that was changed
  and switched off.
- `credentials`: the read-only Qdrant key can read and cannot write, and reading
  without a key is refused.
- `other containers unchanged`: the containers outside the throwaway project are
  the same, with the same start times. Do not start or restart containers while
  it runs.
- `cleanup`: what the run made was removed.

It removes its containers, volumes, networks, folder and the service images that
were not there before, also after a failure or Ctrl+C. The Docker build cache
stays. If something it made cannot be removed, it keeps the folder and prints
the command to run. A downloaded image that cannot be removed stays and is named
in the report.

**Report.** The report is saved as `report.txt`, next to the setup logs
`setup.log` and `setup-again.log` (second run), in a new
`aetulla-install-check-…` folder in your temporary folder. The path is printed at
the end. Exit code 0 means everything passed.

## Third-party components

These are downloaded when you install or run Aetulla. They are not part of this
repository and keep their own licenses, checked at the versions pinned here
(Ollama, which you install yourself: 0.40.21).

| Component | What it does here | License |
|---|---|---|
| Open WebUI | chat interface | [Open WebUI License](https://github.com/open-webui/open-webui/blob/v0.13.5/LICENSE) (not OSI-approved) |
| n8n | workflow automation | [Sustainable Use License](https://github.com/n8n-io/n8n/blob/n8n%402.49.8/LICENSE.md) (not OSI-approved); `.ee` files: [Enterprise License](https://github.com/n8n-io/n8n/blob/n8n%402.49.8/LICENSE_EE.md) |
| OpenMemory, mem0ai | long-term memory | [Apache-2.0](https://github.com/mem0ai/mem0/blob/v0.1.108/LICENSE) |
| Qdrant | vector store | [Apache-2.0](https://github.com/qdrant/qdrant/blob/v1.20.2/LICENSE) |
| Ollama (you install it) | runs the models | [MIT](https://github.com/ollama/ollama/blob/v0.40.21/LICENSE) |
| LiteLLM (optional) | model gateway | [MIT, except its enterprise directory](https://github.com/BerriAI/litellm/blob/v1.111.1/LICENSE) |
| Playwright | headless browser | [Apache-2.0](https://github.com/microsoft/playwright/blob/v1.60.0/LICENSE); bundled browsers have their own |
| Trafilatura | web page text extraction | [Apache-2.0](https://github.com/adbar/trafilatura/blob/v2.0.0/LICENSE) |
| curl image | keeps the model warm | [curl](https://github.com/curl/curl/blob/curl-8_23_0/COPYING); image files [MIT](https://github.com/curl/curl-container/blob/8.23.0/LICENSE) |
| Python base image | web-extractor and voice | [PSF](https://github.com/python/cpython/blob/v3.12.16/LICENSE); Debian packages have their own |
| faster-whisper, CTranslate2 (voice) | speech-to-text | [MIT](https://github.com/SYSTRAN/faster-whisper/blob/v1.2.1/LICENSE), [MIT](https://github.com/OpenNMT/CTranslate2/blob/v4.8.3/LICENSE) |
| PyAV with FFmpeg (voice) | audio decoding | [BSD](https://github.com/PyAV-Org/PyAV/blob/v16.0.1/LICENSE.txt); the package bundles x264 and x265 (**GPL**) |
| NVIDIA CUDA (voice) | GPU speech-to-text | NVIDIA proprietary: [cuBLAS](https://pypi.org/project/nvidia-cublas-cu12/12.9.2.10/), [cuDNN](https://pypi.org/project/nvidia-cudnn-cu12/9.27.0.42/) |
| Piper `piper-tts` (voice) | text-to-speech | [**GPL-3.0**-or-later](https://github.com/OHF-Voice/piper1-gpl/blob/v1.8.0/COPYING) |

Before you use Aetulla for more than yourself, read these:

- **n8n** allows internal business use and personal or non-commercial use. You
  may only pass it on to others free of charge and for non-commercial purposes.
- **Open WebUI** forbids removing or changing its branding (condition 4 of its
  license) unless you have 50 users or fewer in a 30-day period, written
  permission, or an enterprise license.
- **Default voices are non-commercial.** The Greek default
  [`el_GR-joy-medium`](https://huggingface.co/rhasspy/piper-voices/blob/5041a7a49ae5b3a0f30e6837769eb03fdbb231bd/el/el_GR/joy/medium/MODEL_CARD) is CC BY-NC 4.0.
  The English default
  [`en_US-lessac-medium`](https://huggingface.co/rhasspy/piper-voices/blob/5041a7a49ae5b3a0f30e6837769eb03fdbb231bd/en/en_US/lessac/medium/MODEL_CARD) is trained
  on data under a [research license](https://www.cstr.ed.ac.uk/projects/blizzard/2013/lessac_blizzard2013/license.html)
  that excludes commercial use.
- **GPL code in the voice images.** If you redistribute a built `stt` or `tts`
  image, GPL obligations apply.

## License

Aetulla is licensed under the [Apache License 2.0](LICENSE); see [NOTICE](NOTICE).
The `*.patched` files are modified copies of OpenMemory source files, also under
Apache-2.0.
