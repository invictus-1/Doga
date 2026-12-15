-- SPDX-License-Identifier: GPL-3.0-only
-- Load after the UI in the isolated review harness.
local title = ('雪の日の音楽🎹'):rep(12)
local played, rows = 0, {}
st.track_rows(rows, { label = title, meta = 'AAC · 48 kHz', fn = function() played = played + 1 end })
assert(#rows > 3)
local joined = ''
for _, row in ipairs(rows) do
  joined = joined .. row.label
  row.fn()
end
assert(joined == title and played == #rows)
st.w, st.h, st.s = 360, 240, 1
local box = {}
local first, last = st.cm_window(box, rows)
assert(first == 1 and last < #rows)
box.first = #rows
first, last = st.cm_window(box, rows)
assert(first > 1 and last == #rows)
