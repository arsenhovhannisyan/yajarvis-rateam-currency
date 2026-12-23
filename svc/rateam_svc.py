#!/usr/bin/env python3
"""rateam-svc: compact rate.am bank exchange rates for the YaJarvis speaker.

GET /rates[?currency=USD,EUR]  ->  JSON (see README.md)

Security model (in this order, before any work is done for the caller):
  1. source IP must be in the allowlist, otherwise a fixed 403 is written and
     the connection is closed without reading the request;
  2. ``Authorization: Bearer <token>`` compared with hmac.compare_digest -> 401.
Concurrency is capped (503 when over the cap) and every client socket has a
read timeout.  Upstream fetches have a total deadline and a size cap.

Stdlib only.  Run with ``python3 -I``.
"""
from __future__ import annotations

import argparse
import hmac
import http.server
import json
import os
import re
import socket
import socketserver
import sys
import threading
import time
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import rateam_parse as rp  # noqa: E402

PAGE_URL = "https://www.rate.am/{lang}/armenian-dram-exchange-rates/banks"
API_URL = "https://www.rate.am/api/rates?organizationType=BANK"
UA = ("Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) "
      "Chrome/131.0 Safari/537.36")
MAX_BODY = 4 * 1024 * 1024
CUR_PARAM_RE = re.compile(r"[A-Z]{3}(?:,[A-Z]{3}){0,4}")


def log(msg: str) -> None:
    sys.stderr.write(time.strftime("%Y-%m-%dT%H:%M:%SZ ", time.gmtime()) + msg + "\n")
    sys.stderr.flush()


# --------------------------------------------------------------------------- upstream

class FetchError(Exception):
    pass


def http_get(url: str, headers: dict, deadline_s: float, max_bytes: int = MAX_BODY) -> str:
    """GET with a *total* deadline covering connect, headers and body."""
    end = time.monotonic() + deadline_s
    req = urllib.request.Request(url, headers={"User-Agent": UA, **headers})
    try:
        with urllib.request.urlopen(req, timeout=deadline_s) as resp:  # noqa: S310 (fixed https URLs)
            if resp.status != 200:
                raise FetchError(f"HTTP {resp.status}")
            chunks, total = [], 0
            while True:
                left = end - time.monotonic()
                if left <= 0:
                    raise FetchError("deadline exceeded while reading body")
                try:
                    resp.fp.raw._sock.settimeout(min(left, 5.0))  # type: ignore[attr-defined]
                except AttributeError:
                    pass
                chunk = resp.read1(65536)  # at most one recv: the deadline check runs between recvs
                if not chunk:
                    break
                total += len(chunk)
                if total > max_bytes:
                    raise FetchError("response too large")
                chunks.append(chunk)
    except FetchError:
        raise
    except Exception as e:  # urllib/socket/ssl errors, HTTPError (non-2xx)
        raise FetchError(f"{type(e).__name__}: {e}"[:200]) from None
    if time.monotonic() > end:
        raise FetchError("deadline exceeded")
    return b"".join(chunks).decode("utf-8", errors="replace")


# --------------------------------------------------------------------------- cache

class RateCache:
    """Single-flight, TTL cache with stale-on-error.

    * fresh data (age < ttl) is served directly;
    * otherwise exactly one background refresh starts (single-flight); callers
      wait for it at most ``wait_s`` when old data exists (then get the old data
      marked ``stale``), or up to the full fetch budget when there is no data;
    * on failure the last good payload is served with ``stale: true`` and
      upstream is not retried for ``retry_s`` (so voice requests stay fast
      while rate.am is down).
    """

    def __init__(self, fetch=http_get, ttl: int = 600, retry_s: int = 60,
                 names_ttl: int = 86400, deadline_s: float = 8.0, clock=time.time,
                 lang: str = "ru", background_names: bool = True, wait_s: float = 3.0):
        self.fetch, self.ttl, self.retry_s, self.wait_s = fetch, ttl, retry_s, wait_s
        self.names_ttl, self.deadline_s, self.clock, self.lang = names_ttl, deadline_s, clock, lang
        self.background_names = background_names
        self._lock = threading.Lock()
        self._inflight: threading.Event | None = None
        self._names_busy = False
        self.banks: dict | None = None
        self.via: str | None = None
        self.warnings: list = []
        self.fetched_at: float | None = None
        self.last_attempt: float = 0.0
        self.last_error: str | None = None
        self.names: dict = {"ru": {}, "en": {}, "hy": {}}
        self.names_at: float = 0.0

    # -- refresh
    def _fetch_rates(self):
        errors = []
        try:
            doc = self.fetch(PAGE_URL.format(lang=self.lang), {"RSC": "1", "Accept": "text/x-component"},
                             self.deadline_s)
            res = rp.parse_rsc(doc)
            if res["banks"]:
                return res, "rsc"
            errors.append("rsc: no banks parsed")
        except (FetchError, rp.ParseError) as e:
            errors.append(f"rsc: {e}")
        try:
            res = rp.parse_api_json(self.fetch(API_URL, {"Accept": "application/json"}, self.deadline_s))
            if res["banks"]:
                return res, "api"
            errors.append("api: no banks parsed")
        except (FetchError, rp.ParseError) as e:
            errors.append(f"api: {e}")
        raise FetchError("; ".join(errors))

    def _refresh(self) -> None:
        now = self.clock()
        try:
            res, via = self._fetch_rates()
        except Exception as e:  # noqa: BLE001 - any failure => stale path
            with self._lock:
                self.last_attempt, self.last_error = now, str(e)[:300]
            log(f"refresh failed: {self.last_error}")
            return
        warnings = res["warnings"] + rp.drop_outliers(res["banks"])
        with self._lock:
            if via == "rsc" and res["names"]:
                self.names[self.lang] = res["names"]
            self.banks, self.via, self.warnings = res["banks"], via, warnings[:50]
            self.fetched_at, self.last_attempt, self.last_error = now, now, None
        log(f"refresh ok via={via} banks={len(res['banks'])} warnings={len(warnings)}")
        self._maybe_refresh_names()

    def _maybe_refresh_names(self) -> None:
        with self._lock:
            if self._names_busy or self.clock() - self.names_at < self.names_ttl:
                return
            self._names_busy = True

        def work():
            ok = True
            try:
                for lang in ("en", "hy", "ru"):
                    if lang == self.lang and self.names.get(lang):
                        continue
                    try:
                        doc = self.fetch(PAGE_URL.format(lang=lang), {"RSC": "1"}, self.deadline_s)
                        names = rp.parse_rsc(doc)["names"]
                        if names:
                            with self._lock:
                                self.names[lang] = names
                        else:
                            ok = False
                    except Exception as e:  # noqa: BLE001 - names are best effort
                        ok = False
                        log(f"names {lang} failed: {str(e)[:200]}")
                with self._lock:
                    # on any failure retry after one rates TTL instead of a whole day
                    self.names_at = self.clock() - (0 if ok else self.names_ttl - self.ttl)
            finally:
                with self._lock:
                    self._names_busy = False

        if self.background_names:
            threading.Thread(target=work, name="names", daemon=True).start()
        else:
            work()

    # -- read
    def _run_refresh(self, ev: threading.Event) -> None:
        try:
            self._refresh()
        finally:
            with self._lock:
                self._inflight = None
            ev.set()

    def get(self) -> dict | None:
        now = self.clock()
        ev = None
        with self._lock:
            fresh = self.banks is not None and self.fetched_at is not None and now - self.fetched_at < self.ttl
            backoff = self.last_error is not None and now - self.last_attempt < self.retry_s
            have_data = self.banks is not None
            if not fresh and not backoff:
                if self._inflight is None:
                    self._inflight = threading.Event()
                    threading.Thread(target=self._run_refresh, args=(self._inflight,),
                                     name="refresh", daemon=True).start()
                ev = self._inflight
        if ev is not None:
            # bounded wait: the voice client gives up after 8 s, so never hold it longer than wait_s
            # when stale data can be served; without data wait for the whole fetch budget (RSC + API)
            ev.wait(timeout=self.wait_s if have_data else 2 * self.deadline_s + 1)
        return self.snapshot()

    def snapshot(self) -> dict | None:
        with self._lock:
            if self.banks is None:
                return None
            now = self.clock()
            payload = rp.build_payload(self.banks, self.names, int(now))
            age = int(now - self.fetched_at)
            payload.update({
                "source": "rate.am", "via": self.via, "fetched_at": int(self.fetched_at),
                "age_s": age, "stale": age >= self.ttl, "last_error": self.last_error,
                "warnings": len(self.warnings),
            })
            return payload


# --------------------------------------------------------------------------- HTTP

FORBIDDEN = b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
BUSY = b"HTTP/1.1 503 Service Unavailable\r\nRetry-After: 2\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"


class Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True
    request_queue_size = 32

    def __init__(self, addr, handler, *, allow: set, token: str, cache: RateCache, max_inflight: int = 16):
        self.allow, self.token, self.cache = allow, token.encode(), cache
        self.slots = threading.BoundedSemaphore(max_inflight)
        super().__init__(addr, handler)

    def verify_request(self, request, client_address) -> bool:
        if client_address[0] in self.allow:
            return True
        log(f"deny ip={client_address[0]}")  # before the reply, so the log line exists when the client sees 403
        try:
            request.sendall(FORBIDDEN)
        except OSError:
            pass
        return False

    def process_request(self, request, client_address):
        if not self.slots.acquire(blocking=False):
            try:
                request.sendall(BUSY)
            except OSError:
                pass
            self.shutdown_request(request)
            return
        try:
            super().process_request(request, client_address)
        except Exception:
            self.slots.release()
            raise

    def process_request_thread(self, request, client_address):
        try:
            super().process_request_thread(request, client_address)
        finally:
            self.slots.release()


class Handler(http.server.BaseHTTPRequestHandler):
    server: Server
    timeout = 10
    server_version = "rateam-svc"
    sys_version = ""
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):  # never logs headers (token)
        log(f"{self.client_address[0]} " + (fmt % args))

    def _send(self, code: int, obj: dict, extra: dict | None = None) -> None:
        body = json.dumps(obj, ensure_ascii=False, separators=(",", ":")).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)
        self.close_connection = True

    def _authorized(self) -> bool:
        h = self.headers.get("Authorization", "")
        if not h.startswith("Bearer "):
            return False
        return hmac.compare_digest(h[7:].strip().encode(), self.server.token)

    def do_GET(self):  # noqa: N802
        if not self._authorized():
            return self._send(401, {"error": "unauthorized"}, {"WWW-Authenticate": "Bearer"})
        path, _, query = self.path.partition("?")
        if path != "/rates":
            return self._send(404, {"error": "not found"})
        currencies = None
        if query:
            params = dict(p.partition("=")[::2] for p in query.split("&") if p)
            cur = params.get("currency", "").upper()
            if set(params) - {"currency"} or not CUR_PARAM_RE.fullmatch(cur):
                return self._send(400, {"error": "bad query; use ?currency=USD[,EUR]"})
            currencies = set(cur.split(","))
        payload = self.server.cache.get()
        if payload is None:
            return self._send(503, {"error": "no data yet", "last_error": self.server.cache.last_error},
                              {"Retry-After": "30"})
        if currencies:
            for b in payload["banks"]:
                b["rates"] = {c: v for c, v in b["rates"].items() if c in currencies}
            payload["banks"] = [b for b in payload["banks"] if b["rates"]]
            payload["summary"] = {c: v for c, v in payload["summary"].items() if c in currencies}
        return self._send(200, payload)

    def _deny_method(self):
        if not self._authorized():
            return self._send(401, {"error": "unauthorized"}, {"WWW-Authenticate": "Bearer"})
        return self._send(405, {"error": "method not allowed"}, {"Allow": "GET"})

    do_POST = do_PUT = do_DELETE = do_PATCH = _deny_method  # noqa: N815


# --------------------------------------------------------------------------- main

def load_token(path: str) -> str:
    with open(path, encoding="utf-8") as f:
        tok = f.read().strip()
    if len(tok) < 32 or not re.fullmatch(r"[A-Za-z0-9_-]+", tok):
        raise SystemExit("token file must hold >= 32 chars of [A-Za-z0-9_-]")
    return tok


def main(argv=None) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--bind", action="append", default=None,
                    help="address to listen on (repeatable); default 192.0.2.10 and 127.0.0.1")
    ap.add_argument("--port", type=int, default=8897)
    ap.add_argument("--allow", default="192.0.2.21,127.0.0.1")
    ap.add_argument("--token-file", default=None,
                    help="default: $CREDENTIALS_DIRECTORY/token (systemd LoadCredential)")
    ap.add_argument("--ttl", type=int, default=600)
    a = ap.parse_args(argv)
    tf = a.token_file or os.path.join(os.environ.get("CREDENTIALS_DIRECTORY", "/nonexistent"), "token")
    token = load_token(tf)
    allow = {x.strip() for x in a.allow.split(",") if x.strip()}
    cache = RateCache(ttl=a.ttl)
    servers = []
    for host in a.bind or ["192.0.2.10", "127.0.0.1"]:
        s = Server((host, a.port), Handler, allow=allow, token=token, cache=cache)
        servers.append(s)
        threading.Thread(target=s.serve_forever, name=f"http-{host}", daemon=True).start()
        log(f"listening on {host}:{a.port} allow={sorted(allow)}")
    threading.Thread(target=cache.get, name="warmup", daemon=True).start()
    try:
        threading.Event().wait()
    except KeyboardInterrupt:
        pass
    for s in servers:
        s.shutdown()
    return 0


if __name__ == "__main__":
    socket.setdefaulttimeout(30)
    sys.exit(main())
