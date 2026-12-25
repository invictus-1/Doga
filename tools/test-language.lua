-- SPDX-License-Identifier: GPL-3.0-only
-- Run by `cargo test` (src/lua_test.rs). Choosing the language in Settings: it changes at once, is kept, and
-- the host hears of it. Without a choice, or with one Dōga doesn't know, it's the language of Windows.
local told
local say = mp.commandv
mp.commandv = function(...) local a = { ... }; if a[3] == 'doga-lang' then told = a[4] end; return say(...) end
local function choose(lang) SET_ACT['set-seg']({ data = { id = 'lang', value = lang } }) end
local function speaks(lang, open)
  assert(K.words.lang == lang and told == lang, K.words.lang .. ', told ' .. tostring(told) .. ', not ' .. lang)
  assert(tr('Open file…') == open, tr('Open file…'))
end
OPT.syslang = 'ru'
choose(''); speaks('ru', 'Открыть файл…')
choose('de'); speaks('de', 'Datei öffnen …')
messages['doga-syslang']('ko'); speaks('de', 'Datei öffnen …') -- chosen: Windows' own doesn't matter
cfg.lang = 'xx'; st.speak(); assert(K.words.lang == 'ko')
OPT.syslang = 'pt'; st.speak(); speaks('en', 'Open file…')
messages['doga-syslang']('es'); assert(K.words.lang == 'es')
-- what was put into words in the old language isn't left standing
st.osd, st.cm = { icon = 'info', lead = 'x' }, { x = 0, y = 0, items = {} }
choose('en'); assert(not st.osd and not st.cm); speaks('en', 'Open file…')
choose('ja')
assert(read_json(settings_path).lang == 'ja')
