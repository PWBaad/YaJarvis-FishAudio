-- Озвучка fish.audio для YaJarvis («Свой пайплайн»). Документация API: https://docs.fish.audio
local API = "https://api.fish.audio"
local MAX_KEYS = 5
local COOLDOWN_MS = 60 * 60 * 1000 -- нерабочий ключ на час уходит в конец очереди
local BUDGET_MS = 27000            -- ядро даёт на озвучку 30 секунд
local LONG_TEXT = 900              -- длиннее: 16 кГц в буферном режиме, чтобы ответ влез в лимит 4 МБ
local MAX_TEXT = 1600
local MAX_STREAM_TEXT = 4000
local PREWARM_TTL_MS = 20000       -- пул соединений ядра держит keep-alive 30 с
local CACHE_MAX_CHARS = 80         -- кешируем только короткие частые ответы («Включил», «Готово»…)
local CACHE_MAX_ITEM_BYTES = 160 * 1024
local CACHE_MAX_BYTES = 512 * 1024 -- не больше 512 КБ в 12 МБ песочнице Lua
local CATALOG_TTL_MS = 15 * 60 * 1000 -- кеш каталога голосов на 15 минут
local CATALOG_PAGE_SIZE = 30
local CATALOG_BUDGET_MS = 14000
local FREE_MODEL = "s3-pro-free"
local MODELS = { ["s3-pro-free"] = true, ["s3-pro"] = true, ["s2.1-pro-free"] = true,
                 ["s2.1-pro"] = true, ["s2-pro"] = true, ["drama-3"] = true }
local LATENCIES = { low = true, balanced = true, normal = true }
local SAMPLE_VOICE = "933563129e564b19a115bedd57b7406a" -- Sarah из документации fish.audio
-- При этих кодах пробуем следующий ключ. 400/404: личный голос виден только своему аккаунту.
local NEXT_KEY = { [400] = true, [401] = true, [402] = true, [403] = true, [404] = true, [429] = true }
local REASON = { [400] = "запрос или голос отклонён", [401] = "неверный ключ", [402] = "нет средств",
                 [403] = "нет доступа", [404] = "голос не найден", [429] = "слишком много запросов" }
local COOL = { [401] = true, [402] = true, [403] = true }

local cooling = {} -- "модель ключ" -> { till, status }
local current = nil -- последний сработавший ключ
local last_stream = nil -- { model, key, n } последнего потокового запроса (для fallback_on_error)
local last_net = 0 -- время последнего успешного контакта с api.fish.audio (для прогрева keep-alive)
local cache = {}   -- ключ -> { audio, rate, seq }
local cache_bytes = 0
local cache_seq = 0
local catalog_cache = nil -- { at, lang, items, recommended, popular }

local function fail(message)
  error("Fish Audio: " .. message, 0)
end

local function clear_cache()
  cache = {}
  cache_bytes = 0
  cache_seq = 0
end

local function cache_get(key)
  local item = cache[key]
  if not item then return nil end
  cache_seq = cache_seq + 1
  item.seq = cache_seq
  return item
end

local function cache_put(key, audio, rate)
  local size = #audio
  if size == 0 or size > CACHE_MAX_ITEM_BYTES or size > CACHE_MAX_BYTES then return end
  local prev = cache[key]
  if prev then
    cache_bytes = cache_bytes - #prev.audio
    cache[key] = nil
  end
  while cache_bytes + size > CACHE_MAX_BYTES do
    local oldest_key, oldest_seq = nil, nil
    for k, entry in pairs(cache) do
      if not oldest_seq or entry.seq < oldest_seq then
        oldest_key, oldest_seq = k, entry.seq
      end
    end
    if not oldest_key then break end
    cache_bytes = cache_bytes - #cache[oldest_key].audio
    cache[oldest_key] = nil
  end
  cache_seq = cache_seq + 1
  cache[key] = { audio = audio, rate = rate, seq = cache_seq }
  cache_bytes = cache_bytes + size
end

local function keys()
  local out, seen = {}, {}
  for i = 1, MAX_KEYS do
    local key = jarvis.settings["api_key_" .. i]
    if type(key) == "string" and key ~= "" and not seen[key] then
      seen[key] = true
      out[#out + 1] = { n = i, key = key }
    end
  end
  return out
end

-- Принимает чистый ID или ссылку на голос.
local function voice_id(value)
  if type(value) ~= "string" then return nil end
  for run in value:gmatch("%x+") do
    if #run == 32 then return run:lower() end
  end
  return nil
end

local function valid_lang(value)
  if type(value) ~= "string" then return nil end
  local trimmed = value:match("^%s*(.-)%s*$")
  if trimmed == "" or #trimmed > 35 then return nil end
  if not trimmed:match("^[A-Za-z0-9_%-]+$") then return nil end
  return trimmed
end

local function my_voices()
  local out, seen = {}, {}
  local rows = type(jarvis.settings.voices) == "table" and jarvis.settings.voices or {}
  for _, row in ipairs(rows) do
    local id = voice_id(row.id)
    if id and not seen[id] then
      seen[id] = true
      local name = (type(row.name) == "string" and row.name ~= "") and row.name or id
      out[#out + 1] = { id = id, name = name, note = "мой голос" }
    end
  end
  return out
end

local function catalog_language()
  local pref = jarvis.settings.catalog_lang
  if pref == "all" then return nil end
  if pref == "ru" or pref == "en" then return pref end
  local raw = type(jarvis.info) == "table" and valid_lang(jarvis.info.language) or nil
  if not raw then return "ru" end
  local base = raw:match("^([A-Za-z]+)")
  return base and base:lower() or "ru"
end

local function clip_utf8(s, max_chars)
  local len = utf8.len(s)
  if not len or len <= max_chars then return s end
  local stop = utf8.offset(s, max_chars + 1)
  return stop and (s:sub(1, stop - 1) .. "…") or s
end

local function format_count(n)
  if type(n) ~= "number" or n <= 0 then return nil end
  if n >= 1000000 then
    return (string.format("%.1fM", n / 1000000):gsub("%.0M$", "M"))
  elseif n >= 1000 then
    return tostring(math.floor(n / 1000 + 0.5)) .. "K"
  end
  return tostring(math.floor(n))
end

local function short_langs(langs, preferred)
  if type(langs) ~= "table" or #langs == 0 then return nil end
  local out, seen = {}, {}
  if preferred then
    for _, code in ipairs(langs) do
      if type(code) == "string" and code:match("^[A-Za-z0-9_%-]+$") and code:lower() == preferred then
        out[#out + 1] = code
        seen[code:lower()] = true
        break
      end
    end
  end
  for _, code in ipairs(langs) do
    if type(code) == "string" and code:match("^[A-Za-z0-9_%-]+$") then
      local low = code:lower()
      if not seen[low] then
        seen[low] = true
        out[#out + 1] = code
        if #out >= 2 then break end
      end
    end
  end
  return (#out > 0) and table.concat(out, "/") or nil
end

local function fetch_model_page(sort_by, lang, timeout_ms)
  local url = API .. "/model?page_size=" .. tostring(CATALOG_PAGE_SIZE) .. "&sort_by=" .. sort_by
  if lang then url = url .. "&language=" .. jarvis.urlencode(lang) end
  local attempts = {}
  for _, item in ipairs(keys()) do
    if item.key == current then
      table.insert(attempts, 1, item.key)
    else
      attempts[#attempts + 1] = item.key
    end
  end
  if #attempts == 0 then attempts[1] = false end

  local deadline = jarvis.now() + timeout_ms
  local last_err = nil
  for _, key in ipairs(attempts) do
    local left = deadline - jarvis.now()
    if left < 1000 then break end
    local headers = key and { Authorization = "Bearer " .. key } or nil
    local sent, res = pcall(jarvis.fetch, url, { headers = headers, timeout_ms = math.floor(left) })
    if not sent then return nil, "нет связи с api.fish.audio" end
    last_net = jarvis.now()
    if res.ok then
      local ok, data = pcall(jarvis.json.decode, res.body)
      if not ok or type(data) ~= "table" or type(data.items) ~= "table" then
        return nil, "некорректный ответ каталога"
      end
      if key and last_err then current = key end
      return data.items, nil
    end
    last_err = "HTTP " .. tostring(res.status)
    if res.status ~= 401 and res.status ~= 403 then
      return nil, last_err
    end
  end
  return nil, last_err or "превышено время ожидания"
end

-- Загружает рекомендуемые (score) и популярные (task_count) голоса без дублей по ID и названию.
local function load_catalog(force)
  if jarvis.settings.catalog_enabled == false then
    return {}, 0, 0, nil
  end
  local lang = catalog_language()
  local lang_key = lang or ""
  local now = jarvis.now()
  if not force and catalog_cache and catalog_cache.lang == lang_key and now - catalog_cache.at < CATALOG_TTL_MS then
    return catalog_cache.items, catalog_cache.recommended, catalog_cache.popular, nil
  end
  if jarvis.online and not jarvis.online() then
    if not force and catalog_cache and catalog_cache.lang == lang_key then
      return catalog_cache.items, catalog_cache.recommended, catalog_cache.popular, nil
    end
    return {}, 0, 0, "нет сети"
  end

  local deadline = now + CATALOG_BUDGET_MS
  local sources = {
    { sort = "score", label = "рекомендуемый" },
    { sort = "task_count", label = "популярный" },
  }
  local items, seen_ids, seen_titles = {}, {}, {}
  local rec_count, pop_count = 0, 0
  local fetched_any, last_err = false, nil

  for _, src in ipairs(sources) do
    local left = deadline - jarvis.now()
    if left < 1500 then
      last_err = last_err or "превышено время ожидания"
      break
    end
    local page, err = fetch_model_page(src.sort, lang, math.min(6000, math.floor(left)))
    if not page then
      last_err = err
      jarvis.log("Fish Audio: каталог (" .. src.sort .. "): " .. tostring(err))
    else
      fetched_any = true
      for _, row in ipairs(page) do
        if type(row) == "table"
          and (row.type == nil or row.type == "tts")
          and (row.state == nil or row.state == "trained")
          and row.dmca_taken_down ~= true
        then
          local id = voice_id(row._id)
          local raw_title = type(row.title) == "string" and row.title:gsub("%s+", " "):match("^%s*(.-)%s*$") or ""
          if id and raw_title ~= "" and not seen_ids[id] then
            local norm_title = jarvis.norm(raw_title)
            if norm_title == "" or not seen_titles[norm_title] then
              seen_ids[id] = true
              if norm_title ~= "" then seen_titles[norm_title] = true end
              local parts = { src.label }
              local langs = short_langs(row.languages, lang)
              if langs then parts[#parts + 1] = langs end
              local uses = format_count(row.task_count)
              if uses then parts[#parts + 1] = uses end
              items[#items + 1] = {
                id = id,
                name = clip_utf8(raw_title, 64),
                note = table.concat(parts, ", "),
              }
              if src.sort == "score" then
                rec_count = rec_count + 1
              else
                pop_count = pop_count + 1
              end
            end
          end
        end
      end
    end
  end

  if not fetched_any then
    if not force and catalog_cache and catalog_cache.lang == lang_key then
      return catalog_cache.items, catalog_cache.recommended, catalog_cache.popular, nil
    end
    return {}, 0, 0, last_err or "не удалось загрузить каталог"
  end

  catalog_cache = {
    at = jarvis.now(),
    lang = lang_key,
    items = items,
    recommended = rec_count,
    popular = pop_count,
  }
  return items, rec_count, pop_count, nil
end

local function all_voices()
  local out, seen = {}, {}
  for _, v in ipairs(my_voices()) do
    seen[v.id] = true
    out[#out + 1] = v
  end
  local catalog = load_catalog(false)
  for _, v in ipairs(catalog) do
    if not seen[v.id] then
      seen[v.id] = true
      out[#out + 1] = v
    end
  end
  if #out > 0 then return out end
  return { { id = SAMPLE_VOICE, name = "Sarah (пример)", note = "Добавьте свои голоса в настройках плагина" } }
end

local function refresh_voices_action()
  if jarvis.settings.catalog_enabled == false then
    return "Автозагрузка каталога выключена в настройках («Голоса»)."
  end
  local items, rec_count, pop_count, err = load_catalog(true)
  local mine = #my_voices()
  if err then
    return "Не удалось обновить каталог: " .. err .. ". Своих голосов: " .. mine .. "."
  end
  return "Каталог обновлён: " .. #items .. " голосов (" .. rec_count .. " рекомендуемых, " .. pop_count .. " популярных). Своих голосов: " .. mine .. ". Обновите страницу профиля, чтобы увидеть список."
end

-- Убирает простую Markdown-разметку и лишние переносы, не трогая кириллицу и теги [эмоций].
local function clean_text(raw)
  local trimmed = raw:match("^%s*(.-)%s*$")
  local s = trimmed
  s = s:gsub("```[%w_%-]*", " ")
  s = s:gsub("`", "")
  s = s:gsub("%*%*", "")
  s = s:gsub("__", "")
  s = s:gsub("^%s*#+%s+", "")
  s = s:gsub("\n%s*#+%s+", "\n")
  s = s:gsub("%s+", " ")
  s = s:match("^%s*(.-)%s*$")
  return (s ~= "") and s or trimmed
end

-- Обрезает слишком длинный ответ по концу предложения и выбирает частоту.
local function fit(text, streaming)
  text = clean_text(text)
  local max_len = streaming and MAX_STREAM_TEXT or MAX_TEXT
  local length = utf8.len(text) or #text
  if length > max_len then
    local cut = text:sub(1, (utf8.offset(text, max_len + 1) or #text + 1) - 1)
    text = cut:match("^(.*[%.!%?])") or cut
    length = utf8.len(text) or #text
    jarvis.log("Fish Audio: ответ слишком длинный, озвучена только начальная часть")
  end
  local pref = jarvis.settings.sample_rate
  local rate
  if pref == nil or pref == "" or pref == "16000" or pref == 16000 then
    rate = 16000
  elseif streaming then
    rate = 24000
  else
    rate = (length > LONG_TEXT) and 16000 or 24000
  end
  return text, rate, length
end

-- Рабочий ключ первым, отложенные в конце.
local function queue(list, model, skip_cooled)
  local first, ready, later, broke = {}, {}, {}, false
  for _, item in ipairs(list) do
    local mark = cooling[model .. " " .. item.key]
    if mark and mark.till > jarvis.now() then
      if skip_cooled and mark.status == 402 then
        broke = true -- баланс пуст: есть запасная модель, платную пока не дёргаем
      else
        later[#later + 1] = item
      end
    elseif item.key == current then
      first[#first + 1] = item
    else
      ready[#ready + 1] = item
    end
  end
  for _, item in ipairs(ready) do first[#first + 1] = item end
  for _, item in ipairs(later) do first[#first + 1] = item end
  return first, broke
end

-- Прогревает TCP/TLS-соединение к api.fish.audio, пока человек ещё договаривает фразу.
local function on_event(ev)
  if jarvis.settings.prewarm == false then return end
  if type(ev) ~= "table" or ev.type ~= "dialog.listening" then return end
  if ev.engine ~= nil and ev.engine ~= "classic" then return end
  if jarvis.online and not jarvis.online() then return end
  if #keys() == 0 then return end
  local now = jarvis.now()
  if now - last_net < PREWARM_TTL_MS then return end
  local sent = pcall(jarvis.fetch, API .. "/", { method = "HEAD", timeout_ms = 2000 })
  if sent then last_net = jarvis.now() end
end

local function speak(req)
  local text = tostring(req.text or "")
  if text:match("^%s*$") then fail("пустой текст для озвучки") end
  local list = keys()
  if #list == 0 then fail("добавьте API-ключ в настройках плагина") end

  local wants_stream = req.stream == true
  local rate, length
  text, rate, length = fit(text, wants_stream)

  local voice = voice_id(req.voice)
  if not voice then
    local mine = my_voices()
    voice = mine[1] and mine[1].id or nil -- nil: голос сервиса по умолчанию
  end
  local latency = LATENCIES[jarvis.settings.latency] and jarvis.settings.latency or "low"
  local lang = valid_lang(req.language) or (type(jarvis.info) == "table" and valid_lang(jarvis.info.language)) or nil

  local payload = {
    text = text,
    reference_id = voice,
    format = "pcm",
    sample_rate = rate,
    latency = latency,
  }
  if lang then payload.language = lang end
  local body = jarvis.json.encode(payload)

  -- Модель из профиля берём только из списка: незнакомое имя fish.audio тарифицирует как s3-pro.
  local model = MODELS[req.model] and req.model or jarvis.settings.model
  if not MODELS[model] then model = FREE_MODEL end
  local models = { model }
  if model ~= FREE_MODEL and jarvis.settings.fallback_free ~= false then models[2] = FREE_MODEL end

  local use_cache = jarvis.settings.cache_short ~= false and length <= CACHE_MAX_CHARS
  local cache_suffix = "\0" .. (voice or "") .. "\0" .. tostring(rate) .. "\0" .. latency .. "\0" .. (lang or "") .. "\0" .. text

  -- Потоковый путь (если ядро передало stream = true): отдаём дескриптор HTTP-запроса ядру,
  -- чтобы оно лило PCM-чанки напрямую в плеер без base64 и ожидания конца генерации.
  if wants_stream then
    last_stream = nil
    for index, name in ipairs(models) do
      local order = queue(list, name, index < #models)
      if use_cache and #order > 0 then
        local hit = cache_get(name .. cache_suffix)
        if hit then
          return { audio = hit.audio, rate = hit.rate }
        end
      end
      if #order > 0 then
        local item = order[1]
        last_stream = { model = name, key = item.key, n = item.n }
        jarvis.status("Ключ " .. item.n .. ", " .. name .. " (" .. math.floor(rate / 1000) .. " кГц, поток)")
        return {
          stream = {
            url = API .. "/v1/tts",
            method = "POST",
            headers = {
              Authorization = "Bearer " .. item.key,
              ["Content-Type"] = "application/json",
              model = name,
            },
            body = body,
            rate = rate,
            format = "pcm",
            timeout_ms = 25000,
          },
          fallback_on_error = true,
        }
      end
    end
  end

  local deadline = jarvis.now() + BUDGET_MS
  local problems = {}
  local stream_err = (type(req.stream_error_status) == "number") and req.stream_error_status or nil
  local failed_stream = nil
  if stream_err and last_stream then
    failed_stream = last_stream
    last_stream = nil
    if not NEXT_KEY[stream_err] then
      fail("сервис временно недоступен (HTTP " .. tostring(stream_err) .. ")")
    end
    if COOL[stream_err] then
      cooling[failed_stream.model .. " " .. failed_stream.key] = {
        till = jarvis.now() + COOLDOWN_MS,
        status = stream_err,
      }
    end
    local problem = "ключ " .. failed_stream.n .. ": " .. REASON[stream_err]
    problems[#problems + 1] = problem
    jarvis.log("Fish Audio, " .. failed_stream.model .. ", " .. problem)
  else
    last_stream = nil
  end
  for index, name in ipairs(models) do
    local order, no_money = queue(list, name, index < #models)
    if use_cache and #order > 0 then
      local hit = cache_get(name .. cache_suffix)
      if hit then
        return { audio = hit.audio, rate = hit.rate }
      end
    end
    for _, item in ipairs(order) do
      if failed_stream and name == failed_stream.model and item.key == failed_stream.key then
        if stream_err == 402 then no_money = true end
      else
        local left = deadline - jarvis.now()
        if left < 2000 then fail("сервис отвечает слишком долго") end
        local sent, res = pcall(jarvis.fetch, API .. "/v1/tts", {
          method = "POST",
          headers = { Authorization = "Bearer " .. item.key, ["Content-Type"] = "application/json", model = name },
          body = body,
          timeout_ms = math.min(25000, math.floor(left)),
          response_encoding = "base64",
        })
        if not sent then
          jarvis.log("Fish Audio: " .. tostring(res))
          fail("нет связи с api.fish.audio или ответ слишком большой. Проверьте интернет и VPN")
        end
        last_net = jarvis.now()
        if res.status == 200 then
          if not res.body_base64 or res.body_base64 == "" then fail("сервис вернул пустой звук") end
          current = item.key
          cooling[name .. " " .. item.key] = nil
          if use_cache then cache_put(name .. cache_suffix, res.body_base64, rate) end
          jarvis.status("Ключ " .. item.n .. ", " .. name .. " (" .. math.floor(rate / 1000) .. " кГц)")
          return { audio = res.body_base64, rate = rate }
        end
        if not NEXT_KEY[res.status] then
          fail("сервис временно недоступен (HTTP " .. tostring(res.status) .. ")")
        end
        if res.status == 402 then no_money = true end
        if COOL[res.status] then
          cooling[name .. " " .. item.key] = { till = jarvis.now() + COOLDOWN_MS, status = res.status }
        end
        local problem = "ключ " .. item.n .. ": " .. REASON[res.status]
        problems[#problems + 1] = problem
        jarvis.log("Fish Audio, " .. name .. ", " .. problem)
      end
    end
    if not no_money then break end -- бесплатная модель нужна только при пустом балансе
  end
  jarvis.status("Ошибка озвучки, смотрите журнал")
  fail(table.concat(problems, "; "))
end

-- Бесплатная проверка: GET /apikey/self не тратит баланс и не показывает его.
local function check_keys()
  local list = keys()
  if #list == 0 then return "Ни одного ключа нет." end
  cooling, current, last_stream = {}, nil, nil
  local lines, teams = {}, {}
  local deadline = jarvis.now() + 17000
  for _, item in ipairs(list) do
    local left = deadline - jarvis.now()
    local note = "не успел проверить"
    if left >= 1000 then
      local sent, res = pcall(jarvis.fetch, API .. "/apikey/self", {
        headers = { Authorization = "Bearer " .. item.key },
        timeout_ms = math.min(5000, math.floor(left)),
      })
      if not sent then
        note = "нет связи"
      else
        last_net = jarvis.now()
        if res.status == 401 then
          note = "неверный или отозван"
        elseif not res.ok then
          note = "HTTP " .. tostring(res.status)
        else
          local ok, data = pcall(jarvis.json.decode, res.body)
          data = (ok and type(data) == "table") and data or {}
          note = "принят"
          if type(data.spend_remaining_usd) == "string" then
            note = note .. ", остаток лимита $" .. data.spend_remaining_usd
          end
          if type(data.team_id) == "string" then
            if teams[data.team_id] then
              note = note .. ", тот же аккаунт, что у ключа " .. teams[data.team_id]
            else
              teams[data.team_id] = item.n
            end
          end
        end
      end
    end
    lines[#lines + 1] = "Ключ " .. item.n .. ": " .. note
  end
  return table.concat(lines, ". ") .. "."
end

local function ready()
  cooling, current, last_stream = {}, nil, nil
  clear_cache()
  catalog_cache = nil
  local count = #keys()
  jarvis.status(count > 0 and ("Ключей: " .. count) or "Добавьте API-ключ")
end

return {
  init = ready,
  configure = ready,
  on_event = on_event,
  speak = speak,
  voices = all_voices,
  panel_action = function(req)
    if req.action == "check-keys" then return { message = check_keys() } end
    if req.action == "refresh-voices" then return { message = refresh_voices_action() } end
    return { message = "Неизвестное действие" }
  end,
}
