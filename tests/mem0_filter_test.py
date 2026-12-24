"""Tests for openwebui/functions/mem0_memory.py (Y-143: recall must not block Open WebUI's event loop).

Run: PYTHONPATH=$PWD python3 tests/mem0_filter_test.py

The REAL Filter is exec'd from the source file, exactly as hc_filter_recall and Open WebUI load it. Only the
network (`requests`) is replaced by a fake that routes by URL. "Slow" means BLOCKED on a threading.Event that
the test releases itself (the Event.wait cap is only a safety net so unfixed code can finish; it is never the
thing that makes a passing test pass). Every blocker is released in cleanup.
"""
import asyncio
import contextlib
import copy
import io
import json
import sys
import threading
import time
import types
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "openwebui" / "functions" / "mem0_memory.py"
FIXTURE = ROOT / "installer" / "fixtures" / "mem0_memory_function.json"

# Safety net for a blocked fake request: on unfixed code the blocked call runs ON the event loop, so it
# must end by itself. Long enough to be unmistakable (>> TICK_LIMIT), short enough to keep the suite fast.
CAP = 0.8
TICK = 0.01
TICK_LIMIT = 0.25  # a healthy loop never gaps this much; a stalled one gaps ~CAP
SHORT = 0.15  # recall_timeout used where the deadline is meant to fire
SECRET = "sk-FAKE-SECRET-0123456789"


class Resp:
    def __init__(self, status=200, data=None, bad_json=False):
        self.status_code, self._data, self._bad = status, data, bad_json

    def json(self):
        if self._bad:
            raise ValueError("Expecting value: " + SECRET)
        return self._data

    def raise_for_status(self):
        if self.status_code >= 400:
            raise RuntimeError(f"HTTP {self.status_code} {SECRET}")


class Blocker:
    """A fake request handler that blocks until released. Ignores the HTTP timeout on purpose."""

    def __init__(self, then=None):
        self.release = threading.Event()
        self.reached = threading.Event()
        self.count = 0
        self._lock = threading.Lock()
        self.then = then  # what to answer after release: callable(url, kw) -> Resp

    def __call__(self, url, kw):
        with self._lock:
            self.count += 1
        self.reached.set()
        self.release.wait(CAP)
        return self.then(url, kw) if self.then else None  # None -> default answer


class Net:
    """Fake `requests`. handlers[route] = callable(url, kw) -> Resp | None (None = default). Records calls."""

    def __init__(self):
        self.handlers = {}
        self.calls = []
        self._lock = threading.Lock()
        self.hits = [{"id": "m1", "payload": {"data": "likes tea"}}]
        self.states = {}  # id -> (status, state)

    def _route(self, url):
        if url.endswith("/api/embeddings"):
            return "embed"
        if url.endswith("/points/search"):
            return "search"
        return "state"

    def _do(self, url, kw):
        route = self._route(url)
        with self._lock:
            self.calls.append((route, kw.get("timeout"), url, kw.get("json")))
        h = self.handlers.get(route)
        out = h(url, kw) if h else None
        if out is not None:
            return out
        if route == "embed":
            return Resp(200, {"embedding": [0.1, 0.2, 0.3]})
        if route == "search":
            return Resp(200, {"result": self.hits})
        mid = url.rsplit("/", 1)[1]
        status, state = self.states.get(mid, (200, "active"))
        return Resp(status, {"state": state} if status == 200 else {})

    def post(self, url, json=None, headers=None, timeout=None):
        return self._do(url, {"json": json, "headers": headers, "timeout": timeout})

    def get(self, url, timeout=None):
        return self._do(url, {"timeout": timeout})

    def count(self, route):
        with self._lock:
            return sum(1 for c in self.calls if c[0] == route)


class FakeClock:
    def __init__(self):
        self.t = 1000.0

    def monotonic(self):
        return self.t


def _body(text="what tea do I like?"):
    return {"messages": [{"role": "user", "content": text}]}


class FilterCase(unittest.TestCase):
    def setUp(self):
        self.net = Net()
        self._old_requests = sys.modules.get("requests")
        sys.modules["requests"] = self.net  # the filter does `import requests`
        self.addCleanup(self._restore_requests)
        self.ns = {"__name__": "mem0_memory_under_test"}
        exec(compile(SRC.read_text(), "mem0_memory", "exec"), self.ns)  # as Open WebUI loads it
        self.blockers = []
        self.addCleanup(self._drain)
        self.out = io.StringIO()
        self._redirect = contextlib.redirect_stdout(self.out)
        self._redirect.__enter__()
        self.addCleanup(self._redirect.__exit__, None, None, None)

    def _restore_requests(self):
        if self._old_requests is None:
            sys.modules.pop("requests", None)
        else:
            sys.modules["requests"] = self._old_requests

    def _drain(self):
        for b in self.blockers:
            b.release.set()
        pool = self.ns.get("_RECALL_POOL")
        if pool is not None:
            pool.shutdown(wait=True)  # joins the workers: late work is finished before the next test

    def blocker(self, route, then=None):
        b = Blocker(then)
        self.blockers.append(b)
        self.net.handlers[route] = b
        return b

    def make(self, **valves):
        f = self.ns["Filter"]()
        # Valves(**x) ignores unknown keys, so on 1.4.2 (no recall_timeout) this still builds.
        f.valves = f.Valves(**valves)
        return f

    def lines(self):
        return [l for l in self.out.getvalue().splitlines() if l.startswith("AETULLA-MEM")]

    async def with_ticker(self, coro_fn):
        """Start a ticker on the loop, let it tick, run coro_fn(), return (result, max_gap, ticks_before)."""
        gaps, state = [], {"stop": False}

        async def ticker():
            last = time.monotonic()
            while not state["stop"]:
                await asyncio.sleep(TICK)
                now = time.monotonic()
                gaps.append(now - last)
                last = now

        task = asyncio.ensure_future(ticker())
        while len(gaps) < 5:  # the ticker is running BEFORE anything blocks
            await asyncio.sleep(TICK)
        before = len(gaps)
        gaps.clear()
        try:
            result = await coro_fn()
            await asyncio.sleep(TICK * 3)
        finally:
            state["stop"] = True
            await task
        return result, (max(gaps) if gaps else 0.0), before

    async def wait_for_event(self, ev, limit=3.0):
        end = time.monotonic() + limit
        while not ev.is_set() and time.monotonic() < end:
            await asyncio.sleep(TICK)
        return ev.is_set()


class Recall(FilterCase):
    # ---- 1. the loop stays alive while recall is blocked (embed, search, state check) ----
    def _loop_alive(self, route):
        if route == "state":
            self.net.hits = [{"id": "m1", "payload": {"data": "a"}}, {"id": "m2", "payload": {"data": "b"}}]
        b = self.blocker(route)
        f = self.make(recall_timeout=SHORT)
        body, statuses = _body(), []

        async def emit(ev):
            statuses.append(ev["data"]["description"])

        async def go():
            return await f.inlet(body, {"id": "u"}, {"chat_id": "c", "message_id": "m"}, emit)

        _, gap, before = asyncio.run(self.with_ticker(go))
        self.assertGreaterEqual(before, 5, "ticker did not run before the block")
        self.assertTrue(b.reached.is_set(), f"the {route} step was never reached")
        self.assertLess(gap, TICK_LIMIT, f"event loop stalled {gap:.2f}s while {route} was blocked")
        self.assertIn("memory unavailable", statuses[0])

    def test_loop_alive_embed(self):
        self._loop_alive("embed")

    def test_loop_alive_search(self):
        self._loop_alive("search")

    def test_loop_alive_state_check(self):
        self._loop_alive("state")

    # ---- 2. a worker that ignores its HTTP timeout ----
    def test_stuck_worker_inlet_returns_on_time_and_nothing_is_injected_later(self):
        for debug in (False, True):
            with self.subTest(debug=debug):
                self.out.seek(0)
                self.out.truncate()
                b = self.blocker("embed")
                f = self.make(recall_timeout=SHORT, debug=debug)
                body, statuses = _body(), []
                before = copy.deepcopy(body)
                meta = {"chat_id": "c", "message_id": "m-%s" % debug}

                async def emit(ev):
                    statuses.append(ev["data"]["description"])

                t0 = time.monotonic()
                out = asyncio.run(f.inlet(body, {"id": "u"}, meta, emit))
                took = time.monotonic() - t0
                self.assertTrue(b.reached.is_set())
                self.assertLess(took, SHORT + 0.2, f"inlet took {took:.2f}s, deadline {SHORT}s")
                self.assertEqual(out, before)
                self.assertEqual(len(self.lines()), 1)
                self.assertIn("embed", self.lines()[0])
                self.assertIn("memory unavailable", statuses[0])
                self.assertIn(("c", "m-%s" % debug), self.ns["_TIMERS"], "timeout path must register the round-trip timer")
                seen = self.out.getvalue()
                b.release.set()  # now the abandoned worker finishes
                self.ns["_RECALL_POOL"].shutdown(wait=True)
                self.assertEqual(out, before, "late result must not change the body")
                self.assertEqual(self.out.getvalue(), seen, "abandoned worker must not log late lines")
                self.assertEqual(self.net.count("search"), 0, "abandoned worker must not start a new request")
                # a fresh filter for the next subTest
                self.setUp_again()

    def setUp_again(self):
        self._drain()
        self.ns = {"__name__": "mem0_memory_under_test"}
        exec(compile(SRC.read_text(), "mem0_memory", "exec"), self.ns)
        self.net.handlers.clear()
        self.net.calls.clear()

    # ---- 3. all 4 slots busy: the next call fails at once and never runs; recovery after release ----
    def test_saturation_fails_fast_and_recovers(self):
        async def main():
            b = self.blocker("embed")
            f = self.make(recall_timeout=5)
            statuses = []

            async def emit(ev):
                statuses.append(ev["data"]["description"])

            tasks = [asyncio.ensure_future(f.inlet(_body(f"q{i}"), {"id": "u"}, None, None)) for i in range(4)]
            end = time.monotonic() + 3
            while b.count < 4 and time.monotonic() < end:
                await asyncio.sleep(TICK)
            self.assertEqual(b.count, 4, "4 recalls should be running")
            t0 = time.monotonic()
            body5 = _body("q5")
            meta = {"chat_id": "c", "message_id": "sat"}
            out5 = await f.inlet(body5, {"id": "u"}, meta, emit)
            self.assertLess(time.monotonic() - t0, 0.1, "5th call must fail at once")
            self.assertEqual(out5, _body("q5"))
            self.assertIn("memory unavailable", statuses[0])
            self.assertEqual(b.count, 4, "5th call must never run")
            self.assertIn(("c", "sat"), self.ns["_TIMERS"], "saturation path must register the round-trip timer")
            b.release.set()
            outs = await asyncio.gather(*tasks)
            for o in outs:
                self.assertIn("Recalled from the user's long-term memory", o["messages"][0]["content"])

        asyncio.run(main())

    def test_recovers_after_saturation(self):
        async def main():
            b = self.blocker("embed")
            f = self.make(recall_timeout=5)
            tasks = [asyncio.ensure_future(f.inlet(_body(f"q{i}"), {"id": "u"})) for i in range(4)]
            end = time.monotonic() + 3
            while b.count < 4 and time.monotonic() < end:
                await asyncio.sleep(TICK)
            self.assertEqual(b.count, 4)
            failed = await f.inlet(_body("x"), {"id": "u"})
            self.assertNotIn("Recalled", failed["messages"][0]["content"])
            b.release.set()
            await asyncio.gather(*tasks)
            self.net.handlers.pop("embed")
            ok = await f.inlet(_body("again"), {"id": "u"})
            self.assertIn("Recalled", ok["messages"][0]["content"])

        asyncio.run(main())

    # ---- 4. cancelled during embed: CancelledError passes through, no search follows ----
    def test_cancel_during_embed_propagates_and_stops_work(self):
        async def main():
            b = self.blocker("embed")
            f = self.make(recall_timeout=5)
            body = _body()
            before = copy.deepcopy(body)
            task = asyncio.ensure_future(f.inlet(body, {"id": "u"}))
            self.assertTrue(await self.wait_for_event(b.reached))
            task.cancel()
            with self.assertRaises(asyncio.CancelledError):
                await task
            b.release.set()
            return body, before

        body, before = asyncio.run(main())
        self.ns["_RECALL_POOL"].shutdown(wait=True)
        self.assertEqual(self.net.count("search"), 0, "no search request after cancellation")
        self.assertEqual(body, before)

    # ---- 5. embed and search each fit the limit, together they do not: total limit wins ----
    def test_total_deadline_wins_and_search_gets_only_the_time_left(self):
        clock = FakeClock()
        self.ns["time"] = types.SimpleNamespace(monotonic=clock.monotonic)  # the filter only uses time.monotonic
        f = self.make(recall_timeout=10, timeout=8)

        def embed(url, kw):
            clock.t += 7  # embed took 7 s: fits timeout=8 and recall_timeout=10 on its own
            return None

        def search(url, kw):
            clock.t += 5  # search would fit timeout=8, but only 3 s of the total are left
            return None

        self.net.handlers["embed"] = embed
        self.net.handlers["search"] = search
        self.net.hits = [{"id": "m1", "payload": {"data": "a"}}]
        statuses = []

        async def emit(ev):
            statuses.append(ev["data"]["description"])

        out = asyncio.run(f.inlet(_body(), {"id": "u"}, None, emit))
        timeouts = {r: t for r, t, *_ in self.net.calls}
        self.assertLessEqual(timeouts["embed"], 8)
        self.assertAlmostEqual(timeouts["search"], 3.0, places=3, msg="search must get only the time left")
        self.assertEqual(self.net.count("state"), 0, "no new request once the deadline has passed")
        self.assertNotIn("Recalled", out["messages"][0]["content"])
        self.assertIn("memory unavailable", statuses[0])

    # ---- 6. two overlapping chats, one failing ----
    def test_overlapping_chats_do_not_share_failure_state(self):
        def embed(url, kw):
            if "ALPHA" in kw["json"]["prompt"]:
                raise ConnectionError("down " + SECRET)
            return None

        self.net.handlers["embed"] = embed
        f = self.make()
        sa, sb = [], []

        async def ea(ev):
            sa.append(ev["data"]["description"])

        async def eb(ev):
            sb.append(ev["data"]["description"])

        async def main():
            return await asyncio.gather(
                f.inlet(_body("ALPHA question"), {"id": "u"}, None, ea),
                f.inlet(_body("BETA question"), {"id": "u"}, None, eb),
            )

        a, b = asyncio.run(main())
        self.assertIn("memory unavailable", sa[0])
        self.assertNotIn("Recalled", a["messages"][0]["content"])
        self.assertIn("1 memory recalled", sb[0])
        self.assertIn("likes tea", b["messages"][0]["content"])

    # ---- 7. malformed JSON, unexpected exception with a secret ----
    def test_malformed_json_gives_no_memories_one_line_no_secret(self):
        self.net.handlers["search"] = lambda u, kw: Resp(200, None, bad_json=True)
        statuses = []

        async def emit(ev):
            statuses.append(ev["data"]["description"])

        out = asyncio.run(self.make().inlet(_body(), {"id": "u"}, None, emit))
        self.assertNotIn("Recalled", out["messages"][0]["content"])
        self.assertIn("memory unavailable", statuses[0])
        self.assertEqual(len(self.lines()), 1)
        self.assertNotIn(SECRET, self.out.getvalue())
        self.assertNotIn("Expecting value", self.out.getvalue())

    def test_unexpected_exception_gives_no_memories_one_line_no_secret(self):
        for debug in (False, True):
            with self.subTest(debug=debug):
                self.setUp_again()
                self.out.seek(0)
                self.out.truncate()
                f = self.make(debug=debug)

                def boom(query, call):
                    raise RuntimeError("token=" + SECRET + " query=" + query)

                f._recall = boom
                statuses = []

                async def emit(ev):
                    statuses.append(ev["data"]["description"])

                body = _body("my private question")
                before = copy.deepcopy(body)
                out = asyncio.run(f.inlet(body, {"id": "u"}, None, emit))
                self.assertEqual(out, before)
                self.assertIn("memory unavailable", statuses[0])
                self.assertEqual(len(self.lines()), 1)
                self.assertIn("RuntimeError", self.lines()[0])
                for needle in (SECRET, "my private question"):
                    self.assertNotIn(needle, self.out.getvalue())
                    self.assertNotIn(needle, " ".join(statuses))

    # ---- findings 3/4/5: any failure discards memories, status honesty, log content ----
    def test_embed_failure_reports_unavailable_not_no_memories(self):
        self.net.handlers["embed"] = lambda u, kw: Resp(500, {})
        statuses = []

        async def emit(ev):
            statuses.append(ev["data"]["description"])

        asyncio.run(self.make().inlet(_body(), {"id": "u"}, None, emit))
        self.assertIn("memory unavailable", statuses[0])
        self.assertNotIn("no memories", statuses[0])
        self.assertEqual(len(self.lines()), 1)
        self.assertNotIn(SECRET, self.out.getvalue())

    def test_memories_returned_with_failure_flag_are_not_injected(self):
        f = self.make()

        def half(query, call):
            call.fail("search", RuntimeError("x"))
            return ["a leaked memory"]

        f._recall = half
        statuses = []

        async def emit(ev):
            statuses.append(ev["data"]["description"])

        out = asyncio.run(f.inlet(_body(), {"id": "u"}, None, emit))
        self.assertNotIn("a leaked memory", json.dumps(out))
        self.assertIn("memory unavailable", statuses[0])

    def test_state_check_error_drops_all_hits(self):  # plan case f
        self.net.hits = [{"id": "m1", "payload": {"data": "a"}}, {"id": "m2", "payload": {"data": "b"}}]
        self.net.states["m2"] = (500, None)
        statuses = []

        async def emit(ev):
            statuses.append(ev["data"]["description"])

        out = asyncio.run(self.make().inlet(_body(), {"id": "u"}, None, emit))
        self.assertNotIn("Recalled", out["messages"][0]["content"])
        self.assertIn("memory unavailable", statuses[0])
        self.assertEqual(len(self.lines()), 1)

    def test_show_timing_off_never_calls_the_emitter(self):  # plan case g, normal AND failure paths
        for fail in (False, True):
            with self.subTest(fail=fail):
                self.setUp_again()
                if fail:
                    self.net.handlers["embed"] = lambda u, kw: Resp(500, {})
                calls = []

                async def emit(ev):
                    calls.append(ev)

                f = self.make(SHOW_TIMING=False)
                asyncio.run(f.inlet(_body(), {"id": "u"}, {"chat_id": "c", "message_id": "t%s" % fail}, emit))
                self.assertEqual(calls, [])
                self.assertNotIn(("c", "t%s" % fail), self.ns["_TIMERS"])

    def test_valves_are_a_real_copy(self):
        seen = []

        def embed(url, kw):
            seen.append(url)
            f.valves.ollama_url = "http://changed:1"  # Open WebUI reassigns/changes valves mid-call
            return None

        self.net.handlers["embed"] = embed
        f = self.make(ollama_url="http://orig:1")
        asyncio.run(f.inlet(_body(), {"id": "u"}))
        self.assertTrue(seen[0].startswith("http://orig:1"))
        self.assertTrue(all("changed" not in c[2] for c in self.net.calls))

    # ---- valve ----
    def test_recall_timeout_default_and_rejects_zero_and_negative(self):
        V = self.ns["Filter"].Valves
        self.assertEqual(V().recall_timeout, 15)
        for bad in (0, -1):
            with self.assertRaises(Exception, msg=f"recall_timeout={bad} must be rejected"):
                V(recall_timeout=bad)


class Guard(FilterCase):
    # ---- plan cases d, e, h (f, g are above) ----
    def test_score_order_is_kept_when_first_state_check_is_slowest(self):  # d
        self.net.hits = [{"id": f"m{i}", "payload": {"data": f"mem{i}"}} for i in range(3)]
        first_started = threading.Event()
        others_done = threading.Event()
        done = []

        def slow_first(url, kw):
            if url.endswith("m0"):
                first_started.set()
                others_done.wait(2)  # answers last, on purpose
            else:
                done.append(url)
                if len(done) == 2:
                    others_done.set()
            return None

        self.net.handlers["state"] = slow_first
        out = asyncio.run(self.make().inlet(_body(), {"id": "u"}))
        c = out["messages"][0]["content"]
        self.assertTrue(first_started.is_set())
        self.assertLess(c.index("mem0"), c.index("mem1"))
        self.assertLess(c.index("mem1"), c.index("mem2"))

    def test_deleted_paused_and_404_hits_are_dropped(self):  # e
        self.net.hits = [{"id": i, "payload": {"data": f"mem-{i}"}} for i in ("ok", "gone", "paused", "deleted")]
        self.net.states.update({"gone": (404, None), "paused": (200, "paused"), "deleted": (200, "deleted")})
        out = asyncio.run(self.make().inlet(_body(), {"id": "u"}))
        c = out["messages"][0]["content"]
        self.assertIn("mem-ok", c)
        for n in ("mem-gone", "mem-paused", "mem-deleted"):
            self.assertNotIn(n, c)
        self.assertEqual(self.lines(), [], "404/non-active hits are normal drops, not failures")

    def test_inlet_without_emitter_injects_like_hc_filter_recall(self):  # h
        out = asyncio.run(self.make().inlet(_body(), {"id": "aetulla-healthcheck"}))
        self.assertIn("likes tea", out["messages"][0]["content"])

    def test_qdrant_headers_work_without_arguments(self):  # lib/apply.sh calls it bare
        f = self.make(qdrant_api_key="k1")
        self.assertEqual(f._qdrant_headers(), {"api-key": "k1"})


class FixtureCase(unittest.TestCase):
    def test_fixture_contains_the_full_current_filter(self):  # i
        d = json.loads(FIXTURE.read_text())
        self.assertEqual(d["content"].rstrip(), SRC.read_text().rstrip())
        self.assertEqual(FIXTURE.read_text(), json.dumps(d, indent=2) + "\n", "formatting/final newline unchanged")

    def test_filter_compiles(self):
        compile(SRC.read_text(), str(SRC), "exec")


if __name__ == "__main__":
    unittest.main(verbosity=2)
