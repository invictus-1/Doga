-- SPDX-License-Identifier: GPL-3.0-only
-- Run by `cargo test` (src/lua_test.rs). A file with a huge number of chapters must not swamp the bar.
local function bar(n)
  local list = {}
  for i = 1, n do list[i] = { time = 1400 * (i - 1) / n, title = 'Part ' .. i } end
  tell('chapter-list', list)
  out = {}
  draw_bar(st.vw)
  return #table.concat(out), #out
end
st.w, st.h, st.vw, st.vh, st.s, st.idle = 1280, 720, 1280, 720, 1, false
tell('path', 'C:\\made up.mkv'); tell('duration', 1400); tell('time-pos', 700)
local _, none = bar(0)
local _, few = bar(5)
assert(few == none + 4, few - none) -- the first one is at 0
assert(bar(100000) < 200000, 'too much to draw')
