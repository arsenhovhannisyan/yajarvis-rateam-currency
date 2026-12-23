-- rate-am: Armenian bank exchange rates straight from rate.am (www.rate.am/api/rates, ~12 KB JSON).
-- Voice commands (RU/EN/HY) answer without an LLM; tool `exchange_rates` serves the assistant.

local RATES_URL = "https://www.rate.am/api/rates?organizationType=BANK"
local FETCH_TIMEOUT_MS = 8000     -- rate.am answers in ~2 s
local TTL_S = 600                 -- reuse data for 10 min
local RETRY_S = 60                -- after a failed fetch, serve old data without retrying for 60 s
local OLD_S = 72 * 3600           -- a bank not updated for 72 h is left out of best/average
local OUTLIER_FACTOR = 2.0        -- pair dropped if outside [median/2, median*2] for its currency
local OUTLIER_MIN = 4             -- ...when the currency has at least 4 values
local MIN_BANKS = 5               -- fewer banks than this = broken answer, keep the old data
local MAX_BODY = 1024 * 1024
local STORE_KEY = "last_good"

---------------------------------------------------------------------------- lexicon

-- currency stems (prefix match on a normalized word)
local CURRENCIES = {
  { code = "USD", stems = { "доллар", "бакс", "dollar", "buck", "usd", "դոլար" } },
  { code = "EUR", stems = { "евро", "euro", "eur", "եվրո" } },
  { code = "RUB", stems = { "рубл", "ruble", "rouble", "rub", "ռուբլ" } },
  { code = "GBP", stems = { "фунт", "pound", "gbp", "ֆունտ" } },
  { code = "CHF", stems = { "франк", "franc", "chf", "ֆրանկ" } },
  { code = "CNY", stems = { "юан", "yuan", "cny", "յուան" } },
  { code = "GEL", stems = { "лари", "lari", "gel", "լարի" } },
  { code = "AED", stems = { "дирхам", "dirham", "aed", "դիրհամ" } },
  { code = "JPY", stems = { "иен", "йен", "yen", "jpy", "իեն" } },
  { code = "XAU", stems = { "золот", "gold", "xau", "ոսկ" } },
  { code = "CAD", stems = { "cad" } },
  { code = "AUD", stems = { "aud" } },
  { code = "SEK", stems = { "sek", "крон", "krona", "kronor" } },
}
-- adjective before "доллар"/"dollar" switches the currency
local DOLLAR_ADJ = {
  { code = "CAD", stems = { "канадск", "canadian", "կանադական" } },
  { code = "AUD", stems = { "австралийск", "australian", "ավստրալիական" } },
  { code = "USD", stems = { "американск", "american", "ամերիկյան" } },
}

local CUR_TEXT = {
  ru = {
    USD = { "доллар", "доллара" }, EUR = { "евро", "евро" }, RUB = { "рубль", "рубля" },
    GBP = { "фунт", "фунта" }, CHF = { "франк", "франка" }, CNY = { "юань", "юаня" },
    GEL = { "лари", "лари" }, AED = { "дирхам", "дирхама" }, JPY = { "иену", "иены" },
    XAU = { "золото", "золота" }, CAD = { "канадский доллар", "канадского доллара" },
    AUD = { "австралийский доллар", "австралийского доллара" }, SEK = { "шведскую крону", "шведской кроны" },
  },
  en = {
    USD = { "US dollar" }, EUR = { "euro" }, RUB = { "rouble" }, GBP = { "pound" }, CHF = { "Swiss franc" },
    CNY = { "yuan" }, GEL = { "lari" }, AED = { "dirham" }, JPY = { "yen" }, XAU = { "gold" },
    CAD = { "Canadian dollar" }, AUD = { "Australian dollar" }, SEK = { "Swedish krona" },
  },
  hy = {
    USD = { "դոլար" }, EUR = { "եվրո" }, RUB = { "ռուբլի" }, GBP = { "ֆունտ" }, CHF = { "ֆրանկ" },
    CNY = { "յուան" }, GEL = { "լարի" }, AED = { "դիրհամ" }, JPY = { "իեն" }, XAU = { "ոսկի" },
    CAD = { "կանադական դոլար" }, AUD = { "ավստրալիական դոլար" }, SEK = { "շվեդական կրոն" },
  },
}

-- order matters: "безнал"/"non" before "налич"/"cash", "անկանխիկ" before "կանխիկ"
local KINDS = {
  { kind = "noncash", stems = { "безнал", "безнальн", "noncash", "cashless", "clearing", "transfer", "wire", "անկանխիկ" } },
  { kind = "cash", stems = { "налич", "нал", "кэш", "кеш", "cash", "կանխիկ" } },
  { kind = "card", stems = { "карт", "card", "քարտ" } },
}
local KIND_TEXT = {
  ru = { cash = "наличные", noncash = "безналичный", card = "по карте" },
  en = { cash = "cash", noncash = "non-cash", card = "card" },
  hy = { cash = "կանխիկ", noncash = "անկանխիկ", card = "քարտով" },
}

local RATE_WORDS = { ["курс"] = true, ["курсы"] = true, ["курса"] = true, ["почем"] = true, ["стоит"] = true,
  ["rate"] = true, ["rates"] = true, ["price"] = true,
  ["փոխարժեք"] = true, ["փոխարժեքը"] = true, ["փոխարժեքն"] = true, ["կուրս"] = true, ["կուրսը"] = true }
local WHERE_WORDS = { ["где"] = true, ["where"] = true, ["որտեղ"] = true, ["best"] = true, ["cheapest"] = true }
local BUY_WORDS = { ["купить"] = true, ["куплю"] = true, ["покупать"] = true, ["купить"] = true,
  ["buy"] = true, ["գնել"] = true }
local SELL_WORDS = { ["продать"] = true, ["продам"] = true, ["продавать"] = true, ["сдать"] = true,
  ["поменять"] = true, ["обменять"] = true, ["sell"] = true, ["վաճառել"] = true, ["ծախել"] = true,
  ["փոխել"] = true }
local PREP_WORDS = { ["в"] = true, ["во"] = true, ["at"] = true, ["in"] = true, ["у"] = true }
local FILLERS = {}
for w in ([[а и скажи подскажи какой какая какие каков сейчас сегодня мне нам пожалуйста узнай покажи
  назови по на банках банки банков банк банке банка армении ереване рейт ам обмена обменный обменные валют валюты валюта к
  драму драма драмов драм за один текущий актуальный самый лучший лучше выгоднее выгодно дешевле дороже всего
  можно сколько среди интересует какой-нибудь ли
  what whats is the tell me current todays today exchange of for to dram drams amd armenia yerevan banks
  now right please a an place can i it cheaper and price s
  ինչ ինչքան է այսօր հիմա բանկերում հայաստանում ասա որն ամենաշահավետ շահավետ ավելի լավ ա որտեղից]]):gmatch("%S+") do
  FILLERS[w] = true
end

-- bank aliases by rate.am slug (covers STT spellings); full names come from BANK_NAMES
local BANK_ALIASES = {
  ["acba-bank"] = { "акба", "acba", "akba", "ակբա" },
  ["ameriabank"] = { "америа", "америя", "ameria", "ամերիա" },
  ["ardshinbank"] = { "ардшин", "ardshin", "արդշին" },
  ["inekobank"] = { "инеко", "ineco", "ինեկո" },
  ["evocabank"] = { "эвока", "evoca", "էվոկա" },
  ["konvers-bank"] = { "конверс", "converse", "կոնվերս" },
  ["hayekonombank"] = { "армэконом", "арэконом", "армеконом", "armeconom", "հայէկոնոմ" },
  ["haybiznesbank"] = { "амио", "amio", "ամիօ" },
  ["fast-bank"] = { "фаст", "fastbank", "ֆասթ" },
  ["aydi-bank"] = { "айди", "idbank", "այդի" },
  ["arcakhbank"] = { "арцах", "artsakh", "արցախ" },
  ["vtbhayastan-bank"] = { "втб", "vtb", "վտբ" },
  ["yunibank"] = { "юнибанк", "unibank", "յունիբանկ" },
  ["armsvisbank"] = { "армсвис", "armswiss", "արմսվիս" },
  ["biblos-bank-armenia"] = { "библос", "byblos", "բիբլոս" },
  ["mellat-bank"] = { "меллат", "мелат", "mellat", "մելլաթ" },
  ["araratbank"] = { "арарат", "ararat", "արարատ" },
}

---------------------------------------------------------------------------- helpers

local function norm(s)
  return jarvis.norm(tostring(s or ""))
end

local function starts(s, p)
  return #p > 0 and s:sub(1, #p) == p
end

local function num(v)
  if type(v) == "number" and v == v and v > 0 and v < 1e7 then return v end
  return nil -- JSON null arrives as a sentinel, not nil
end

local function words(s)
  local out = {}
  for w in s:gmatch("%S+") do out[#out + 1] = w end
  return out
end

local function stem_hit(tok, list)
  for _, e in ipairs(list) do
    for _, st in ipairs(e.stems) do
      if starts(tok, st) then return e end
    end
  end
  return nil
end

local function detect_lang(text)
  if text:find("[\xd4\xd5\xd6]") and not text:find("\xd0") and not text:find("\xd1") then return "hy" end
  if text:find("[\xd0\xd1]") then return "ru" end
  return "en"
end

local function fmt(x, lang)
  if not x then return "?" end
  local s
  if x >= 100 then
    s = string.format("%.1f", x)
  else
    s = string.format("%.2f", x)
  end
  s = s:gsub("0+$", ""):gsub("%.$", "")
  if lang ~= "en" then s = s:gsub("%.", ",") end
  return s
end

local function join_names(list, lang)
  local n = #list
  local AND = ({ ru = " и ", en = " and ", hy = " և " })[lang]
  if n == 0 then return "" end
  if n == 1 then return list[1] end
  if n <= 3 then
    return table.concat(list, ", ", 1, n - 1) .. AND .. list[n]
  end
  local more = ({ ru = "ещё ", en = "", hy = "ևս " })[lang] .. tostring(n - 3)
  local tail = ({ ru = " банка", en = " more", hy = " բանկ" })[lang]
  if lang == "ru" then
    local m = (n - 3) % 10
    local h = (n - 3) % 100
    tail = (m == 1 and h ~= 11) and " банк" or ((m >= 2 and m <= 4 and (h < 12 or h > 14)) and " банка" or " банков")
  end
  return table.concat(list, ", ", 1, 3) .. AND .. more .. tail
end

---------------------------------------------------------------------------- data access
-- rate.am JSON: {slug: {lastUpdated: "2026-12-23T16:45:13" (UTC), rates: {CUR: {CASH|CLEARING|CARD: {buy, sell}}}}}
-- Port of svc/rateam_parse.py (parse_api_json + drop_outliers + build_payload). Upstream is untrusted:
-- every field is optional, a bad bank/currency/pair is skipped, never fatal.

-- BEGIN BANK_NAMES (generated by tools/gen_bank_names.py, do not edit by hand)
local BANK_NAMES = {
  ["acba-bank"] = { en = "Acba bank", ru = "Акба банк", hy = "Ակբա բանկ" },
  ["ameriabank"] = { en = "Ameriabank", ru = "Америабанк", hy = "Ամերիաբանկ" },
  ["araratbank"] = { en = "AraratBank", ru = "АраратБанк", hy = "ԱրարատԲանկ" },
  ["arcakhbank"] = { en = "Artsakhbank", ru = "Арцахбанк", hy = "Արցախբանկ" },
  ["ardshinbank"] = { en = "Ardshinbank", ru = "Ардшинбанк", hy = "Արդշինբանկ" },
  ["armsvisbank"] = { en = "ArmSwissBank", ru = "Армсвисбанк", hy = "Արմսվիսբանկ" },
  ["aydi-bank"] = { en = "ID Bank", ru = "АйДи Банк", hy = "ԱյԴի Բանկ" },
  ["biblos-bank-armenia"] = { en = "Byblos Bank Armenia", ru = "Библос Банк Армения", hy = "Բիբլոս Բանկ Արմենիա" },
  ["evocabank"] = { en = "Evocabank", ru = "Эвокабанк", hy = "Էվոկաբանկ" },
  ["fast-bank"] = { en = "Fast Bank", ru = "Фаст Банк", hy = "Ֆասթ Բանկ" },
  ["haybiznesbank"] = { en = "Amio Bank", ru = "Амио Банк", hy = "Ամիօ Բանկ" },
  ["hayekonombank"] = { en = "Armeconombank", ru = "Армэкономбанк", hy = "Հայէկոնոմբանկ" },
  ["inekobank"] = { en = "Inecobank", ru = "Инекобанк", hy = "Ինեկոբանկ" },
  ["konvers-bank"] = { en = "Converse Bank", ru = "Конверс Банк", hy = "Կոնվերս Բանկ" },
  ["mellat-bank"] = { en = "Mellat Bank", ru = "Меллат Банк", hy = "Մելլաթ բանկ" },
  ["vtbhayastan-bank"] = { en = "VTB Bank Armenia", ru = "ВТБ Армения", hy = "ՎՏԲ-Հայաստան Բանկ" },
  ["yunibank"] = { en = "Unibank", ru = "Юнибанк", hy = "Յունիբանկ" },
}
-- END BANK_NAMES

local KIND_MAP = { CASH = "cash", CLEARING = "noncash", CARD = "card" }
local CUR_ALIAS = { RUR = "RUB" }

local function pretty_slug(code)
  local parts = {}
  for p in code:gmatch("[^%-]+") do parts[#parts + 1] = p:sub(1, 1):upper() .. p:sub(2) end
  return table.concat(parts, " ")
end

local function bank_record(code)
  local n = BANK_NAMES[code] or {}
  local p = pretty_slug(code)
  return { code = code, name = n.en or n.ru or p, name_ru = n.ru or n.en or p, name_hy = n.hy or n.en or p }
end

-- slug -> {code, name, name_ru, name_hy}: static names + every slug seen in a rate.am response
local known_banks = {}
for code in pairs(BANK_NAMES) do known_banks[code] = bank_record(code) end
for code in pairs(BANK_ALIASES) do known_banks[code] = known_banks[code] or bank_record(code) end

local KIND_SETTING = { ["наличные"] = "cash", ["безналичный"] = "noncash", ["по карте"] = "card",
  cash = "cash", noncash = "noncash", card = "card" }
local function default_kind()
  return KIND_SETTING[tostring(jarvis.settings.default_kind or "")] or "cash"
end

local function set_status(text)
  pcall(jarvis.status, text)
end

local function now_s()
  return math.floor(jarvis.now() / 1000)
end

local function valid_slug(code)
  return type(code) == "string" and #code <= 64 and code:match("^[a-z0-9][a-z0-9%-]*$") ~= nil
end

-- "355.0" / "4,18" / 355 -> number; zero, negative, huge, hex, inf/nan, junk -> nil ("0.0" = no rate)
local function to_rate(v)
  if type(v) == "string" then
    v = v:gsub("^%s+", ""):gsub("%s+$", ""):gsub(",", ".")
    if #v == 0 or #v > 20 or not v:match("^[0-9]+%.?[0-9]*$") then return nil end
    v = tonumber(v)
  end
  if math.type(v) == nil or v ~= v or v <= 0 or v >= 1e7 then return nil end
  return v + 0.0
end

local function days_from_civil(y, m, d) -- Howard Hinnant's algorithm, proleptic Gregorian
  if m <= 2 then y = y - 1 end
  local era = (y >= 0 and y or y - 399) // 400
  local yoe = y - era * 400
  local mp = (m + 9) % 12
  local doy = (153 * mp + 2) // 5 + d - 1
  local doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
  return era * 146097 + doe - 719468
end

-- ISO "YYYY-MM-DDTHH:MM:SS[.fff][Z|±hh:mm]" (naive = UTC, as rate.am sends) or epoch ms/s -> epoch s
local function to_epoch(v)
  if math.type(v) ~= nil then
    if v ~= v or v <= 0 then return nil end
    return math.floor(v > 1e11 and v / 1000 or v)
  end
  if type(v) ~= "string" or #v < 19 or #v > 40 then return nil end
  local y, mo, d, h, mi, s, rest = v:match("^([0-9][0-9][0-9][0-9])%-([0-9][0-9])%-([0-9][0-9])[T ]([0-9][0-9]):([0-9][0-9]):([0-9][0-9])(.*)$")
  if not y then return nil end
  y, mo, d, h, mi, s = tonumber(y), tonumber(mo), tonumber(d), tonumber(h), tonumber(mi), tonumber(s)
  if mo < 1 or mo > 12 or d < 1 or d > 31 or h > 23 or mi > 59 or s > 60 then return nil end
  rest = rest:gsub("^%.[0-9]+", "")
  local off = 0
  if rest ~= "" and rest ~= "Z" then
    local sign, oh, om = rest:match("^([+-])([0-9][0-9]):?([0-9][0-9])$")
    if not sign then return nil end
    off = (tonumber(oh) * 3600 + tonumber(om) * 60) * (sign == "+" and 1 or -1)
  end
  return days_from_civil(y, mo, d) * 86400 + h * 3600 + mi * 60 + s - off
end

-- doc (decoded JSON) -> banks {slug -> {updated, rates = {CUR = {kind = {buy, sell}}}}}, count
local function parse_rates(doc)
  local banks, n = {}, 0
  if type(doc) ~= "table" then return banks, 0 end
  for code, e in pairs(doc) do
    if valid_slug(code) and type(e) == "table" and type(e.rates) == "table" then
      local rates, any = {}, false
      for cur, kinds in pairs(e.rates) do
        if type(cur) == "string" and cur:match("^[A-Z][A-Z][A-Z]$") and type(kinds) == "table" then
          cur = CUR_ALIAS[cur] or cur
          for kind, pair in pairs(kinds) do
            local k = KIND_MAP[kind]
            if k and type(pair) == "table" then
              local buy, sell = to_rate(pair.buy), to_rate(pair.sell)
              if buy or sell then
                rates[cur] = rates[cur] or {}
                rates[cur][k] = { buy = buy, sell = sell }
                any = true
              end
            end
          end
        end
      end
      if any then
        banks[code] = { updated = to_epoch(e.lastUpdated), rates = rates }
        n = n + 1
      end
    end
  end
  return banks, n
end

-- Drop pairs quoted in another currency (Converse card USD 78.62 = RUB per USD): per currency,
-- a pair with a value outside [median/2, median*2] of all values is removed. Returns drops count.
local function drop_outliers(banks)
  local by_cur = {}
  for _, b in pairs(banks) do
    for cur, kinds in pairs(b.rates) do
      local list = by_cur[cur] or {}
      by_cur[cur] = list
      for _, p in pairs(kinds) do
        if p.buy then list[#list + 1] = p.buy end
        if p.sell then list[#list + 1] = p.sell end
      end
    end
  end
  local med = {}
  for cur, list in pairs(by_cur) do
    if #list >= OUTLIER_MIN then
      table.sort(list)
      local mid = #list // 2
      med[cur] = (#list % 2 == 1) and list[mid + 1] or (list[mid] + list[mid + 1]) / 2
    end
  end
  local dropped = 0
  for code, b in pairs(banks) do
    for cur, kinds in pairs(b.rates) do
      local m = med[cur]
      if m then
        local lo, hi = m / OUTLIER_FACTOR, m * OUTLIER_FACTOR
        for kind, p in pairs(kinds) do
          if (p.buy and (p.buy < lo or p.buy > hi)) or (p.sell and (p.sell < lo or p.sell > hi)) then
            kinds[kind] = nil
            dropped = dropped + 1
          end
        end
        if next(kinds) == nil then b.rates[cur] = nil end
      end
    end
    if next(b.rates) == nil then banks[code] = nil end
  end
  return dropped
end

-- banks map -> {banks = sorted list with names + old flag, summary = {CUR = {kind = {best_buy, ...}}}}
local function build_payload(banks, now)
  local list = {}
  for code, b in pairs(banks) do
    local rec = known_banks[code] or bank_record(code)
    list[#list + 1] = { code = code, name = rec.name, name_ru = rec.name_ru, name_hy = rec.name_hy,
      updated = b.updated, rates = b.rates, old = (b.updated ~= nil and now - b.updated > OLD_S) }
  end
  table.sort(list, function(a, b) return a.code < b.code end)
  local acc = {}
  for _, rec in ipairs(list) do
    if not rec.old then
      for cur, kinds in pairs(rec.rates) do
        for kind, p in pairs(kinds) do
          acc[cur] = acc[cur] or {}
          local s = acc[cur][kind] or { buys = {}, sells = {} }
          acc[cur][kind] = s
          if p.buy then s.buys[#s.buys + 1] = { p.buy, rec.code } end
          if p.sell then s.sells[#s.sells + 1] = { p.sell, rec.code } end
        end
      end
    end
  end
  local summary = {}
  for cur, kinds in pairs(acc) do
    summary[cur] = {}
    for kind, s in pairs(kinds) do
      local out = { n_buy = #s.buys, n_sell = #s.sells }
      if #s.buys > 0 then
        local top, sum, who = -math.huge, 0, {}
        for _, x in ipairs(s.buys) do sum = sum + x[1]; if x[1] > top then top = x[1] end end
        for _, x in ipairs(s.buys) do if x[1] == top then who[#who + 1] = x[2] end end
        out.best_buy, out.avg_buy = { rate = top, banks = who }, sum / #s.buys
      end
      if #s.sells > 0 then
        local low, sum, who = math.huge, 0, {}
        for _, x in ipairs(s.sells) do sum = sum + x[1]; if x[1] < low then low = x[1] end end
        for _, x in ipairs(s.sells) do if x[1] == low then who[#who + 1] = x[2] end end
        out.best_sell, out.avg_sell = { rate = low, banks = who }, sum / #s.sells
      end
      summary[cur][kind] = out
    end
  end
  return { banks = list, summary = summary }
end

-- in-memory cache (+ last good body in jarvis.store so a restart while rate.am is down still answers)
local cache = { banks = nil, fetched_at = nil, last_attempt = nil, last_error = nil }

-- body -> banks map or nil, error kind. Refuses partial answers (fewer than MIN_BANKS banks).
local function decode_body(body)
  if type(body) ~= "string" or #body == 0 or #body > MAX_BODY then return nil, "bad" end
  local okj, doc = pcall(jarvis.json.decode, body)
  if not okj or type(doc) ~= "table" then return nil, "bad" end
  local banks, n = parse_rates(doc)
  if n < MIN_BANKS then return nil, "bad" end
  drop_outliers(banks)
  for code in pairs(banks) do known_banks[code] = known_banks[code] or bank_record(code) end
  return banks
end

local function restore_from_store()
  local ok, saved = pcall(jarvis.store.get, STORE_KEY)
  if not ok or type(saved) ~= "table" or math.type(saved.fetched_at) == nil then return end
  local banks = decode_body(saved.body)
  if banks then cache.banks, cache.fetched_at = banks, math.floor(saved.fetched_at) end
end

local function refresh(now)
  cache.last_attempt = now
  local ok, res = pcall(jarvis.fetch, RATES_URL, { method = "GET", timeout_ms = FETCH_TIMEOUT_MS })
  if not ok then
    cache.last_error = "net"
    jarvis.log("rate-am: fetch failed: " .. tostring(res):sub(1, 200))
    return
  end
  if type(res) ~= "table" or not res.ok then
    cache.last_error = "http " .. tostring(type(res) == "table" and res.status or "?")
    jarvis.log("rate-am: rate.am answered " .. cache.last_error)
    return
  end
  local banks, err = decode_body(res.body)
  if not banks then
    cache.last_error = err
    jarvis.log("rate-am: unusable answer from rate.am")
    return
  end
  cache.banks, cache.fetched_at, cache.last_error = banks, now, nil
  pcall(jarvis.store.set, STORE_KEY, { body = res.body, fetched_at = now })
end

local MSG = {
  ru = {
    net = "Сайт rate.am сейчас недоступен.",
    bad = "rate.am вернул непонятный ответ.",
    none = "На rate.am нет курса %s.",
    stale = " Данные могут быть устаревшими: обновлены %d мин. назад.",
    no_bank = "Не нашёл такой банк на rate.am.",
    bank_none = "У банка %s нет курса %s на rate.am.",
    old = " Курс банка давно не обновлялся.",
  },
  en = {
    net = "rate.am is unavailable right now.",
    bad = "rate.am returned an unexpected answer.",
    none = "rate.am has no %s rate.",
    stale = " The data may be outdated: updated %d minutes ago.",
    no_bank = "I could not find that bank on rate.am.",
    bank_none = "%s has no %s rate on rate.am.",
    old = " This bank has not updated its rate for a while.",
  },
  hy = {
    net = "rate.am-ը հիմա հասանելի չէ։",
    bad = "rate.am-ը անհասկանալի պատասխան տվեց։",
    none = "rate.am-ում %s-ի փոխարժեք չկա։",
    stale = " Տվյալները կարող են հնացած լինել՝ թարմացվել են %d րոպե առաջ։",
    no_bank = "Այդ բանկը rate.am-ում չգտա։",
    bank_none = "%s-ում %s-ի փոխարժեք չկա։",
    old = " Բանկի փոխարժեքը վաղուց չի թարմացվել։",
  },
}

-- returns payload {banks, summary, stale, age_s} or nil, spoken error
local function load_rates(lang)
  local now = now_s()
  if not cache.banks and not cache.last_attempt then restore_from_store() end
  local fresh = cache.banks ~= nil and now - cache.fetched_at < TTL_S
  local backoff = cache.last_error ~= nil and cache.last_attempt ~= nil and now - cache.last_attempt < RETRY_S
  if not fresh and not backoff then refresh(now) end
  if not cache.banks then
    set_status(cache.last_error == "bad" and "rate.am: непонятный ответ" or
      (cache.last_error == "net" and "Нет связи с rate.am" or ("rate.am: " .. tostring(cache.last_error))))
    return nil, cache.last_error == "bad" and MSG[lang].bad or MSG[lang].net
  end
  local data = build_payload(cache.banks, now)
  data.age_s = now - cache.fetched_at
  data.stale = data.age_s >= TTL_S
  set_status(data.stale and "Готов (данные rate.am устарели)" or "Готов")
  return data
end

---------------------------------------------------------------------------- bank matching

local function squash(s)
  return (norm(s):gsub("%s+", ""))
end

local function bank_stems(b)
  local stems = {}
  for _, a in ipairs(BANK_ALIASES[b.code] or {}) do stems[#stems + 1] = a end
  for _, key in ipairs({ "name", "name_ru", "name_hy" }) do
    if type(b[key]) == "string" then
      local s = squash(b[key])
      for _, suf in ipairs({ "банкармения", "bankarmenia", "բանկարմենիա", "банк", "bank", "բանկ" }) do
        if #s > #suf + 2 and s:sub(-#suf) == suf then s = s:sub(1, #s - #suf); break end
      end
      if #s >= 3 then stems[#stems + 1] = s end
    end
  end
  if type(b.code) == "string" then
    local c = b.code:gsub("%-bank.*$", ""):gsub("bank$", ""):gsub("%-", "")
    if #c >= 3 then stems[#stems + 1] = c end
  end
  return stems
end

-- Returns the known_banks record whose longest stem occurs in text, or nil.
local function match_bank(text)
  local s = squash(text)
  if s == "" then return nil end
  local best, best_len = nil, 0
  for _, b in pairs(known_banks) do
    for _, st in ipairs(bank_stems(b)) do
      if #st > best_len and s:find(st, 1, true) then best, best_len = b, #st end
    end
  end
  return best
end

local function bank_name(b, lang)
  if lang == "ru" then return b.name_ru or b.name or b.code end
  if lang == "hy" then return b.name_hy or b.name or b.code end
  return b.name or b.code
end

---------------------------------------------------------------------------- answers

local function cur_word(code, lang, case)
  local t = CUR_TEXT[lang][code]
  if not t then return code end
  return t[case or 1] or t[1]
end

local function stale_note(data, lang)
  if data.stale == true and type(data.age_s) == "number" then
    return string.format(MSG[lang].stale, math.floor(data.age_s / 60))
  end
  return ""
end

local function names_for(codes, data, lang)
  local by = {}
  for _, b in ipairs(data.banks) do by[b.code] = b end
  local out = {}
  if type(codes) ~= "table" then return out end
  for _, c in ipairs(codes) do
    if type(c) == "string" then out[#out + 1] = by[c] and bank_name(by[c], lang) or c end
  end
  return out
end

local function summary_answer(data, cur, kind, goal, lang)
  local s = data.summary[cur]
  s = type(s) == "table" and s[kind] or nil
  local kt = KIND_TEXT[lang][kind]
  if type(s) ~= "table" then
    local all = data.summary[cur]
    if type(all) == "table" then
      for _, k in ipairs({ "cash", "noncash", "card" }) do
        if k ~= kind and type(all[k]) == "table" then
          return summary_answer(data, cur, k, goal, lang)
        end
      end
    end
    return string.format(MSG[lang].none, cur_word(cur, lang, 2))
  end
  local bb, bs = type(s.best_buy) == "table" and s.best_buy or {}, type(s.best_sell) == "table" and s.best_sell or {}
  local buy, sell = num(bb.rate), num(bs.rate)
  local ab, as = num(s.avg_buy), num(s.avg_sell)
  local buyers, sellers = join_names(names_for(bb.banks, data, lang), lang), join_names(names_for(bs.banks, data, lang), lang)
  local out
  if lang == "ru" then
    if goal == "buy" and sell then
      out = string.format("Купить %s, %s, выгоднее всего: %s, по %s. В среднем по банкам %s.",
        cur_word(cur, lang, 1), kt, sellers, fmt(sell, lang), fmt(as, lang))
    elseif goal == "sell" and buy then
      out = string.format("Продать %s, %s, выгоднее всего: %s, по %s. В среднем по банкам %s.",
        cur_word(cur, lang, 1), kt, buyers, fmt(buy, lang), fmt(ab, lang))
    else
      local parts = { string.format("Курс %s, %s.", cur_word(cur, lang, 2), kt) }
      if buy then parts[#parts + 1] = string.format("Лучшая покупка %s: %s.", fmt(buy, lang), buyers) end
      if sell then parts[#parts + 1] = string.format("Лучшая продажа %s: %s.", fmt(sell, lang), sellers) end
      if ab and as then
        parts[#parts + 1] = string.format("В среднем покупка %s, продажа %s.", fmt(ab, lang), fmt(as, lang))
      end
      out = table.concat(parts, " ")
    end
  elseif lang == "hy" then
    if goal == "buy" and sell then
      out = string.format("%s (%s) գնելն ամենաշահավետն է՝ %s, %s։ Միջինը՝ %s։",
        cur_word(cur, lang), kt, sellers, fmt(sell, lang), fmt(as, lang))
    elseif goal == "sell" and buy then
      out = string.format("%s (%s) վաճառելն ամենաշահավետն է՝ %s, %s։ Միջինը՝ %s։",
        cur_word(cur, lang), kt, buyers, fmt(buy, lang), fmt(ab, lang))
    else
      out = string.format("%s, %s։ Լավագույն առք %s՝ %s։ Լավագույն վաճառք %s՝ %s։ Միջինը՝ առք %s, վաճառք %s։",
        cur_word(cur, lang), kt, fmt(buy, lang), buyers, fmt(sell, lang), sellers, fmt(ab, lang), fmt(as, lang))
    end
  else
    if goal == "buy" and sell then
      out = string.format("Best place to buy %s, %s: %s, at %s. Bank average %s.",
        cur_word(cur, lang), kt, sellers, fmt(sell, lang), fmt(as, lang))
    elseif goal == "sell" and buy then
      out = string.format("Best place to sell %s, %s: %s, at %s. Bank average %s.",
        cur_word(cur, lang), kt, buyers, fmt(buy, lang), fmt(ab, lang))
    else
      local parts = { string.format("%s, %s.", cur_word(cur, lang), kt) }
      if buy then parts[#parts + 1] = string.format("Best buy %s at %s.", fmt(buy, lang), buyers) end
      if sell then parts[#parts + 1] = string.format("Best sell %s at %s.", fmt(sell, lang), sellers) end
      if ab and as then parts[#parts + 1] = string.format("Average: buy %s, sell %s.", fmt(ab, lang), fmt(as, lang)) end
      out = table.concat(parts, " ")
    end
  end
  return out
end

local function bank_answer(data, b, cur, kind, lang)
  local name = bank_name(b, lang)
  local kinds = type(b.rates) == "table" and b.rates[cur] or nil
  if type(kinds) ~= "table" then
    return string.format(MSG[lang].bank_none, name, cur_word(cur, lang, 2))
  end
  local use = kind
  if type(kinds[use]) ~= "table" then
    use = nil
    for _, k in ipairs({ "cash", "noncash", "card" }) do
      if type(kinds[k]) == "table" then use = k; break end
    end
  end
  if not use then
    return string.format(MSG[lang].bank_none, name, cur_word(cur, lang, 2))
  end
  local p = kinds[use]
  local buy, sell = num(p.buy), num(p.sell)
  local kt = KIND_TEXT[lang][use]
  local out
  if lang == "ru" then
    local parts = {}
    if buy then parts[#parts + 1] = "покупка " .. fmt(buy, lang) end
    if sell then parts[#parts + 1] = "продажа " .. fmt(sell, lang) end
    out = string.format("%s, курс %s, %s: %s.", name, cur_word(cur, lang, 2), kt, table.concat(parts, ", "))
  elseif lang == "hy" then
    out = string.format("%s, %s, %s՝ առք %s, վաճառք %s։", name, cur_word(cur, lang), kt, fmt(buy, lang), fmt(sell, lang))
  else
    local parts = {}
    if buy then parts[#parts + 1] = "buy " .. fmt(buy, lang) end
    if sell then parts[#parts + 1] = "sell " .. fmt(sell, lang) end
    out = string.format("%s, %s, %s: %s.", name, cur_word(cur, lang), kt, table.concat(parts, ", "))
  end
  if b.old == true then out = out .. MSG[lang].old end
  return out
end

-- query = { currencies = {...}, kind = "cash", goal = "rate"|"buy"|"sell", bank_text = str|nil, lang = "ru" }
local function answer(q)
  local lang = q.lang
  local data, err = load_rates(lang)
  if not data then return err end
  local bank = nil
  if q.bank_text and q.bank_text ~= "" then
    local known = match_bank(q.bank_text)
    if not known then return MSG[lang].no_bank end
    bank = known -- no rates field -> bank_answer says the bank has no such rate
    for _, b in ipairs(data.banks) do if b.code == known.code then bank = b end end
  end
  local out = {}
  for _, cur in ipairs(q.currencies) do
    if bank then
      out[#out + 1] = bank_answer(data, bank, cur, q.kind, lang)
    else
      out[#out + 1] = summary_answer(data, cur, q.kind, q.goal, lang)
    end
  end
  return table.concat(out, " ") .. stale_note(data, lang) -- stale note once, at the end
end

---------------------------------------------------------------------------- command grammar

-- Returns query table or nil when the phrase is not ours. Every word must be understood.
local function parse_phrase(text)
  local t = words(text)
  if #t == 0 or #t > 14 then return nil end
  local q = { currencies = {}, kind = nil, goal = nil, lang = detect_lang(text) }
  local seen_cur, has_rate, has_where, verb = {}, false, false, nil
  local after_prep, bank_tokens, unknown = false, {}, {}
  local i = 1
  while i <= #t do
    local w = t[i]
    local adj = stem_hit(w, DOLLAR_ADJ)
    local nextw = t[i + 1] or ""
    if adj and (starts(nextw, "доллар") or starts(nextw, "dollar") or starts(nextw, "դոլար")) then
      if not seen_cur[adj.code] then seen_cur[adj.code] = true; q.currencies[#q.currencies + 1] = adj.code end
      i = i + 2
    else
      local k = stem_hit(w, KINDS)
      local c = (not k) and stem_hit(w, CURRENCIES) or nil
      if w == "non" and (nextw == "cash") then
        q.kind = "noncash"; i = i + 1
      elseif k then
        q.kind = q.kind or k.kind
      elseif c then
        if not seen_cur[c.code] then seen_cur[c.code] = true; q.currencies[#q.currencies + 1] = c.code end
      elseif RATE_WORDS[w] then
        has_rate = true
      elseif WHERE_WORDS[w] then
        has_where = true
      elseif BUY_WORDS[w] then
        verb = verb or "buy"
      elseif SELL_WORDS[w] then
        verb = verb or "sell"
      elseif PREP_WORDS[w] then
        after_prep = true
      elseif FILLERS[w] then
        -- fillers are fine anywhere
      elseif match_bank(w) then
        bank_tokens[#bank_tokens + 1] = w
      else
        unknown[#unknown + 1] = { i = i, w = w, prep = after_prep }
      end
      i = i + 1
    end
  end
  -- multi-word bank names ("ай ди банке", "конверс банк"): unknown words may join into a bank name
  if #unknown > 0 then
    local joined = {}
    for _, u in ipairs(unknown) do joined[#joined + 1] = u.w end
    local cand = table.concat(joined, "")
    if #unknown <= 3 and match_bank(cand) then
      for _, u in ipairs(unknown) do bank_tokens[#bank_tokens + 1] = u.w end
      unknown = {}
    end
  end
  if #unknown > 0 then return nil end
  if #q.currencies == 0 or #q.currencies > 3 then return nil end
  if verb and has_where then
    q.goal = verb
  elseif has_rate and not verb then
    q.goal = "rate"
  else
    return nil
  end
  if #bank_tokens > 0 then q.bank_text = table.concat(bank_tokens, " ") end
  q.kind = q.kind or default_kind()
  return q
end

---------------------------------------------------------------------------- tool

local function resolve_currency(v)
  local s = norm(v)
  if s:match("^[a-z][a-z][a-z]$") then
    local up = s:upper()
    if up == "RUR" then up = "RUB" end
    return up
  end
  local w = words(s)
  for idx, tok in ipairs(w) do
    local adj = stem_hit(tok, DOLLAR_ADJ)
    if adj and w[idx + 1] then return adj.code end
    local c = stem_hit(tok, CURRENCIES)
    if c then return c.code end
  end
  return nil
end

local function tool_handler(args)
  args = type(args) == "table" and args or {}
  local lang = tostring(args.lang or "")
  if lang ~= "ru" and lang ~= "en" and lang ~= "hy" then
    local il = type(jarvis.info) == "table" and tostring(jarvis.info.language or "") or ""
    lang = (il:sub(1, 2) == "en") and "en" or ((il:sub(1, 2) == "hy") and "hy" or "ru")
  end
  local cur = resolve_currency(args.currency or "USD")
  if not cur then
    return lang == "en" and "Unknown currency." or "Не понял валюту. Укажите код, например USD."
  end
  local kind = tostring(args.kind or "")
  if kind ~= "cash" and kind ~= "noncash" and kind ~= "card" then kind = default_kind() end
  local goal = tostring(args.goal or "rate")
  if goal ~= "buy" and goal ~= "sell" then goal = "rate" end
  local bank = type(args.bank) == "string" and args.bank:sub(1, 80) or nil
  return answer({ currencies = { cur }, kind = kind, goal = goal, bank_text = bank, lang = lang })
end

---------------------------------------------------------------------------- plugin

local function refresh_status()
  load_rates("ru") -- sets "Готов" or the concrete problem (fetches only when the cache is old)
end

return {
  init = function()
    refresh_status()
  end,

  configure = function(_settings)
    refresh_status()
  end,

  command = function(text)
    local q = parse_phrase(jarvis.normalize(tostring(text or "")))
    if not q then return nil end
    return answer(q)
  end,

  panel_action = function(req)
    if type(req) == "table" and req.action == "check" then
      return { message = tool_handler({ currency = "USD", kind = "cash", lang = "ru" }) }
    end
    return { message = "Неизвестное действие." }
  end,

  tools = {
    {
      name = "exchange_rates",
      description = "Курсы валют в банках Армении с rate.am (к армянскому драму). Возвращает лучшую покупку и продажу "
        .. "с названиями банков и средний курс, либо курс конкретного банка. «Покупка» = банк покупает валюту "
        .. "(по этому курсу выгодно продать), «продажа» = банк продаёт валюту (по этому курсу выгодно купить).",
      parameters = {
        type = "object",
        properties = {
          currency = { type = "string", description = "Код валюты ISO: USD, EUR, RUB, GBP, CHF, CNY, GEL, AED, CAD, AUD, JPY, SEK или XAU (золото)" },
          bank = { type = "string", description = "Название банка, если спрашивают про конкретный банк (например Ardshinbank, Америабанк)" },
          kind = { type = "string", enum = { "cash", "noncash", "card" }, description = "cash = наличные (по умолчанию), noncash = безналичный, card = по карте" },
          goal = { type = "string", enum = { "rate", "buy", "sell" }, description = "rate = курс; buy = где выгоднее купить валюту; sell = где выгоднее продать" },
          lang = { type = "string", enum = { "ru", "en", "hy" }, description = "Язык ответа" },
        },
        required = { "currency" },
      },
      handler = tool_handler,
    },
  },

}
