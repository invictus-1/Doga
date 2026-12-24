-- SPDX-License-Identifier: GPL-3.0-only
-- Copyright (c) 2026 invictus-1. Additional terms under section 7: see ADDITIONAL-TERMS.md

-- What the window says, in the language of whoever reads it. The English text is the key; a missing
-- translation stays English. lang/*.json hold the rest (the host reads the same files: src/words.rs),
-- and src/words_test.rs finds every key and checks them. Used by doga.lua and installer.lua.
--
-- In a key, {name} is a place to fill, and what follows || is a hint for translators nobody sees.
-- Never put a text together from pieces: a whole sentence with places.

local utils = require 'mp.utils'
local K = require 'kit'

local W = { lang = 'en' }

-- As Settings lists them, each by its own name.
W.NAMES = { { 'en', 'English' }, { 'de', 'Deutsch' }, { 'es', 'Español' }, { 'ru', 'Русский' }, { 'zh', '中文' },
  { 'ja', '日本語' }, { 'ko', '한국어' } }

local said, english = {}, {}

local function read(dir, lang)
  local f = io.open(dir .. '/lang/' .. lang .. '.json', 'rb')
  local s = f and f:read('*a')
  if f then f:close() end
  local t = s and utils.parse_json(s)
  return type(t) == 'table' and t or nil
end

function W.known(lang)
  for _, n in ipairs(W.NAMES) do if n[1] == lang then return true end end
  return false
end

-- dir: the folder with lang/ in it. A language that isn't there, or whose file is gone, is English.
function W.speak(dir, lang, android)
  english = read(dir, 'en') or {}
  local t = W.known(lang) and lang ~= 'en' and read(dir, lang) or nil
  W.lang, said = t and lang or 'en', t or {}
  K.use_font(W.lang, android)
end

local function plain(k) return (k:gsub('||.*$', '')) end
-- What is put in is never looked at again: a file may be called {n}.
local function put(text, with)
  if not with then return text end
  return (text:gsub('{(%w+)}', function(p) if with[p] ~= nil then return tostring(with[p]) end end))
end

-- tr('Update to {version}', { version = '1.2.3' })
function tr(k, with)
  local t = said[k]
  return put(type(t) == 'string' and t or plain(k), with)
end

local function form(lang, n)
  if lang == 'zh' or lang == 'ja' or lang == 'ko' then return 1 end
  if lang == 'ru' then
    local a, b = n % 10, n % 100
    return a == 1 and b ~= 11 and 1 or a >= 2 and a <= 4 and not (b >= 12 and b <= 14) and 2 or 3
  end
  return n == 1 and 1 or 2
end
W.form = form

-- trn('{n} videos', 3): the form that fits the number
function trn(k, n, with)
  local t, lang = said[k], W.lang
  if type(t) ~= 'table' then t, lang = english[k], 'en' end
  local text = type(t) == 'table' and (t[form(lang, n)] or t[#t]) or plain(k)
  local all = { n = n }
  for p, v in pairs(with or {}) do all[p] = v end
  return put(text, all)
end

-- Marks a text that is translated later, where it's shown: the test that lists all of them finds it.
function phrase(k) return k end

-- A number as the language writes it: 0,5 or 0.5
function W.num(s)
  if W.lang == 'de' or W.lang == 'es' or W.lang == 'ru' then return (tostring(s):gsub('%.', ',')) end
  return tostring(s)
end

local MONTHS = { phrase('Jan||month'), phrase('Feb||month'), phrase('Mar||month'), phrase('Apr||month'), phrase('May||month, short'), phrase('Jun||month'),
  phrase('Jul||month'), phrase('Aug||month'), phrase('Sep||month'), phrase('Oct||month'), phrase('Nov||month'), phrase('Dec||month') }
-- "4 Dec, 18:05"
function W.day(t)
  local d = os.date('*t', t)
  return tr('{day} {month}, {time}', { day = d.day, month = tr(MONTHS[d.month]), time = string.format('%02d:%02d', d.hour, d.min) })
end

K.words = W
