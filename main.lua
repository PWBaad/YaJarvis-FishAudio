-- Озвучка fish.audio для YaJarvis («Свой пайплайн»). Документация API: https://docs.fish.audio
local API = "https://api.fish.audio"
local MAX_KEYS = 5
local COOLDOWN_MS = 60 * 60 * 1000 -- нерабочий ключ на час уходит в конец очереди
local BUDGET_MS = 27000            -- ядро даёт на озвучку 30 секунд
local LONG_TEXT = 900              -- длиннее: 16 кГц, чтобы ответ влез в лимит 4 МБ
local MAX_TEXT = 1600
local FREE_MODEL = "s3-pro-free"
local MODELS = { ["s3-pro-free"] = true, ["s3-pro"] = true, ["s2.1-pro"] = true,
                 ["s2-pro"] = true, ["drama-3"] = true }
local SAMPLE_VOICE = "933563129e564b19a115bedd57b7406a" -- Sarah из документации fish.audio
-- При этих кодах пробуем следующий ключ. 400/404: личный голос виден только своему аккаунту.
local NEXT_KEY = { [400] = true, [401] = true, [402] = true, [403] = true, [404] = true, [429] = true }
local REASON = { [400] = "запрос или голос отклонён", [401] = "неверный ключ", [402] = "нет средств",
                 [403] = "нет доступа", [404] = "голос не найден", [429] = "слишком много запросов" }
local COOL = { [401] = true, [402] = true, [403] = true }

local cooling = {} -- "модель ключ" -> { till, status }
local current = nil -- последний сработавший ключ

local function fail(message)
  error("Fish Audio: " .. message, 0)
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

local function my_voices()
  local out, seen = {}, {}
  local rows = type(jarvis.settings.voices) == "table" and jarvis.settings.voices or {}
  for _, row in ipairs(rows) do
    local id = voice_id(row.id)
    if id and not seen[id] then
      seen[id] = true
      local name = (type(row.name) == "string" and row.name ~= "") and row.name or id
      out[#out + 1] = { id = id, name = name, note = id }
    end
  end
  return out
end

-- Обрезает слишком длинный ответ по концу предложения и выбирает частоту.
local function fit(text)
  local length = utf8.len(text) or #text
  if length > MAX_TEXT then
    local cut = text:sub(1, (utf8.offset(text, MAX_TEXT + 1) or #text + 1) - 1)
    text = cut:match("^(.*[%.!%?])") or cut
    length = utf8.len(text) or #text
    jarvis.log("Fish Audio: ответ слишком длинный, озвучена только начальная часть")
  end
  return text, (length > LONG_TEXT) and 16000 or 24000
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

local function speak(req)
  local text = tostring(req.text or "")
  if text:match("^%s*$") then fail("пустой текст для озвучки") end
  local list = keys()
  if #list == 0 then fail("добавьте API-ключ в настройках плагина") end

  local rate
  text, rate = fit(text)

  local voice = voice_id(req.voice)
  if not voice then
    local mine = my_voices()
    voice = mine[1] and mine[1].id or nil -- nil: голос сервиса по умолчанию
  end
  local body = jarvis.json.encode({ text = text, reference_id = voice, format = "pcm", sample_rate = rate })

  -- Модель из профиля берём только из списка: незнакомое имя fish.audio тарифицирует как s3-pro.
  local model = MODELS[req.model] and req.model or jarvis.settings.model
  if not MODELS[model] then model = FREE_MODEL end
  local models = { model }
  if model ~= FREE_MODEL and jarvis.settings.fallback_free ~= false then models[2] = FREE_MODEL end

  local deadline = jarvis.now() + BUDGET_MS
  local problems = {}
  for index, name in ipairs(models) do
    local order, no_money = queue(list, name, index < #models)
    for _, item in ipairs(order) do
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
      if res.status == 200 then
        if not res.body_base64 or res.body_base64 == "" then fail("сервис вернул пустой звук") end
        current = item.key
        cooling[name .. " " .. item.key] = nil
        jarvis.status("Ключ " .. item.n .. ", модель " .. name)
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
    if not no_money then break end -- бесплатная модель нужна только при пустом балансе
  end
  jarvis.status("Ошибка озвучки, смотрите журнал")
  fail(table.concat(problems, "; "))
end

-- Бесплатная проверка: GET /apikey/self не тратит баланс и не показывает его.
local function check_keys()
  local list = keys()
  if #list == 0 then return "Ни одного ключа нет." end
  cooling, current = {}, nil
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
      elseif res.status == 401 then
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
    lines[#lines + 1] = "Ключ " .. item.n .. ": " .. note
  end
  return table.concat(lines, ". ") .. "."
end

local function ready()
  cooling, current = {}, nil
  local count = #keys()
  jarvis.status(count > 0 and ("Ключей: " .. count) or "Добавьте API-ключ")
end

return {
  init = ready,
  configure = ready,
  speak = speak,
  voices = function()
    local mine = my_voices()
    if #mine > 0 then return mine end
    return { { id = SAMPLE_VOICE, name = "Sarah (пример)", note = "Добавьте свои голоса в настройках плагина" } }
  end,
  panel_action = function(req)
    if req.action ~= "check-keys" then return { message = "Неизвестное действие" } end
    return { message = check_keys() }
  end,
}
