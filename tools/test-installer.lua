-- SPDX-License-Identifier: GPL-3.0-only
-- Run by `cargo test` (src/lua_test.rs), after ui/installer.lua. What the last page of an update says.
st.w, st.h = 880, 560
local function says(text)
  st.screen, st.screen_t0, st.t0 = 'done', mp.get_time() - 5, mp.get_time() - 9
  render()
  return ov.data:find(text, 1, true) ~= nil
end
OPT.existing, OPT.auto, OPT.open = true, true, true
assert(says('Dōga is up to date.') and says('Reopening'))
OPT.open = false -- Seikatsu's updates: it only closes
assert(says('Dōga is up to date.') and not says('Reopening') and not says('One more step'))
OPT.auto = false
assert(says('One more step') and not says('Reopening'))
