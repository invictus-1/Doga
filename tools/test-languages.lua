-- SPDX-License-Identifier: GPL-3.0-only
-- Run by `cargo test` (src/lua_test.rs). Every page of the player in every language, and with texts 40 %
-- longer than that: nothing is cut off, runs out of its button or window, or stands over another text.
-- Made-up names only.
local L = looker(K, function() return st.s end)
local real_txt, real_zone = txt, zone
txt = function(x, y, s, o) L.text(x, y, s, o); return real_txt(x, y, s, o) end
zone = function(id, x, y, w, h, data)
  real_zone(id, x, y, w, h, data)
  L.box(zones[#zones])
end
fit = K.fit
-- what is drawn over the rest covers it
local function over(fn) return function(...) L.layer = L.layer + 1; return fn(...) end end
draw_panel, draw_menu, draw_osd, cm_panel, draw_settings = over(draw_panel), over(draw_menu), over(draw_osd), over(cm_panel), over(draw_settings)
local real_control = st.measure -- drawn beside the page, only to be measured
st.measure = function(control)
  L.away = true
  local w, h = real_control(control)
  L.away = false
  return w, h
end
local function look(name)
  L.start(name)
  render()
  L.check(st.w)
  if PICTURE then PICTURE(name, ov) end
end

-- Made-up videos, folders and what the engine would say.
mp.add_timeout = function() return { kill = function() end } end
mp.add_periodic_timer = mp.add_timeout
write_json = function() return true end
local native = mp.get_property_native
mp.get_property_native = function(name, d)
  if name == 'audio-device-list' then return { { name = 'auto', description = 'Auto' }, { name = 'wasapi/1', description = 'Speakers (made up)' } } end
  if name == 'video-params' then return { w = 1920, h = 1080, gamma = 'pq', colormatrix = 'bt.2020-ncl', colorlevels = 'limited', pixelformat = 'yuv420p10', primaries = 'bt.2020' } end
  return native(name, d)
end
local function film(n) return [[C:\made up\Show ]] .. n .. '.mkv' end
local json = utils.format_json
local function file(name, t)
  local f = assert(io.open(OPT.datadir .. '/' .. name, 'wb'))
  f:write(json(t)); f:close()
end
file('directories.json', { { path = [[C:\made up]], name = 'made up' }, { path = [[D:\gone]], name = 'gone' } })
file('library.json', { roots = { { path = [[C:\made up]], ok = true, files = { film(1), film(2), film(3), film(4), film(5) }, times = { 5, 4, 3, 2, 1 } },
  { path = [[D:\gone]], ok = false, files = {} } } })
local now = mp.get_time
local clock = now() + 100
mp.get_time = function() return clock end
recent = { { path = film(1), pos = 700, dur = 1400, t = 5 }, { path = film(2), pos = 1400, dur = 1400, watched = true, seen = true, t = 4 },
  { path = film(3), pos = 300, dur = 1400, t = 3 } }
local tracks = { { id = 1, type = 'video', codec = 'hevc', selected = true },
  { id = 1, type = 'audio', lang = 'jpn', codec = 'flac', selected = true, default = true, ['demux-channel-count'] = 6, ['demux-samplerate'] = 48000 },
  { id = 2, type = 'audio', lang = 'eng', codec = 'aac', external = true, ['demux-channel-count'] = 2, ['demux-samplerate'] = 44100 },
  { id = 1, type = 'sub', lang = 'eng', codec = 'ass', selected = true, forced = true }, { id = 2, type = 'sub', lang = 'ger', codec = 'hdmv_pgs_subtitle', image = true, external = true } }
local phrases = { cfg = json(cfg) }
local problem = { on = true, kept = true, said = 'Copied. You can paste it anywhere.', report = 'Dōga 0.0.0\nmade up\n',
  list = { { when = '1 Jan, 10:00', version = '0.0.0', place = '', what = '', fix = '', code = 'open-1' } } }

local function clean()
  st.cm, st.menu, st.settings, st.osd, st.error, st.update, st.resumed, st.ended_until, st.capture, st.info, st.panel, st.mix = nil
  st.info, st.panel, st.L.on, st.L.stack, st.L.pick, st.L.scanning = false, false, false, {}, nil, nil
  st.idle, st.paused, st.inside, st.mx, st.my, st.scroll, st.tab = true, false, false, -1, -1, 0, nil
  st.chapters, st.chapter = {}, nil
  cfg.lib = {}
  intro.idle_t0 = clock - 50
  apply_margin()
end
local function playing()
  clean()
  st.idle, st.paused, st.title, st.path, st.pos, st.dur = false, true, 'Show 1', film(1), 700, 1400
  st.tracks = tracks
  st.playlist = { { filename = film(1), current = true, id = 1 }, { filename = film(2), id = 2 }, { filename = film(3), id = 3 } }
  st.pl_cur = 1
end
local function menus(name)
  local cm = st.cm
  look(name)
  for i, it in ipairs(cm.items) do
    if it.sub and not it.disabled then
      cm.sub = { index = i, build = it.sub, items = it.sub(), y = 40 }
      look(name .. ' > ' .. it.label)
      cm.sub = nil
    end
  end
end

local function pages(tag)
  -- start screen
  clean(); refresh_continue(); look(tag .. ' start')
  st.update = { version = '9.9.9' }; st.ended_until = clock + 9; look(tag .. ' start, newer one and closed badly')
  st.update = { version = '9.9.9', state = 'downloading', pct = 100 }
  st.error = { file = 'Show 1.mkv', msg = 'The file couldn’t be opened. It may be missing, damaged or still downloading.' }
  look(tag .. ' start, a file that failed')
  -- while something plays
  playing(); look(tag .. ' playing')
  st.resumed = { pos = 700, until_t = clock + 9 }
  st.chapters, st.chapter = { { title = 'Opening', time = 690 } }, 0
  st.skip_key, st.skip_t0 = film(1) .. '#0', clock - 1
  look(tag .. ' resumed and skip'); st.ended_until = clock + 9; look(tag .. ' closed badly, playing')
  playing(); st.info = true; look(tag .. ' info')
  playing(); st.menu = 'chip-sub'; look(tag .. ' tracks')
  playing(); st.menu = 'chip-audio'; look(tag .. ' audio tracks')
  playing(); st.panel = true; apply_margin(); look(tag .. ' playlist')
  st.tab = 'continue'; look(tag .. ' continue watching')
  CW.backups()[1] = { t = 0, items = { {}, {} } }; look(tag .. ' continue watching, previous')
  for _, kind in ipairs({ 'sort', 'clear', 'prev' }) do
    CW.menu(kind, { x = st.w - 120, y = 80, w = 60, h = 28 }); menus(tag .. ' continue watching: ' .. kind); st.cm = nil
  end
  CW.backups()[1] = nil
  for _, m in ipairs({ { 'info', tr('Hotkey'), 'Ctrl + S', tr('taken from “{action}”', { action = tr('Play / pause') }) },
    { 'list', tr('Continue watching'), tr('not cleared'), tr('the copy could not be saved') }, { 'audio', tr('Audio'), tr('use each file’s default') } }) do
    playing(); osd(m[1], m[2], m[3], m[4]); st.osd_until = clock + 5; look(tag .. ' notice')
  end
  -- right-click
  playing(); st.update = { version = '9.9.9' }; st.cm = { x = 10, y = 10, items = cm_main() }; menus(tag .. ' menu')
  st.mix = { vols = {} }; st.cm = { x = 10, y = 10, items = cm_audio() }; look(tag .. ' menu, all tracks')
  -- settings, all the way down
  for _, section in ipairs(SECTIONS) do
    for _, more in ipairs({ false, true }) do
      clean()
      st.alang = more and 'jpn' or nil
      st.update = more and { version = '9.9.9' } or nil
      cfg.keys = more and { shot = 'Ctrl+Alt+Shift+F12' } or {}
      cfg.click_one, cfg.web_streams, OPT.explorer = more and 'pause' or 'none', more, 'on'
      st.problems = more and problem or { on = true, kept = true, list = {} }
      if problem then problem.rows = nil end
      open_settings(section)
      local at = 0
      repeat
        st.settings.scroll = at
        look(tag .. ' settings, ' .. section .. (more and ' (all of it) ' or ' ') .. at)
        at = at + 300 * st.s
      until at > (st.settings.max_scroll or 0) + 299 * st.s
    end
  end
  cfg.keys, cfg.click_one, cfg.web_streams, st.alang = {}, 'none', false, nil
  -- Library and Directories
  clean(); st.L.scanned = true; st.L.open('library'); look(tag .. ' library')
  cfg.lib = { sort = 'last', status = { new = true, part = true } }; st.L.regroup(); look(tag .. ' library, narrowed down')
  cfg.lib = { types = { MP4 = true } }; st.L.regroup(); look(tag .. ' library, narrowed down to a type that is gone')
  cfg.lib = {}; st.L.regroup(); render()
  for _, kind in ipairs({ 'sort', 'dirs', 'types', 'status' }) do
    st.L.menu(kind, { data = { x = 20 }, y = 70, h = 40 }); look(tag .. ' library: ' .. kind); st.cm = nil
  end
  st.L.open('directories'); look(tag .. ' directories')
  st.L.scanning = 1234; look(tag .. ' directories, looking'); st.L.scanning = nil
  st.L.remove_menu({ path = 'x' }, 40, 40); look(tag .. ' directories: remove'); st.cm = nil
  if OPT.android then
    for _, ok in ipairs({ false, true }) do st.L.access, st.files = ok, false; look(tag .. ' directories, access') end
    st.L.pick = { items = {} }; look(tag .. ' picking a folder')
    st.L.pick = { path = '/made up', name = 'made up', items = {}, videos = 0 }; look(tag .. ' picking a folder, inside')
  end
  st.L.on = false
end

local plain_tr, plain_trn = tr, trn
OPT.syslang = 'en'
for _, n in ipairs(K.words.NAMES) do
  local lang = n[1]
  if not ONLY or ONLY == lang then
    cfg.lang = lang
    st.w, st.h, st.s = 1100, 680, 1
    st.speak()
    assert(K.words.lang == lang)
    problem.list[1].place, problem.list[1].what, problem.list[1].fix = tr('Playback'), tr('The file has no video or audio that can be played.'), tr('Playback failed.')
    for _, size in ipairs(SIZES or { { 1100, 680, 1 }, { 1920, 1080, 1.5 }, { 800, 500, 1 }, { 360, 760, 1, true }, { 760, 360, 1, true } }) do
      st.w, st.h, st.s, OPT.android = size[1], size[2], size[3], size[4]
      K.use_font(lang, OPT.android)
      for _, long in ipairs(ONLY and { false } or { false, true }) do
        tr = long and function(k, with) return L.longer(plain_tr(k, with)) end or plain_tr
        trn = long and function(...) return L.longer(plain_trn(...)) end or plain_trn
        pages(lang .. (long and ' + 40 %' or '') .. ' ' .. size[1] .. 'x' .. size[2] .. (size[4] and ' phone' or ''))
      end
      tr, trn = plain_tr, plain_trn
    end
    OPT.android = false
  end
end
L.done()
