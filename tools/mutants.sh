#!/bin/sh
# Mutation controls: each mutant must make at least one test FAIL. Prints KILLED / SURVIVED per mutant.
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
run lua-unknown-words-ok plugin/rate-am/main.lua "if #unknown > 0 then return nil end" "" "$LUA"
run lua-null-as-number   plugin/rate-am/main.lua "if type(v) == \"number\" and v == v and v > 0 and v < 1e7 then return v end" "if v then return v end" "$LUA"
run lua-no-url-check     plugin/rate-am/main.lua "if not u:match(\"^https?://[%w%.%-]+:?%d*\$\") then return nil end" "" "$LUA"
run lua-no-token-check   plugin/rate-am/main.lua "if token == \"\" then set_status(\"Укажите токен rateam-svc\"); return nil, m.no_token end" "" "$LUA"
run lua-goal-swapped     plugin/rate-am/main.lua "BUY_WORDS[w] then
        verb = verb or \"buy\"" "BUY_WORDS[w] then
        verb = verb or \"sell\"" "$LUA"
run lua-stale-ignored    plugin/rate-am/main.lua "if data.stale == true and type(data.age_s) == \"number\" then" "if false then" "$LUA"
run unbounded-stale-wait svc/rateam_svc.py "ev.wait(timeout=self.wait_s if have_data else 2 * self.deadline_s + 1)" "ev.wait(timeout=2 * self.deadline_s + 1)" "$PYS"
run lua-403-as-401       plugin/rate-am/main.lua "if res.status == 403 then" "if res.status == 4030 then" "$LUA"
