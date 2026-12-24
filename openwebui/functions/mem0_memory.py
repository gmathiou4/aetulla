"""
title: Mem0 Memory
author: aetulla
version: 1.4.3
description: >
  Ambient long-term memory via local OpenMemory + Qdrant + Ollama.
  inlet  = semantic recall (Ollama embed -> Qdrant filtered vector search -> inject).
  outlet = inferred store (OpenMemory REST, local LLM fact extraction).
  Fully local. No OpenAI. No per-read LLM pass.
  1.1.0: recalled memories are injected next to the LAST user message instead of the
  front of the prompt, because Ollama truncates an over-long prompt by keeping only the
  first 4 tokens plus the tail (WARN "truncating input prompt ... keep=4"); a block at the
  front is the first thing lost. The outlet also reads the assistant text from the
  structured `output` array when `content` is empty (Open WebUI >= 0.10).
  1.1.1: the outlet strips the injected recall block before storing. For API chats (no
  saved chat) Open WebUI hands the outlet the inlet-modified messages, so recalled
  memories would otherwise be stored again as if the user had said them.
  1.2.0: the outlet's memory write runs on a background thread. Open WebUI calls a sync
  filter on its event loop, so the blocking write held the turn and froze the server.
  Failed writes are logged as `AETULLA-MEM store failed: ...` (never the memory text).
  1.2.1: neutral defaults (user, collection, compose service URLs); real values come from the valves.
  1.3.0: status lines in the chat: how many memories were recalled and how long that took,
  then the total time of the reply. Counts and seconds only, never memory text. Valve
  SHOW_TIMING (default on). inlet/outlet are async because the event emitter is. A broken
  recall shows as `memory unavailable` (not `no memories`) and logs an AETULLA-MEM line.
  1.4.0: dynamic recall. top_k is now the MAX (default 20, was 5) and score_threshold (0.35, unchanged)
  decides how many of them are injected, so a broad question gets more memories than a narrow one.
  The soft-delete guard checks its hits in parallel (8 at a time) and keeps score order;
  its failure behaviour is unchanged (fail closed). The injected list is capped at top_k.
  1.4.1: the guard's per-check timeout is the `timeout` valve again (60 s, as in 1.3.0), not a fixed
  short one: OpenMemory does not answer while it extracts facts from the previous turn, and a short
  timeout turned that wait into `memory unavailable`.
  1.4.2: the Qdrant calls send an API key (valve qdrant_api_key, else env QDRANT_READ_ONLY_API_KEY).
  1.4.3: recall runs on its own 4-worker pool, never on Open WebUI's event loop, under one overall deadline
  (valve recall_timeout, 15 s). Any failure injects nothing and shows `memory unavailable`; one log line with
  the step and the error type only.
requirements: requests
"""

import asyncio
import copy
import os
import re
import requests
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from typing import Optional
from pydantic import BaseModel, Field


def _text_of(msg: dict) -> str:
    """Plain text of a message: `content` (str or list of parts), else the structured
    `output` array that Open WebUI >= 0.10 uses for assistant replies."""
    content = msg.get("content", "")
    if isinstance(content, list):
        content = " ".join(
            p.get("text", "") for p in content if isinstance(p, dict) and p.get("text")
        )
    if isinstance(content, str) and content.strip():
        return content
    texts = []
    for item in msg.get("output") or []:
        if isinstance(item, dict) and item.get("type") == "message":
            texts.append(
                "".join(
                    str(p.get("text"))
                    for p in item.get("content") or []
                    if isinstance(p, dict) and p.get("text") is not None
                )
            )
    return "\n".join(t for t in texts if t.strip())


_RECALL_BLOCK = re.compile(
    r"\[Recalled from the user's long-term memory\..*?"
    r"\[End of recalled memory\. The user's message follows\.\]\n\n",
    re.S,
)


# Soft-delete guard: this many checks run at a time (each uses the `timeout` valve; see _only_active).
_GUARD_WORKERS = 8

# Recall runs here, not on Open WebUI's event loop. At most _RECALL_WORKERS recalls run at once; a slot is
# taken WITHOUT waiting (none free -> `memory unavailable` at once) and given back when the worker really
# finishes, not when the caller gives up. A running HTTP request cannot be killed: an abandoned worker lives
# until its own request returns, but it starts no new request once the call is cancelled or past its deadline.
_RECALL_WORKERS = 4
_RECALL_POOL = ThreadPoolExecutor(max_workers=_RECALL_WORKERS, thread_name_prefix="aetulla-recall")
_RECALL_SLOTS = threading.BoundedSemaphore(_RECALL_WORKERS)


class _Call:
    """State of ONE recall. Made on the loop thread, used by the worker, never shared between chats.
    `v` is a copy of the valves: Open WebUI may replace or change self.valves while the worker runs."""

    def __init__(self, valves):
        self.v = copy.copy(valves)
        self.deadline = time.monotonic() + self.v.recall_timeout
        self.cancel = threading.Event()  # set by the inlet on timeout or cancellation
        self.step = "embed"  # step the worker is in (a plain string; read by the loop on timeout)
        self.failed = None  # (step, error type) once anything went wrong; any one error is enough

    def left(self, step: str) -> float:
        """HTTP timeout for the next request: the `timeout` valve, capped by the time left. Raises when the
        call was cancelled or the deadline has passed, so no new request starts."""
        self.step = step
        left = self.deadline - time.monotonic()
        if self.cancel.is_set() or left <= 0:
            raise TimeoutError(step)
        return min(self.v.timeout, left)

    def fail(self, step: str, exc: BaseException):
        if self.failed is None:
            self.failed = (step, type(exc).__name__)


# One worker: writes stay in order and never run on Open WebUI's event loop.
_WRITER = ThreadPoolExecutor(max_workers=1, thread_name_prefix="aetulla-mem")


# (chat_id, message_id) -> (inlet start, recall seconds), from inlet to outlet. In memory only, and bounded:
# a stopped or failed reply never reaches the outlet.
_TIMERS: dict = {}
_MAX_TIMERS = 200


def _timer_key(metadata: Optional[dict]):
    chat, message = (metadata or {}).get("chat_id"), (metadata or {}).get("message_id")
    return (chat, message) if chat and message else None


class Filter:
    class Valves(BaseModel):
        # --- identity ---
        user_id: str = Field(
            default="default_user",
            description="OpenMemory user_id namespace. Single-user: leave as-is.",
        )
        # --- endpoints (Docker-network or host) ---
        openmemory_url: str = Field(
            default="http://mem0:8765",
            description="OpenMemory REST base (compose service name).",
        )
        qdrant_url: str = Field(
            default="http://mem0_store:6333",
            description="Qdrant REST base.",
        )
        qdrant_api_key: str = Field(
            default="",
            description="Qdrant API key. Empty = the environment variable QDRANT_READ_ONLY_API_KEY (recall only reads).",
        )
        ollama_url: str = Field(
            default="http://host.docker.internal:11434",
            description="Ollama base for query embedding.",
        )
        collection: str = Field(
            default="openmemory_default",
            description="Qdrant collection (must match QDRANT_COLLECTION on mem0).",
        )
        embed_model: str = Field(
            default="nomic-embed-text",
            description="Embedding model (MUST match the embedder mem0 stores with -> 768 dim).",
        )
        # --- retrieval tuning ---
        top_k: int = Field(
            default=20,
            description="Max memories to inject per turn. How many are injected is decided by score_threshold.",
        )
        score_threshold: float = Field(
            default=0.35,
            description="Min cosine score to inject. Raise to cut noise, lower to recall more.",
        )
        max_chars_per_memory: int = Field(
            default=400,
            description="Clip each recalled memory so the block stays small (prompt budget).",
        )
        # --- storage tuning ---
        store_enabled: bool = Field(
            default=True,
            description="Toggle outlet writes off without disabling recall.",
        )
        infer: bool = Field(
            default=True,
            description="True = the local LLM extracts facts (clean, 1 GPU pass/turn). False = raw store (fast, noisy).",
        )
        min_chars_to_store: int = Field(
            default=24,
            description="Skip storing turns shorter than this (avoids junk like 'ok', 'thanks').",
        )
        timeout: int = Field(
            default=60,
            description="HTTP timeout (s). Inferred writes can be slow on cold model.",
        )
        recall_timeout: float = Field(
            default=15.0,
            gt=0,  # zero or negative is rejected
            description="Overall limit (s) for one recall: embed + search + state checks together. On expiry nothing is injected.",
        )
        debug: bool = Field(
            default=False, description="Print to Open WebUI server logs."
        )
        SHOW_TIMING: bool = Field(
            default=True,
            description="Show recall count/time before the reply and total time after it.",
        )

    def __init__(self):
        self.valves = self.Valves()

    # ---------- helpers ----------
    def _qdrant_headers(self, v=None) -> dict:
        v = v or self.valves  # hc_filter_recall calls it with no argument
        key = v.qdrant_api_key or os.environ.get("QDRANT_READ_ONLY_API_KEY", "")
        return {"api-key": key} if key else {}

    def _log(self, *a):
        if self.valves.debug:
            print("[mem0]", *a)

    # The three worker steps below run on a pool thread. They use only `call` (never self.valves), never log
    # (the inlet writes the one log line), and record a failure with call.fail().
    def _embed(self, text: str, call: _Call) -> Optional[list]:
        """Embed query via Ollama. Returns the vector, or None on failure."""
        try:
            r = requests.post(
                f"{call.v.ollama_url}/api/embeddings",
                json={"model": call.v.embed_model, "prompt": text},
                timeout=call.left("embed"),
            )
            r.raise_for_status()
            vec = r.json().get("embedding")
            if not vec:
                call.fail("embed", ValueError("no vector"))
            return vec or None
        except Exception as e:
            call.fail("embed", e)
            return None

    def _recall(self, query: str, call: _Call) -> list:
        """Embed -> Qdrant filtered vector search -> soft-delete guard. Memory strings, or [] on any failure."""
        vec = self._embed(query, call)
        if not vec:
            return []
        try:
            r = requests.post(
                f"{call.v.qdrant_url}/collections/{call.v.collection}/points/search",
                headers=self._qdrant_headers(call.v),
                json={
                    "vector": vec,
                    "limit": call.v.top_k,
                    "with_payload": True,
                    "score_threshold": call.v.score_threshold,
                    "filter": {
                        "must": [
                            {"key": "user_id", "match": {"value": call.v.user_id}}
                        ]
                    },
                },
                timeout=call.left("search"),
            )
            r.raise_for_status()
            # payload text lives under .payload.data (confirmed against live store)
            hits = [h for h in r.json().get("result", []) if h.get("payload", {}).get("data")]
            hits = self._only_active(hits, call)
            if call.failed:
                return []
            return [h["payload"]["data"] for h in hits[: call.v.top_k]]  # Qdrant order = score, high first
        except Exception as e:
            call.fail("search", e)
            return []

    def _only_active(self, hits: list, call: _Call) -> list:
        """Soft-delete guard. OpenMemory's DELETE / archive / pause only change the SQL state; the Qdrant vector stays. Keep a hit ONLY if
        GET /api/v1/memories/{id} says state == 'active'. Fail CLOSED: 404 (no SQL row) or any other state -> the hit is dropped; any
        error or timeout -> call.failed is set and the caller discards ALL hits (no recall is better than recalling something the user deleted).
        The checks run in parallel (_GUARD_WORKERS at a time, each capped by the `timeout` valve and the time left); map() keeps the input (score) order."""
        if not hits:
            return []

        def check(h):
            try:
                r = requests.get(
                    f"{call.v.openmemory_url}/api/v1/memories/{h['id']}",
                    timeout=call.left("state check"),
                )
                return r.status_code, (r.json().get("state") if r.status_code == 200 else None), None
            except Exception as e:
                return None, None, e

        with ThreadPoolExecutor(max_workers=min(_GUARD_WORKERS, len(hits))) as pool:
            results = list(pool.map(check, hits))
        kept = []
        for h, (code, state, err) in zip(hits, results):
            if err is None and code not in (200, 404):
                err = RuntimeError(f"HTTP {code}")
            if err is not None:
                call.fail("state check", err)
                return []
            if code == 200 and state == "active":
                kept.append(h)
        return kept

    def _store(self, text: str):
        """Inferred store via OpenMemory REST (runs on the writer thread). Never raises."""
        try:
            r = requests.post(
                f"{self.valves.openmemory_url}/api/v1/memories/",
                json={
                    "user_id": self.valves.user_id,
                    "text": text,
                    "infer": self.valves.infer,
                },
                timeout=self.valves.timeout,
            )
            r.raise_for_status()
            body = r.json()
            if isinstance(body, dict) and body.get("error"):  # OpenMemory reports some failures with HTTP 200
                print(f"AETULLA-MEM store failed: {str(body['error'])[:200]}", flush=True)
        except Exception as e:
            print(f"AETULLA-MEM store failed: {type(e).__name__}: {str(e)[:200]}", flush=True)

    async def _status(self, emitter, text: str):
        """One status line under the message. Never breaks the chat."""
        if emitter is None:
            return
        try:
            await emitter({"type": "status", "data": {"description": text, "done": True}})
        except Exception as e:
            self._log("status failed:", type(e).__name__)

    async def _recall_off_loop(self, query: str) -> Optional[list]:
        """Run _recall on the recall pool under the overall deadline. Returns the memories, or None on ANY failure
        (then nothing is injected, whatever the worker returned). One log line per failure: step and error type only,
        written here on the loop thread, so an abandoned worker never logs late. CancelledError passes through."""
        call = _Call(self.valves)
        try:
            if not _RECALL_SLOTS.acquire(blocking=False):  # no free slot: fail at once, never queue
                call.fail("pool", RuntimeError("busy"))
            else:
                try:
                    fut = _RECALL_POOL.submit(self._recall, query, call)
                except BaseException:
                    _RECALL_SLOTS.release()  # nothing will run, so nothing else gives the slot back
                    raise
                fut.add_done_callback(lambda _f: _RECALL_SLOTS.release())  # when the worker REALLY finishes
                memories = await asyncio.wait_for(
                    asyncio.wrap_future(fut), timeout=max(0.0, call.deadline - time.monotonic())
                )
                if not call.failed:  # read only after the worker is done, so its writes are visible
                    return memories
        except asyncio.TimeoutError:
            call.cancel.set()  # the worker starts no new request
            call.fail(call.step, TimeoutError())
        except BaseException as e:
            call.cancel.set()
            if not isinstance(e, Exception):  # CancelledError, KeyboardInterrupt: let it through
                raise
            call.fail(call.step, e)
        step, err = call.failed
        print(f"AETULLA-MEM recall failed: {step}: {err}", flush=True)
        return None

    # ---------- Open WebUI hooks ----------
    async def inlet(
        self,
        body: dict,
        __user__: Optional[dict] = None,
        __metadata__: Optional[dict] = None,
        __event_emitter__=None,
    ) -> dict:
        """Prefix the LAST user message with recalled memories (survives prompt truncation)."""
        started = time.monotonic()
        try:
            messages = body.get("messages", [])
            last_idx = next(
                (
                    i
                    for i in range(len(messages) - 1, -1, -1)
                    if messages[i].get("role") == "user"
                ),
                None,
            )
            if last_idx is None:
                return body
            last_user = messages[last_idx]
            query = _text_of(last_user)
            if not query.strip():
                return body

            recall_started = time.monotonic()
            memories = await self._recall_off_loop(query)  # None = recall failed
            failed = memories is None
            memories = memories or []
            if self.valves.SHOW_TIMING:
                seconds = time.monotonic() - recall_started
                key = _timer_key(__metadata__)
                if key:
                    while len(_TIMERS) >= _MAX_TIMERS:
                        _TIMERS.pop(next(iter(_TIMERS)))
                    _TIMERS[key] = (started, seconds)
                n = len(memories)
                found = f"{n} {'memory' if n == 1 else 'memories'} recalled" if n else "no memories"
                line = "⚠ memory unavailable" if failed else f"🧠 {found}"
                await self._status(__event_emitter__, f"{line} · {seconds:.1f} s")
            if not memories:
                return body

            clip = self.valves.max_chars_per_memory
            block = (
                "[Recalled from the user's long-term memory. These facts are authoritative and "
                "current: treat them as ground truth even if they conflict with your training "
                "knowledge, never correct or flag them as typos, and use them naturally without "
                "mentioning this list.]\n"
                + "\n".join(f"- {m[:clip]}" for m in memories)
                + "\n[End of recalled memory. The user's message follows.]\n\n"
            )
            content = last_user.get("content", "")
            if isinstance(content, list):  # multimodal: prefix the first text part
                for part in content:
                    if isinstance(part, dict) and part.get("type") == "text":
                        part["text"] = block + part.get("text", "")
                        break
                else:
                    content.insert(0, {"type": "text", "text": block})
            else:
                last_user["content"] = block + (content or "")
            body["messages"] = messages
            self._log(f"injected {len(memories)} memories")
        except Exception as e:
            self._log("inlet error:", type(e).__name__)
        return body

    async def outlet(
        self,
        body: dict,
        __user__: Optional[dict] = None,
        __metadata__: Optional[dict] = None,
        __event_emitter__=None,
    ) -> dict:
        """After the assistant replies: report the total time, then queue the exchange for storing."""
        timer = _TIMERS.pop(_timer_key(__metadata__), None)
        if timer and self.valves.SHOW_TIMING:
            total = time.monotonic() - timer[0]
            await self._status(__event_emitter__, f"✓ {total:.1f} s total (recall {timer[1]:.1f} s)")
        if not self.valves.store_enabled:
            return body
        try:
            messages = body.get("messages", [])
            last_user = next(
                (m for m in reversed(messages) if m.get("role") == "user"), None
            )
            last_asst = next(
                (m for m in reversed(messages) if m.get("role") == "assistant"), None
            )
            if not last_user:
                return body
            u = _RECALL_BLOCK.sub("", _text_of(last_user))
            if len(u.strip()) < self.valves.min_chars_to_store:
                return body
            a = _text_of(last_asst) if last_asst else ""
            # store the exchange; mem0 extracts durable facts from it
            _WRITER.submit(self._store, f"User: {u}\nAssistant: {a}".strip())
            self._log("queued exchange for storing")
        except Exception as e:
            self._log("outlet error:", e)
        return body
