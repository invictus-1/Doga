-- SPDX-License-Identifier: GPL-3.0-only
-- Run by `cargo test` (src/lua_test.rs) after test-language.lua, in the same folder: the choice is still there.
assert(cfg.lang == 'ja' and K.words.lang == 'ja', K.words.lang)
