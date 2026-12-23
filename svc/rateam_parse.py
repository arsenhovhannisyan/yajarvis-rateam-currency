"""rate.am parsers (stdlib only).

Two upstream shapes are understood:

1. The Next.js RSC flight payload of
   https://www.rate.am/<lang>/armenian-dram-exchange-rates/banks
   either fetched with header ``RSC: 1`` (raw ``id:payload`` rows) or embedded
   in the full HTML as ``self.__next_f.push([1,"..."])`` chunks.
   Rows reference each other with ``"$<hex>"`` strings.  We do not depend on
   row ids or on the component tree; we search the decoded rows structurally:
     * organisation objects: dicts with str ``code`` + ``name`` + ``organizationType``
     * rate maps: dicts whose values (after ``$ref`` resolution) are dicts with
       ``lastUpdated`` and ``rates``; the key is the organisation ``code``.
2. The JSON of https://www.rate.am/api/rates?organizationType=BANK
   (``{code: {lastUpdated: "ISO naive UTC", rates: {...}}}``), used as fallback.

Everything coming from upstream is untrusted: sizes are capped, every field is
optional, a broken bank or currency is skipped and recorded in ``warnings``
instead of failing the whole parse.
"""
from __future__ import annotations

import datetime as _dt
import json
import math
import re

MAX_INPUT_BYTES = 8 * 1024 * 1024
MAX_ROWS = 20000
MAX_REF_HOPS = 16
MAX_WALK_NODES = 2_000_000

KIND_MAP = {"CASH": "cash", "CLEARING": "noncash", "CARD": "card"}
CURRENCY_ALIASES = {"RUR": "RUB"}

_CODE_RE = re.compile(r"[a-z0-9][a-z0-9-]{0,63}")
_CUR_RE = re.compile(r"[A-Z]{3}")
_HEX_RE = re.compile(rb"[0-9a-f]{1,8}")
_REF_RE = re.compile(r"\$([0-9a-f]{1,8})((?::[A-Za-z0-9_-]{1,64}){0,8})")
_PUSH_RE = re.compile(r'self\.__next_f\.push\(\[1,("(?:[^"\\]|\\.)*")\]\)')
_WS_RE = re.compile(r"\s+")


class ParseError(ValueError):
    """Upstream document could not be parsed at all."""


# --------------------------------------------------------------------------- flight

def extract_flight(text: str) -> str:
    """Return the raw flight stream from either an RSC response or full HTML."""
    if len(text) > MAX_INPUT_BYTES:
        raise ParseError("input too large")
    if "self.__next_f.push(" not in text:
        return text
    out = []
    for lit in _PUSH_RE.findall(text):
        try:
            out.append(json.loads(lit))
        except ValueError:
            continue
    if not out:
        raise ParseError("no flight chunks in HTML")
    return "".join(out)


def parse_rows(flight: str) -> dict:
    """Split a flight stream into ``{row_id: decoded_json}`` (JSON rows only).

    ``T<hexlen>,`` text rows are length-prefixed in UTF-8 bytes and may contain
    newlines, so we scan bytes rather than splitting lines.
    """
    data = flight.encode("utf-8")
    n = len(data)
    rows: dict = {}
    pos = 0
    while pos < n and len(rows) < MAX_ROWS:
        colon = data.find(b":", pos)
        if colon < 0:
            break
        rid = data[pos:colon]
        if not _HEX_RE.fullmatch(rid):
            nl = data.find(b"\n", pos)
            if nl < 0:
                break
            pos = nl + 1  # resync on next line
            continue
        p = colon + 1
        if data[p:p + 1] == b"T":
            comma = data.find(b",", p, p + 12)
            hexlen = data[p + 1:comma] if comma > 0 else b""
            if comma > 0 and _HEX_RE.fullmatch(hexlen):
                end = comma + 1 + int(hexlen, 16)
                pos = min(end, n)
                continue
        nl = data.find(b"\n", p)
        if nl < 0:
            nl = n
        payload = data[p:nl]
        pos = nl + 1
        if payload[:1] in (b"{", b"["):
            try:
                rows[rid.decode()] = json.loads(payload)
            except ValueError:
                continue
    return rows


class _Resolver:
    def __init__(self, rows: dict):
        self.rows = rows

    def deref(self, value):
        """Follow ``$hex[:path]`` references (bounded)."""
        for _ in range(MAX_REF_HOPS):
            if not isinstance(value, str) or not value.startswith("$"):
                return value
            m = _REF_RE.fullmatch(value)
            if not m:
                return value
            target = self.rows.get(m.group(1))
            if target is None:
                return None
            for key in filter(None, m.group(2).split(":")):
                target = self.deref(target) if isinstance(target, str) else target
                if isinstance(target, dict):
                    target = target.get(key)
                elif isinstance(target, list) and key.isdigit() and int(key) < len(target):
                    target = target[int(key)]
                else:
                    return None
            value = target
        return None


def _iter_dicts(rows: dict):
    """Yield every dict in every row (no ref following; refs point at rows)."""
    budget = MAX_WALK_NODES
    for root in rows.values():
        stack = [root]
        while stack:
            budget -= 1
            if budget < 0:
                return
            v = stack.pop()
            if isinstance(v, dict):
                yield v
                stack.extend(x for x in v.values() if isinstance(x, (dict, list)))
            elif isinstance(v, list):
                stack.extend(x for x in v if isinstance(x, (dict, list)))


# --------------------------------------------------------------------------- values

def clean_name(name) -> str | None:
    if not isinstance(name, str):
        return None
    name = name.split("/")[0].replace("(", " ").replace(")", " ")
    name = "".join(ch for ch in name if ch.isprintable())
    name = _WS_RE.sub(" ", name).strip()
    return name[:80] or None


def to_rate(v) -> float | None:
    if isinstance(v, bool):
        return None
    if isinstance(v, str):
        v = v.strip().replace(",", ".")
        if not v or len(v) > 20:
            return None
        try:
            v = float(v)
        except ValueError:
            return None
    if isinstance(v, (int, float)) and math.isfinite(v) and 0 < v < 1e7:
        return float(v)
    return None


def to_epoch(v) -> int | None:
    if isinstance(v, bool):
        return None
    if isinstance(v, (int, float)) and math.isfinite(v) and v > 0:
        return int(v / 1000) if v > 1e11 else int(v)
    if isinstance(v, str) and 10 <= len(v) <= 40:
        try:
            d = _dt.datetime.fromisoformat(v.replace("Z", "+00:00"))
        except ValueError:
            return None
        if d.tzinfo is None:
            d = d.replace(tzinfo=_dt.timezone.utc)  # /api/rates sends naive UTC
        return int(d.timestamp())
    return None


def _norm_rates(raw, deref, code: str, warnings: list) -> dict:
    raw = deref(raw)
    out: dict = {}
    if not isinstance(raw, dict):
        warnings.append(f"{code}: rates missing")
        return out
    for cur, kinds in raw.items():
        if not isinstance(cur, str) or not _CUR_RE.fullmatch(cur):
            continue  # cross pairs / unknown keys
        cur = CURRENCY_ALIASES.get(cur, cur)
        kinds = deref(kinds)
        if not isinstance(kinds, dict):
            warnings.append(f"{code}/{cur}: bad kinds")
            continue
        for kind, pair in kinds.items():
            k = KIND_MAP.get(kind)
            if not k:
                continue
            pair = deref(pair)
            if not isinstance(pair, dict):
                continue
            buy, sell = to_rate(deref(pair.get("buy"))), to_rate(deref(pair.get("sell")))
            if buy is None and sell is None:
                continue
            out.setdefault(cur, {})[k] = {"buy": buy, "sell": sell}
    return out


# --------------------------------------------------------------------------- public

def parse_rsc(text: str, org_type: str = "BANK") -> dict:
    """Parse an RSC/HTML document.

    Returns ``{"banks": {code: {"name", "slug", "updated", "rates"}},
    "names": {code: name}, "warnings": [...]}``.  Raises ParseError only when
    the document is not a flight payload at all.
    """
    rows = parse_rows(extract_flight(text))
    if not rows:
        raise ParseError("no JSON rows in flight payload")
    r = _Resolver(rows)
    warnings: list = []
    orgs: dict = {}
    entries: dict = {}
    for d in _iter_dicts(rows):
        code = d.get("code")
        if isinstance(code, str) and "name" in d and "organizationType" in d:
            if _CODE_RE.fullmatch(code):
                orgs.setdefault(code, {
                    "type": d.get("organizationType") if isinstance(d.get("organizationType"), str) else None,
                    "name": clean_name(d.get("name")),
                    "slug": d.get("slug") if isinstance(d.get("slug"), str) and _CODE_RE.fullmatch(d.get("slug")) else None,
                })
            continue
        for key, val in d.items():
            if not (isinstance(val, str) and val.startswith("$")) and not isinstance(val, dict):
                continue
            e = r.deref(val)
            if isinstance(e, dict) and "rates" in e and "lastUpdated" in e \
                    and isinstance(key, str) and _CODE_RE.fullmatch(key):
                upd = to_epoch(r.deref(e.get("lastUpdated")))
                prev = entries.get(key)
                if prev is None or (upd or 0) > (prev[0] or 0):
                    entries[key] = (upd, e.get("rates"))
    banks: dict = {}
    for code, (upd, raw_rates) in entries.items():
        org = orgs.get(code)
        if org and org["type"] and org["type"] != org_type:
            continue
        rates = _norm_rates(raw_rates, r.deref, code, warnings)
        if not rates:
            warnings.append(f"{code}: no usable rates")
            continue
        banks[code] = {
            "name": (org or {}).get("name"),
            "slug": (org or {}).get("slug"),
            "updated": upd,
            "rates": rates,
        }
        if not org or not org.get("name"):
            warnings.append(f"{code}: name missing")
    names = {c: o["name"] for c, o in orgs.items() if o["name"] and (o["type"] in (None, org_type))}
    return {"banks": banks, "names": names, "warnings": warnings}


def parse_api_json(text: str) -> dict:
    """Parse /api/rates?organizationType=BANK JSON (no names)."""
    if len(text) > MAX_INPUT_BYTES:
        raise ParseError("input too large")
    try:
        doc = json.loads(text)
    except ValueError as e:
        raise ParseError(f"bad JSON: {e}") from None
    if not isinstance(doc, dict):
        raise ParseError("JSON root is not an object")
    warnings: list = []
    banks: dict = {}
    ident = lambda v: v  # noqa: E731 - no refs in plain JSON
    for code, e in doc.items():
        if not (isinstance(code, str) and _CODE_RE.fullmatch(code) and isinstance(e, dict)):
            continue
        rates = _norm_rates(e.get("rates"), ident, code, warnings)
        if not rates:
            warnings.append(f"{code}: no usable rates")
            continue
        banks[code] = {"name": None, "slug": None, "updated": to_epoch(e.get("lastUpdated")), "rates": rates}
    return {"banks": banks, "names": {}, "warnings": warnings}


def drop_outliers(banks: dict, factor: float = 2.0, min_samples: int = 4) -> list:
    """Remove rate pairs that are clearly not AMD prices (in place).

    rate.am occasionally lists card rates quoted in another currency (e.g.
    Converse Bank card USD 78.62/85.14 = RUB per USD).  Per currency we take the
    median of every buy/sell value across banks and kinds; a bank/kind pair with
    a value outside [median/factor, median*factor] is dropped.  Returns warnings.
    The band is deliberately wide: real spreads are large (Byblos RUB cash buy 3.11 vs
    median ~4.3 on 2026-12-23) while foreign-quoted rates are off by >= x4.
    """
    warnings = []
    by_cur: dict = {}
    for b in banks.values():
        for cur, kinds in b["rates"].items():
            for pair in kinds.values():
                by_cur.setdefault(cur, []).extend(v for v in (pair["buy"], pair["sell"]) if v is not None)
    for code in list(banks):
        rates = banks[code]["rates"]
        for cur in list(rates):
            vals = sorted(by_cur.get(cur, []))
            if len(vals) < min_samples:
                continue
            mid = len(vals) // 2
            med = vals[mid] if len(vals) % 2 else (vals[mid - 1] + vals[mid]) / 2
            lo, hi = med / factor, med * factor
            for kind in list(rates[cur]):
                pair = rates[cur][kind]
                if any(v is not None and not (lo <= v <= hi) for v in (pair["buy"], pair["sell"])):
                    del rates[cur][kind]
                    warnings.append(f"{code}/{cur}/{kind}: outlier dropped")
            if not rates[cur]:
                del rates[cur]
        if not rates:
            del banks[code]
            warnings.append(f"{code}: no rates left after outlier filter")
    return warnings


def pretty_code(code: str) -> str:
    """Fallback display name derived from the org code (e.g. fast-bank -> Fast Bank)."""
    return " ".join(p.capitalize() for p in code.split("-") if p)


def _fmt_names(names: list) -> list:
    return sorted(names)


def build_payload(banks: dict, names: dict, now: int, max_age_s: int = 72 * 3600) -> dict:
    """Compact output for the speaker: bank list + per-currency summary.

    ``names`` = ``{"en": {code: name}, "ru": {...}, "hy": {...}}``.
    Summary semantics (bank's point of view, as on rate.am):
      * ``best_buy``  = highest price a bank pays for the currency (best place to SELL it)
      * ``best_sell`` = lowest price a bank asks for the currency (best place to BUY it)
    Banks whose data is older than ``max_age_s`` stay in the list but are
    excluded from the summary.
    """
    out_banks = []
    for code in sorted(banks):
        b = banks[code]
        rec = {
            "code": code,
            "name": names.get("en", {}).get(code) or b.get("name") or pretty_code(code),
            "name_ru": names.get("ru", {}).get(code) or b.get("name") or pretty_code(code),
            "name_hy": names.get("hy", {}).get(code) or names.get("en", {}).get(code) or b.get("name") or pretty_code(code),
            "updated": b.get("updated"),
            "rates": b["rates"],
        }
        rec["old"] = bool(rec["updated"] is not None and now - rec["updated"] > max_age_s)
        out_banks.append(rec)

    summary: dict = {}
    for rec in out_banks:
        if rec["old"]:
            continue
        for cur, kinds in rec["rates"].items():
            for kind, pair in kinds.items():
                s = summary.setdefault(cur, {}).setdefault(kind, {"buys": [], "sells": []})
                if pair.get("buy") is not None:
                    s["buys"].append((pair["buy"], rec["code"]))
                if pair.get("sell") is not None:
                    s["sells"].append((pair["sell"], rec["code"]))
    for cur, kinds in summary.items():
        for kind, s in list(kinds.items()):
            buys, sells = s.pop("buys"), s.pop("sells")
            if buys:
                top = max(v for v, _ in buys)
                s["best_buy"] = {"rate": top, "banks": _fmt_names([c for v, c in buys if v == top])}
                s["avg_buy"] = round(sum(v for v, _ in buys) / len(buys), 4)
            if sells:
                low = min(v for v, _ in sells)
                s["best_sell"] = {"rate": low, "banks": _fmt_names([c for v, c in sells if v == low])}
                s["avg_sell"] = round(sum(v for v, _ in sells) / len(sells), 4)
            s["n_buy"], s["n_sell"] = len(buys), len(sells)
    return {"banks": out_banks, "summary": summary}
