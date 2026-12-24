"""
Web extractor sidecar for Open WebUI.

Receives a batch of URLs, fetches each via the existing Playwright container
(so JavaScript is executed and pages render fully), runs Trafilatura to strip
nav/footer/ads/cookie-banners, returns clean main-article text.

Contract: matches Open WebUI's ExternalWebLoader expectations.
  POST /load
  body: { "urls": ["...", ...] }   (max 20)
  returns: [ { "page_content": "...", "metadata": {...} }, ... ] in request order
"""

import asyncio
import logging
import os
import time
from contextlib import asynccontextmanager
from typing import List, Optional

import trafilatura
from fastapi import FastAPI, HTTPException
from fastapi.responses import JSONResponse
from playwright.async_api import async_playwright, Browser
from pydantic import BaseModel, Field

# ---------------------------------------------------------------------------
# Config
# ---------------------------------------------------------------------------

PLAYWRIGHT_WS = os.environ.get("PLAYWRIGHT_WS", "ws://playwright:3000/")
PAGE_TIMEOUT_MS = int(os.environ.get("PAGE_TIMEOUT_MS", "30000"))      # 30s per page
MAX_URLS_PER_BATCH = int(os.environ.get("MAX_URLS_PER_BATCH", "20"))
MAX_CONTENT_CHARS = int(os.environ.get("MAX_CONTENT_CHARS", "6000"))   # cap per-source content; prevents one mega-page from drowning out the signal
CONCURRENCY = int(os.environ.get("CONCURRENCY", "3"))                  # parallel fetches

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [%(levelname)s] %(message)s",
)
log = logging.getLogger("web-extractor")

# ---------------------------------------------------------------------------
# Models
# ---------------------------------------------------------------------------

class LoadRequest(BaseModel):
    urls: List[str] = Field(..., max_length=MAX_URLS_PER_BATCH)

class Document(BaseModel):
    page_content: str
    metadata: dict

# ---------------------------------------------------------------------------
# Playwright lifecycle — connect on demand, reuse, reconnect after a drop
# ---------------------------------------------------------------------------

CONNECT_TIMEOUT_MS = 10000
RECONNECT_PAUSE_S = 2      # after a failed attempt, waiting requests fail at once instead of queueing
_playwright_ctx = None
_browser: Optional[Browser] = None
_connect_lock = asyncio.Lock()
_retry_at = 0.0

async def get_browser() -> Browser:
    """The connected browser; reconnects after a drop, one attempt at a time."""
    global _playwright_ctx, _browser, _retry_at
    async with _connect_lock:
        if _browser is not None and _browser.is_connected():
            return _browser
        if time.monotonic() < _retry_at:
            raise RuntimeError("Playwright not connected")
        _browser = None
        try:
            if _playwright_ctx is None:
                _playwright_ctx = await async_playwright().start()
            _browser = await _playwright_ctx.chromium.connect(PLAYWRIGHT_WS, timeout=CONNECT_TIMEOUT_MS)
        except Exception as e:
            _retry_at = time.monotonic() + RECONNECT_PAUSE_S
            log.warning(f"Playwright connect to {PLAYWRIGHT_WS} failed: {e}")
            raise
        log.info("Playwright connected")
        return _browser

@asynccontextmanager
async def lifespan(app: FastAPI):
    yield  # the first request that needs the browser connects
    log.info("Shutting down")
    try:
        if _browser:
            await _browser.close()
    except Exception as e:
        log.warning(f"Browser close failed: {e}")
    if _playwright_ctx:
        await _playwright_ctx.stop()

app = FastAPI(title="web-extractor", lifespan=lifespan)

# ---------------------------------------------------------------------------
# Core: fetch one URL, extract clean text
# ---------------------------------------------------------------------------

async def fetch_and_extract(url: str) -> Document:
    """Fetch one URL via Playwright, extract main content with Trafilatura."""
    page = None
    try:
        page = await (await get_browser()).new_page()
        await page.goto(url, timeout=PAGE_TIMEOUT_MS, wait_until="domcontentloaded")
        html = await page.content()
        title = await page.title()
    except Exception as e:
        log.warning(f"Fetch failed for {url}: {e}")
        return Document(
            page_content="",
            metadata={"source": url, "title": "", "error": str(e)},
        )
    finally:
        if page is not None:
            try:
                await page.close()
            except Exception as e:
                log.warning(f"Page close failed for {url}: {e}")

    # Trafilatura does structure-aware main-content extraction.
    # Strips nav/footer/sidebar/comments/ads. Returns plain text.
    clean = trafilatura.extract(
        html,
        include_comments=False,
        include_tables=True,        # tables often hold key facts (specs, scores)
        no_fallback=False,           # if heuristics fail, fall back to basic extraction
        favor_recall=True,           # prefer keeping more content over aggressive stripping
        output_format="markdown",   # preserve table structure for infoboxes / spec tables
    )

    if not clean:
        # Trafilatura found nothing usable. Don't pass nav garbage to the LLM —
        # return empty so the RAG template's "insufficient context" rule fires.
        log.info(f"Trafilatura returned no content for {url} (page may be SPA/empty)")
        return Document(
            page_content="",
            metadata={"source": url, "title": title, "error": "no_main_content"},
        )

    if len(clean) > MAX_CONTENT_CHARS:
        clean = clean[:MAX_CONTENT_CHARS] + "\n\n[... truncated]"
        log.info(f"Truncated to {MAX_CONTENT_CHARS} chars from {url}")
    else:
        log.info(f"Extracted {len(clean)} chars from {url}")
    return Document(
        page_content=clean,
        metadata={"source": url, "title": title},
    )

# ---------------------------------------------------------------------------
# Endpoint
# ---------------------------------------------------------------------------

@app.post("/load", response_model=List[Document])
async def load_urls(req: LoadRequest):
    try:
        await get_browser()
    except Exception:
        raise HTTPException(status_code=503, detail="Playwright not connected")

    # Bounded concurrency — don't slam Playwright server with 20 parallel pages
    sem = asyncio.Semaphore(CONCURRENCY)

    async def bounded(url: str) -> Document:
        async with sem:
            return await fetch_and_extract(url)

    # Preserve request order — Open WebUI expects results[i] to match urls[i]
    results = await asyncio.gather(
        *(bounded(u) for u in req.urls),
        return_exceptions=False,
    )
    return results

@app.get("/health")
async def health():
    try:
        await get_browser()
    except Exception:
        return JSONResponse(status_code=503, content={"status": "error", "browser_connected": False})
    return {"status": "ok", "browser_connected": True}
