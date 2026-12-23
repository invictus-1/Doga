-- SPDX-License-Identifier: GPL-3.0-only
-- Run by `cargo test` (src/lua_test.rs). An open right-click menu goes when another video opens.
local function menu() bindings['context-menu'](); assert(st.cm, 'no menu') end
menu(); fire('start-file'); assert(not st.cm, 'still open over the next video')
-- a playlist entry's own menu stays with its entry
st.cm = { x = 0, y = 0, row_id = 1, items = {} }
fire('start-file'); assert(st.cm)
-- the Library stays open while the playlist moves on under it, and so does its menu
st.cm, st.L.on = { x = 0, y = 0, lib = 'sort', items = {} }, true
fire('end-file', { reason = 'eof' }); fire('start-file'); assert(st.L.on and st.cm)
fire('end-file', { reason = 'stop' }); fire('start-file'); assert(not st.L.on and not st.cm)
