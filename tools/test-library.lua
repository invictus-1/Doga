-- SPDX-License-Identifier: GPL-3.0-only
-- Run by `cargo test` (src/lua_test.rs). A preview that has shown enough gives way to the still picture and
-- doesn't begin anew while the pointer rests; and the titles of a big library are worked out once.
local said, overlays, waits = {}, {}, {}
mp.commandv = function(_, _, name) said[#said + 1] = name end
mp.command_native = function(c) overlays[#overlays + 1] = c[1] end
mp.add_timeout = function(_, fn) waits[#waits + 1] = fn; return { kill = function() end } end
local function rest() st.L.card = { path = 'C:\\a.mkv', x = 0, y = 0, w = 320, h = 180, pw = 320, ph = 180, vh = 180, top = 0, t = 5 }; st.L.preview_sync() end
local function count(list, what) local n = 0; for _, v in ipairs(list) do if v == what then n = n + 1 end end return n end
rest(); waits[#waits]()
assert(count(said, 'doga-preview') == 1)
messages['doga-preview-frame']('1', '4096')
assert(count(overlays, 'overlay-add') == 1)
messages['doga-preview-end']('0'); assert(count(overlays, 'overlay-remove') == 0) -- one from before
messages['doga-preview-end']('1'); assert(count(overlays, 'overlay-remove') == 1)
local n = #waits
rest(); assert(#waits == n and count(said, 'doga-preview') == 1, 'it began again')
st.L.preview_sync(); assert(count(overlays, 'overlay-remove') == 1)

local worked = 0
local real = basename
basename = function(p) worked = worked + 1; return real(p) end
for _ = 1, 2 do for i = 1, 10000 do clean_title('C:\\films\\made up ' .. i .. '.mkv') end end
assert(worked == 10000, worked)
