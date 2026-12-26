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
local page -- { render, listen(on), kind(zone), front(all) -> from, to, over() -> the topmost layer, act(what, node, value),
           -- layer() -> what is on top, busy() -> no keys now, reveal(node), key(zone) -> its thing's key }
local items, layer_away, hushed
local last_t, timer = -1, nil
local numbers, count = {}, 1 -- each thing keeps its number as long as Dōga is open
local told, sent = {}, nil
local news_n, news, news_key, news_t = 0, '', nil, 0
local K = { order = {}, layers = {} } -- the keyboard, further down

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
    if A.on then page.render(); K.woken() end
  end)
  mp.register_script_message('doga-access-do', function(what, n, value)
    local node = A.on and told[tonumber(n)]
    if node and what == 'focus' then K.put(node)
    elseif node and not node.dead then page.act(what, node, value) end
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
-- A named part of the page, up to A.close(). Its small print is told with the part, not as a text in it: on
-- opening a dialog a reader says every text that stands in it. With `texts` it is a list of what is written there.
function A.open(name, help, texts) if items then items[#items + 1] = { open = true, name = name, help = help, texts = texts } end end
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

---------------------------------------------------------------------------
-- The keyboard. While someone listens, Tab and Shift+Tab go through what can be pressed, and the thing
-- they stop at is told as the one the keyboard is on. Things of one kind side by side (rows, choices, tabs)
-- are one stop, and the arrows go on inside. Enter presses the thing, and over the picture Space does too.
-- On the picture itself Enter, Space and the arrows stay what they are until Tab was pressed: then Enter
-- is for the thing, up to Esc, a click with the mouse, or STAY seconds without such a key while a video
-- plays. A ring is drawn round the thing for whoever still sees a little.
---------------------------------------------------------------------------
-- K.layers: what lies over what, each with the key of the thing the keyboard is on: { name, key }
local STAY = 8
-- (nowhere: it has no place to be seen at, and a key does the same)
local function stands(n) return not n.nowhere and (n.press and not n.dead or n.role == 's') end
local function in_menu(n) return n.up and n.up.role == 'm' end
-- the things n is one stop with
local function set_of(n)
  if in_menu(n) or not stands(n) then return end
  if n.up and n.up.role == 'l' then return n.up.k end
  if n.role == 'r' or n.role == 'c' or n.role == 't' then return (n.up and n.up.k or '') .. ' ' .. n.role end
end
local function top() return K.layers[#K.layers] end
local function on_thing()
  local key = top() and top().key
  if key then for _, n in ipairs(K.order) do if n.k == key then return n end end end
end

-- where Tab stops
local function stops(at)
  local one, all, late = {}, {}, {}
  for _, n in ipairs(K.order) do
    local s = set_of(n)
    if s and (not one[s] or n == at or n.chosen and one[s] ~= at) then one[s] = n end
  end
  for _, n in ipairs(K.order) do
    local s, over = set_of(n), n.up and set_of(n.up) -- (what belongs to a row comes with that row only)
    if stands(n) and (not s or one[s] == n) and (not over or one[over] == n.up) then
      local to = n.late and late or all -- (a Close comes last)
      to[#to + 1] = n
    end
  end
  for _, n in ipairs(late) do all[#all + 1] = n end
  return all
end

-- now: this drawing is told at once
local function again() last_t = -1; page.render() end

function K.put(n)
  if not page.layer or not top() or not stands(n) then return end
  -- What was left quietly is still the last thing a reader knows of, and it drops the same one told again:
  -- so that one comes back as another.
  if K.left == n.k then numbers[n.k] = nil end
  K.left = nil
  K.used, top().key, K.node, K.t = true, n.k, n, mp.get_time()
  if page.reveal then page.reveal(n) end
  again()
end
-- A press of a key while the page rests: it is asked for first.
function K.when_awake(fn)
  if A.on then return fn() end
  K.todo, K.todo_t = fn, mp.get_time()
  mp.commandv('script-message-to', 'main', 'doga-access', table.concat({ news_n, 0, news }, '\t'))
  mp.add_timeout(0.6, function() -- nobody listens any more: the keys do again what they always did
    if K.todo == fn and not A.on then K.todo = nil; A.leave(); K.free() end
  end)
end
function K.woken()
  local fn = K.todo
  K.todo = nil
  if fn and mp.get_time() - K.todo_t < 2 then fn() end
end

local function step(by)
  again()
  local at = on_thing()
  local all, to = stops(at), nil
  if K.into and by > 0 then -- a part that has just opened
    for _, n in ipairs(all) do
      if n.up and n.up.role == 'l' then to = n; break end
      if not to and n.k:sub(1, #K.into) == K.into then to = n end
    end
  end
  K.into = nil
  if not to and #all > 0 then
    local i = by > 0 and 0 or #all + 1
    for j, n in ipairs(all) do if n == at then i = j end end
    to = all[(i + by - 1) % #all + 1]
  end
  if to then K.put(to) end
end
local function beside(by)
  again()
  local at = on_thing()
  if not at then return step(by) end
  local s, all, i = set_of(at), {}, nil
  for _, n in ipairs(K.order) do
    if stands(n) and n.up == at.up and set_of(n) == s then all[#all + 1] = n; if n == at then i = #all end end
  end
  if i and all[i + by] then K.put(all[i + by]) end
end
local function press()
  again()
  local at = on_thing()
  K.t = mp.get_time()
  if at and at.press and not at.dead then page.act('press', at); again() end
end

-- Forced, and only while each is needed: at every other time a key does what it always did.
local KEYS = { { 'TAB', step, 1 }, { 'Shift+TAB', step, -1 }, { 'ENTER', press }, { 'KP_ENTER', press }, { 'SPACE', press },
  { 'DOWN', beside, 1 }, { 'UP', beside, -1 }, { 'RIGHT', beside, 1 }, { 'LEFT', beside, -1 }, { 'ESC', function() A.leave() end } }
local bound = {}
function K.free()
  for name in pairs(bound) do mp.remove_key_binding(name) end
  bound = {}
end
local function keys()
  if not page.layer then return end
  local at, want = on_thing(), {}
  if not (page.busy and page.busy()) then
    local picture = top() and top().name == 'video'
    want.TAB = not (page.taken and page.taken('TAB'))
    want['Shift+TAB'] = not (page.taken and page.taken('Shift+TAB'))
    if at then
      local s = set_of(at)
      want.ENTER, want.KP_ENTER, want.SPACE, want.ESC = true, true, not picture, picture
      want.UP = s ~= nil or in_menu(at)
      want.LEFT = s ~= nil and at.role ~= 'r' and not picture
    else want.UP = K.used and top() and top().name == 'menu' end
    want.DOWN, want.RIGHT = want.UP, want.LEFT
  end
  for _, k in ipairs(KEYS) do
    local name = 'reader-' .. k[1]
    if want[k[1]] and not bound[name] then
      bound[name] = true
      mp.add_forced_key_binding(k[1], name, function(e)
        -- a key that is held goes on slowly enough to be read, and never piles up drawings and messages
        if e and (e.event == 'up' or e.event == 'repeat' and (not k[3] or mp.get_time() - (K.t or 0) < 0.15)) then return end
        K.when_awake(function() k[2](k[3]) end)
      end, { complex = true, repeatable = true })
    elseif bound[name] and not want[k[1]] then
      bound[name] = nil
      mp.remove_key_binding(name)
    end
  end
end

-- The keyboard is on no thing any more, but on the window: Esc, or a click with the mouse. Quietly: nobody
-- did it, so the reader isn't told, or it would say the window's title into the film.
function A.leave(quietly)
  if not K.used then return end
  K.left = quietly and K.node and K.node.k or nil
  K.used, K.into = false, nil
  for _, l in ipairs(K.layers) do l.key = nil end
  K.node = nil
  keys()
  again()
end
-- The thing the keyboard is on, and the layer it is in.
function A.thing() if K.node then return K.node, top() and top().name end end
-- Now and then: over a video that plays, a keyboard that rests goes back to it.
function A.tick(playing)
  local n, layer = A.thing()
  if not n then return end
  if not playing or layer ~= 'video' then K.t = mp.get_time()
  elseif mp.get_time() - K.t > STAY then A.leave(true) end
end
-- The ring round it, last of a drawing. corner(zone): how much is cut off its corners, nil for one that is
-- only an area; that one gets the ring inside, a drawn one a little way off. To be seen on anything, it
-- lies on a dark one.
function A.ring(zones, corner, s, T, cut, stroke)
  local n = K.node
  if not n then return end
  for i = #zones, 1, -1 do
    local z = zones[i]
    if z.w > 0 and z.h > 0 and page.key(z) == n.key then
      local c = corner(z)
      local g = c and 2 * s or -2 * s
      -- (a line is drawn on the outside of its shape only, half as wide as asked for)
      local function line(at, wide, color, alpha)
        stroke(cut(z.x - at, z.y - at, z.w + 2 * at, z.h + 2 * at, c and c * s + 0.6 * at or 0), color, 2 * wide, alpha)
      end
      line(g - 2 * s, 6 * s, T.scrim, 0x20)
      line(g, 2 * s, T.accent, 0)
      return
    end
  end
end
-- A part of the page opened: the next Tab goes into it. Its things' keys begin with `key`.
function A.into(key) K.into = key end
-- It closed: a keyboard that was in it goes to the thing with this key.
function A.out(key) K.into, K.back = nil, key end

-- After the drawing: which layer is on top, and what the keyboard is on there. A layer that opens begins
-- without one, and the one below keeps its own until it is on top again.
function K.settle(over)
  if not page.layer then return over end
  local name = page.layer()
  for i, l in ipairs(K.layers) do
    if l.name == name then for j = #K.layers, i + 1, -1 do K.layers[j] = nil end end
  end
  if not top() or top().name ~= name then K.layers[#K.layers + 1] = { name = name } end
  if top().key and not on_thing() then top().key = K.back end
  K.back = nil
  local at = on_thing()
  if not at then top().key = nil end
  if at or over then K.left = nil end -- (it is told where the keyboard is now)
  if at and not K.node then K.t = mp.get_time() end -- (back from what lay over it)
  K.node = at
  keys()
  return at or over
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
  told, K.order = {}, {}
  local function add(n, d, up)
    local key = n.key
    while used[key] do key = key .. '+' end
    used[key] = true
    n.n = number(key)
    told[n.n] = n
    n.k, n.up, K.order[#K.order + 1] = key, up, n
    local flags = (n.press and 'p' or '') .. (n.dead and 'd' or '') .. (n.away and 'a' or '') .. (n.on == true and 'O' or n.on == false and 'o' or '')
      .. (n.chosen == true and 'C' or n.chosen == false and 'c' or '') .. (n.open == true and 'E' or n.open == false and 'e' or '')
    local x, y, w, h = 0, 0, 0, 0
    if n.w and n.x and not n.away then x, y, w, h = math.floor(n.x), math.floor(n.y), math.ceil(n.w), math.ceil(n.h) end
    lines[#lines + 1] = table.concat({ n.n, d, n.role, flags, x, y, w, h, n.at or 0, n.of or 0, n.value and '=' .. clean(n.value) or '',
      clean((n.more or '') ~= '' and n.name .. ', ' .. n.more or n.name), clean(n.help) }, '\t')
    for _, k in ipairs(n.kids or {}) do add(k, d + 1, n) end
  end
  local over = page.over() -- what lies over everything: a menu, the settings
  local deep = over and 2 or 1
  if over then add(over, 1) end
  for _, n in ipairs(page.more and page.more(all) or {}) do add(n, deep, over) end
  local open, anon = nil, 0
  for i = from, to do
    local it = all[i]
    if it.open then
      open = { key = 'g ' .. clean(it.name), role = it.texts and 'l' or 'g', name = it.name, help = it.help, texts = it.texts, kids = {} }
    elseif it.close then
      if open then add(open, deep, over) end
      open = nil
    elseif it.list then
      add(it.list, deep, over)
    elseif it.node and it.node.bare then
      for _, n in ipairs(it.node.kids) do add(n, deep, over) end
    elseif it.node then
      local n = it.node
      n.name = n.name or table.concat(it.words or {}, ', ')
      n.x, n.y, n.w, n.h, n.away = it.z.x, it.z.y, it.z.w, it.z.h, it.away == true or it.z.w <= 0
      n.mid = it.y + it.h / 2 -- where it would be, cut off or not
      if open then open.kids[#open.kids + 1] = n else add(n, deep, over) end
    elseif it.text and (not open or open.texts) and not (it.clip and not over) and not (over and it.text == over.name) then
      -- (a named part has its texts already, and a list too: what is left of it is cut off)
      anon = anon + 1
      local n = { key = 'x' .. anon, role = open and 'r' or 'x', name = it.text, x = it.x, y = it.y - it.px / 2, w = 40 * it.px / 14, h = it.px,
        away = it.away == true }
      local y = it.y
      for j = i + 1, to do -- a sentence over several lines is one text
        local t = all[j]
        if not t.text or t.x ~= it.x or t.px ~= it.px or t.y <= y or t.y - y >= 1.6 * it.px then break end
        n.name, n.h, y, t.text = n.name .. ' ' .. t.text, n.h + t.y - y, t.y, nil
      end
      if open then open.kids[#open.kids + 1] = n else add(n, deep, over) end
    end
  end
  local text = table.concat(lines, '\n')
  if page.told then page.told() end
  local at = K.settle(over)
  -- (below zero: on the window, and that thing was left quietly)
  local head = table.concat({ news_n, at and at.n or K.left and -number(K.left) or 0, news }, '\t')
  local whole = head .. '\n' .. text
  if whole ~= sent then
    sent = whole
    mp.commandv('script-message-to', 'main', 'doga-access', whole)
  end
end

return A
