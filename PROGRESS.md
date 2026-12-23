# rate-am — PROGRESS

Task (Arsen, 2026-12-23): YaJarvis plugin answering Armenian bank FX rates from rate.am (voice command + LLM tool), backed by `rateam-svc` on rates-host.

## Decisions
- Source: rate.am has no public documented API. Found:
  - `GET https://www.rate.am/<lang>/armenian-dram-exchange-rates/banks` with header `RSC: 1` → Next.js flight payload only (~130 KB instead of 520 KB HTML). Contains org objects (name/code/slug/organizationType) **and** rates map `{code: {lastUpdated(ms), rates: {CUR: {CASH|CLEARING|CARD: {buy,sell}}}}}` via `$hex` refs.
  - `GET https://www.rate.am/api/rates?organizationType=BANK` → clean JSON rates keyed by org `code` (no names; `lastUpdated` naive UTC ISO). Undocumented, unauthenticated.
  - `/api/*` otherwise needs a user-session Bearer (site proxy); `api.rate.am` → 403 "Missing Authentication Token".
- Primary = RSC payload (ru) for names+rates; fallback = `/api/rates` JSON for rates when RSC parse yields nothing. en/hy names refreshed at most every 24 h.
- Port 8897 on 192.0.2.10 (8896/8899 excluded, 8897 free on 2026-12-23).
- Own git repo in this dir (parent `/opt` repo has no commits, root-owned).

## Done
- [x] Source investigation + fixtures saved (tests/fixtures)

## Next
- [ ] svc parser + tests
- [ ] svc HTTP server (auth, allowlist, cache/stale) + tests
- [ ] systemd unit + install, curl evidence
- [ ] Lua plugin + harness tests
- [ ] zip, upload to speaker, verify "Готов", tool + command live
- [ ] README, self-review, report

## Open questions
- none
