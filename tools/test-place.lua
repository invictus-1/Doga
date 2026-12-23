-- SPDX-License-Identifier: GPL-3.0-only
-- Run by `cargo test` (src/lua_test.rs), which then reads the settings the way the next start does.
mp.add_timeout = function(_, fn) return { fn = fn, kill = function() end } end
messages["doga-window"]("\\\\.\\DISPLAY1 100 60 1100 680 3")
save_settings()
