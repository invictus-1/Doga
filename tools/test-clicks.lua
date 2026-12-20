-- Clicks on the picture, as they come: a single click does nothing, a double click plays and pauses.
-- (Every choice of Settings > Mouse is tried in the real app: Security/tests/apps/doga-clicks.py.)
-- Run after ui/doga.lua in the review's isolated Lua harness (no window, no files):
-- it drives the real handlers with a manual clock and counts what they ask mpv to do.
local clock, pause, full, plays = 10, 0, 0, {}
mp.get_time = function() return clock end
local get = mp.get_property_bool
mp.get_property_bool = function(k, ...)
  if k == 'pause' then return pause % 2 == 1 end
  if k == 'eof-reached' then return false end
  return get(k, ...)
end
mp.commandv = function(a, b, c, ...)
  if c == 'pause' then pause = pause + 1 end
  if b == 'fullscreen' then full = full + 1 end
  if a == 'playlist-play-index' then plays[#plays + 1] = b end
end
mp.set_property_bool = function() end
local function press()
  on_left({ event = 'down' })
  on_left({ event = 'up' })
end
-- mpv sends down/up, then on the second down also the double-click binding
local function double()
  press(); clock = clock + 0.1; press(); bindings.dblclick(); clock = clock + 0.5
end
local function counts(p, f, name)
  assert(pause == p and full == f, name .. ': ' .. pause .. ' pauses and ' .. full .. ' fullscreen changes')
  pause, full = 0, 0
end
local function point(id, i)
  render()
  for _, z in ipairs(zones) do
    if z.id == id and (not i or z.data.i == i) then
      st.mx, st.my = z.x + z.w / 2, z.y + z.h / 2
      return
    end
  end
  error('missing ' .. id)
end
local function picture() st.mx, st.my = 510, 310 end

st.w, st.h, st.s, st.idle, st.paused = 1100, 660, 1, false, true -- paused: the controls stay up
st.path, st.dur = 'demo.mkv', 120
apply_margin(); picture()
press(); clock = clock + 1; counts(0, 0, 'single click')
double(); counts(1, 0, 'double click')
press(); clock = clock + 1; press(); clock = clock + 1; counts(0, 0, 'two slow clicks')
point('play'); press(); clock = clock + 1; counts(1, 0, 'play button')
bindings['play-pause'](); counts(1, 0, 'Space')
point('full'); press(); clock = clock + 1; counts(0, 1, 'fullscreen button')

-- a double click that starts by closing a menu only closes it
st.cm = { x = 100, y = 100, items = {} }; picture(); double(); counts(0, 0, 'double click on an open menu')
assert(not st.cm, 'menu still open')
picture(); double(); counts(1, 0, 'double click after the menu')

st.idle = true; picture(); double(); counts(0, 0, 'start screen')
st.idle = false; OPT.android = true; picture(); double(); counts(0, 0, 'phone taps')
OPT.android = false

-- playlist rows: a double click plays that video, nothing else
st.playlist = { { filename = 'one.mkv', title = 'One' }, { filename = 'two.mkv', title = 'Two' } }
st.panel = true; apply_margin()
point('pl-row', 2); double(); counts(0, 0, 'playlist row')
assert(#plays == 1 and plays[1] == 1, 'playlist row played ' .. #plays .. ' times')
