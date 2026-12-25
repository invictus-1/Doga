-- SPDX-License-Identifier: GPL-3.0-only
-- What src/lua_test.rs runs first, in an engine without a window or sound: it notes what the page
-- registers, so a test (tools/test-*.lua, which runs as the last part of the page itself) can press a
-- key, end a file or change a property without any of it happening.
local getenv = os.getenv
os.getenv = function(name) if name ~= 'APPDATA' then return getenv(name) end end -- nobody's own settings
bindings, hooks, events, messages, observers = {}, {}, {}, {}, {}
local function note(name, fn)
  local real = mp[name]
  mp[name] = function(...) fn(...); return real(...) end
end
local function into(list, name, fn) list[name] = list[name] or {}; table.insert(list[name], fn) end
for _, kind in ipairs({ 'add_key_binding', 'add_forced_key_binding' }) do
  note(kind, function(_, name, fn) bindings[name] = fn end)
end
note('add_hook', function(name, priority, fn) hooks[name .. priority] = fn end)
note('register_script_message', function(name, fn) messages[name] = fn end)
note('register_event', function(name, fn) into(events, name, fn) end)
note('observe_property', function(name, _, fn) into(observers, name, fn) end)
function fire(name, e) for _, fn in ipairs(events[name]) do fn(e or { event = name }) end end
function tell(name, value) for _, fn in ipairs(observers[name]) do fn(name, value) end end

-- For the tests of the languages: looks at what a page draws. Nothing may be cut off, leave the window or
-- the button it stands in, or stand over another text.
function looker(K, scale)
  local L = { layer = 0 }
  local faults, seen, texts, boxes, where = {}, {}, {}, {}, ''
  local function fault(what, s)
    local line = where .. ': ' .. what .. ': ' .. s
    if not seen[line] then seen[line] = true; faults[#faults + 1] = line end
  end
  function L.start(name) where, texts, boxes, L.layer = name, {}, {}, 0 end
  -- a text as the page's own txt gets it
  function L.text(x, y, s, o)
    o = o or {}
    s = o.raw and s:gsub('{[^}]*}', ''):gsub('\\h', ' ') or tostring(s)
    local px, extra, an = (o.size or 14) * scale(), o.extra or '', o.an or 4
    local w = (o.font and px * 0.6 * K.len(s) or K.text_w(s, px, o.mono, o.brand)) + (tonumber(extra:match('\\fsp([%d.]+)')) or 0) * K.len(s)
    local col = (an - 1) % 3 -- 0 left, 1 middle, 2 right
    local top, low = extra:match('\\clip%(%-?%d+,(%-?%d+),%-?%d+,(%-?%d+)')
    if L.away or s == '' or (o.alpha or 0) > 250 or top and (y <= tonumber(top) or y >= tonumber(low)) then return end
    texts[#texts + 1] = { s = s, x = x - w * col / 2, y = y - (an <= 3 and px * 0.4 or 0), w = w, h = px, layer = L.layer,
      ax = x + (col == 0 and 2 or col == 2 and -2 or 0) }
  end
  function L.box(z)
    z.layer = L.layer
    if not L.away then boxes[#boxes + 1] = z end
  end
  function L.check(width)
    for i, a in ipairs(texts) do
      if a.x < -1 or a.x + a.w > width + 1 then fault('outside the window', a.s) end
      local at -- the smallest thing it stands in
      for _, b in ipairs(boxes) do
        if b.layer == a.layer and b.w > 0 and a.ax >= b.x and a.ax < b.x + b.w and a.y >= b.y and a.y < b.y + b.h and (not at or b.w < at.w) then at = b end
      end
      -- (these two are only where a click counts)
      if at and at.id ~= 'idle-open' and at.id ~= 'lib-tab' and (a.x < at.x - 1 or a.x + a.w > at.x + at.w + 1) then fault('wider than ' .. at.id, a.s) end
      for j = i + 1, #texts do
        local b = texts[j]
        if a.layer == b.layer and math.abs(a.y - b.y) < (a.h + b.h) / 2 * 0.8 and a.x + 1 < b.x + b.w and b.x + 1 < a.x + a.w then
          fault('over each other', a.s .. ' | ' .. b.s)
        end
      end
    end
  end
  local fit = K.fit
  function K.fit(s, maxw, px, mono)
    local f = fit(s, maxw, px, mono)
    -- a made-up name may be cut, what Dōga says about it not. (94: what a menu keeps for a track's details)
    local own = s:match('^(.*) · [^·]*made up') or s:match('^(.*) · [^·]*gone')
    if f ~= s and maxw ~= 94 and not (own and f:find(own, 1, true)) then fault('cut off', s .. ' -> ' .. f) end
    return f
  end
  -- four more letters for every ten, in words as long as they are elsewhere
  function L.longer(s)
    local n = math.ceil(K.len(s) * 0.4)
    local add = K.words.lang == 'ru' and 'ж' or s:find('[\227-\237]') and '長' or 'n'
    while n > 0 do
      local k = math.min(n, 9)
      s = s .. (n < 4 and '' or ' ') .. add:rep(k)
      n = n - k - 1
    end
    return s
  end
  function L.done()
    if #faults > 0 then error(#faults .. ' faults:\n' .. table.concat(faults, '\n', 1, math.min(#faults, FAULTS or 60)), 0) end
  end
  return L
end
