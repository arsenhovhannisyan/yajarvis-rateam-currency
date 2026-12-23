"""rateam-svc tests over real TCP sockets (allowlist, token, cache/stale, caps, deadlines)."""
import http.client
import http.server
import json
import os
import socket
import sys
import tempfile
import threading
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "svc"))
import rateam_svc as svc  # noqa: E402

FIX = os.path.join(HERE, "fixtures")
TOKEN = "t" * 40
with open(os.path.join(FIX, "banks_ru.rsc"), encoding="utf-8") as _f:
    RSC_RU = _f.read()
with open(os.path.join(FIX, "banks_en.rsc"), encoding="utf-8") as _f:
    RSC_EN = _f.read()
with open(os.path.join(FIX, "api_rates_bank.json"), encoding="utf-8") as _f:
    API_JSON = _f.read()


class Clock:
    def __init__(self, t=1798050000.0):
        self.t = t

    def __call__(self):
        return self.t


class FakeUpstream:
    """Injectable fetch(url, headers, deadline) with per-URL behaviour + call log."""

    def __init__(self):
        self.calls = []
        self.fail_rsc = False
        self.fail_api = False
        self.delay = 0.0
        self.lock = threading.Lock()

    def __call__(self, url, headers, deadline):
        with self.lock:
            self.calls.append(url)
        if self.delay:
            time.sleep(self.delay)
        if "/api/rates" in url:
            if self.fail_api:
                raise svc.FetchError("api down")
            return API_JSON
        if self.fail_rsc:
            raise svc.FetchError("rsc down")
        if "/ru/" in url:
            return RSC_RU
        if "/en/" in url:
            return RSC_EN
        raise svc.FetchError("hy down")

    def rate_calls(self):
        return [u for u in self.calls if "/ru/" in u or "/api/" in u]


def make_cache(up=None, clock=None, **kw):
    kw.setdefault("background_names", False)
    return svc.RateCache(fetch=up or FakeUpstream(), clock=clock or Clock(), **kw)


class CacheTests(unittest.TestCase):
    def test_fresh_then_ttl_then_stale_on_error(self):
        up, clk = FakeUpstream(), Clock()
        c = make_cache(up, clk)
        p = c.get()
        self.assertEqual(len(p["banks"]), 17)
        self.assertFalse(p["stale"])
        self.assertEqual(p["via"], "rsc")
        self.assertIsNone(p["last_error"])
        self.assertEqual(len(up.rate_calls()), 1)

        clk.t += 599
        self.assertFalse(c.get()["stale"])
        self.assertEqual(len(up.rate_calls()), 1)  # served from cache

        clk.t += 2  # past TTL, upstream fully down -> last good data, stale
        up.fail_rsc = up.fail_api = True
        p = c.get()
        self.assertTrue(p["stale"])
        self.assertEqual(len(p["banks"]), 17)
        self.assertIn("rsc down", p["last_error"])
        self.assertIn("api down", p["last_error"])
        n = len(up.rate_calls())

        clk.t += 30  # inside retry backoff: no upstream call, instant stale answer
        self.assertTrue(c.get()["stale"])
        self.assertEqual(len(up.rate_calls()), n)

        clk.t += 31  # backoff over, upstream back
        up.fail_rsc = up.fail_api = False
        p = c.get()
        self.assertFalse(p["stale"])
        self.assertIsNone(p["last_error"])
        self.assertEqual(p["age_s"], 0)

    def test_fallback_to_api_keeps_known_names(self):
        up, clk = FakeUpstream(), Clock()
        c = make_cache(up, clk)
        c.get()
        clk.t += 601
        up.fail_rsc = True
        p = c.get()
        self.assertEqual(p["via"], "api")
        self.assertFalse(p["stale"])
        ard = next(b for b in p["banks"] if b["code"] == "ardshinbank")
        self.assertEqual(ard["name_ru"], "Ардшинбанк")

    def test_fallback_to_api_without_names_uses_code(self):
        up = FakeUpstream()
        up.fail_rsc = True
        p = make_cache(up).get()
        self.assertEqual(p["via"], "api")
        fb = next(b for b in p["banks"] if b["code"] == "fast-bank")
        self.assertEqual(fb["name_ru"], "Fast Bank")

    def test_no_data_and_upstream_down_returns_none(self):
        up = FakeUpstream()
        up.fail_rsc = up.fail_api = True
        c = make_cache(up)
        self.assertIsNone(c.get())
        self.assertIn("rsc down", c.last_error)

    def test_single_flight_under_concurrency(self):
        up = FakeUpstream()
        up.delay = 0.3
        c = make_cache(up, names_ttl=10 ** 9)
        c.names_at = c.clock()  # names considered fresh -> only rate fetches counted
        results = []
        ts = [threading.Thread(target=lambda: results.append(c.get())) for _ in range(12)]
        for t in ts:
            t.start()
        for t in ts:
            t.join(5)
        self.assertEqual(len(results), 12)
        self.assertTrue(all(r and len(r["banks"]) == 17 for r in results))
        self.assertEqual(len(up.calls), 1)

    def test_slow_upstream_does_not_block_when_stale_data_exists(self):
        up, clk = FakeUpstream(), Clock()
        c = make_cache(up, clk, wait_s=0.2)
        c.get()
        clk.t += 601
        up.delay = 1.0  # rate.am slow: refresh takes 1 s
        t = time.monotonic()
        p = c.get()
        self.assertLess(time.monotonic() - t, 0.6)  # answered from old data after wait_s
        self.assertTrue(p["stale"])
        self.assertEqual(len(p["banks"]), 17)
        time.sleep(1.2)  # background refresh finishes
        p = c.get()
        self.assertFalse(p["stale"])
        self.assertEqual(len(up.rate_calls()), 2)  # exactly one extra refresh

    def test_first_request_waits_for_data(self):
        up = FakeUpstream()
        up.delay = 0.5
        p = make_cache(up, wait_s=0.1).get()  # no data yet -> waits for the fetch, not wait_s
        self.assertIsNotNone(p)
        self.assertFalse(p["stale"])

    def test_names_refresh_failure_retries_after_ttl_not_a_day(self):
        up, clk = FakeUpstream(), Clock()
        c = make_cache(up, clk)
        c.get()  # en ok, hy fails
        self.assertEqual(c.names["en"]["ardshinbank"], "Ardshinbank")
        self.assertEqual(c.names["hy"], {})
        calls = len(up.calls)
        clk.t += 601
        c.get()
        self.assertGreater(len([u for u in up.calls[calls:] if "/hy/" in u]), 0)

    def test_payload_uses_language_names_and_drops_outliers(self):
        p = make_cache().get()
        ard = next(b for b in p["banks"] if b["code"] == "ardshinbank")
        self.assertEqual((ard["name"], ard["name_ru"]), ("Ardshinbank", "Ардшинбанк"))
        conv = next(b for b in p["banks"] if b["code"] == "konvers-bank")
        self.assertNotIn("card", conv["rates"]["USD"])


class ServerHarness:
    def __init__(self, allow=("127.0.0.1",), max_inflight=16, cache=None):
        self.up = FakeUpstream()
        self.cache = cache or make_cache(self.up)
        self.srv = svc.Server(("127.0.0.1", 0), svc.Handler, allow=set(allow), token=TOKEN,
                              cache=self.cache, max_inflight=max_inflight)
        self.port = self.srv.server_address[1]
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()

    def close(self):
        self.srv.shutdown()
        self.srv.server_close()

    def request(self, path="/rates", token=TOKEN, method="GET", source="127.0.0.1", headers=None):
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10, source_address=(source, 0))
        h = dict(headers or {})
        if token is not None:
            h["Authorization"] = f"Bearer {token}"
        conn.request(method, path, headers=h)
        r = conn.getresponse()
        body = r.read()
        conn.close()
        return r.status, (json.loads(body) if body else None), r


class ServerTests(unittest.TestCase):
    def setUp(self):
        self.h = ServerHarness()

    def tearDown(self):
        self.h.close()

    def test_ok_with_token(self):
        st, body, r = self.h.request()
        self.assertEqual(st, 200)
        self.assertEqual(len(body["banks"]), 17)
        self.assertIn("USD", body["summary"])
        self.assertEqual(r.getheader("Cache-Control"), "no-store")

    def test_bad_missing_and_malformed_token_401_without_upstream_work(self):
        for tok, hdr in [("x" * 40, None), (TOKEN[:-1] + "u", None), (TOKEN + "x", None), ("", None),
                         (None, None), (None, {"Authorization": TOKEN}), (None, {"Authorization": "Basic " + TOKEN})]:
            st, body, r = self.h.request(token=tok, headers=hdr)
            self.assertEqual(st, 401, (tok, hdr))
            self.assertEqual(r.getheader("WWW-Authenticate"), "Bearer")
        st, _, _ = self.h.request(path="/rates?currency=" + "A" * 5000, token="bad")
        self.assertEqual(st, 401)  # auth before query validation
        self.assertEqual(self.h.up.calls, [])  # no upstream fetch for unauthenticated callers

    def test_ip_not_in_allowlist_gets_403_before_request_is_read(self):
        st, body, _ = self.h.request(source="127.0.0.2")
        self.assertEqual(st, 403)
        self.assertEqual(self.h.up.calls, [])
        st, _, _ = self.h.request(source="127.0.0.1")
        self.assertEqual(st, 200)

    def test_currency_filter_and_validation(self):
        st, body, _ = self.h.request("/rates?currency=usd,EUR")
        self.assertEqual(st, 200)
        self.assertEqual(sorted(body["summary"]), ["EUR", "USD"])
        self.assertTrue(all(set(b["rates"]) <= {"USD", "EUR"} for b in body["banks"]))
        for bad in ["US1", "USD;rm", "USDX", "%EF%BC%B5SD", "USD,EUR,GBP,CHF,CNY,AED", "USD%0A", ""]:
            st, _, _ = self.h.request("/rates?currency=" + bad)
            self.assertEqual(st, 400, bad)
        st, _, _ = self.h.request("/rates?bank=x")
        self.assertEqual(st, 400)

    def test_other_paths_and_methods(self):
        self.assertEqual(self.h.request("/")[0], 404)
        self.assertEqual(self.h.request("/rates/../etc")[0], 404)
        self.assertEqual(self.h.request(method="POST")[0], 405)
        self.assertEqual(self.h.request(method="POST", token="bad")[0], 401)

    def test_503_when_no_data(self):
        self.h.up.fail_rsc = self.h.up.fail_api = True
        st, body, r = self.h.request()
        self.assertEqual(st, 503)
        self.assertEqual(r.getheader("Retry-After"), "30")

    def test_response_and_logs_never_contain_token(self):
        import io
        buf, old = io.StringIO(), sys.stderr
        sys.stderr = buf
        try:
            for tok in (TOKEN, "bad"):
                st, body, r = self.h.request(token=tok)
                self.assertNotIn(TOKEN, json.dumps(body) + str(r.getheaders()))
            self.h.request(token=TOKEN, source="127.0.0.2")
        finally:
            sys.stderr = old
        logs = buf.getvalue()
        self.assertIn('"GET /rates HTTP/1.1" 200', logs)  # control: we did capture the request log
        self.assertIn("deny ip=127.0.0.2", logs)
        self.assertNotIn(TOKEN, logs)
        self.assertNotIn("Bearer", logs)


class CapTests(unittest.TestCase):
    def test_inflight_cap_503_and_slots_released_on_client_abort(self):
        h = ServerHarness(max_inflight=2)
        try:
            idle = []
            for _ in range(2):  # connect, send nothing: holds a slot until handler timeout or abort
                s = socket.create_connection(("127.0.0.1", h.port))
                idle.append(s)
            time.sleep(0.2)
            s3 = socket.create_connection(("127.0.0.1", h.port))
            s3.settimeout(3)
            self.assertTrue(s3.recv(100).startswith(b"HTTP/1.1 503"))
            s3.close()
            for s in idle:  # client hangs up before sending a request
                s.close()
            deadline = time.time() + 3
            while time.time() < deadline:
                try:
                    if h.request()[0] == 200:
                        break
                except (ConnectionError, http.client.HTTPException):
                    pass
                time.sleep(0.1)
            self.assertEqual(h.request()[0], 200)
            # all slots are free again: two more parallel requests still work
            self.assertEqual([h.request()[0], h.request()[0]], [200, 200])
        finally:
            h.close()


class StallingHandler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_GET(self):  # noqa: N802
        self.send_response(200 if "ok" in self.path else 500)
        self.send_header("Content-Length", "100000")
        self.end_headers()
        if "big" in self.path:
            self.wfile.write(b"x" * 100000)
            return
        for _ in range(100):  # drip one byte per 0.3 s forever-ish
            try:
                self.wfile.write(b"x")
                self.wfile.flush()
            except OSError:
                return
            time.sleep(0.3)


class DeadlineTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), StallingHandler)
        cls.srv.daemon_threads = True
        threading.Thread(target=cls.srv.serve_forever, daemon=True).start()
        cls.base = f"http://127.0.0.1:{cls.srv.server_address[1]}"

    @classmethod
    def tearDownClass(cls):
        cls.srv.shutdown()

    def test_slow_drip_body_hits_total_deadline(self):
        for path in ("/ok", "/err"):
            t = time.monotonic()
            with self.assertRaises(svc.FetchError):
                svc.http_get(self.base + path, {}, 1.5)
            self.assertLess(time.monotonic() - t, 3.0, path)

    def test_size_cap(self):
        with self.assertRaises(svc.FetchError) as cm:
            svc.http_get(self.base + "/ok-big", {}, 5, max_bytes=50000)
        self.assertIn("too large", str(cm.exception))


class TokenFileTests(unittest.TestCase):
    def test_short_or_weird_token_refused(self):
        for content in ["", "short", "a" * 31, "a" * 40 + " b", "ä" * 40]:
            with tempfile.NamedTemporaryFile("w", delete=False, encoding="utf-8") as f:
                f.write(content)
            with self.assertRaises(SystemExit):
                svc.load_token(f.name)
            os.unlink(f.name)
        with tempfile.NamedTemporaryFile("w", delete=False) as f:
            f.write("A" * 43 + "\n")
        self.assertEqual(svc.load_token(f.name), "A" * 43)
        os.unlink(f.name)


if __name__ == "__main__":
    unittest.main()
