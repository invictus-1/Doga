-- SPDX-License-Identifier: GPL-3.0-only
-- Run by `cargo test` (src/lua_test.rs). A list that can't be saved is said so, and nothing gets lost.
local broken, saved, waits = {}, {}, {}
local function at(name) return utils.join_path(OPT.datadir, name .. '.json') end
local settings, list, copies = at('settings'), at('recent'), at('continue-backups')
write_json = function(p, t)
  if broken[p] then return end
  saved[#saved + 1] = p
  return true
end
mp.commandv = function() end
mp.add_timeout = function(seconds, fn)
  local t = { fn = fn }
  function t:kill() self.fn = nil end
  if seconds == 1 then waits[#waits + 1] = t end -- (the others are redraws)
  return t
end

-- Continue watching: cleared, then brought back
local A = 'C:\\a.mkv'
recent = { { path = A, pos = 500, dur = 1400, t = 1 } }
for i = #CW.backups(), 1, -1 do table.remove(CW.backups(), i) end
CW.clear()
assert(#CW.list() == 0 and #CW.backups() == 1)
broken[list] = true
CW.restore(1)
assert(#CW.backups() == 1 and #CW.list() == 0 and st.osd.value == 'not brought back')
broken[list], saved = nil, {}
CW.restore(1)
assert(#CW.backups() == 0 and #CW.list() == 1 and st.osd.value == '1 video back')
assert(saved[1] == list and saved[2] == copies, 'the copy went first')

-- a copy that couldn't be deleted is still there
CW.clear(); broken[copies] = true
CW.forget(1)
assert(#CW.backups() == 1 and st.osd.value == 'copy not deleted')

-- the volume is saved once it rests, and not for the one read at the start
saved, waits = {}, {}
tell('volume', 80); assert(#waits == 0)
tell('volume', 85); tell('volume', 90)
local n = 0
for _, w in ipairs(waits) do if w.fn then n = n + 1; w.fn() end end
assert(n == 1 and #saved == 1 and saved[1] == settings and st.volume == 90)
tell('volume', 95); tell('volume', 90)
assert(not waits[#waits].fn, 'back where it was: nothing to save')
