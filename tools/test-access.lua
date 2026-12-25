-- SPDX-License-Identifier: GPL-3.0-only
-- What a screen reader is told and what its presses do (ui/access.lua, "What a screen reader is told" in
-- doga.lua). Run by `cargo test` (src/lua_test.rs, no window, no files), with a clock of its own.
local clock, asked, told, at = 10, {}, nil, nil
mp.get_time = function() return clock end
mp.commandv = function(...)
  local a = { ... }
  if a[3] == 'doga-access' then told = a[4] elseif a[3] == 'doga-access-at' then at = a[4]
  else asked[#asked + 1] = table.concat(a, ' ') end
end
mp.command = function(c) asked[#asked + 1] = c; local n = c:match('^script%-binding doga/(.*)$'); if n and bindings[n] then bindings[n]() end end
mp.set_property_bool = function() end
local get = mp.get_property_bool
mp.get_property_bool = function(k, ...) if k == 'pause' then return st.paused elseif k == 'eof-reached' or k == 'mute' then return false end return get(k, ...) end
local number = mp.get_property_number
mp.get_property_number = function(k, ...) if k == 'volume' then return st.volume end return number(k, ...) end
local vol
mp.set_property_number = function(k, v) if k == 'volume' then vol = v; st.volume = v end end

local function look() -- what is told now, as a list
  clock = clock + 1
  render()
  local all, by = {}, {}
  for line in (told or ''):gmatch('[^\n]+') do
    local f = {}
    for x in (line .. '\t'):gmatch('([^\t]*)\t') do f[#f + 1] = x end
    if #f == 13 then
      local n = { n = f[1], depth = tonumber(f[2]), role = f[3], flags = f[4], x = tonumber(f[5]), w = tonumber(f[7]), value = f[11], name = f[12], help = f[13] }
      all[#all + 1] = n
      by[n.role .. ' ' .. n.name] = by[n.role .. ' ' .. n.name] or n
    else all.news, all.top, all.said = f[1], f[2], f[3] end
  end
  return all, by
end
local function need(by, what)
  if by[what] then return by[what] end
  local has = {}
  for k in pairs(by) do has[#has + 1] = k end
  table.sort(has)
  error('not told: ' .. what .. '\nbut:\n' .. table.concat(has, '\n'), 2)
end
local function press(n) asked = {}; clock = clock + 1; messages['doga-access-do']('press', n.n, '0'); return table.concat(asked, '\n') end
local function did(what, found) assert(found:find(what, 1, true), 'expected "' .. what .. '", it was: ' .. found) end

st.w, st.h, st.s, st.idle, st.paused, st.volume = 1100, 660, 1, false, true, 55
st.path, st.dur, st.pos, st.title = 'demo.mkv', 120, 30, 'demo'
st.tracks = { { id = 1, type = 'audio', lang = 'jpn', selected = true }, { id = 2, type = 'audio', lang = 'eng' },
  { id = 1, type = 'sub', lang = 'eng', selected = true }, { id = 2, type = 'sub', lang = 'ger', title = 'Signs' } }
for i = 1, 40 do st.playlist[i] = { id = i, filename = 'D:\\made up\\Show - ' .. string.format('%02d', i) .. '.mkv', current = i == 3 or nil } end
st.mx, st.my = 510, 310
apply_margin(); render()

-- nobody listens: nothing is noted, and nothing is different on the screen
assert(not told and not st.ax and not st.telling, 'told without being asked')
local function drawn() clock = clock + 1; render(); return ov.data end
local before = drawn()
messages['doga-access']('on')
assert(st.ax and told, 'asked, and nothing told')
assert(drawn() == before, 'drawn differently while a reader listens')

-- the controls and their states
local all, by = look()
need(by, 'x demo'); need(by, 'b Play'); need(by, 'b Menu')
assert(need(by, 's Volume').value == '=55')
need(by, 'b Audio, Japanese')
assert(need(by, 'k Mute').flags == 'po' and need(by, 'k Playlist').flags == 'po')
assert(at == '30.0\t120.0', at)
-- the place in the video goes by itself: nothing new is told as it plays
local same = told
st.pos = 90; look()
assert(told == same, 'told again only because the video went on')
st.pos = 30

-- hidden controls are told too, where they come when the pointer moves, and nothing of them is drawn
st.paused, st.inside, st.last_move = false, false, 0
local hidden = drawn()
all, by = look()
assert(need(by, 'b Pause').flags == 'p' and by['b Pause'].w > 0, 'hidden controls')
messages['doga-access']('off')
assert(not st.ax and drawn() == hidden, 'the picture is another without a reader')
messages['doga-access']('on')
-- a press is a click: the same is asked as with the mouse on that place
local function click(id, twice)
  st.inside, st.last_move = true, clock
  render()
  for _, z in ipairs(zones) do
    if z.id == id then
      st.mx, st.my = z.x + z.w / 2, z.y + z.h / 2
      asked = {}
      for _ = 1, twice and 2 or 1 do on_left({ event = 'down' }); on_left({ event = 'up' }) end
      st.mx, st.my, st.inside, st.last_move = 510, 310, false, 0
      return table.concat(asked, '\n')
    end
  end
  error('missing ' .. id)
end
for id, name in pairs({ play = 'b Pause', back = 'b Seek back', fwd = 'b Seek forward', mute = 'k Mute', full = 'k Fullscreen' }) do
  local mouse = click(id)
  st.inside, st.last_move = false, 0
  all, by = look()
  local reader = press(need(by, name))
  assert(mouse ~= '' and mouse == reader, name .. ': the mouse did ' .. mouse .. ', the reader ' .. reader)
end
assert(st.mx == 510 and st.my == 310, 'the pointer went away')

-- tracks: which are there and which one is chosen
all, by = look()
press(need(by, 'b Subtitles, English'))
all, by = look()
local function state(group, name) -- a choice in a named part
  local inside
  for _, x in ipairs(select(1, look())) do
    if x.role == 'g' then inside = x.name == group elseif inside and x.name:find(name, 1, true) == 1 then return x end
  end
  error('no ' .. group .. ' ' .. name)
end
assert(state('Audio', 'Japanese').flags == 'pC' and state('Audio', 'English').flags == 'pc', 'sound')
assert(state('Subtitles', 'English').flags == 'pC' and state('Subtitles', 'German — Signs').flags == 'pc', 'subtitles')
assert(not by['b Pause'], 'told under a menu, where a click only closes it')
assert(all.top == need(by, 'm Audio, Subtitles').n, 'the menu is not the one in front')
local picked
mp.set_property = function(k, v) if k:find('sid') then picked = v end end
press(state('Subtitles', 'German — Signs'))
assert(picked == '2', 'subtitle track')
all, by = look()
press(need(by, 'b Close'))
assert(not st.menu, 'still open')

-- the volume and the place in the video
messages['doga-access-do']('set', need(select(2, look()), 's Volume').n, '80')
assert(vol == 80, 'volume ' .. tostring(vol))
messages['doga-access-do']('set', need(select(2, look()), 's Volume').n, '9999')
assert(vol == 150)
asked = {}
messages['doga-access-do']('set', need(select(2, look()), 's Position').n, '61.5')
did('seek 61.5 absolute+exact', table.concat(asked, '\n'))
messages['doga-access-do']('set', need(select(2, look()), 's Position').n, 'nan')
messages['doga-access-do']('press', '99999', '0')

-- a message is said once
osd('info', 'Made up', 'message'); all = look()
local n = all.news
assert(all.said == 'Made up, message' and n ~= '0', 'said: ' .. tostring(all.said))
osd('info', 'Made up', 'message'); assert(look().news == n, 'said twice')
fire('end-file', { event = 'end-file', reason = 'error', file_error = 'unrecognized file format', playlist_entry_id = 3 })
all = look()
assert(all.said:find('Couldn’t play “Show - 03.mkv”', 1, true) and all.said:find('format', 1, true), all.said)
n = all.news
assert(look().news == n, 'the error was said twice')

-- the playlist: every row, also those out of sight, and a press plays it like a double click
st.panel = true; apply_margin()
all, by = look()
local row = need(by, 'r 30 Show - 30')
assert(row.w == 0 and row.flags == 'pac' and need(by, 'r 03 Show - 03, Now').flags == 'pC', 'rows')
did('playlist-play-index 29', press(row))
-- its own menu has the only way to take one off: told there, not here
for _, x in ipairs(all) do assert(not x.name:find('Remove'), 'removes without its menu') end
st.panel = false; apply_margin()

-- the menu of the right button
all, by = look()
press(need(by, 'b Menu'))
all, by = look()
need(by, 'k Always on top'); need(by, 'i Speed')
press(need(by, 'i Audio, JPN'))
all, by = look()
assert(need(by, 'i Audio, JPN').flags:find('E') and need(by, 'c Japanese').flags == 'pC', 'submenu')
press(need(by, 'i Open file…')); did('doga-open', table.concat(asked, '\n'))

-- the settings: all rows, their states, and a press on one that is out of sight
bindings.settings()
all, by = look()
assert(all.top == need(by, 'd Settings').n)
assert(state('Always on top', 'Off').flags == 'paC' and state('Always on top', 'On').w == 0, 'out of sight')
press(state('Always on top', 'On'))
assert(cfg.ontop == true and state('Always on top', 'On').flags == 'pC', 'a switch that is out of sight')
press(state('Always on top', 'Off')); assert(cfg.ontop == false)
press(need(select(2, look()), 't Hotkeys')); assert(st.settings.section == 'Hotkeys')
press(need(select(2, look()), 'b Close')); assert(not st.settings)

-- taking a folder off the list asks first, as with the mouse
st.L.open('directories')
messages['doga-lib-picked']('D:\\made up')
st.cm = nil
all, by = look()
assert(need(by, 'l Directories'))
press(need(by, 'b Remove made up'))
all, by = look()
need(by, 'm REMOVE FROM DIRECTORIES?, The videos stay where they are')
assert(select(2, look())['i Cancel'], 'no way back')
press(need(by, 'i Cancel'))
assert(select(2, look())['b Remove made up'], 'removed in one step')
st.L.close()

-- and quiet again
messages['doga-access']('off')
told = nil
render()
assert(not told and not st.ax, 'still told')
-- while it rests a message goes out alone, and the whole page has it again when it is asked for
clock = clock + 10
fire('end-file', { reason = 'error', file_error = 'unrecognized file format', playlist_entry_id = 99 })
local alone = told
assert(alone and not alone:find('\n') and alone:find('Couldn’t play', 1, true), alone or 'not said')
render()
assert(told == alone, 'a resting page tells')
messages['doga-access']('on')
assert(told:match('^%d+') == alone:match('^%d+') and told:find('\n'), 'another message')
