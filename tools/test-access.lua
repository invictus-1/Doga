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

-- the keyboard: Tab goes through what can be pressed, and what it stops at is told as the one it is on
local gone = mp.remove_key_binding
mp.remove_key_binding = function(n) bindings[n] = nil; return gone(n) end
local function on() -- the thing the keyboard is on
  local list = look()
  for _, x in ipairs(list) do if x.n == list.top then return x.role .. ' ' .. x.name, x end end
  return 'window'
end
local function key(k) asked = {}; clock = clock + 1; assert(bindings['reader-' .. k], 'no key ' .. k)(); return (on()) end
st.paused = true
assert(on() == 'window' and not bindings['reader-ENTER'] and not bindings['reader-SPACE'] and not bindings['reader-UP'], 'keys taken before Tab')
local first = key('TAB')
assert(first == 'b Menu', first)
local function tour(most)
  local stops, start = {}, on()
  for _ = 1, most do
    local now = key('TAB')
    if now == start then return stops, start end
    stops[#stops + 1] = now
  end
  error('Tab does not come round: ' .. table.concat(stops, ' | '))
end
local stops = table.concat((tour(30)), ' | ')
for _, x in ipairs({ 'b Play', 'k Mute', 's Volume', 's Position', 'k Playlist', 'k Info', 'k Fullscreen', 'b Subtitles, ' }) do did(x, stops) end
local last = key('Shift+TAB')
assert(key('TAB') == 'b Menu' and last ~= 'b Menu', last)
-- on the picture Enter is for the thing, Space and the arrows are still the video's
while on() ~= 'k Playlist' do key('TAB') end
assert(not bindings['reader-SPACE'] and not bindings['reader-UP'] and not bindings['reader-LEFT'], 'the film has lost its keys')
key('ENTER')
assert(st.panel and look().said == 'Playlist open. Tab goes into it.', look().said)
-- the list is one stop, at the video that plays; the arrows go on in it, and it scrolls along
assert(key('TAB'):find('r 03 Show - 03', 1, true), on())
local a1, a2, a3 = key('UP'), key('UP'), key('UP')
assert(a1 == 'r 02 Show - 02' and a2 == 'r 01 Show - 01' and a3 == a2, a1 .. ' | ' .. a2 .. ' | ' .. a3)
for _ = 1, 29 do key('DOWN') end
local _, there = on()
assert(there.name == '30 Show - 30' and there.w > 0, 'the row the keyboard is on is not in sight')
key('ENTER'); did('playlist-play-index 29', table.concat(asked, '\n'))
assert(not key('TAB'):find('^r '), 'every row is a stop')
key('Shift+TAB')
assert(on():find('r 03 Show - 03', 1, true), on()) -- the list is entered at the video that plays
-- closed under the keyboard: back to its button
bindings['toggle-playlist']()
assert(not st.panel and on() == 'k Playlist' and look().said == 'Playlist closed', on())
-- P without Tab moves nothing
bindings['reader-ESC']()
assert(on() == 'window' and not bindings['reader-ENTER'] and not bindings['reader-ESC'], 'Esc')
bindings['toggle-playlist'](); assert(on() == 'window'); clock = clock + 6
assert(key('TAB'):find('r 03', 1, true), on())
-- a click with the mouse gives the keys back
on_left({ event = 'down' }); on_left({ event = 'up' })
assert(on() == 'window' and not bindings['reader-ENTER'] and not bindings['reader-UP'], 'the mouse')
bindings['toggle-playlist'](); clock = clock + 6

-- the details
bindings['toggle-info'](); did('Info open. The keys stay with the video. ', look().said)
bindings['toggle-info'](); assert(look().said == 'Info closed')
-- pause, by whatever it was
st.idle = false
tell('pause', false); assert(look().said == 'Playing')
tell('pause', true); assert(look().said == 'Paused')
n = look().news
tell('pause', true); assert(look().news == n, 'said without a change')
-- jumps: once for several, when the last is over, and the place it came to
do
  local later, real, prop = {}, mp.add_timeout, mp.get_property_number
  local seeking, get0 = true, mp.get_property_bool
  mp.add_timeout = function(t, fn) local x = { fn = fn, t = t }; function x.kill() x.dead = true end; later[#later + 1] = x; return x end
  mp.get_property_number = function(k, ...) if k == 'time-pos' then return 85.7 end return prop(k, ...) end
  mp.get_property_bool = function(k, ...) if k == 'seeking' then return seeking end return get0(k, ...) end
  local function run() local l = later; later = {}; for _, x in ipairs(l) do if not x.dead then x.fn() end end end
  for _ = 1, 5 do bindings['seek-fwd']() end
  n = look().news
  run(); assert(look().news == n, 'said before it was there')
  seeking = false
  run(); all = look()
  assert(all.said == '1:25' and tonumber(all.news) == tonumber(n) + 1, all.said .. ' ' .. all.news .. ' after ' .. n)
  run(); assert(look().news == all.news)
  mp.add_timeout, mp.get_property_number, mp.get_property_bool = real, prop, get0
end

-- the settings: a dialog of its own; every stop has a name and is in a named part, and it comes round
bindings['reader-TAB']()
local before_it = on()
bindings.settings()
assert(on() == 'd Settings', on())
assert(key('TAB') == 't General', on())
assert(key('RIGHT') == 't Playback' and st.settings.section == 'General', 'an arrow chooses by itself')
key('SPACE'); assert(st.settings.section == 'Playback' and on() == 't Playback', on())
for _, name in ipairs({ 'General', 'Playback', 'Subtitles', 'Audio', 'Mouse', 'Hotkeys', 'Problems', 'About' }) do
  while on() ~= 't ' .. name do key(on():find('^t ') and (name == 'General' and 'LEFT' or 'RIGHT') or 'TAB') end
  key('ENTER')
  local list = look()
  local part = {}
  for _, x in ipairs(list) do
    part[x.depth] = x
    if x.role ~= 'x' and x.name == '' then error(name .. ': a ' .. x.role .. ' without a name') end
    if x.role == 'c' then assert(part[x.depth - 1].role == 'g' and x.flags:find('[Cc]'), name .. ': ' .. x.name .. ' is in no part, or has no state') end
  end
  -- a reader says every text of a dialog when it opens: the small print is told with what it belongs to
  for _, x in ipairs(list) do if x.role == 'x' then error(name .. ': a loose text: ' .. x.name) end end
  tour(60)
end
assert(st.settings.section == 'About')
while on() ~= 't General' do key('LEFT') end
key('ENTER')
while on() ~= 'c Off' or state('Always on top', 'Off').n ~= look().top do key('TAB') end
key('LEFT'); assert(on() == 'c On' and cfg.ontop == false); key('SPACE')
assert(cfg.ontop == true and state('Always on top', 'On').flags == 'pC')
key('RIGHT'); key('ENTER'); assert(cfg.ontop == false)
-- a new hotkey takes every key
assert(need(select(2, look()), 'g Resume where you stopped').help == 'Reopening a file continues from the same moment, with the same tracks')
-- the problems: what the page says is told at its switch, and what is on the list is a list
do
  for _ = 1, 60 do if on() == 't Problems' then break end key(on():find('^t ') and 'RIGHT' or 'TAB') end
  assert(on() == 't Problems', on()); key('ENTER')
  local list = { { when = '2026-12-13 14:05', version = '1', place = 'Made up', what = 'fault', fix = 'Do this', code = 'made-up-1' } }
  messages['doga-problems'](utils.format_json({ ok = true, kept = true, on = true, list = list, report = 'Made up report\n' }))
  local all, by = look()
  for _, x in ipairs(all) do assert(x.role ~= 'x', 'a loose text: ' .. x.name) end
  local help = need(by, 'g Keep a list of problems').help
  assert(help:find('^When something goes wrong') and help:find('Turning it off also deletes the list$'), help)
  assert(state('Keep a list of problems', 'On').flags == 'pC')
  need(by, 'l 1 problem'); assert(need(by, 'r Made up: fault').depth == 3)
  need(by, 'r Do this'); need(by, 'r Made up report')
  st.problems = nil
  key('LEFT')
end
while on() ~= 't Hotkeys' do key(on():find('^t ') and 'RIGHT' or 'TAB') end
key('ENTER'); key('TAB'); key('TAB'); assert(on() == 'b Play / pause, Space', on())
key('ENTER'); assert(st.capture == 'pause' and not bindings['reader-TAB'] and not bindings['reader-ENTER'], 'a key is caught by the reader')
stop_capture(); look(); assert(bindings['reader-TAB'] and bindings['reader-ENTER'])
cfg.keys.pause = 'TAB'; look(); assert(not bindings['reader-TAB'], 'somebody’s own key'); cfg.keys.pause = nil
bindings.settings()
assert(not st.settings and on() == before_it, 'not back where it was: ' .. on())
-- the menu, by its button
while on() ~= 'b Menu' do key('TAB') end
key('ENTER'); assert(on():find('^m '), on())
key('DOWN'); local one = on(); key('DOWN'); assert(on() ~= one and key('UP') == one and not one:find('Close'), one)
bindings.escape(); assert(on() == 'b Menu', on())

-- a key while the page rests: it is asked for first, and then the key counts
messages['doga-access']('off')
told = nil
bindings['reader-TAB']()
assert(told and not told:find('\n'), 'nobody was asked')
messages['doga-access']('on')
assert(on() ~= 'b Menu' and on() ~= 'window', 'the key was lost: ' .. on())
st.reader.leave(); assert(on() == 'window')

-- the ring: in the theme's accent round what the keyboard is on, and only then
local function ring() -- where it is: the last thing drawn
  drawn()
  local all = {}
  for l in ov.data:gmatch('[^\n]+') do all[#all + 1] = l end
  local path = (all[#all] or ''):match('\\bord2%.00\\shad0\\1a&HFF&\\3c&H' .. T.accent .. '&\\3a&H00&.-\\p3}(.-){')
  if not path then return end
  local x0, y0, x1, y1 = math.huge, math.huge, 0, 0
  for x, y in path:gmatch('(%-?%d+) (%-?%d+)') do
    x, y = x / 4, y / 4
    x0, y0, x1, y1 = math.min(x0, x), math.min(y0, y), math.max(x1, x), math.max(y1, y)
  end
  return { x = x0, y = y0, w = x1 - x0, h = y1 - y0 }
end
local function round(id) -- it is round the control `id`
  local q = ring()
  for _, z in ipairs(zones) do
    if z.id == id and math.abs(q.x + q.w / 2 - z.x - z.w / 2) < 2 and math.abs(q.w - z.w) < 8 and math.abs(q.h - z.h) < 8 then return true end
  end
end
st.paused, st.inside, st.last_move = false, false, 0
assert(not ring() and not controls_visible(clock), 'a ring without the keyboard')
key('TAB'); assert(ring(), 'no ring at the menu’s name')
for name, id in pairs({ ['b Pause'] = 'play', ['k Mute'] = 'mute', ['s Volume'] = 'vol', ['s Position'] = 'seek', ['k Playlist'] = 'playlist', ['k Fullscreen'] = 'full' }) do
  while on() ~= name do key('TAB') end
  assert(round(id) and controls_visible(clock), 'no ring round ' .. id .. ', or the bar is gone')
  assert(not bindings['reader-SPACE'] and not bindings['reader-UP'] and not bindings['reader-DOWN'] and not bindings['reader-LEFT'] and not bindings['reader-RIGHT'],
    name .. ' takes keys of the video')
end
-- it is to be seen in every theme, on the page and on the bar over a white picture
local function light(c)
  local v = {}
  for i = 1, 3 do local p = tonumber(c:sub(2 * i - 1, 2 * i), 16) / 255; v[i] = p <= 0.04045 and p / 12.92 or ((p + 0.055) / 1.055) ^ 2.4 end
  return 0.2126 * v[3] + 0.7152 * v[2] + 0.0722 * v[1] -- (blue comes first here)
end
for i, th in ipairs(THEMES) do
  local c = K.colors(i)
  for _, under in ipairs({ 'surface0', 'surface1', 'surface2', 'scrim' }) do
    assert((light(c.accent) + 0.05) / (light(c[under]) + 0.05) >= 3, th.name .. ': the ring can’t be seen on ' .. under)
  end
end
-- a held Tab goes on slowly, and tells no more than it does
local hold, steps, heard = bindings['reader-TAB'], 0, told
for i = 1, 40 do -- one second of a held key
  clock = clock + 0.025
  hold({ event = i == 1 and 'down' or 'repeat' })
  if told ~= heard then steps, heard = steps + 1, told end
end
hold({ event = 'up' }); assert(told == heard, 'letting go is a step')
assert(steps >= 4 and steps <= 8, steps .. ' steps in a second')
-- some seconds after the last key the video has its keys and its picture again
for _ = 1, 20 do clock = clock + 0.25; st.reader.tick(true) end
assert(st.reader.thing(), 'too soon')
for _ = 1, 20 do clock = clock + 0.25; st.reader.tick(true) end
assert(on() == 'window' and not ring() and not controls_visible(clock) and not bindings['reader-ENTER'], 'it stays')
-- nobody did it, so it isn't told: the head says which thing was left, and Tab onto the same one is told as another
do
  key('TAB')
  local _, was = on()
  for _ = 1, 40 do clock = clock + 0.25; st.reader.tick(true) end
  assert(look().top == '-' .. was.n, 'the way back is told: ' .. look().top)
  key('TAB')
  local _, now = on()
  assert(now.name == was.name and now.n ~= was.n, 'the same thing again, which a reader drops')
  bindings['reader-ESC'](); assert(look().top == '0', 'Esc is told')
  key('TAB'); for _ = 1, 40 do clock = clock + 0.25; st.reader.tick(true) end
  bindings.settings(); assert(on() == 'd Settings'); bindings.settings(); assert(look().top == '0', 'back from the settings is told')
end
key('TAB'); for _ = 1, 80 do clock = clock + 0.25; st.reader.tick(false) end
assert(on() == 'b Menu', 'gone while the video is paused')
bindings['reader-ESC'](); assert(not ring(), 'Esc leaves the ring')
-- fullscreen says so
tell('fullscreen', true); assert(look().said == 'Fullscreen')
tell('fullscreen', false); assert(look().said == 'Window')
st.paused = true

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
