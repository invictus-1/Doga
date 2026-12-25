-- SPDX-License-Identifier: GPL-3.0-only
-- Copyright (c) 2026 invictus-1. Additional terms under section 7: see ADDITIONAL-TERMS.md

-- Screen readers, the page's side. While one listens, each drawing is also noted in words: the texts and
-- the places that can be pressed, as they are drawn. The host (src/access.rs) gets that as one message
-- and answers Windows with it. A press comes back as a number and is a click on that same place, so
-- nothing can be done here that a click can't do. While nobody listens, none of this runs.

local mp = require 'mp'

local A = { on = false, asked = false, whole = {} }
local EVERY = 0.2 -- seconds between two descriptions, at least
-- A thing: { key, role, name, more (said with the name), help, press, on, chosen, open, dead, away, value, at, of, kids }
local page -- { render, listen(on), kind(zone), front(all) -> from, to, over() -> the topmost layer, act(what, node, value) }
local items, layer_away, hushed
local last_t, timer = -1, nil
local numbers, count = {}, 1 -- each thing keeps its number as long as Dōga is open
local told, sent = {}, nil
local news_n, news, news_key, news_t = 0, '', nil, 0

-- What a thing is, as src/access.rs reads it:
-- b button, c one of several, k switch, l list, r row, m menu, i menu item, t tab, x text,
-- g group, d dialog, s slider, p progress

local function clean(s) return (tostring(s or ''):gsub('[%c]', ' '):gsub('\226\128\139', '')) end
A.clean = clean

function A.start(p)
  page = p
  mp.register_script_message('doga-access', function(v)
    if (v == 'on') == A.on then sent = nil; if A.on then page.render() end; return end
    A.on = v == 'on'
    A.asked = true
    items, sent, told, A.whole = nil, nil, {}, {}
    page.listen(A.on)
    if A.on then page.render() end
  end)
  mp.register_script_message('doga-access-do', function(what, n, value)
    local node = A.on and told[tonumber(n)]
    if node and not node.dead then page.act(what, node, value) end
  end)
end

-- Before a drawing: is this one to be told?
function A.begin()
  local now = mp.get_time()
  if now - last_t < EVERY and now >= last_t then
    timer = timer or mp.add_timeout(EVERY - (now - last_t) + 0.005, function() timer = nil; if A.on then page.render() end end)
    return false
  end
  last_t, items, layer_away, hushed = now, {}, false, false
  return true
end
function A.away(v) layer_away = v end -- what follows is only told, not drawn
function A.hush(v) hushed = v end     -- what follows is not told

function A.text(x, y, s, o, scale)
  if not items or hushed then return end
  o = o or {}
  if o.raw then s = s:gsub('{[^}]*}', ''):gsub('\\h', ' ') end
  s = A.whole[s] or s
  if s == '' then return end
  local an, px = o.an or 4, (o.size or 14) * scale
  items[#items + 1] = { text = s, x = x + ((an == 5 or an == 2) and 0 or (an == 6 or an == 3) and -1 or 1), y = an <= 3 and y - px * 0.4 or y,
    px = px, away = layer_away, clip = (o.extra or ''):find('\\clip', 1, true) and true or nil }
end
function A.zone(z)
  if not items or hushed then return end
  items[#items + 1] = { z = z, x = z.x, y = z.y, w = z.w, h = z.h, away = layer_away }
end
-- a named part of the page, up to A.close()
function A.open(name, help) if items then items[#items + 1] = { open = true, name = name, help = help } end end
function A.close() if items then items[#items + 1] = { close = true } end end
-- a list with all its rows, in sight or not
function A.list(node) if items and not hushed then items[#items + 1] = { list = node } end end
-- a drawing kit whose texts and places are noted (Setup)
function A.wrap(ctx)
  local txt, zone = ctx.txt, ctx.zone
  function ctx:txt(x, y, s, o) A.text(x, y, s, o, self.s); return txt(self, x, y, s, o) end
  function ctx:zone(...) zone(self, ...); A.zone(self.zones[#self.zones]) end
end

-- Said aloud once, with the next drawing. The same key again within five seconds says nothing.
-- While the host lets the page rest (nobody has asked for a while), the message alone goes to it.
function A.say(text, key)
  key = key or text
  if not A.asked or not text or text == '' then return end
  local now = mp.get_time()
  local again = key == news_key and now - news_t < 5
  news_t = now
  if again then return end
  news_key, news, news_n = key, clean(text), news_n + 1
  if not A.on then mp.commandv('script-message-to', 'main', 'doga-access', table.concat({ news_n, 0, news }, '\t')) end
end

local function number(key)
  local n = numbers[key]
  if not n then count = count + 1; n = count; numbers[key] = n end
  return n
end

-- After the drawing: puts it together and sends it, if it is different.
function A.finish()
  local all = items
  items = nil
  if not all then return end
  local from, to = page.front(all)
  -- what each text stands in: the last place drawn around it, or drawn right after it
  local places = {}
  for i = from, to do
    local it = all[i]
    if it.z then
      it.node = page.kind(it.z) -- nil: only a background; false: told elsewhere, its texts too
      if it.node ~= nil then places[#places + 1] = it end
    end
  end
  for i = from, to do
    local t = all[i]
    if t.text then
      local best
      for _, p in ipairs(places) do
        if p.away == t.away and t.x >= p.x and t.x < p.x + p.w and t.y >= p.y and t.y < p.y + p.h
          and (not best or p.w * p.h <= best.w * best.h) then best = p end
      end
      if best and not (best.node and best.node.only and best.node.name ~= t.text) then
        if best.node and not best.node.name then best.words = best.words or {}; best.words[#best.words + 1] = t.text end
        t.text = nil
      end
    end
  end
  local lines, used = {}, {}
  told = {}
  local function add(n, d)
    local key = n.key
    while used[key] do key = key .. '+' end
    used[key] = true
    n.n = number(key)
    told[n.n] = n
    local flags = (n.press and 'p' or '') .. (n.dead and 'd' or '') .. (n.away and 'a' or '') .. (n.on == true and 'O' or n.on == false and 'o' or '')
      .. (n.chosen == true and 'C' or n.chosen == false and 'c' or '') .. (n.open == true and 'E' or n.open == false and 'e' or '')
    local x, y, w, h = 0, 0, 0, 0
    if n.w and n.x and not n.away then x, y, w, h = math.floor(n.x), math.floor(n.y), math.ceil(n.w), math.ceil(n.h) end
    lines[#lines + 1] = table.concat({ n.n, d, n.role, flags, x, y, w, h, n.at or 0, n.of or 0, n.value and '=' .. clean(n.value) or '',
      clean((n.more or '') ~= '' and n.name .. ', ' .. n.more or n.name), clean(n.help) }, '\t')
    for _, k in ipairs(n.kids or {}) do add(k, d + 1) end
  end
  local over = page.over() -- what lies over everything: a menu, the settings
  local deep = over and 2 or 1
  if over then add(over, 1) end
  for _, n in ipairs(page.more and page.more(all) or {}) do add(n, deep) end
  local open, anon = nil, 0
  for i = from, to do
    local it = all[i]
    if it.open then
      open = { key = 'g ' .. clean(it.name), role = 'g', name = it.name, kids = {} }
      if (it.help or '') ~= '' then open.kids[1] = { key = 'h ' .. clean(it.name), role = 'x', name = it.help } end
    elseif it.close then
      if open then add(open, deep) end
      open = nil
    elseif it.list then
      add(it.list, deep)
    elseif it.node and it.node.bare then
      for _, n in ipairs(it.node.kids) do add(n, deep) end
    elseif it.node then
      local n = it.node
      n.name = n.name or table.concat(it.words or {}, ', ')
      n.x, n.y, n.w, n.h, n.away = it.z.x, it.z.y, it.z.w, it.z.h, it.away == true or it.z.w <= 0
      n.mid = it.y + it.h / 2 -- where it would be, cut off or not
      if open then open.kids[#open.kids + 1] = n else add(n, deep) end
    elseif it.text and not open and not (it.clip and not over) and not (over and it.text == over.name) then
      -- (a named part has its texts already, and a list too: what is left of it is cut off)
      anon = anon + 1
      local n = { key = 'x' .. anon, role = 'x', name = it.text, x = it.x, y = it.y - it.px / 2, w = 40 * it.px / 14, h = it.px,
        away = it.away == true }
      local y = it.y
      for j = i + 1, to do -- a sentence over several lines is one text
        local t = all[j]
        if not t.text or t.x ~= it.x or t.px ~= it.px or t.y <= y or t.y - y >= 1.6 * it.px then break end
        n.name, n.h, y, t.text = n.name .. ' ' .. t.text, n.h + t.y - y, t.y, nil
      end
      add(n, deep)
    end
  end
  local text = table.concat(lines, '\n')
  if page.told then page.told() end
  local head = table.concat({ news_n, over and over.n or 0, news }, '\t')
  local whole = head .. '\n' .. text
  if whole ~= sent then
    sent = whole
    mp.commandv('script-message-to', 'main', 'doga-access', whole)
  end
end

return A
