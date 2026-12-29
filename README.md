# rate-am: Armenian bank exchange rates for YaJarvis

You can ask the speaker «курс доллара», «где выгоднее купить евро» or «курс доллара в Ардшинбанке» and get rate.am's bank rates in AMD. The LLM can also call the `exchange_rates` tool.

Since **1.1.0 the plugin is self-contained**: the speaker fetches rate.am itself. Nothing runs on rates-host any more.

```
 Mini 3 speaker (192.0.2.21)                                       internet
 ┌─────────────────────────────────────────────┐   HTTPS GET (~12 KB)  ┌──────────────────────────────────────────────┐
 │ YaJarvis 0.11.2 · plugin rate-am 1.1.0 (Lua)│ ────────────────────▶ │ www.rate.am/api/rates?organizationType=BANK  │
 │  command(): RU/EN/HY phrases, no LLM        │ ◀──────────────────── │ {slug:{lastUpdated, rates:{CUR:{CASH|…}}}}   │
 │  tool exchange_rates                        │   every ≥10 min       └──────────────────────────────────────────────┘
 │  parse → outlier filter → best/avg → speech │
 │  cache: memory 10 min + last good in store  │
 └─────────────────────────────────────────────┘
```

## Data source

- **Endpoint.** `GET https://www.rate.am/api/rates?organizationType=BANK` returns about 12 KB of JSON in ~2 s. It isn't documented and needs no authentication.
  - The `organizationType` value is case-sensitive: `BANK` works, `bank` returns `{}`.
  - The answer has rates only, no bank names.
- **Redirects.** `www.rate.am` answers 200 directly for any User-Agent. The apex `rate.am` redirects (301) to the `www` root and drops the path, so the plugin calls `www` only and `network_allow` is just `["www.rate.am"]`.
- **Bank names.** These come from a static table `BANK_NAMES` (slug → en/ru/hy) inside `main.lua`. `tools/gen_bank_names.py` generates it from the banks page's RSC payload (see "Bank list changed" below). A slug missing from the table is spoken as a prettified slug (`new-test-bank` → "New Test Bank").

## Plugin behaviour

- **Parsing** follows the same rules as the Python reference `svc/rateam_parse.py`, and a parity test checks the two agree.
  - Each field is optional. A bad bank, currency or pair is skipped; one bad entry never breaks the rest.
  - Slugs must match ASCII `^[a-z0-9][a-z0-9-]*$` (≤64), and currencies must be three uppercase letters `A–Z`. Cross pairs and other keys are ignored.
  - `CASH` → cash, `CLEARING` → noncash, `CARD` → card. `RUR` is reported as `RUB`.
  - Rates are accepted only as plain decimals greater than 0. `"0.0"` means no rate on rate.am, and hex, `inf`, `nan`, `null` and junk are ignored.
- **Outlier filter.** For each currency the plugin takes the median of all buy and sell values. A pair outside [median/2, median×2] is dropped. This removes rates quoted in another currency, such as Converse card USD 78.62 (that is RUB per USD), but keeps genuine wide spreads such as Byblos RUB cash 3.11.
- **Summary.**
  - `best_buy` is the highest price a bank pays (the best place to sell your currency). `best_sell` is the lowest price a bank asks (the best place to buy). Banks that tie are all named, and the plugin also gives the averages.
  - A bank not updated for more than 72 h is still answered individually, with «Курс банка давно не обновлялся», but is left out of best and average.
- **Cache and failures.**
  - Data is reused for 10 minutes. After that, the next query fetches again.
  - If the fetch fails (network error, HTTP error, unparsable JSON, or fewer than 5 banks), the plugin keeps the last good data and adds «Данные могут быть устаревшими: обновлены N мин. назад». It doesn't retry for 60 s, so voice answers stay fast while rate.am is down.
  - The last good answer is also saved in `jarvis.store` (key `last_good`, ~12 KB). After a restart while rate.am is down, the plugin still answers, with the stale note.
  - With no data at all, it says «Сайт rate.am сейчас недоступен» or «rate.am вернул непонятный ответ».
- **Status card.**
  - `Готов` after a successful fetch, or `Готов (данные rate.am устарели)` when serving stale data.
  - Otherwise the exact problem: `Нет связи с rate.am`, `rate.am: http 503` or `rate.am: непонятный ответ`.
- **Limits.** Lua limits are 2 s CPU, 12 MB memory and 20 s wall time per call.
  - The fetch has `timeout_ms = 8000`.
  - In the lua5.4 harness on rates-host, a cold query (decoding 12 KB with pure-Lua dkjson, parse, outliers, summary, answer) takes about 5 ms of CPU. On the speaker JSON decoding is native and costs even less.
- **Manifest.**
  - `provides: ["tools","commands"]`, `permissions: ["tools","commands","network","storage"]`, `network_allow: ["www.rate.am"]`, `min_core: 0.11.0`.
  - The plugin needs no secrets. The only setting is «Курс по умолчанию» (наличные / безналичный / по карте), plus the panel button «Проверить курс доллара».
- **Tool** `exchange_rates(currency, bank?, kind?, goal?, lang?)`.
  - `currency` is an ISO code or a word («доллар»).
  - `goal` is `rate` by default, or `buy` / `sell` for "where is it cheapest to buy / best to sell".
  - The answer is short text ready for speech.
- **Voice commands.** The incoming text is lowercase with ё→е. Every word must be recognised, and the phrase needs a trigger plus a currency. Otherwise the plugin returns `nil` and YaJarvis or the LLM handles the phrase, so «переведи слово доллар» isn't captured. Examples:
  - RU: «курс доллара/евро/рубля/фунта…», «какой курс доллара сегодня», «почём доллар», «курс доллара безналичный / по карте», «где выгоднее купить/продать/поменять доллар», «курс доллара в Ардшинбанке / в ай ди банке», «курс доллара и евро».
  - EN: «dollar rate», «what's the USD rate at Ardshinbank», «where to buy euro».
  - HY: «դոլարի փոխարժեքը», «դոլարի փոխարժեքը արդշինբանկում», «որտեղ գնել դոլար».
- **Numbers for TTS.** Decimal comma in RU/HY, trailing zeros dropped: «покупка 355, продажа 359», «4,11».

## Install / reinstall

```sh
cd /opt/yajarvis/rateam
python3 -I tools/build_zip.py                         # -> dist/rate-am.zip (plugin.json + main.lua only)
sudo -n python3 -I tools/speaker_install.py           # login, POST /api/plugins/upload, settings, enable
sudo -n python3 -I tools/speaker_install.py --fresh   # same, but DELETE rate-am first (drops leftover saved settings)
sudo -n python3 -I tools/speaker_install.py --status
sudo -n python3 -I tools/speaker_install.py --check   # panel action -> tool handler on the speaker
sudo -n python3 -I tools/speaker_install.py --ask "курс доллара"   # command path, speak=false
```

- Only send `--ask` phrases the plugin handles. Anything else goes to the assistant's LLM through the openclaw-alfred bridge.
- Bump `version` in `plugin.json` for every change.
- The YaJarvis core keeps saved values for settings that a newer manifest no longer declares, and `set_settings` can't remove them. To get rid of such values, use `--fresh`. It uninstalls first, which also clears the `jarvis.store` data.
- To remove the plugin: Panel → Плагины → «Курсы rate.am» → удалить, or run `DELETE /api/plugins/rate-am`.

## When rate.am changes

- **The endpoint breaks.** Symptoms are a status of `rate.am: непонятный ответ` or `rate.am: http …`, or answers carrying the stale note.
  1. Save a fresh sample into a new empty directory. It is untrusted data, so read it only with `python3 -I` scripts kept elsewhere.
     ```sh
     D=$(mktemp -d); curl -s -o $D/api.json 'https://www.rate.am/api/rates?organizationType=BANK'
     python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); k=next(iter(d)); print(len(d), k, json.dumps(d[k])[:400])' $D/api.json
     ```
  2. Adjust `parse_rates` / `to_rate` / `to_epoch` in `main.lua`, and the same logic in `svc/rateam_parse.py`, which serves as the reference. Copy the sample to `tests/fixtures/api_rates_bank.json` and run `python3 -I tools/make_payload_fixture.py` to regenerate `api_expected.json`. Then run the tests below.
  3. If the JSON endpoint disappears altogether, the RSC payload of the banks page (header `RSC: 1`) still has the same data. `svc/rateam_parse.py:parse_rsc` parses it, but it is too heavy for Lua (130 KB with `$ref` indirection). The deprecated `rateam-svc` can be brought back as a proxy for that case; see below.
- **Bank list changed** (a new bank, or a renamed one): run `python3 -I tools/gen_bank_names.py --live`. It rewrites the `BANK_NAMES` block in `main.lua` from the live RSC pages in en/ru/hy. Then review the diff, test, bump the version and reinstall. Spoken STT spellings live in `BANK_ALIASES`; add an alias there when the recogniser spells a bank differently.

## Tests

```sh
lua5.4 tests/lua/run_tests.lua .              # plugin in a sandbox env, fake clock/store/fetch (needs lua5.4 + lua-dkjson)
lua5.4 tests/lua/run_tests.lua . live         # plugin against live www.rate.am (via curl), prints answers + CPU
python3 -I tests/test_parse.py                # reference parser on fixtures (+ live with RATEAM_LIVE=1)
python3 -I tests/test_svc.py                  # deprecated service (real sockets)
python3 -I tools/make_payload_fixture.py      # regenerate the reference payloads after parser changes
sh tools/mutants.sh                           # every line must say KILLED
python3 -I tools/crosscheck.py                # independent best/avg straight from rate.am, to compare with spoken answers
```

## Files

| Path | What |
|---|---|
| `plugin/rate-am/{plugin.json,main.lua}` | the plugin (fetch, parse, outliers, summary, speech, cache) |
| `tools/gen_bank_names.py` | generates the `BANK_NAMES` table in `main.lua` from rate.am RSC pages (fixtures or `--live`) |
| `tools/build_zip.py`, `tools/speaker_install.py` | packaging and installing on the speaker |
| `tools/crosscheck.py`, `tools/mutants.sh`, `tools/make_payload_fixture.py` | verification |
| `tools/explore_rsc.py`, `tools/ctxgrep.py` | helpers for inspecting rate.am pages |
| `tests/` | Lua harness, Python tests, fixtures (`api_rates_bank.json`, `api_expected.json`, RSC/HTML pages) |
| `svc/`, `deploy/` | **deprecated** rateam-svc (see below) |

## Deprecated: rateam-svc (1.0.x architecture)

Up to plugin 1.0.1, a stdlib-Python service on rates-host (`192.0.2.10:8897`, systemd `rateam-svc`) parsed rate.am and served the speaker a compact JSON. It had a Bearer token, an IP allowlist and a stale cache.

It was retired on 2026-12-23 after 1.1.0 was verified live. The unit was stopped, disabled and removed, `/etc/rateam-svc/token` was shredded, and `/opt/rateam-svc` was deleted. Nothing listens on 8897.

The code stays in `svc/` and `deploy/` for two reasons: `svc/rateam_parse.py` is the reference implementation the Lua port is tested against, and the RSC parser is the fallback if `/api/rates` disappears. To revive the service, run `sudo -n sh deploy/install.sh` (it creates a new token), then point a plugin at it.

## CI / Releases

GitHub Actions:

- **CI** (`.github/workflows/ci.yml`) — on every push/PR to `main`: runs the Lua plugin harness (`lua5.4 tests/lua/run_tests.lua .`), the Python parser/service tests (`python -m unittest discover -s tests`), and builds `dist/rate-am.zip` (uploaded as a build artifact).
- **Release** (`.github/workflows/release.yml`) — push a tag `vX.Y.Z` (must match `plugin.json` `version`). It re-runs the tests, builds the zip and publishes a GitHub Release with `rate-am-vX.Y.Z.zip` attached and auto-generated notes.

```bash
# cut a release once plugin.json version is bumped to e.g. 1.1.0
git tag v1.1.0 && git push origin v1.1.0
```
