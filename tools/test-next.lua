-- SPDX-License-Identifier: GPL-3.0-only
-- Run by `cargo test` (src/lua_test.rs). What must not stay from one video, list or step to the next.
local said, props = {}, {}
local real = mp.get_property_native
mp.get_property_native = function(k, d) if props[k] ~= nil then return props[k] end return real(k, d) end
mp.commandv = function(...) said[#said + 1] = table.concat({ ... }, ' ') end
st.w, st.h, st.vw, st.vh, st.s, st.idle, st.panel = 1280, 720, 1280, 720, 1, false, true

-- "Resumed at" belongs to the video before
st.resumed = { pos = 2470, until_t = mp.get_time() + 6 }
fire('start-file')
assert(not st.resumed)

-- the footer names a series only for a list that is one
local function footer() out = {}; draw_panel(); return table.concat(out):find('Series:', 1, true) ~= nil end
local function list(a, b) tell('playlist', { { filename = a, id = 1, current = true }, { filename = b, id = 2 } }); tell('path', a) end
st.series = { name = 'Show', matched = 2, total = 2, entries = { ['C:\\a1.mkv'] = '1', ['C:\\a2.mkv'] = '2' } }
list('C:\\a1.mkv', 'C:\\a2.mkv'); assert(footer())
list('C:\\x.mkv', 'C:\\y.mkv'); assert(not footer())

-- a failed download isn't a failed check
local upd = messages['doga-update']
upd('available', '9.9.9'); upd('downloading', '9.9.9', '10'); upd('error', 'download failed')
assert(st.update_status == 'Couldn’t update: download failed' and st.update.state == 'available')
upd('error', 'no reply'); assert(st.update_status == 'Couldn’t check: no reply')

-- Android: a file that can only be opened once leaves the list
props.playlist = { { filename = 'fdclose://70', id = 5 }, { filename = '/storage/b.mkv', id = 6 }, { filename = 'fdclose://71', id = 7, current = true } }
said = {}
fire('end-file', { reason = 'eof', playlist_entry_id = 5 }); assert(#said == 0) -- not on Windows
OPT.android = true
fire('end-file', { reason = 'eof', playlist_entry_id = 6 }); assert(#said == 0)
fire('end-file', { reason = 'eof', playlist_entry_id = 7 }); assert(#said == 0)
fire('end-file', { reason = 'eof', playlist_entry_id = 5 }); assert(#said == 1 and said[1] == 'playlist-remove 0', said[1])
