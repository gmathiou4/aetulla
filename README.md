<img src="assets/logo.svg" alt="Aetulla logo" width="96" />

# Aetulla

Local, fully-offline AI stack: Open WebUI + Mem0/OpenMemory (long-term memory)
+ Qdrant (vector store) + n8n (automation) + Playwright/Trafilatura (web
extraction). Chat/embedding models run on a **native host Ollama install** —
not containerized.

## Prerequisites

- Docker + Docker Compose v2 (`docker compose version`)
- [Ollama](https://ollama.com) installed natively on the host (WSL2, Linux, or macOS)
- NVIDIA GPU + drivers recommended for the `qwen3:8b` chat + memory model; CPU-only works but is slow
- ~10GB disk for models, ~2GB for containers/volumes
- **≥16GB RAM recommended.** On an 8GB machine the model competes with Docker
  Desktop's own VM (default 4GB), which can cause heavy swapping and stall
  memory writes: lower Docker Desktop's memory allocation (Settings →
  Resources → Memory, ~2GB) before first boot.

Pull the required models before first boot:

```bash
ollama pull qwen3:8b
ollama pull nomic-embed-text
```

## Install

```bash
git clone git@github.com:gmathiou4/ai-stack.git
cd ai-stack
cp .env.example .env
# edit .env: set N8N_ENCRYPTION_KEY (openssl rand -hex 32), review OLLAMA_BASE_URL
docker compose up -d
```

First build compiles the patched `mem0` image (see "Mem0 patches" below) —
expect a few minutes on first run.

## Port map

| Service      | Host port (default) | Purpose                          |
|--------------|----------------------|-----------------------------------|
| open-webui   | 3000                  | Chat UI                          |
| n8n          | 5678                  | Workflow automation              |
| mem0         | 8765 (127.0.0.1 only) | OpenMemory REST API              |
| mem0_store   | 6333 / 6334 (127.0.0.1 only) | Qdrant HTTP / gRPC        |

`mem0` and `mem0_store` bind to `127.0.0.1` only — not exposed on the LAN.
Adjust in `.env` if you need remote access (and add auth in front of them
first, neither has any).

## First-run checklist

1. **Verify all containers are up:**
   ```bash
   docker compose ps
   ```
   Expect 7 services, `open-webui` shows `(healthy)`.

2. **Seed the OpenMemory user** (OpenMemory does NOT auto-create users on a
   plain REST write — a write for an unknown user 404s "User not found").
   The simplest seed is one inferred write, which also doubles as the smoke
   test in step 4.

3. **Verify the Qdrant collection came up at the right dimensionality:**
   ```bash
   curl -s http://127.0.0.1:6333/collections/${QDRANT_COLLECTION:-openmemory_default} | python3 -m json.tool | grep -A2 '"vectors"'
   ```
   Expect `"size": 768` (or whatever `EMBED_DIMS` you set). If it shows the
   wrong size, your embedder model changed after the collection already
   existed — mem0 does not re-dimension an existing collection. Delete it and
   let the next write recreate it:
   ```bash
   curl -s -X DELETE http://127.0.0.1:6333/collections/${QDRANT_COLLECTION:-openmemory_default}
   ```

4. **End-to-end smoke test:**
   ```bash
   bash scripts/test-mem0.sh
   ```
   Pushes LLM/embedder config, writes an inferred memory, reads it back via
   `POST /api/v1/memories/filter`, confirms the Qdrant collection exists.
   Expect no errors in any step. (The script deliberately uses `/filter`
   instead of `GET /api/v1/memories/` to read memories back — see
   Troubleshooting below for why.)

5. **Enable memory in Open WebUI:** create/import a model with the Mem0
   filter function attached (`Workspace → Functions → Mem0 Memory`, toggle
   it **on** — this is a separate step from binding it to a model; a newly
   created function defaults to disabled and binding alone does not enable
   it). Attach the filter to a model under `Workspace → Models → [model] →
   Filters`, and turn the model's built-in Memory feature **off** (the Mem0
   filter replaces it).

## Mem0 patches

`mem0/openmemory-mcp` ships with two bugs this Kit patches at build time
(`Dockerfile.mem0` bakes 3 files into the image — see file headers for
details):

1. **Vector store misconfigured for local embeddings.** Upstream hardcodes
   OpenAI's 1536-dim embedder assumptions; patched to read
   `EMBED_DIMS`/`QDRANT_HOST`/`QDRANT_PORT`/`QDRANT_COLLECTION` from env.
2. **Two separate config layers must agree.** `memory.py`
   (`get_default_memory_config()`, the mem0-client itself) and `config.py`
   (`get_default_configuration()`, the `/config` API's DB-seed defaults) are
   independent functions — the `/config` API serves from the database, not
   the file, so the file only seeds an *empty* database. Both are patched to
   read the same `LLM_MODEL`/`EMBED_MODEL` env vars.
3. **Categorization hardcoded to OpenAI's gpt-4o-mini.** Every inferred
   write triggered a non-fatal error (`categorization.py` used a bare
   `OpenAI()` client with no base_url override, so it always hit real OpenAI
   with a dummy key). Repointed at Ollama's OpenAI-compatible endpoint.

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
| `ENABLE_OPENAI_API=false` | Open WebUI | the default OpenAI connection (`api.openai.com`); Aetulla uses Ollama only. **Fresh installs only; Y-16 brings it to existing installs** (it is a persistent setting). |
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

- **Model downloads.** Open WebUI (embedding model) and the voice service fetch models from Hugging Face on first boot. That is a download, not telemetry; offline mode is a separate setting (`HF_HUB_OFFLINE=1` once cached).
- **Web search.** If you use Open WebUI's web search, the queries and the pages fetched go to the internet. That is your action.
- **LiteLLM admin UI.** Opening the autorouter page makes LiteLLM fetch presets from GitHub. LiteLLM listens on `127.0.0.1` only and nothing in the stack opens that page.
- **Ollama** runs on the host, outside this compose file, with its own settings.
- **Image pulls** (`docker pull`) contact the registries; that is Docker, not the services.
- **Voice services.** `stt` and `tts` (optional, experimental `voice` profile) are not exercised by `egress-check` yet. `HF_HUB_DISABLE_TELEMETRY` on `stt` is set but not capture-verified.

### Verify

```bash
bin/egress-check.sh --minutes 30
```

It takes a verified backup, starts a packet capture on the Docker VM's network, recreates the running stack under capture,
drives chats (one that writes a memory, then a recall question), an n8n page and a headless browser load of Open WebUI and
n8n, then prints every DNS name and outbound connection made by a container, classified as telemetry / update-check / model-download / infra / other. Traffic that comes from Docker Desktop itself is listed separately and does not count.
Exit code 0 means zero telemetry, zero update checks and nothing unexplained; 1 means findings; 2 means the check could not run.
It deletes the test memory it creates.

## Troubleshooting

**`docker logs mem0` shows `AttributeError: 'Completions' object has no
attribute ...` or similar on writes.** You're running the unpatched upstream
image. Rebuild: `docker compose build --no-cache mem0 && docker compose up -d mem0`.

**Qdrant collection has the wrong vector size / writes silently fail to
embed.** See "First-run checklist" step 3 above — delete and let it recreate.

**`open-webui` can't reach `mem0`/`qdrant`/`ollama`.** All containers reach
the host via `host.docker.internal` + `extra_hosts: host.docker.internal:host-gateway`
(works on WSL2/Docker Desktop and Docker Engine ≥20.10 on Linux). Verify from
inside the container:
```bash
docker exec open-webui getent hosts host.docker.internal
docker exec open-webui python3 -c "import urllib.request; print(urllib.request.urlopen('http://mem0:8765/api/v1/config/mem0/llm', timeout=5).read())"
```

**Web search / page extraction returns `428 Precondition Required`.** The
`playwright` container's version must exactly match the `playwright` pin in
Open WebUI's own `requirements.txt` (currently `1.58.0`). Never bump one
without checking the other.

**Memory isn't recalled/stored in chat despite the backend working via
curl.** Check the Mem0 filter function is toggled **on** in
`Workspace → Functions` — a function newly created via script/API defaults
to disabled, and binding it to a model via `filterIds` does not implicitly
enable it. This is a distinct step from the model binding.

**SearXNG.** Permanently disabled in this Kit — a WSL2 bind-mount issue at
the runc level that isn't worth re-fighting. Don't attempt to re-enable the
commented-out block in `docker-compose.yml` without reading its comment
first. DuckDuckGo (`duckduckgo`, no extra service) is the active web-search
engine.

**Open WebUI RAG/web-search settings don't match what's in `.env`.** These
settings are DB-authoritative (`webui.db`) once configured via the UI — env
vars only seed first-boot defaults, they don't override an existing DB value.

**`GET /api/v1/memories/?user_id=...` returns `Internal Server Error`.** This
is a known bug in the upstream `mem0/openmemory-mcp` image itself
(`routers/memories.py`'s `list_memories`), not something this Kit's patches
touch or introduce: the endpoint outer-joins `App`/`Category` for filtering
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
curl -sS -X POST http://localhost:8765/api/v1/memories/filter \
  -H "Content-Type: application/json" \
  -d '{"user_id":"default_user","page":1,"size":20}'
```
`scripts/test-mem0.sh` already uses this endpoint for its read-back step.
