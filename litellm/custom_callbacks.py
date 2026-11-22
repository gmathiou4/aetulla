"""LiteLLM proxy hook: (1) enforce the per-alias token cap, (2) defer GPU-alias calls while a voice/code job holds the model lock.

(1) `litellm_params.max_tokens` in config.yaml is only a DEFAULT: a client that sends a larger max_tokens wins (measured 2026-11-22). clamp() applies the cap.
(2) A voice or code job swaps the big resident model out of VRAM. A gateway call for a GPU alias that arrives meanwhile would make Ollama load that alias's model and
evict the job's model (and the job's owner reloads the resident model only AFTER the job). So while a FRESH lock exists the call is HELD here, with no Ollama request and no model
load, polling once a second, for at most AETULLA_DEFER_MAX_S (default 120 s); after that it is answered with 503 + Retry-After so the caller can retry. It is never forwarded early.
Lock contract (host script bin/aetulla-lock, mounted read-only at /locks): file model.lock holding JSON {"mode": "code"|"voice", ...}; it is FRESH while its mtime is younger than
STALE_S (180 s; the owner touches it every 30 s), so a crashed owner cannot block the gateway forever. Policy: mode code -> fast/memory/review deferred, code allowed (it is the
job's own model); mode voice (or an unreadable fresh lock) -> every alias deferred.
Not covered, by design: Hermes talks to Ollama directly, and Mem0's EMBEDDER (nomic-embed-text, 0.3 GB) also goes to Ollama directly.
CAPS must equal config.yaml's max_tokens (tests/litellm_caps_test.sh)."""
import asyncio
import json
import os
import time

from litellm.integrations.custom_logger import CustomLogger

CAPS = {"fast": 4096, "memory": 2000, "review": 16000, "code": 8192}
LOCK_FILE = os.environ.get("AETULLA_LOCK_FILE", "/locks/model.lock")
STALE_S = 180
DEFER_MAX_S = int(os.environ.get("AETULLA_DEFER_MAX_S", "120"))


def clamp(data: dict) -> dict:
    cap = CAPS.get(data.get("model"))
    if cap is None:
        return data
    given = False
    for key in ("max_tokens", "max_completion_tokens"):
        v = data.get(key)
        if v is not None:
            given = True
            if isinstance(v, int) and v > cap:
                data[key] = cap
    if not given:
        data["max_tokens"] = cap
    return data


def lock_mode(path=None, now=None):
    """None (no lock / stale) or the mode of a fresh lock ('code', 'voice', or 'unknown' for a fresh but unreadable one: be conservative)."""
    path = path or LOCK_FILE
    try:
        st = os.stat(path)
    except OSError:
        return None
    if (now if now is not None else time.time()) - st.st_mtime > STALE_S:
        return None
    try:
        with open(path) as f:
            return str(json.load(f).get("mode") or "unknown")
    except Exception:
        return "unknown"


def blocked(alias, mode):
    if mode is None or alias not in CAPS:
        return False
    if mode == "code":
        return alias != "code"
    return True                       # voice / unknown: every gateway alias would load a big model


def log(event, **kv):
    """One greppable line per event on the container's stdout:  docker logs litellm | grep AETULLA-LOCK"""
    print("AETULLA-LOCK " + event + " " + " ".join(f"{k}={v}" for k, v in kv.items()) + f" ts={int(time.time())}", flush=True)


class TokenCapHandler(CustomLogger):
    async def async_pre_call_hook(self, user_api_key_dict, cache, data, call_type):
        data = clamp(data)
        alias, waited, was_held = data.get("model"), 0, False
        while blocked(alias, lock_mode()):
            if not was_held:
                was_held = True
                log("held", alias=alias, mode=lock_mode(), max_hold_s=DEFER_MAX_S)      # first second of the hold: nothing was sent to Ollama
            if waited >= DEFER_MAX_S:
                log("503", alias=alias, mode=lock_mode(), waited_s=waited, outcome="rejected_nothing_loaded")
                from fastapi import HTTPException
                raise HTTPException(status_code=503, detail=f"model lock ({lock_mode()}) held: alias {alias!r} deferred {DEFER_MAX_S}s, nothing was loaded; retry later",
                                    headers={"Retry-After": "30"})
            await asyncio.sleep(1)
            waited += 1
        if was_held:
            log("released", alias=alias, waited_s=waited, outcome="forwarded_after_lock_released")
        return data


proxy_handler_instance = TokenCapHandler()
