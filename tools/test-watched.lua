-- SPDX-License-Identifier: GPL-3.0-only
-- Run by `cargo test` (src/lua_test.rs). The tick of a finished video, and what is offered to go on with.
local A, B = [[C:\made up\Show 3.mkv]], [[C:\made up\Show 4.mkv]]
local asked
mp.commandv = function(_, _, name, path) if name == 'doga-next' then asked = path end end
write_json = function() return true end
local function leave(path, pos, finished)
  fire('start-file')
  tell('path', path); tell('duration', 1400); tell('time-pos', pos)
  st.finished = finished
  asked = nil
  fire('end-file', { reason = 'stop' }); refresh_continue()
end
local function listed(path)
  for _, e in ipairs(CW.list()) do if e.path == path then return e.pos end end
end
recent = { { path = A, pos = 1400, dur = 1400, watched = true, t = 1 } } -- as 0.17.0 kept it

-- a short look at a finished episode changes nothing
for _, pos in ipairs({ 0, 2, 119 }) do
  leave(A, pos)
  assert(recent[1].path == A and recent[1].watched and recent[1].seen and recent[1].pos == 1400, 'lost at ' .. pos)
  assert(not listed(A) and asked == A and not st.cont)
end
-- a real second viewing is offered, and the tick stays
leave(A, 700)
assert(recent[1].seen and not recent[1].watched and listed(A) == 700 and st.cont.pos == 700 and not asked)
-- begun again from the start: nothing to go on with, so the next one is offered
leave(A, 30)
assert(recent[1].seen and not listed(A) and asked == A and not st.cont)
messages['doga-next'](utils.format_json({ ['for'] = A, name = 'Show', next = { { B, '4' } } }))
assert(st.cont.path == B)
leave(A, 1390)
assert(recent[1].watched and recent[1].seen)

-- one never finished is as before
leave(B, 3); assert(not recent[1].seen and not listed(B) and not st.cont and not asked)
leave(B, 60); assert(not recent[1].seen and not recent[1].watched and listed(B) == 60 and st.cont.pos == 60)
-- "Skip ending" counts, though the place is written once more on the way out
leave(B, 0.88 * 1400, true)
assert(recent[1].path == B and recent[1].watched and recent[1].seen and not listed(B), 'skipped the ending')
assert(#recent == 2)
