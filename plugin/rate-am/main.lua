-- rate-am: Armenian bank exchange rates from rate.am (via rateam-svc on rates-host).
-- Voice commands (RU/EN/HY) answer without an LLM; tool `exchange_rates` serves the assistant.

local DEFAULT_URL = "http://192.0.2.10:8897"
local FETCH_TIMEOUT_MS = 8000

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

-- bank aliases by rate.am code (covers STT spellings); names from rateam-svc are added at runtime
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

-- code -> {code, name, name_ru, name_hy}: every bank seen in any response (responses are filtered by
-- currency, so one response may not list every bank). Seeded with rate.am codes for alias matching.
local known_banks = {}
for code in pairs(BANK_ALIASES) do known_banks[code] = { code = code } end

local function remember_banks(list)
  for _, b in ipairs(list) do
    if type(b) == "table" and type(b.code) == "string" and #b.code <= 64 then
      local k = known_banks[b.code] or { code = b.code }
      for _, f in ipairs({ "name", "name_ru", "name_hy" }) do
        if type(b[f]) == "string" then k[f] = b[f]:sub(1, 80) end
      end
      known_banks[b.code] = k
    end
  end
end

local KIND_SETTING = { ["наличные"] = "cash", ["безналичный"] = "noncash", ["по карте"] = "card",
  cash = "cash", noncash = "noncash", card = "card" }
local function default_kind()
  return KIND_SETTING[tostring(jarvis.settings.default_kind or "")] or "cash"
end

local function svc_base()
  local u = tostring(jarvis.settings.svc_url or "")
  if u == "" then u = DEFAULT_URL end
  u = u:gsub("/+$", "")
  if not u:match("^https?://[%w%.%-]+:?%d*$") then return nil end
  return u
end

local function set_status(text)
  pcall(jarvis.status, text)
end

local MSG = {
  ru = {
    no_token = "Укажите токен rateam-svc в настройках плагина «Курсы rate.am».",
    bad_url = "Адрес rateam-svc в настройках плагина неверный.",
    net = "Сервис курсов rate.am сейчас недоступен.",
    auth = "Сервис курсов отклонил токен. Проверьте токен в настройках плагина.",
    nodata = "Сервис курсов ещё не получил данные с rate.am. Попробуйте через минуту.",
    bad = "Сервис курсов вернул непонятный ответ.",
    none = "На rate.am нет курса %s.",
    forbidden = "Сервис курсов не принимает запросы с этой колонки (HTTP 403).",
    stale = " Данные могут быть устаревшими: обновлены %d мин. назад.",
    no_bank = "Не нашёл такой банк на rate.am.",
    bank_none = "У банка %s нет курса %s на rate.am.",
    old = " Курс банка давно не обновлялся.",
  },
  en = {
    no_token = "Set the rateam-svc token in the rate.am plugin settings.",
    bad_url = "The rateam-svc address in the plugin settings is invalid.",
    net = "The rate.am rates service is unavailable right now.",
    auth = "The rates service rejected the token. Check the plugin settings.",
    nodata = "The rates service has no data from rate.am yet. Try again in a minute.",
    bad = "The rates service returned an unexpected answer.",
    none = "rate.am has no %s rate.",
    forbidden = "The rates service does not accept requests from this speaker (HTTP 403).",
    stale = " The data may be outdated: updated %d minutes ago.",
    no_bank = "I could not find that bank on rate.am.",
    bank_none = "%s has no %s rate on rate.am.",
    old = " This bank has not updated its rate for a while.",
  },
  hy = {
    no_token = "Նշեք rateam-svc-ի թոքենը պլագինի կարգավորումներում։",
    bad_url = "rateam-svc-ի հասցեն սխալ է։",
    net = "Փոխարժեքների ծառայությունը հիմա հասանելի չէ։",
    auth = "Ծառայությունը մերժեց թոքենը։",
    nodata = "Ծառայությունը դեռ տվյալներ չունի։",
    bad = "Ծառայությունը անհասկանալի պատասխան տվեց։",
    none = "rate.am-ում %s-ի փոխարժեք չկա։",
    forbidden = "Ծառայությունը չի ընդունում այս բարձրախոսի հարցումները (HTTP 403)։",
    stale = " Տվյալները կարող են հնացած լինել՝ թարմացվել են %d րոպե առաջ։",
    no_bank = "Այդ բանկը rate.am-ում չգտա։",
    bank_none = "%s-ում %s-ի փոխարժեք չկա։",
    old = " Բանկի փոխարժեքը վաղուց չի թարմացվել։",
  },
}

-- returns data table or nil, message
local function load_rates(cur, lang)
  local m = MSG[lang]
  local token = tostring(jarvis.settings.token or "")
  if token == "" then set_status("Укажите токен rateam-svc"); return nil, m.no_token end
  local base = svc_base()
  if not base then set_status("Неверный адрес rateam-svc"); return nil, m.bad_url end
  local url = base .. "/rates"
  if cur then url = url .. "?currency=" .. cur end
  local ok, res = pcall(jarvis.fetch, url, {
    method = "GET",
    timeout_ms = FETCH_TIMEOUT_MS,
    headers = { ["Authorization"] = "Bearer " .. token, ["Accept"] = "application/json" },
  })
  if not ok then
    set_status("Нет связи с rateam-svc")
    jarvis.log("rate-am: fetch failed: " .. tostring(res):sub(1, 200))
    return nil, m.net
  end
  if res.status == 401 then set_status("rateam-svc: неверный токен (401)"); return nil, m.auth end
  if res.status == 403 then set_status("rateam-svc: колонке доступ запрещён (403)"); return nil, m.forbidden end
  if res.status == 503 then set_status("rateam-svc: нет данных"); return nil, m.nodata end
  if not res.ok then set_status("rateam-svc: HTTP " .. tostring(res.status)); return nil, m.net end
  local okj, data = pcall(jarvis.json.decode, res.body or "")
  if not okj or type(data) ~= "table" or type(data.banks) ~= "table" or type(data.summary) ~= "table" then
    set_status("rateam-svc: непонятный ответ")
    return nil, m.bad
  end
  remember_banks(data.banks)
  set_status(data.stale == true and "Готов (данные rate.am устарели)" or "Готов")
  return data, nil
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
  local data, err = load_rates(#q.currencies == 1 and q.currencies[1] or table.concat(q.currencies, ","), lang)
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
  if tostring(jarvis.settings.token or "") == "" then
    set_status("Укажите токен rateam-svc")
    return
  end
  load_rates("USD", "ru") -- sets "Готов" or the concrete problem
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
