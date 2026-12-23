-- Local test harness for plugin/rate-am/main.lua (Lua 5.4 + dkjson).
--   lua5.4 tests/lua/run_tests.lua <repo-root>            fixture tests
--   lua5.4 tests/lua/run_tests.lua <repo-root> live <hdrfile>  live: plugin -> rateam-svc on 127.0.0.1
-- The plugin runs in a sandbox env that only has what YaJarvis gives Lua plugins (no os/io/require/load).
package.path = "/usr/share/lua/5.4/?.lua;" .. package.path
local dkjson = require("dkjson")

local ROOT, MODE, HDRFILE = arg[1] or ".", arg[2] or "fixture", arg[3]
local NULL = setmetatable({}, { __tostring = function() return "NULL" end }) -- like mlua's null sentinel

local function readfile(p)
  local f = assert(io.open(p, "rb")); local s = f:read("a"); f:close(); return s
end
local SRC = readfile(ROOT .. "/plugin/rate-am/main.lua")
local PAYLOAD = readfile(ROOT .. "/tests/fixtures/svc_payload.json")
local TOKEN = "test-token-0123456789abcdef0123456789"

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
local function new_plugin(opts)
  opts = opts or {}
  local st = { calls = {}, status = nil, logs = {} }
  local settings = { svc_url = "http://192.0.2.10:8897", token = TOKEN, default_kind = "наличные" }
  for k, v in pairs(opts.settings or {}) do settings[k] = v end
  if opts.settings and opts.settings.token == false then settings.token = "" end
  local jarvis = {
    settings = settings,
    info = { language = opts.language or "ru" },
    log = function(t) st.logs[#st.logs + 1] = tostring(t) end,
    status = function(t) st.status = t end,
    now = function() return 1798050000000 end,
    norm = norm_text,
    normalize = command_text,
    urlencode = function(s) return (s:gsub("[^%w%-_.~]", function(c) return string.format("%%%02X", c:byte()) end)) end,
    json = {
      encode = function(v) return dkjson.encode(v) end,
      decode = function(s)
        local v, _, err = dkjson.decode(s, 1, NULL)
        if err then error(err) end
        return v
      end,
    },
    fetch = function(url, o)
      st.calls[#st.calls + 1] = { url = url, opts = o }
      local host = url:match("^https?://([^/:]+)")
      if host ~= "192.0.2.10" then error("network_allow: host " .. tostring(host) .. " not allowed") end
      if MODE == "live" then
        local u = url:gsub("^http://10%.145%.67%.17", "http://127.0.0.1")
        assert(u:match("^http://127%.0%.0%.1:%d+/rates[%w%?=,]*$"), "unexpected url " .. u)
        local p = io.popen("curl -s --max-time 10 -H @" .. HDRFILE .. " -w '\\n%{http_code}' '" .. u .. "'")
        local out = p:read("a"); p:close()
        local body, code = out:match("^(.*)\n(%d+)$")
        code = tonumber(code)
        return { status = code, ok = code >= 200 and code < 300, body = body }
      end
      local b = opts.backend or "ok"
      if b == "neterr" then error("connection refused (os error 111)") end
      if b == "401" then return { status = 401, ok = false, body = '{"error":"unauthorized"}' } end
      if b == "403" then return { status = 403, ok = false, body = "" } end
      if b == "503" then return { status = 503, ok = false, body = '{"error":"no data yet"}' } end
      if b == "garbage" then return { status = 200, ok = true, body = "<html>" } end
      if b == "custom" then return { status = 200, ok = true, body = opts.body } end
      local body = PAYLOAD
      if b == "stale" then body = body:gsub('"age_s":60,"stale":false', '"age_s":1500,"stale":true') end
      return { status = 200, ok = true, body = body }
    end,
  }
  local env = {
    jarvis = jarvis, table = table, string = string, math = math, utf8 = utf8,
    pairs = pairs, ipairs = ipairs, type = type, tostring = tostring, tonumber = tonumber, select = select,
    next = next, pcall = pcall, error = error, assert = assert, setmetatable = setmetatable,
    getmetatable = getmetatable, rawget = rawget, rawset = rawset, rawequal = rawequal, rawlen = rawlen,
  }
  local chunk = assert(load(SRC, "main.lua", "t", env))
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
local function tool(plugin) return plugin.tools[1] end

if MODE == "live" then
  -- live: plugin -> rateam-svc (rate.am). Print answers; the caller cross-checks numbers against rate.am.
  local p, st = new_plugin({ settings = { token = readfile(HDRFILE):match("Bearer (%S+)") } })
  p.init()
  print("status: " .. tostring(st.status))
  for _, ph in ipairs({ "курс доллара", "курс евро", "курс рубля", "где выгоднее купить доллар",
                         "где выгоднее продать доллар", "курс доллара в ардшинбанке", "dollar rate" }) do
    print(ph .. " => " .. tostring(p.command(ph)))
  end
  print("tool USD => " .. tool(p).handler({ currency = "USD" }))
  print("tool EUR ardshin noncash => " .. tool(p).handler({ currency = "EUR", bank = "Ardshinbank", kind = "noncash" }))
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
  eq(st.calls[1].url, "http://192.0.2.10:8897/rates?currency=USD,EUR")
end)

test("canadian dollar adjective", function()
  local p, st = new_plugin()
  local out = p.command("курс канадского доллара")
  eq(st.calls[1].url, "http://192.0.2.10:8897/rates?currency=CAD")
  eq(out:sub(1, #"Курс канадского доллара, наличные."), "Курс канадского доллара, наличные.")
end)

test("default kind from settings", function()
  local p = new_plugin({ settings = { default_kind = "безналичный" } })
  eq(p.command("курс доллара в ардшинбанке"), "Ардшинбанк, курс доллара, безналичный: покупка 355, продажа 359.")
end)

test("fetch request: allowlisted host, bearer token, currency filter, timeout", function()
  local p, st = new_plugin()
  p.command("курс доллара")
  local c = st.calls[1]
  eq(c.url, "http://192.0.2.10:8897/rates?currency=USD")
  eq(c.opts.headers["Authorization"], "Bearer " .. TOKEN)
  eq(c.opts.timeout_ms, 8000)
  eq(c.opts.method, "GET")
end)

test("stale note also on bank-has-no-rate answers", function()
  local p = new_plugin({ backend = "stale" })
  eq(p.command("курс доллара в меллат банке"),
    "У банка Меллат Банк нет курса доллара на rate.am. Данные могут быть устаревшими: обновлены 25 мин. назад.")
end)

test("stale data is announced", function()
  local p = new_plugin({ backend = "stale" })
  eq(p.command("курс доллара в ардшинбанке"),
    "Ардшинбанк, курс доллара, наличные: покупка 355, продажа 359. Данные могут быть устаревшими: обновлены 25 мин. назад.")
end)

test("stale note only once for two currencies", function()
  local p = new_plugin({ backend = "stale" })
  local out = p.command("курс доллара и евро")
  local _, n = out:gsub("Данные могут быть устаревшими", "")
  eq(n, 1)
  eq(out:sub(-#"обновлены 25 мин. назад."), "обновлены 25 мин. назад.")
end)

local ERRORS = {
  { "401", "Сервис курсов отклонил токен. Проверьте токен в настройках плагина.", "rateam-svc: неверный токен (401)" },
  { "403", "Сервис курсов не принимает запросы с этой колонки (HTTP 403).", "rateam-svc: колонке доступ запрещён (403)" },
  { "503", "Сервис курсов ещё не получил данные с rate.am. Попробуйте через минуту.", "rateam-svc: нет данных" },
  { "neterr", "Сервис курсов rate.am сейчас недоступен.", "Нет связи с rateam-svc" },
  { "garbage", "Сервис курсов вернул непонятный ответ.", "rateam-svc: непонятный ответ" },
}
for _, e in ipairs(ERRORS) do
  test("backend " .. e[1] .. " -> clear spoken error + status", function()
    local p, st = new_plugin({ backend = e[1] })
    eq(p.command("курс доллара"), e[2])
    eq(st.status, e[3])
    for _, l in ipairs(st.logs) do assert(not l:find(TOKEN, 1, true), "token in log") end
  end)
end

test("no token: no fetch, asks to configure", function()
  local p, st = new_plugin({ settings = { token = false } })
  p.init()
  eq(st.status, "Укажите токен rateam-svc")
  eq(p.command("курс доллара"), "Укажите токен rateam-svc в настройках плагина «Курсы rate.am».")
  eq(#st.calls, 0)
end)

test("bad svc_url refused before any fetch", function()
  for _, u in ipairs({ "file:///etc/passwd", "http://user:pw@192.0.2.10:8897", "http://192.0.2.10:8897/x?y", "javascript:x" }) do
    local p, st = new_plugin({ settings = { svc_url = u } })
    eq(p.command("курс доллара"), "Адрес rateam-svc в настройках плагина неверный.", u)
    eq(#st.calls, 0, u)
  end
end)

test("svc_url pointing elsewhere is blocked by network_allow (token never leaves)", function()
  local p, st = new_plugin({ settings = { svc_url = "http://evil.example.com:8897" } })
  eq(p.command("курс доллара"), "Сервис курсов rate.am сейчас недоступен.")
  eq(st.status, "Нет связи с rateam-svc")
end)

test("init/configure set live status", function()
  local p, st = new_plugin()
  p.init(); eq(st.status, "Готов")
  local p2, st2 = new_plugin({ backend = "neterr" })
  p2.init(); eq(st2.status, "Нет связи с rateam-svc")
  local p3, st3 = new_plugin({ backend = "stale" })
  p3.configure({}); eq(st3.status, "Готов (данные rate.am устарели)")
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

test("null fields from JSON are not numbers", function()
  local body = PAYLOAD:gsub('"USD":{"cash":{"best_buy":{"rate":356.0,"banks":%["fast%-bank"%]},"avg_buy":355.0',
    '"USD":{"cash":{"best_buy":null,"avg_buy":null', 1)
  assert(body ~= PAYLOAD, "fixture substitution failed")
  local p = new_plugin({ backend = "custom", body = body })
  eq(p.command("курс доллара"), "Курс доллара, наличные. Лучшая продажа 358,5: Фаст Банк.")
end)

test("missing kind falls back to an available one", function()
  local p = new_plugin()
  -- Mellat has EUR cash+noncash only; card requested
  eq(p.command("курс евро по карте в меллат банке"), "Меллат Банк, курс евро, наличные: покупка 377, продажа 387.")
end)

test("number formatting", function()
  local p = new_plugin()
  local body = PAYLOAD:gsub('"avg_buy":355.0,', '"avg_buy":355.04,', 1)
  local p2 = new_plugin({ backend = "custom", body = body })
  eq(p2.command("курс доллара"), "Курс доллара, наличные. Лучшая покупка 356: Фаст Банк. Лучшая продажа 358,5: Фаст Банк. В среднем покупка 355, продажа 359,4.")
end)

test("panel action check", function()
  local p = new_plugin()
  eq(p.panel_action({ action = "check", step = "", value = "" }).message, EXPECT["курс доллара"])
  eq(p.panel_action({ action = "x" }).message, "Неизвестное действие.")
end)

test("manifest: provides/permissions parity and exports", function()
  local m = dkjson.decode(readfile(ROOT .. "/plugin/rate-am/plugin.json"))
  local p = new_plugin()
  local function has(list, x) for _, v in ipairs(list) do if v == x then return true end end return false end
  eq(has(m.provides, "tools"), p.tools ~= nil)
  eq(has(m.provides, "commands"), p.command ~= nil)
  eq(has(m.permissions, "tools"), true)
  eq(has(m.permissions, "commands"), true)
  eq(has(m.permissions, "network"), true)
  eq(#m.permissions, 3, "no unused permissions")
  eq(#m.provides, 2)
  for _, f in ipairs({ "chat", "transcribe", "speak", "music", "on_event" }) do eq(p[f], nil, f) end
  eq(m.network_allow[1], "192.0.2.10"); eq(#m.network_allow, 1)
  assert(m.id:match("^[a-z0-9][a-z0-9%-]+$") and #m.id <= 32)
  for _, s in ipairs(m.settings) do
    if s.type == "password" then eq(s.default, "", "no secret default") end
  end
end)

test("source uses no forbidden modules", function()
  for _, bad in ipairs({ "os%.", "io%.", "require%s*[%(\"']", "package%.", "debug%.", "coroutine%.", "dofile", "loadfile",
                         "load%(", "collectgarbage", "string%.lower", ":lower%(" }) do
    assert(not SRC:find(bad), "forbidden: " .. bad)
  end
end)

print(string.format("%d passed, %d failed", passed, failed))
os.exit(failed == 0 and 0 or 1)
