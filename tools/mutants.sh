#!/bin/sh
# Mutation controls: each mutant must make at least one test FAIL. svc/ mutants cover the deprecated
# rateam-svc (code kept, tests kept); lua-* cover the live plugin.
# Not listed because they are equivalent mutants (no observable effect, checked 2026-12-23):
#   num(): in 1.1 every value it sees is computed in Lua (number or nil), so "if v then return v" behaves the same;
#   currency-key grammar: a non-[A-Z]{3} key can never be asked for, so accepting it changes no answer. Prints KILLED / SURVIVED per mutant.
#   sh tools/mutants.sh
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
run() { # name, file, python-replace-old, python-replace-new, test command (relative to copy)
  name=$1; file=$2; old=$3; new=$4; cmd=$5
  T=$(mktemp -d)
  cp -r "$ROOT/svc" "$ROOT/tests" "$ROOT/plugin" "$T/"
  python3 -I - "$T/$file" "$old" "$new" <<'EOF' || { echo "MUTANT-APPLY-FAILED $name"; rm -rf "$T"; return; }
import sys
p, old, new = sys.argv[1:4]
s = open(p, encoding="utf-8").read()
assert old in s, "pattern not found"
open(p, "w", encoding="utf-8").write(s.replace(old, new, 1))
EOF
  if (cd "$T" && sh -c "$cmd" >/dev/null 2>&1); then echo "SURVIVED $name"; else echo "KILLED   $name"; fi
  rm -rf "$T"
}
PYS="python3 -I tests/test_svc.py"
PYP="python3 -I tests/test_parse.py"
LUA="lua5.4 tests/lua/run_tests.lua ."
run token-check-disabled svc/rateam_svc.py "return hmac.compare_digest(h[7:].strip().encode(), self.server.token)" "return True" "$PYS"
run token-prefix-only    svc/rateam_svc.py "return hmac.compare_digest(h[7:].strip().encode(), self.server.token)" "return self.server.token.startswith(h[7:].strip().encode())" "$PYS"
run allowlist-disabled   svc/rateam_svc.py "if client_address[0] in self.allow:" "if True:" "$PYS"
run auth-after-work      svc/rateam_svc.py "        if not self._authorized():
            return self._send(401, {\"error\": \"unauthorized\"}, {\"WWW-Authenticate\": \"Bearer\"})
        path, _, query" "        self.server.cache.get()
        if not self._authorized():
            return self._send(401, {\"error\": \"unauthorized\"}, {\"WWW-Authenticate\": \"Bearer\"})
        path, _, query" "$PYS"
run ttl-ignored          svc/rateam_svc.py "now - self.fetched_at < self.ttl" "False" "$PYS"
run no-fail-backoff      svc/rateam_svc.py "backoff = self.last_error is not None and now - self.last_attempt < self.retry_s" "backoff = False" "$PYS"
run stale-flag-wrong     svc/rateam_svc.py "\"stale\": age >= self.ttl" "\"stale\": False" "$PYS"
run no-api-fallback      svc/rateam_svc.py "res = rp.parse_api_json(self.fetch(API_URL" "raise FetchError('x'); res = rp.parse_api_json(self.fetch(API_URL" "$PYS"
run no-single-flight     svc/rateam_svc.py "if self._inflight is None:" "if True:" "$PYS"
run no-inflight-cap      svc/rateam_svc.py "if not self.slots.acquire(blocking=False):" "if False:" "$PYS"
run body-deadline-gone   svc/rateam_svc.py "chunk = resp.read1(65536)" "chunk = resp.read()" "$PYS"
run size-cap-gone        svc/rateam_svc.py "if total > max_bytes:" "if False:" "$PYS"
run currency-regex-loose svc/rateam_svc.py "CUR_PARAM_RE = re.compile(r\"[A-Z]{3}(?:,[A-Z]{3}){0,4}\")" "CUR_PARAM_RE = re.compile(r\".*\")" "$PYS"
run outlier-band-narrow  svc/rateam_parse.py "factor: float = 2.0" "factor: float = 1.3" "$PYP"
run outlier-filter-off   svc/rateam_parse.py "if any(v is not None and not (lo <= v <= hi)" "if False and any(v is not None and not (lo <= v <= hi)" "$PYP"
run zero-rate-accepted   svc/rateam_parse.py "math.isfinite(v) and 0 < v < 1e7" "math.isfinite(v) and 0 <= v < 1e7" "$PYP"
run text-row-skip-gone   svc/rateam_parse.py "if data[p:p + 1] == b\"T\":" "if False:" "$PYP"
run non-bank-included    svc/rateam_parse.py "if org and org[\"type\"] and org[\"type\"] != org_type:" "if False:" "$PYP"
run code-grammar-loose   svc/rateam_parse.py "_CODE_RE = re.compile(r\"[a-z0-9][a-z0-9-]{0,63}\")" "_CODE_RE = re.compile(r\"\\w.*\", re.S)" "$PYP"
run unbounded-stale-wait svc/rateam_svc.py "ev.wait(timeout=self.wait_s if have_data else 2 * self.deadline_s + 1)" "ev.wait(timeout=2 * self.deadline_s + 1)" "$PYS"
run lua-unknown-words-ok plugin/rate-am/main.lua "if #unknown > 0 then return nil end" "" "$LUA"
run lua-goal-swapped     plugin/rate-am/main.lua "BUY_WORDS[w] then
        verb = verb or \"buy\"" "BUY_WORDS[w] then
        verb = verb or \"sell\"" "$LUA"
run lua-ttl-ignored      plugin/rate-am/main.lua "local fresh = cache.banks ~= nil and now - cache.fetched_at < TTL_S" "local fresh = false" "$LUA"
run lua-no-backoff       plugin/rate-am/main.lua "local backoff = cache.last_error ~= nil and cache.last_attempt ~= nil and now - cache.last_attempt < RETRY_S" "local backoff = false" "$LUA"
run lua-stale-flag-off   plugin/rate-am/main.lua "data.stale = data.age_s >= TTL_S" "data.stale = false" "$LUA"
run lua-stale-note-gone  plugin/rate-am/main.lua "if data.stale == true and type(data.age_s) == \"number\" then" "if false then" "$LUA"
run lua-outlier-off      plugin/rate-am/main.lua "if (p.buy and (p.buy < lo or p.buy > hi)) or (p.sell and (p.sell < lo or p.sell > hi)) then" "if false then" "$LUA"
run lua-outlier-narrow   plugin/rate-am/main.lua "local OUTLIER_FACTOR = 2.0" "local OUTLIER_FACTOR = 1.3" "$LUA"
run lua-zero-accepted    plugin/rate-am/main.lua "v ~= v or v <= 0 or v >= 1e7" "v ~= v or v < 0 or v >= 1e7" "$LUA"
run lua-hex-accepted     plugin/rate-am/main.lua "not v:match(\"^[0-9]+%.?[0-9]*\$\")" "false" "$LUA"
run lua-old-included     plugin/rate-am/main.lua "    if not rec.old then" "    if true then" "$LUA"
run lua-partial-accepted plugin/rate-am/main.lua "if n < MIN_BANKS then return nil, \"bad\" end" "" "$LUA"
run lua-no-store-restore plugin/rate-am/main.lua "if not cache.banks and not cache.last_attempt then restore_from_store() end" "" "$LUA"
run lua-no-store-save    plugin/rate-am/main.lua "pcall(jarvis.store.set, STORE_KEY, { body = res.body, fetched_at = now })" "" "$LUA"
run lua-rur-alias-gone   plugin/rate-am/main.lua "cur = CUR_ALIAS[cur] or cur" "cur = cur" "$LUA"
run lua-slug-loose       plugin/rate-am/main.lua "return type(code) == \"string\" and #code <= 64 and code:match(\"^[a-z0-9][a-z0-9%-]*\$\") ~= nil" "return type(code) == \"string\"" "$LUA"
run lua-best-sell-max    plugin/rate-am/main.lua "if x[1] < low then low = x[1] end" "if x[1] > low or low == math.huge then low = x[1] end" "$LUA"
run lua-names-static-gone plugin/rate-am/main.lua "for code in pairs(BANK_NAMES) do known_banks[code] = bank_record(code) end" "" "$LUA"
