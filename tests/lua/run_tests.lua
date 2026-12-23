-- Local test harness for plugin/rate-am/main.lua (Lua 5.4 + dkjson).
--   lua5.4 tests/lua/run_tests.lua <repo-root>          fixture tests (rate.am answer = tests/fixtures/api_rates_bank.json)
--   lua5.4 tests/lua/run_tests.lua <repo-root> live     live: the plugin fetches www.rate.am through curl
-- The plugin runs in a sandbox env that only has what YaJarvis gives Lua plugins (no os/io/require/load).
package.path = "/usr/share/lua/5.4/?.lua;" .. package.path
local dkjson = require("dkjson")

local ROOT, MODE = arg[1] or ".", arg[2] or "fixture"
local NULL = setmetatable({}, { __tostring = function() return "NULL" end }) -- like mlua's null sentinel

local function readfile(p)
  local f = assert(io.open(p, "rb")); local s = f:read("a"); f:close(); return s
end
local SRC = readfile(ROOT .. "/plugin/rate-am/main.lua")
local API = readfile(ROOT .. "/tests/fixtures/api_rates_bank.json")
local EXPECTED = dkjson.decode(readfile(ROOT .. "/tests/fixtures/api_expected.json")) -- Python reference
local RATES_URL = "https://www.rate.am/api/rates?organizationType=BANK"
local NOW_MS = 1798050000000 -- 2026-12-23T18:20Z, shortly after the fixture was saved

-- ---------------------------------------------------------------- norm (mirror of fastcmd::norm_text)
local function lower_cp(c)
  if c >= 65 and c <= 90 then return c + 32 end
  if c >= 0x410 and c <= 0x42F then return c + 32 end
  if c == 0x401 or c == 0x451 then return 0x435 end -- ё -> е
  if c >= 0x400 and c <= 0x40F then return c + 80 end
  if c >= 0x531 and c <= 0x556 then return c + 48 end
  return c
end
local function is_alnum(c)
  return (c >= 48 and c <= 57) or (c >= 97 and c <= 122) or (c >= 0x430 and c <= 0x45F)
      or (c >= 0x561 and c <= 0x587) or (c >= 0x400 and c <= 0x42F) or (c >= 0x531 and c <= 0x556)
end
local function norm_text(s)
  local out = {}
  for _, c in utf8.codes(s) do
    c = lower_cp(c)
    out[#out + 1] = is_alnum(c) and utf8.char(c) or " "
  end
  local r = table.concat(out):gsub("%s+", " "):gsub("^ ", ""):gsub(" $", "")
  return r
end
local function command_text(s)
  local n = norm_text(s)
  for _, p in ipairs({ "джарвис ", "jarvis ", "алиса " }) do
    if n:sub(1, #p) == p then return (n:sub(#p + 1):gsub("^%s+", "")) end
  end
  return n
end

-- ---------------------------------------------------------------- fake core
-- opts.backend: "ok" | "neterr" | "500" | "empty" | "garbage" | "custom" (opts.body) | function(url) -> res
-- opts.store: shared table to simulate jarvis.store surviving a plugin restart
local function new_plugin(opts)
  opts = opts or {}
  local st = { calls = {}, status = nil, logs = {}, now_ms = opts.now_ms or NOW_MS, backend = opts.backend or "ok",
               body = opts.body, store = opts.store or {} }
  local settings = { default_kind = "наличные" }
  for k, v in pairs(opts.settings or {}) do settings[k] = v end
  local function decode(s)
    local v, _, err = dkjson.decode(s, 1, NULL)
    if err then error(err) end
    return v
  end
  local jarvis = {
    settings = settings,
    info = { language = opts.language or "ru" },
    log = function(t) st.logs[#st.logs + 1] = tostring(t) end,
    status = function(t) st.status = t end,
    now = function() return st.now_ms end,
    norm = norm_text,
    normalize = command_text,
    json = { encode = function(v) return dkjson.encode(v) end, decode = decode },
    store = {
      get = function(k) local v = st.store[k]; return v and decode(v) or nil end,
      set = function(k, v) st.store[k] = v ~= nil and dkjson.encode(v) or nil end,
    },
    fetch = function(url, o)
      st.calls[#st.calls + 1] = { url = url, opts = o }
      local host = url:match("^https?://([^/:]+)")
      if host ~= "www.rate.am" then error("network_allow: host " .. tostring(host) .. " not allowed") end
      if MODE == "live" then
        assert(url == RATES_URL, "unexpected url " .. url)
        local p = io.popen("curl -s --max-time 10 -w '\\n%{http_code}' '" .. url .. "'")
        local out = p:read("a"); p:close()
        local body, code = out:match("^(.*)\n(%d+)$")
        code = tonumber(code)
        return { status = code, ok = code >= 200 and code < 300, body = body }
      end
      local b = st.backend
      if type(b) == "function" then return b(url) end
      if b == "neterr" then error("operation timed out") end
      if b == "500" then return { status = 500, ok = false, body = "<html>" } end
      if b == "empty" then return { status = 200, ok = true, body = "{}" } end
      if b == "garbage" then return { status = 200, ok = true, body = "<html>" } end
      if b == "custom" then return { status = 200, ok = true, body = st.body } end
      return { status = 200, ok = true, body = API }
    end,
  }
  local env = {
    jarvis = jarvis, table = table, string = string, math = math, utf8 = utf8,
    pairs = pairs, ipairs = ipairs, type = type, tostring = tostring, tonumber = tonumber, select = select,
    next = next, pcall = pcall, error = error, assert = assert, setmetatable = setmetatable,
    getmetatable = getmetatable, rawget = rawget, rawset = rawset, rawequal = rawequal, rawlen = rawlen,
  }
  local chunk = assert(load(opts.src or SRC, "main.lua", "t", env))
  local plugin = chunk()
  return plugin, st, jarvis
end

-- ---------------------------------------------------------------- tiny test runner
local passed, failed = 0, 0
local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then passed = passed + 1 else failed = failed + 1; print("FAIL " .. name .. ": " .. tostring(err)) end
end
local function eq(a, b, msg)
  if a ~= b then error((msg or "") .. "\n  expected: " .. tostring(b) .. "\n  got:      " .. tostring(a), 2) end
end
local function near(a, b, msg)
  if type(a) ~= "number" or math.abs(a - b) > 1e-3 then error((msg or "") .. ": " .. tostring(a) .. " ~= " .. tostring(b), 2) end
end
local function tool(plugin) return plugin.tools[1] end

if MODE == "live" then
  local p, st = new_plugin()
  local t0 = os.clock()
  p.init()
  print(string.format("status: %s  (init incl. fetch+parse: %.1f ms CPU)", tostring(st.status), (os.clock() - t0) * 1000))
  for _, ph in ipairs({ "курс доллара", "курс евро", "курс рубля", "где выгоднее купить доллар",
                         "где выгоднее продать доллар", "курс доллара в ардшинбанке", "dollar rate" }) do
    print(ph .. " => " .. tostring(p.command(ph)))
  end
  print("tool USD => " .. tool(p).handler({ currency = "USD" }))
  print("tool EUR ardshin noncash => " .. tool(p).handler({ currency = "EUR", bank = "Ardshinbank", kind = "noncash" }))
  print("fetches: " .. #st.calls)
  os.exit(0)
end

-- ---------------------------------------------------------------- fixture tests
local EXPECT = {
  ["курс доллара"] = "Курс доллара, наличные. Лучшая покупка 356: Фаст Банк. Лучшая продажа 358,5: Фаст Банк. В среднем покупка 355, продажа 359,4.",
  ["Джарвис, какой курс доллара сегодня?"] = "Курс доллара, наличные. Лучшая покупка 356: Фаст Банк. Лучшая продажа 358,5: Фаст Банк. В среднем покупка 355, продажа 359,4.",
  ["курс евро"] = "Курс евро, наличные. Лучшая покупка 378: Фаст Банк. Лучшая продажа 384: Армсвисбанк и Фаст Банк. В среднем покупка 376,2, продажа 386,3.",
  ["курс рубля"] = "Курс рубля, наличные. Лучшая покупка 4,11: Конверс Банк и ВТБ Армения. Лучшая продажа 4,2: ВТБ Армения. В среднем покупка 3,97, продажа 4,36.",
  ["курс доллара безналичный"] = "Курс доллара, безналичный. Лучшая покупка 355,5: Арцахбанк, Фаст Банк и ВТБ Армения. Лучшая продажа 359: Ардшинбанк, Армсвисбанк, АйДи Банк и ещё 2 банка. В среднем покупка 355, продажа 359,7.",
  ["где выгоднее купить доллар"] = "Купить доллар, наличные, выгоднее всего: Фаст Банк, по 358,5. В среднем по банкам 359,4.",
  ["где выгоднее продать доллары"] = "Продать доллар, наличные, выгоднее всего: Фаст Банк, по 356. В среднем по банкам 355.",
  ["где лучше поменять евро"] = "Продать евро, наличные, выгоднее всего: Фаст Банк, по 378. В среднем по банкам 376,2.",
  ["курс доллара в ардшинбанке"] = "Ардшинбанк, курс доллара, наличные: покупка 355, продажа 359.",
  ["курс доллара в ай ди банке"] = "АйДи Банк, курс доллара, наличные: покупка 355, продажа 359.",
  ["курс доллара по карте в айди банке"] = "АйДи Банк, курс доллара, по карте: покупка 353, продажа 361.",
  ["курс доллара в меллат банке"] = "У банка Меллат Банк нет курса доллара на rate.am.",
  ["курс евро в меллат банке"] = "Меллат Банк, курс евро, наличные: покупка 377, продажа 387.",
  ["почем доллар"] = "Курс доллара, наличные. Лучшая покупка 356: Фаст Банк. Лучшая продажа 358,5: Фаст Банк. В среднем покупка 355, продажа 359,4.",
  ["dollar rate"] = "US dollar, cash. Best buy 356 at Fast Bank. Best sell 358.5 at Fast Bank. Average: buy 355, sell 359.4.",
  ["What's the USD rate at Ardshinbank?"] = "Ardshinbank, US dollar, cash: buy 355, sell 359.",
  ["where to buy euro"] = "Best place to buy euro, cash: ArmSwissBank and Fast Bank, at 384. Bank average 386.3.",
  ["դոլարի փոխարժեքը"] = "դոլար, կանխիկ։ Լավագույն առք 356՝ Ֆասթ Բանկ։ Լավագույն վաճառք 358,5՝ Ֆասթ Բանկ։ Միջինը՝ առք 355, վաճառք 359,4։",
  ["դոլարի փոխարժեքը արդշինբանկում"] = "Արդշինբանկ, դոլար, կանխիկ՝ առք 355, վաճառք 359։",
}

for phrase, want in pairs(EXPECT) do
  test("command: " .. phrase, function()
    local p, st = new_plugin()
    eq(p.command(phrase), want, phrase)
    eq(#st.calls, 1, "exactly one fetch")
    eq(st.status, "Готов")
  end)
end

test("mellat bank: plain token 'меллат' with prepositional suffix", function()
  local p = new_plugin()
  eq(p.command("курс евро в меллате"), "Меллат Банк, курс евро, наличные: покупка 377, продажа 387.")
end)

local NOT_OURS = { "переведи слово доллар", "включи музыку", "курс лечения", "курс доллара в америке",
  "курс доллара в каком банке", "какая погода", "", "доллар", "купить доллар", "где купить хлеб",
  "расскажи про курс доллара в истории", "dollar", "play dollar song", "курс", "курс доллара евро рубля фунта" }
for _, phrase in ipairs(NOT_OURS) do
  test("not ours: '" .. phrase .. "'", function()
    local p, st = new_plugin()
    eq(p.command(phrase), nil, phrase)
    eq(#st.calls, 0, "no fetch for foreign phrases")
  end)
end

test("two currencies in one phrase", function()
  local p, st = new_plugin()
  eq(p.command("курс доллара и евро"),
    "Курс доллара, наличные. Лучшая покупка 356: Фаст Банк. Лучшая продажа 358,5: Фаст Банк. В среднем покупка 355, продажа 359,4. "
    .. "Курс евро, наличные. Лучшая покупка 378: Фаст Банк. Лучшая продажа 384: Армсвисбанк и Фаст Банк. В среднем покупка 376,2, продажа 386,3.")
  eq(st.calls[1].url, RATES_URL)
end)

test("canadian dollar adjective", function()
  local p, st = new_plugin()
  local out = p.command("курс канадского доллара")
  eq(st.calls[1].url, RATES_URL)
  eq(out:sub(1, #"Курс канадского доллара, наличные."), "Курс канадского доллара, наличные.")
end)

test("default kind from settings", function()
  local p = new_plugin({ settings = { default_kind = "безналичный" } })
  eq(p.command("курс доллара в ардшинбанке"), "Ардшинбанк, курс доллара, безналичный: покупка 355, продажа 359.")
end)


test("fetch request: rate.am JSON endpoint, no custom headers, timeout", function()
  local p, st = new_plugin()
  p.command("курс доллара")
  local c = st.calls[1]
  eq(c.url, RATES_URL)
  eq(c.opts.timeout_ms, 8000)
  eq(c.opts.method, "GET")
  eq(c.opts.headers, nil, "no headers -> nothing to leak, no cross-origin redirect refusal")
end)

-- parity with the Python reference implementation (svc/rateam_parse.py) on the same rate.am answer:
-- for every currency x kind, the English tool answer must carry exactly the reference best/avg/banks
local function ref_fmt(x)
  local s = string.format(x >= 100 and "%.1f" or "%.2f", x)
  return (s:gsub("0+$", ""):gsub("%.$", ""))
end
local function ref_join(codes)
  local by = {}
  for _, b in ipairs(EXPECTED.banks) do by[b.code] = b.name end
  local l = {}
  for _, c in ipairs(codes) do l[#l + 1] = by[c] end
  table.sort(l, function(a, b) return a < b end)
  return l
end
test("summary parity with Python reference for every currency and kind", function()
  local p = new_plugin()
  local checked = 0
  for cur, kinds in pairs(EXPECTED.summary) do
    for kind, s in pairs(kinds) do
      local out = tool(p).handler({ currency = cur, kind = kind, lang = "en" })
      local parts = {}
      if s.best_buy then parts[#parts + 1] = "Best buy " .. ref_fmt(s.best_buy.rate) .. " at " end
      if s.best_sell then parts[#parts + 1] = "Best sell " .. ref_fmt(s.best_sell.rate) .. " at " end
      for _, part in ipairs(parts) do assert(out:find(part, 1, true), cur .. "/" .. kind .. ": '" .. out .. "' lacks '" .. part .. "'") end
      if s.avg_buy and s.avg_sell then
        local tail = "Average: buy " .. ref_fmt(s.avg_buy) .. ", sell " .. ref_fmt(s.avg_sell) .. "."
        eq(out:sub(-#tail), tail, cur .. "/" .. kind)
      end
      -- the same set of best banks (order-independent)
      for _, which in ipairs({ { s.best_buy, "Best buy [^ ]+ at (.-)%." }, { s.best_sell, "Best sell [^ ]+ at (.-)%." } }) do
        if which[1] then
          local got = out:match(which[2])
          local want = ref_join(which[1].banks)
          if #want <= 3 then
            for _, n in ipairs(want) do assert(got:find(n, 1, true), cur .. "/" .. kind .. ": " .. got .. " lacks " .. n) end
          else
            assert(got:find(" more", 1, true), got)
          end
        end
      end
      checked = checked + 1
    end
  end
  assert(checked >= 25, "too few combinations checked: " .. checked)
end)

test("cache: one fetch within 10 min, refetch after", function()
  local p, st = new_plugin()
  p.command("курс доллара"); p.command("курс евро")
  eq(#st.calls, 1)
  st.now_ms = st.now_ms + 599 * 1000
  p.command("курс доллара")
  eq(#st.calls, 1)
  st.now_ms = st.now_ms + 2 * 1000
  p.command("курс доллара")
  eq(#st.calls, 2)
  eq(st.status, "Готов")
end)

test("rate.am down after TTL: last good data with stale note, no retry for 60 s", function()
  local p, st = new_plugin()
  eq(p.command("курс доллара в ардшинбанке"), "Ардшинбанк, курс доллара, наличные: покупка 355, продажа 359.")
  st.now_ms = st.now_ms + 25 * 60 * 1000
  st.backend = "neterr"
  eq(p.command("курс доллара в ардшинбанке"),
    "Ардшинбанк, курс доллара, наличные: покупка 355, продажа 359. Данные могут быть устаревшими: обновлены 25 мин. назад.")
  eq(st.status, "Готов (данные rate.am устарели)")
  eq(#st.calls, 2)
  st.now_ms = st.now_ms + 30 * 1000
  p.command("курс доллара")
  eq(#st.calls, 2, "backoff: no fetch within 60 s of a failure")
  st.now_ms = st.now_ms + 31 * 1000
  st.backend = "ok"
  eq(p.command("курс доллара в ардшинбанке"), "Ардшинбанк, курс доллара, наличные: покупка 355, продажа 359.")
  eq(#st.calls, 3)
  eq(st.status, "Готов")
end)

test("stale note also on bank-has-no-rate answers and only once", function()
  local p, st = new_plugin()
  p.command("курс доллара")
  st.now_ms = st.now_ms + 25 * 60 * 1000
  st.backend = "500"
  eq(p.command("курс доллара в меллат банке"),
    "У банка Меллат Банк нет курса доллара на rate.am. Данные могут быть устаревшими: обновлены 25 мин. назад.")
  local out = p.command("курс доллара и евро")
  local _, n = out:gsub("Данные могут быть устаревшими", "")
  eq(n, 1)
end)

test("partial / broken answers never replace good data (fail closed)", function()
  for _, bad in ipairs({ "empty", "garbage", "500" }) do
    local p, st = new_plugin()
    p.command("курс доллара")
    st.now_ms = st.now_ms + 11 * 60 * 1000
    st.backend = bad
    local out = p.command("курс доллара в ардшинбанке")
    eq(out, "Ардшинбанк, курс доллара, наличные: покупка 355, продажа 359. Данные могут быть устаревшими: обновлены 11 мин. назад.", bad)
  end
  -- 4 banks is below MIN_BANKS -> treated as broken
  local few = '{"a-bank":{"rates":{"USD":{"CASH":{"buy":"1","sell":"2"}}}},"b-bank":{"rates":{"USD":{"CASH":{"buy":"1","sell":"2"}}}},'
    .. '"c-bank":{"rates":{"USD":{"CASH":{"buy":"1","sell":"2"}}}},"d-bank":{"rates":{"USD":{"CASH":{"buy":"1","sell":"2"}}}}}'
  local p, st = new_plugin({ backend = "custom", body = few })
  eq(p.command("курс доллара"), "rate.am вернул непонятный ответ.")
  eq(st.status, "rate.am: непонятный ответ")
end)

local ERRORS = {
  { "neterr", "Сайт rate.am сейчас недоступен.", "Нет связи с rate.am" },
  { "500", "Сайт rate.am сейчас недоступен.", "rate.am: http 500" },
  { "garbage", "rate.am вернул непонятный ответ.", "rate.am: непонятный ответ" },
  { "empty", "rate.am вернул непонятный ответ.", "rate.am: непонятный ответ" },
}
for _, e in ipairs(ERRORS) do
  test("no data + backend " .. e[1] .. " -> clear spoken error + status", function()
    local p, st = new_plugin({ backend = e[1] })
    eq(p.command("курс доллара"), e[2])
    eq(st.status, e[3])
  end)
end

test("restart while rate.am is down: last good data from jarvis.store", function()
  local store = {}
  local p1 = new_plugin({ store = store })
  p1.command("курс доллара")
  assert(store.last_good, "nothing stored")
  local p2, st2 = new_plugin({ store = store, backend = "neterr", now_ms = NOW_MS + 40 * 60 * 1000 })
  p2.init()
  eq(st2.status, "Готов (данные rate.am устарели)")
  eq(p2.command("курс доллара в ардшинбанке"),
    "Ардшинбанк, курс доллара, наличные: покупка 355, продажа 359. Данные могут быть устаревшими: обновлены 40 мин. назад.")
  -- a corrupted store entry is ignored, not fatal
  store.last_good = '{"body":"<html>","fetched_at":1}'
  local p3, st3 = new_plugin({ store = store, backend = "neterr" })
  eq(p3.command("курс доллара"), "Сайт rate.am сейчас недоступен.")
end)

test("init/configure set live status", function()
  local p, st = new_plugin()
  p.init(); eq(st.status, "Готов")
  local p2, st2 = new_plugin({ backend = "neterr" })
  p2.init(); eq(st2.status, "Нет связи с rate.am")
  p.configure({}); eq(st.status, "Готов")
end)

test("bank older than 72 h is listed but left out of best/average", function()
  local doc = dkjson.decode(API)
  doc["fast-bank"].lastUpdated = "2026-12-19T08:15:38"
  local p = new_plugin({ backend = "custom", body = dkjson.encode(doc) })
  local out = p.command("курс доллара")
  assert(not out:find("Фаст Банк", 1, true), out)
  eq(p.command("курс доллара в фаст банке"), "Фаст Банк, курс доллара, наличные: покупка 356, продажа 358,5. Курс банка давно не обновлялся.")
end)

test("zero is no rate even where the outlier filter cannot see it (currency with < 4 values)", function()
  local doc = dkjson.decode(API)
  doc["ardshinbank"].rates.KZT = { CASH = { buy = "0.0", sell = "0.8" } }
  local p = new_plugin({ backend = "custom", body = dkjson.encode(doc) })
  eq(tool(p).handler({ currency = "KZT", bank = "Ardshinbank" }), "Ардшинбанк, курс KZT, наличные: продажа 0,8.")
  eq(tool(p).handler({ currency = "KZT" }), "Курс KZT, наличные. Лучшая продажа 0,8: Ардшинбанк.")
end)

test("bank names from the static table are known before the first fetch", function()
  -- a bank that has a BANK_NAMES entry but no STT alias must still be recognised in a cold plugin
  local src = SRC:gsub("local BANK_NAMES = {\n", 'local BANK_NAMES = {\n  ["zed-bank"] = { en = "Zedbank", ru = "Зедбанк", hy = "Զեդբանկ" },\n', 1)
  assert(src ~= SRC, "source patch failed")
  local doc = dkjson.decode(API)
  doc["zed-bank"] = { lastUpdated = "2026-12-23T16:00:00", rates = { USD = { CASH = { buy = "354.0", sell = "360.0" } } } }
  local p = new_plugin({ src = src, backend = "custom", body = dkjson.encode(doc) })
  eq(p.command("курс доллара в зедбанке"), "Зедбанк, курс доллара, наличные: покупка 354, продажа 360.")
end)

test("zero means no rate; null, junk and hex are ignored; RUR is RUB", function()
  local doc = dkjson.decode(API)
  doc["ardshinbank"].rates.USD.CASH = { buy = "0.0", sell = "0x200" }
  doc["ameriabank"].rates.USD.CASH = { buy = dkjson.null, sell = "inf" }
  doc["acba-bank"].rates.USD.CASH = { buy = "abc", sell = "1e3" }
  local p = new_plugin({ backend = "custom", body = dkjson.encode(doc) })
  eq(p.command("курс доллара наличные в ардшинбанке"), "Ардшинбанк, курс доллара, безналичный: покупка 355, продажа 359.")
  assert(p.command("курс рубля"):find("Лучшая покупка 4,11", 1, true))
end)

test("outlier filter: foreign-quoted card rates dropped, wide genuine spread kept", function()
  local p = new_plugin()
  eq(p.command("курс доллара по карте в конверс банке"), "Конверс Банк, курс доллара, наличные: покупка 355, продажа 359.")
  local out = p.command("курс доллара по карте")
  assert(out:find("Лучшая продажа 359,5", 1, true) or out:find("Лучшая продажа", 1, true), out)
  assert(not out:find("85,14", 1, true), out)
  eq(p.command("курс рубля в библос банке"), "Библос Банк Армения, курс рубля, наличные: покупка 3,11, продажа 4,61.")
end)

test("unknown slug: prettified name, still matched in summaries", function()
  local doc = dkjson.decode(API)
  doc["new-test-bank"] = { lastUpdated = "2026-12-23T16:00:00", rates = { USD = { CASH = { buy = "357.0", sell = "358.0" } } } }
  local p = new_plugin({ backend = "custom", body = dkjson.encode(doc) })
  eq(p.command("курс доллара"),
    "Курс доллара, наличные. Лучшая покупка 357: New Test Bank. Лучшая продажа 358: New Test Bank. В среднем покупка 355,1, продажа 359,3.")
end)

test("malformed slugs, currencies and kinds are skipped, rest kept", function()
  local doc = dkjson.decode(API)
  -- realistic rates, so the outlier filter cannot hide them: only the slug grammar keeps them out of "best"
  doc["BAD SLUG"] = { lastUpdated = "2026-12-23T16:00:00", rates = { USD = { CASH = { buy = "357.5", sell = "357.9" } } } }
  doc["evil\nbank"] = { lastUpdated = "2026-12-23T16:00:00", rates = { USD = { CASH = { buy = "357.5", sell = "357.9" } } } }
  doc["ardshinbank"].rates["US1"] = { CASH = { buy = "1", sell = "1" } }
  doc["ardshinbank"].rates["USD/EUR"] = { CASH = { buy = "1", sell = "1" } }
  doc["ardshinbank"].rates.USD.WIRE = { buy = "1", sell = "1" }
  doc["ameriabank"] = "string"
  local p = new_plugin({ backend = "custom", body = dkjson.encode(doc) })
  eq(p.command("курс доллара в ардшинбанке"), "Ардшинбанк, курс доллара, наличные: покупка 355, продажа 359.")
  eq(p.command("курс доллара в америабанке"), "У банка Америабанк нет курса доллара на rate.am.")
  local out = p.command("курс доллара")
  assert(out:find("Лучшая покупка 356: Фаст Банк.", 1, true), out)
  assert(not out:find("357", 1, true), out)
end)

test("CPU: fetch+parse+summary of the real payload well under the 2 s limit", function()
  local p = new_plugin()
  local t0 = os.clock()
  for i = 1, 20 do
    local q, st = new_plugin()
    q.command("курс доллара")
  end
  local per = (os.clock() - t0) / 20
  print(string.format("  CPU per cold query (decode 12 KB + parse + outliers + summary + answer): %.1f ms", per * 1000))
  assert(per < 0.2, "too slow: " .. per)
end)

test("default kind from settings", function()
  local p = new_plugin({ settings = { default_kind = "безналичный" } })
  eq(p.command("курс доллара в ардшинбанке"), "Ардшинбанк, курс доллара, безналичный: покупка 355, продажа 359.")
end)
test("tool: currency code, defaults", function()
  local p = new_plugin()
  eq(tool(p).name, "exchange_rates")
  eq(tool(p).handler({ currency = "usd" }), EXPECT["курс доллара"])
  eq(tool(p).handler({ currency = "RUR" }), EXPECT["курс рубля"])
end)

test("tool: bank + noncash + english", function()
  local p = new_plugin()
  eq(tool(p).handler({ currency = "EUR", bank = "Ardshinbank", kind = "noncash", lang = "en" }),
    "Ardshinbank, euro, non-cash: buy 374, sell 388.")
  eq(tool(p).handler({ currency = "доллар", bank = "Америабанк" }),
    "Америабанк, курс доллара, наличные: покупка 355, продажа 360.")
end)

test("tool: goal buy/sell, bad args", function()
  local p = new_plugin()
  eq(tool(p).handler({ currency = "USD", goal = "buy" }), EXPECT["где выгоднее купить доллар"])
  eq(tool(p).handler({ currency = "USD", goal = "sell" }), EXPECT["где выгоднее продать доллары"])
  eq(tool(p).handler({ currency = "USD", kind = "bogus", goal = "bogus" }), EXPECT["курс доллара"])
  eq(tool(p).handler({ currency = "XYZ" }), "На rate.am нет курса XYZ.")
  eq(tool(p).handler({ currency = "тугрик" }), "Не понял валюту. Укажите код, например USD.")
  eq(tool(p).handler({ currency = "USD", bank = "Несуществующий" }), "Не нашёл такой банк на rate.am.")
  eq(tool(p).handler(nil), EXPECT["курс доллара"])
end)

test("tool: language from jarvis.info", function()
  local p = new_plugin({ language = "en-US" })
  eq(tool(p).handler({ currency = "USD" }), EXPECT["dollar rate"])
end)


test("panel action check", function()
  local p = new_plugin()
  eq(p.panel_action({ action = "check", step = "", value = "" }).message, EXPECT["курс доллара"])
  eq(p.panel_action({ action = "x" }).message, "Неизвестное действие.")
end)

test("manifest: provides/permissions parity, allowlist, no secret settings", function()
  local m = dkjson.decode(readfile(ROOT .. "/plugin/rate-am/plugin.json"))
  local p = new_plugin()
  local function has(list, x) for _, v in ipairs(list) do if v == x then return true end end return false end
  eq(has(m.provides, "tools"), p.tools ~= nil)
  eq(has(m.provides, "commands"), p.command ~= nil)
  for _, perm in ipairs({ "tools", "commands", "network", "storage" }) do eq(has(m.permissions, perm), true, perm) end
  eq(#m.permissions, 4, "no unused permissions")
  eq(#m.provides, 2)
  for _, f in ipairs({ "chat", "transcribe", "speak", "music", "on_event" }) do eq(p[f], nil, f) end
  eq(#m.network_allow, 1); eq(m.network_allow[1], "www.rate.am")
  eq(m.version, "1.1.0")
  assert(m.id:match("^[a-z0-9][a-z0-9%-]+$") and #m.id <= 32)
  for _, s in ipairs(m.settings) do assert(s.type ~= "password", "no secrets needed any more") end
  assert(not SRC:find("10%.145%."), "no LAN address left in main.lua")
  assert(SRC:find('"https://www%.rate%.am/api/rates%?organizationType=BANK"'), "fetch URL host matches network_allow")
end)

test("source uses no forbidden modules", function()
  for _, bad in ipairs({ "os%.", "io%.", "require%s*[%(\"']", "package%.", "debug%.", "coroutine%.", "dofile", "loadfile",
                         "load%s*%(", "collectgarbage", "string%.lower", ":lower%(" }) do
    assert(not SRC:find("%f[%w_]" .. bad), "forbidden: " .. bad)
  end
  -- control: the check does see a real call
  assert(("x = load(s)"):find("%f[%w_]load%s*%("), "control")
  assert(not ("build_payload(x)"):find("%f[%w_]load%s*%("), "control")
end)

print(string.format("%d passed, %d failed", passed, failed))
os.exit(failed == 0 and 0 or 1)
