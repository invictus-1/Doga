-- SPDX-License-Identifier: GPL-3.0-only
-- Run by `cargo test` (src/lua_test.rs), after ui/installer.lua. What a screen reader is told by Setup,
-- and that its presses are clicks.
local clock, told, asked = 100, nil, {}
mp.get_time = function() return clock end
local gone = mp.remove_key_binding
mp.remove_key_binding = function(n) bindings[n] = nil; return gone(n) end
mp.commandv = function(...)
  local a = { ... }
  if a[3] == 'doga-access' then told = a[4] else asked[#asked + 1] = table.concat(a, ' ') end
end
st.w, st.h, st.t0, st.dir = 880, 560, 0, 'C:/made up/Doga'
render()
assert(not told, 'told without being asked')
local before = ov.data
messages['doga-access']('on')
assert(ov.data == before, 'drawn differently while a reader listens')
local function look()
  clock = clock + 1
  render()
  local by, news = {}, nil
  for line in told:gmatch('[^\n]+') do
    local f = {}
    for x in (line .. '\t'):gmatch('([^\t]*)\t') do f[#f + 1] = x end
    if #f == 13 then by[f[12]] = { n = f[1], role = f[3], flags = f[4], value = f[11], help = f[13] } else news = f[3] end
  end
  return by, news
end
local by = look()
-- Tab goes through its places, Space and Enter press the one it is on; without Tab, Enter installs as ever
assert(not bindings['reader-ENTER'], 'Enter was taken before Tab')
for _ = 1, 20 do
  if told:match('^%d+\t(%d+)') == by['Desktop shortcut'].n then break end
  clock = clock + 1; bindings['reader-TAB'](); by = look()
end
assert(told:match('^%d+\t(%d+)') == by['Desktop shortcut'].n, 'Tab does not reach it')
local was = st.desktop
assert(ov.data:find('\\bord2.00\\shad0\\1a&HFF&\\3c&H' .. T.accent, 1, true), 'no ring')
bindings['reader-SPACE'](); assert(st.desktop ~= was)
clock = clock + 1; bindings['reader-ENTER'](); assert(st.desktop == was and st.screen == 'welcome')
on_left({ event = 'down' }); on_left({ event = 'up' })
assert(not bindings['reader-ENTER'], 'a click leaves the keys')
by = look()
assert(by['Install to, C:\\made up\\Doga'])
assert(by['Desktop shortcut'].role == 'k' and by['Desktop shortcut'].flags == 'pO')
messages['doga-access-do']('press', by['Desktop shortcut'].n)
assert(st.desktop == false and look()['Desktop shortcut'].flags == 'po')
asked = {}
messages['doga-access-do']('press', look()['Install'].n)
assert(asked[1]:find('setup-install', 1, true) and st.screen == 'installing')
st.shown = 0.42
local now, news = look()
assert(news == 'Installing' and now['Preparing'].role == 'p' and now['Preparing'].value == '=42', 'progress')
messages['setup-done']('error', 'Made up reason')
now, news = look()
assert(news:find('couldn’t finish. Made up reason', 1, true) and now['Try again'], news)
-- the last page: the one more step is a part with its reason as its description, and its button in it
st.screen, st.screen_t0, st.assoc = 'done', clock - 5, true
now = look()
local part = now['One more step to open videos with Dōga']
assert(part and part.role == 'g' and part.help == 'Windows asks you to pick the default player yourself.', 'the step')
assert(now['Open Default apps'] and not now['Windows asks you to pick the default player yourself.'], 'told as a loose text')
