-- SPDX-License-Identifier: GPL-3.0-only
-- Run by `cargo test` (src/lua_test.rs), after ui/installer.lua. Every page of the setup in every language,
-- and with texts 40 % longer than that: nothing is cut off, runs out of its button or over another text.
local L = looker(K, function() return st.s end)
local new = K.new
K.new = function(o)
  local ctx = new(o)
  local txt, zone = ctx.txt, ctx.zone
  function ctx:txt(x, y, s, p) L.text(x, y, s, p); return txt(self, x, y, s, p) end
  function ctx:zone(id, x, y, w, h) zone(self, id, x, y, w, h); L.box(self.zones[#self.zones]) end
  -- the name and the cover build themselves up behind everything else
  for _, k in ipairs({ 'intro_blocks', 'intro_name', 'intro_scan' }) do
    local real = ctx[k]
    ctx[k] = function(...) L.away = true; real(...); L.away = false end
  end
  return ctx
end
local function look(name)
  L.start(name)
  render()
  L.check(st.w)
  if PICTURE then PICTURE(name, ov) end
end

local plain_tr = tr
st.dir = [[C:\made up\Doga]]
for _, n in ipairs(K.words.NAMES) do
  if not ONLY or ONLY == n[1] then
    K.words.speak(OPT.uidir, n[1])
    assert(K.words.lang == n[1])
    for _, long in ipairs(ONLY and { false } or { false, true }) do
      tr = long and function(k, with) return L.longer(plain_tr(k, with)) end or plain_tr
      for _, size in ipairs({ { 880, 560, 1 }, { 1320, 840, 1.5 } }) do
        st.w, st.h, st.s = size[1], size[2], size[3]
        for _, existing in ipairs({ false, true }) do
          OPT.existing, st.assoc, st.desktop = existing, true, not existing
          st.shown, st.label = 0.4, tr('Waiting for Dōga to close')
          -- the longest reason there is
          st.err = tr('Could not replace the old files, so they were left as they are: {why}', { why = 'Access is denied. (os error 5)' })
          for _, screen in ipairs({ 'welcome', 'installing', 'done', 'error' }) do
            st.screen, st.screen_t0, st.t0 = screen, mp.get_time() - 5, mp.get_time() - 9
            look(n[1] .. (long and ' + 40 %' or '') .. ' ' .. size[1] .. ' ' .. screen .. (existing and ', update' or ''))
          end
        end
      end
    end
  end
end
L.done()
