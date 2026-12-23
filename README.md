# rate-am: Armenian bank exchange rates for YaJarvis

You can ask the speaker «курс доллара», «где выгоднее купить евро» or «курс доллара в Ардшинбанке» and get rate.am's bank rates in AMD. The LLM can also call the `exchange_rates` tool.

```
 Mini 3 speaker (192.0.2.21)                      rates-host (192.0.2.10)                   internet
 ┌──────────────────────────────┐  HTTP + Bearer   ┌──────────────────────────────┐   HTTPS   ┌──────────────┐
 │ YaJarvis 0.11.2              │ ───────────────▶ │ rateam-svc.service :8897     │ ────────▶ │ www.rate.am  │
 │  plugin rate-am (Lua)        │  GET /rates      │  python3 stdlib, DynamicUser │           │  RSC payload │
 │   command(): RU/EN/HY phrases│  ?currency=USD   │  10-min cache, stale-on-error│           │  /api/rates  │
 │   tool exchange_rates        │ ◀─────────────── │  compact JSON (~3 KB/currency)│ ◀──────── │              │
 └──────────────────────────────┘                  └──────────────────────────────┘           └──────────────┘
```

Parsing rate.am's 520 KB page in Lua on the speaker isn't viable (2 s CPU, 12 MB limits). rateam-svc does the parsing and serves the speaker a small JSON.

## Files

| Path | What |
|---|---|
| `svc/rateam_parse.py` | rate.am parsers (RSC flight payload + `/api/rates` JSON), outlier filter, summary builder |
| `svc/rateam_svc.py` | HTTP service: IP allowlist, then Bearer token, cache, upstream fetch with total deadline |
| `deploy/rateam-svc.service` | systemd unit (DynamicUser, LoadCredential token, hardening) |
| `deploy/install.sh` | idempotent install/update of the service (`--rotate` makes a new token) |
| `plugin/rate-am/{plugin.json,main.lua}` | YaJarvis Lua plugin |
| `tools/build_zip.py` | builds `dist/rate-am.zip` (plugin.json + main.lua only) |
| `tools/speaker_install.py` | uploads the zip to the speaker, sets settings, enables it. Also has `--status`, `--check` and `--ask` |
| `tools/crosscheck.py` | independent numbers straight from rate.am `/api/rates`, to compare with what the plugin says |
| `tools/mutants.sh` | mutation controls (each mutant must break a test) |
| `tests/` | `test_parse.py`, `test_svc.py` (real sockets) and `lua/run_tests.lua` (sandboxed plugin harness), plus fixtures |

## rateam-svc

- **Listens on** `192.0.2.10:8897` and `127.0.0.1:8897`. Ports 8896 and 8899 belong to other services.
- **Order of checks for each connection:**
  1. **Source IP.** It must be `192.0.2.21` (the speaker) or `127.0.0.1`. Any other IP gets a fixed `403` and the connection closes before the request is read. A request from rates-host's own LAN IP (`curl http://192.0.2.10:8897`) has source 192.0.2.10, so it gets 403. That is intended. Use 127.0.0.1 for local checks.
  2. **Token.** The request needs `Authorization: Bearer <token>`. The token is compared with `hmac.compare_digest`, and a missing or wrong token gets `401`. No upstream work happens before this check passes.
  3. **Route.** Only `GET /rates` is served, with an optional `?currency=USD[,EUR…]` (up to 5 ASCII `[A-Z]{3}` codes). A bad query gets 400, any other path 404, and any other method 405.
- **Limits.** At most 16 requests are in flight; the next one gets `503` with `Retry-After`. Each client socket has a 10 s read timeout. Each upstream fetch has a total deadline of 8 s (connect, headers and body) and a 4 MB cap.
- **Cache.**
  - Data is reused for 10 minutes. After that, the next request triggers one refresh (single-flight: other callers wait for that one fetch).
  - If the refresh fails, the service serves the last good data with `"stale": true`, `age_s` and `last_error`, and doesn't try rate.am again for 60 s. This keeps voice answers fast while rate.am is down.
  - If there has never been any data, it answers `503` with `Retry-After: 30`.
  - Bank names in en, hy and ru are refreshed in the background at most once a day. After a failure they are retried after 10 minutes.
- **Token file.** `/etc/rateam-svc/token`, `root:root 0600`. systemd passes it to the service through `LoadCredential`, and the process runs as a throw-away `DynamicUser`. The plugin setting «Токен rateam-svc» holds the same value. The token is not in git and not in the zip.
- **Logs.** `journalctl -u rateam-svc` shows one line per request (IP, request line, status) and one per refresh. Headers and tokens are never logged.

### Response (`GET /rates?currency=USD`)

```json
{"banks":[{"code":"ardshinbank","name":"Ardshinbank","name_ru":"Ардшинбанк","name_hy":"Արդշինբանկ",
           "updated":1798044313,"old":false,
           "rates":{"USD":{"cash":{"buy":355.0,"sell":359.0},"noncash":{"buy":355.0,"sell":359.0}}}}, …],
 "summary":{"USD":{"cash":{"best_buy":{"rate":356.0,"banks":["fast-bank"]},"avg_buy":355.0,
                           "best_sell":{"rate":358.5,"banks":["fast-bank"]},"avg_sell":359.4062,"n_buy":16,"n_sell":16}, …}},
 "source":"rate.am","via":"rsc","fetched_at":1798050000,"age_s":12,"stale":false,"last_error":null,"warnings":3}
```

- `buy` and `sell` are from the bank's side, as on rate.am. `best_buy` is the highest price a bank pays (the best place to sell your currency). `best_sell` is the lowest price a bank asks (the best place to buy).
- `kind` is `cash`, `noncash` (rate.am CLEARING) or `card`. `RUR` is reported as `RUB`.
- A bank whose rate is more than 72 h old is still listed, with `old: true`, but is left out of `summary`.
- Rates rate.am quotes in another currency, such as Converse card USD 78.62 (that is RUB per USD), are dropped. The filter is ×2 around the per-currency median, and each drop counts in `warnings`.
- rate.am uses `"0.0"` to mean "no rate". Values that are zero, negative or not numbers are ignored.

### Install / update / verify

```sh
cd /opt/yajarvis/rateam
sudo -n sh deploy/install.sh                        # copies svc/*.py to /opt/rateam-svc, unit, restart
TOK=$(sudo -n cat /etc/rateam-svc/token)
curl -s -H "Authorization: Bearer $TOK" http://127.0.0.1:8897/rates?currency=USD | head -c 300   # 200
curl -s -o /dev/null -w '%{http_code}\n' -H 'Authorization: Bearer nope' http://127.0.0.1:8897/rates   # 401
curl -s -o /dev/null -w '%{http_code}\n' -H "Authorization: Bearer $TOK" http://192.0.2.10:8897/rates # 403 (source not allowlisted)
```

To rotate the token, run `sudo -n sh deploy/install.sh --rotate`, then run `sudo -n python3 -I tools/speaker_install.py` again. It uploads the same zip and sets the new token.

### Rollback

```sh
sudo -n systemctl disable --now rateam-svc
sudo -n mv /etc/systemd/system/rateam-svc.service /opt/rateam-svc/ && sudo -n systemctl daemon-reload
# optional: sudo -n mv /opt/rateam-svc /etc/rateam-svc /root/rateam-backup-$(date +%F)/
```

Nothing else on rates-host depends on it. Once the service is gone, the plugin answers «Сервис курсов rate.am сейчас недоступен».

## Plugin `rate-am`

- **Manifest.**
  - Exports and permissions match: `provides: ["tools","commands"]` with `permissions: ["tools","commands","network"]`.
  - `network_allow: ["192.0.2.10"]` is an exact-host rule. It matches the IP literal in the URL, so the token can't be sent to any other host even if `svc_url` is changed.
  - `min_core: 0.11.0`. The plugin uses no API beyond 0.11.0.
- **Settings.** `svc_url` (default `http://192.0.2.10:8897`), `token` (password, empty by default), and `default_kind` (наличные / безналичный / по карте).
- **Status card.** Shows `Готов` after a successful fetch, `Готов (данные rate.am устарели)` when the data is stale, or the exact problem: no token, `Нет связи с rateam-svc`, `доступ запрещён (401)` and so on. `init`, `configure` and every query refresh it.
- **Panel button** «Проверить курс доллара» runs the tool handler and shows the answer.
- **Tool** `exchange_rates(currency, bank?, kind?, goal?, lang?)`.
  - `currency` can be an ISO code or a word («доллар»).
  - `goal` is `rate` by default, or `buy` / `sell` for "where is it cheapest to buy / best to sell".
  - The answer is short text ready for speech.
- **Voice commands.** The incoming text is lowercase with ё→е. Every word in the phrase must be recognised, and the phrase needs a trigger and a currency. Otherwise the plugin returns `nil` and YaJarvis or the LLM handles the phrase, so «переведи слово доллар» isn't captured. Examples:
  - RU: «курс доллара/евро/рубля/фунта…», «какой курс доллара сегодня», «почём доллар», «курс доллара безналичный / по карте», «где выгоднее купить/продать/поменять доллар», «курс доллара в Ардшинбанке / в ай ди банке», «курс доллара и евро».
  - EN: «dollar rate», «what's the USD rate at Ardshinbank», «where to buy euro».
  - HY: «դոլարի փոխարժեքը», «դոլարի փոխարժեքը արդշինբանկում», «որտեղ գնել դոլար».
- **Numbers for TTS.** Decimal comma in RU/HY, trailing zeros dropped: «покупка 355, продажа 359», «4,11».

### Reinstall the plugin

```sh
cd /opt/yajarvis/rateam
python3 -I tools/build_zip.py                       # -> dist/rate-am.zip
sudo -n python3 -I tools/speaker_install.py         # login, POST /api/plugins/upload, settings (token from /etc/rateam-svc/token), enable
sudo -n python3 -I tools/speaker_install.py --status
sudo -n python3 -I tools/speaker_install.py --check # panel action -> tool handler on the speaker
sudo -n python3 -I tools/speaker_install.py --ask "курс доллара"   # command path, speak=false
```

Only send `--ask` phrases the plugin handles. Anything else goes to the assistant's LLM through the openclaw-alfred bridge. Bump `version` in `plugin.json` for every change.

To remove the plugin: Panel → Плагины → «Курсы rate.am» → удалить. Or log in and call `DELETE /api/plugins/rate-am`.

## When rate.am changes (fixing the parser)

1. Check the symptoms:
   - `journalctl -u rateam-svc | grep refresh` shows `refresh failed: rsc: …; api: …`, or `via=api` when it should be `rsc`.
   - The plugin's answers carry «Данные могут быть устаревшими».
2. Save fresh samples into a new empty directory. They are untrusted data, so read them only with `python3 -I` scripts kept elsewhere.
   ```sh
   D=$(mktemp -d); UA='Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0 Safari/537.36'
   curl -s -A "$UA" -H 'RSC: 1' -o $D/banks_ru.rsc https://www.rate.am/ru/armenian-dram-exchange-rates/banks
   curl -s -A "$UA" -o $D/api.json 'https://www.rate.am/api/rates?organizationType=BANK'
   python3 -I tools/explore_rsc.py $D/banks_ru.rsc lastUpdated      # rows holding {lastUpdated, rates}
   python3 -I tools/explore_rsc.py $D/banks_ru.rsc organizationType  # org objects {name, code, ...}
   ```
3. Here is what the parser relies on (`svc/rateam_parse.py`). Row ids and the component tree don't matter.
   - **Org objects.** These are dicts with string `code` plus `name` and `organizationType`.
   - **Rate maps.** These are dicts keyed by org `code`. Each value, after `$hex[:path]` references are resolved, is a dict with `lastUpdated` (ms or an ISO string) and `rates`.
   - **`rates`.** This is `{CUR: {CASH|CLEARING|CARD: {buy, sell}}}`, where values are strings or numbers.
   - **`/api/rates` fallback.** The same `{code: {lastUpdated, rates}}` shape as plain JSON.
4. Adjust the detection in `parse_rsc` / `_norm_rates` (for example a renamed key, or a new kind added to `KIND_MAP`). Add the new sample as a fixture next to the old ones and write a test for it.
5. Run the tests and the cross-check (below), then redeploy with `sudo -n sh deploy/install.sh`.

## Tests

```sh
python3 -I tests/test_parse.py                 # parser on fixtures (+ live with RATEAM_LIVE=1)
RATEAM_LIVE=1 python3 -I tests/test_parse.py
python3 -I tests/test_svc.py                   # real sockets: allowlist, token, cache/stale, caps, deadlines
python3 -I tools/make_payload_fixture.py       # regenerate tests/fixtures/svc_payload.json after parser changes
lua5.4 tests/lua/run_tests.lua .               # plugin in a sandbox env (needs lua5.4 + lua-dkjson)
sh tools/mutants.sh                            # every line must say KILLED
python3 -I tools/crosscheck.py                 # independent numbers from rate.am /api/rates
```
