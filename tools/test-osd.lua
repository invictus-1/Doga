-- Run by `cargo test` (src/lua_test.rs, no files or windows).
-- Only the message background uses a filled cut rectangle here. Check the rightmost
-- point against the screen width in quarter pixels, then check the text survived.
local title = ('記録'):rep(80) .. ' last'
local lines = wrap(title, 112, 14, 3)
assert(#lines == 3 and lines[3]:find('…', 1, true))
for _, line in ipairs(lines) do assert(text_w(line, 14) <= 112) end
assert(table.concat(wrap(title, 112, 14, 64)):gsub(' ', '') == title:gsub(' ', ''))
for _, phone in ipairs({ true, false }) do
  OPT.android = phone
  for _, w in ipairs({ 320, 360, 756, 1280 }) do
    st.w, st.h, st.s, st.idle = w * 2, 1420, 2, false
    for _, value in ipairs({ 'A', ('Japanese 日本語 · '):rep(16), ('LongTrackName'):rep(18) }) do
      st.osd = { icon = 'audio', lead = 'Audio', value = value, meta = 'AAC' }
      st.osd_until = mp.get_time() + 5
      out = {}
      draw_osd(mp.get_time())
      local right = tonumber(out[1]:match(' l (%d+) '))
      assert(right and right <= st.w * 4, 'track message extends beyond ' .. w .. 'px')
      local body = table.concat(out)
      assert(body:find('Audio', 1, true))
      if value == 'A' then assert(body:find('AAC', 1, true)) end
      -- over several lines too, the first word is bold and the rest isn't
      assert(body:find('\\b600}A', 1, true) and select(2, body:gsub('\\b600', '')) == 1, body)
    end
  end
end
-- Glacier's ornament is a row of closed diamonds inside its strip; the big lattice stays one
do
  local strip = K.pattern('facets', 100, 20, 72, 8, 1)
  assert(select(2, strip:gsub('m', '')) == 2 * 6, strip)
  for x, y in strip:gmatch('(%d+) (%d+)') do
    assert(tonumber(x) >= 400 and tonumber(x) <= 172 * 4 and tonumber(y) >= 80 and tonumber(y) <= 28 * 4, strip)
  end
  assert(select(2, K.pattern('facets', 0, 0, 40, 30, 1, 10):gsub('m', '')) == 2 * 12)
end
