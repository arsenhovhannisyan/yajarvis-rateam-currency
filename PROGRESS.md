# rate-am — PROGRESS

Task (Arsen, 2026-12-23): YaJarvis plugin answering Armenian bank FX rates from rate.am (voice command + LLM tool), backed by `rateam-svc` on rates-host.

## Decisions
- Source: rate.am has no public documented API. Found:
  - `GET https://www.rate.am/<lang>/armenian-dram-exchange-rates/banks` with header `RSC: 1` → Next.js flight payload only (~130 KB instead of 520 KB HTML). Contains org objects (name/code/slug/organizationType) **and** rates map `{code: {lastUpdated(ms), rates: {CUR: {CASH|CLEARING|CARD: {buy,sell}}}}}` via `$hex` refs.
  - `GET https://www.rate.am/api/rates?organizationType=BANK` → clean JSON rates keyed by org `code` (no names; `lastUpdated` naive UTC ISO; `"0.0"` = no rate). Undocumented, unauthenticated.
  - `/api/*` otherwise needs a user-session Bearer (site proxy); `api.rate.am` → 403 "Missing Authentication Token".
- Primary = RSC payload (ru) for names+rates; fallback = `/api/rates` JSON for rates when RSC fails. en/hy names refreshed ≤ once a day in background.
- Outlier filter ×2 around per-currency median (drops foreign-quoted card rates, keeps genuine wide spreads; ×1.3 wrongly dropped Byblos RUB cash 3.11 — caught by live cross-check).
- Port 8897 on 192.0.2.10 + 127.0.0.1 (8896/8899 excluded). Allowlist 192.0.2.21, 127.0.0.1.
- Own git repo in this dir (parent `/opt` repo has no commits).

## Done
- [x] Source investigation + fixtures (tests/fixtures)
- [x] Parser + tests (fixtures + live)
- [x] rateam-svc (allowlist → token → route; single-flight cache; stale-on-error; bounded waits) + real-socket tests
- [x] systemd unit (DynamicUser, LoadCredential) installed, enabled, active
- [x] Lua plugin rate-am 1.0.1 + sandboxed harness tests
- [x] Installed on speaker: status «Готов»; command path via /api/ha/ask, tool path via temporary probe plugin (removed) and panel action
- [x] Live cross-check against rate.am /api/rates: USD/EUR/RUB best+avg and Ardshinbank match
- [x] Mutation controls (tools/mutants.sh)
- [x] README

## Next
- Tester: e2e by voice on the speaker; Reviewer: diff audit.

## Open questions
- none
