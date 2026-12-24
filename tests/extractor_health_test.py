"""Tests web-extractor/main.py with a fake browser; only outside modules are stubbed."""

import asyncio
import importlib.util
import sys
import types
from pathlib import Path

sys.dont_write_bytecode = True


def stub(name: str, **attrs: object) -> None:
    module = types.ModuleType(name)
    module.__dict__.update(attrs)
    sys.modules[name] = module


class FakeApp:
    def __init__(self, **kwargs):
        pass

    def get(self, *args, **kwargs):
        return lambda func: func

    post = get


class FakeHTTPException(Exception):
    def __init__(self, status_code, detail=None):
        super().__init__(detail)
        self.status_code = status_code


class FakeJSONResponse:
    def __init__(self, content=None, status_code=200):
        self.content = content
        self.status_code = status_code


class FakePage:
    def __init__(self, close_fails):
        self.close_fails = close_fails
        self.close_calls = 0

    async def goto(self, url, **kwargs):
        pass

    async def content(self):
        return "<p>x</p>"

    async def title(self):
        return "title"

    async def close(self):
        self.close_calls += 1
        if self.close_fails:
            raise RuntimeError("close failed")


class FakeBrowser:
    def __init__(self, dead=False, close_fails=False, pages_left=None):
        self.dead = dead
        self.close_fails = close_fails
        self.pages_left = pages_left  # the connection drops when these are used up
        self.connected = True
        self.pages = []

    def is_connected(self):
        return self.connected

    async def new_page(self):
        if self.pages_left == 0:
            self.connected = False
        if self.dead or not self.connected:
            raise RuntimeError("browser gone")
        if self.pages_left is not None:
            self.pages_left -= 1
        page = FakePage(self.close_fails)
        self.pages.append(page)
        return page


stub("playwright")
stub("playwright.async_api", async_playwright=None, Browser=FakeBrowser)
stub("trafilatura", extract=lambda *args, **kwargs: "text")
stub("fastapi", FastAPI=FakeApp, HTTPException=FakeHTTPException)
stub("fastapi.responses", JSONResponse=FakeJSONResponse)

MAIN_PY = Path(__file__).resolve().parent.parent / "web-extractor" / "main.py"
spec = importlib.util.spec_from_file_location("extractor_main", MAIN_PY)
main = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = main
spec.loader.exec_module(main)


async def new_page_failure_gives_one_error_per_address() -> None:
    main._browser = FakeBrowser(dead=True)
    urls = ["http://c", "http://a", "http://b"]
    results = await main.load_urls(main.LoadRequest(urls=urls))
    assert [d.metadata["source"] for d in results] == urls, results
    assert all(d.page_content == "" for d in results), results
    assert all("browser gone" in d.metadata["error"] for d in results), results


async def close_failure_keeps_the_result() -> None:
    main._browser = FakeBrowser(close_fails=True)
    result = await main.fetch_and_extract("http://a")
    assert result.page_content == "text", result
    assert result.metadata == {"source": "http://a", "title": "title"}, result
    assert [p.close_calls for p in main._browser.pages] == [1]


async def normal_fetch_closes_its_page() -> None:
    main._browser = FakeBrowser()
    result = await main.fetch_and_extract("http://a")
    assert result.page_content == "text", result
    assert [p.close_calls for p in main._browser.pages] == [1]


class FakeServer:
    """Stands in for async_playwright() and the Playwright server behind it."""

    def __init__(self, up=True):
        self.up = up
        self.connects = 0
        self.chromium = self

    async def start(self):
        return self

    async def stop(self):
        pass

    async def connect(self, ws_endpoint, **kwargs):
        self.connects += 1
        await asyncio.sleep(0.01)
        if not self.up:
            raise RuntimeError("server down")
        return FakeBrowser()


def fresh_start(server: FakeServer) -> None:
    main.async_playwright = lambda: server
    main._browser = None
    main._playwright_ctx = None
    main._retry_at = 0.0
    main._connect_lock = asyncio.Lock()


async def load_after_a_drop_reconnects() -> None:
    server = FakeServer()
    fresh_start(server)
    req = main.LoadRequest(urls=["http://a"])
    await main.load_urls(req)
    await main.load_urls(req)
    assert server.connects == 1, server.connects
    main._browser.connected = False
    results = await main.load_urls(req)
    assert results[0].page_content == "text", results
    assert server.connects == 2, server.connects


async def drop_mid_batch_gives_one_error_per_address() -> None:
    fresh_start(FakeServer(up=False))
    main._browser = FakeBrowser(pages_left=1)
    urls = ["http://d", "http://c", "http://a", "http://b"]
    results = await main.load_urls(main.LoadRequest(urls=urls))
    assert [d.metadata["source"] for d in results] == urls, results
    assert results[0].page_content == "text", results
    assert all(d.metadata.get("error") for d in results[1:]), results


async def parallel_calls_after_a_drop_connect_once() -> None:
    server = FakeServer()
    fresh_start(server)
    main._browser = FakeBrowser()
    main._browser.connected = False
    browsers = await asyncio.gather(*(main.get_browser() for _ in range(5)))
    assert server.connects == 1, server.connects
    assert all(b is main._browser for b in browsers), browsers


async def server_down_means_one_attempt_then_recovery() -> None:
    server = FakeServer(up=False)
    fresh_start(server)
    results = await asyncio.gather(*(main.fetch_and_extract("http://a") for _ in range(20)))
    assert server.connects == 1, server.connects
    assert len(results) == 20 and all(d.metadata.get("error") for d in results), results
    req = main.LoadRequest(urls=["http://a"])
    try:
        await main.load_urls(req)
    except FakeHTTPException as e:
        assert e.status_code == 503, e.status_code
    else:
        raise AssertionError("no 503 while the server is down")
    server.up = True
    main._retry_at = 0.0  # the pause is over
    results = await main.load_urls(req)
    assert results[0].page_content == "text", results


async def health_follows_the_browser() -> None:
    server = FakeServer(up=False)
    fresh_start(server)
    down = await main.health()
    assert down.status_code == 503, down.status_code
    assert down.content["browser_connected"] is False, down.content
    server.up = True
    main._retry_at = 0.0  # the pause is over
    back = await main.health()
    assert back == {"status": "ok", "browser_connected": True}, back
    server.up = False
    main._browser.connected = False
    dropped = await main.health()
    assert dropped.status_code == 503, dropped.status_code


def run() -> int:
    failed = 0
    for case in (
        new_page_failure_gives_one_error_per_address,
        close_failure_keeps_the_result,
        normal_fetch_closes_its_page,
        load_after_a_drop_reconnects,
        drop_mid_batch_gives_one_error_per_address,
        parallel_calls_after_a_drop_connect_once,
        server_down_means_one_attempt_then_recovery,
        health_follows_the_browser,
    ):
        try:
            asyncio.run(case())
        except Exception as e:
            print(f"FAIL {case.__name__}: {e!r}")
            failed += 1
        else:
            print(f"ok   {case.__name__}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(run())
