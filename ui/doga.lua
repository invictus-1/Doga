-- SPDX-License-Identifier: GPL-3.0-only
-- Copyright (c) 2026 invictus-1. Additional terms under section 7: see ADDITIONAL-TERMS.md

-- Dōga chrome: transport bar, seek bar, track menu, playlist, OSD, info, start screen.
-- Drawn into mpv's own OSD layer so it composites in the same present as the video.

local mp = require 'mp'
local utils = require 'mp.utils'
local msg = require 'mp.msg'

local OPT = {
  datadir = mp.get_opt('doga-datadir') or '',
  uidir = mp.get_opt('doga-uidir') or '',
  ui = mp.get_opt('doga-uifont') or 'Segoe UI',
  mono = mp.get_opt('doga-monofont') or 'Consolas',
  hasfile = mp.get_opt('doga-hasfile') == 'yes',
  version = mp.get_opt('doga-version') or '',
  settings = mp.get_opt('doga-settings') == 'yes', -- started with --settings: open that page
  portable = mp.get_opt('doga-portable') == 'yes', -- running from an unzipped folder (no installer)
  explorer = mp.get_opt('doga-explorer') or 'none', -- pictures of videos in Explorer: on, off, or none to switch
  ended = mp.get_opt('doga-ended') == 'yes', -- the last run ended without closing
  android = mp.get_opt('doga-platform') == 'android',
  syslang = mp.get_opt('doga-syslang') or 'en', -- the language of Windows or the phone
  scale = tonumber(mp.get_opt('doga-scale') or ''), -- Android: the screen's density (mpv can't see it there)
}
package.path = OPT.uidir .. '/?.lua;' .. package.path
local K = require 'kit'
require 'words' -- tr, trn and phrase, and K.words: what is said in which language
local SCRIPT_T0 = mp.get_time()

---------------------------------------------------------------------------
-- Themes: palettes and each theme's signature (motif, thumb, trim, cover) live in kit.lua.
---------------------------------------------------------------------------
local THEMES = K.THEMES
local SCRIM_A = 0x38 -- 78% opaque
local T, TH, theme_i = {}, K.THEMES[1], 1
local function set_theme(i)
  theme_i = ((i - 1) % #THEMES) + 1
  TH = THEMES[theme_i]
  T = K.colors(theme_i)
  if not OPT.android then mp.commandv('script-message-to', 'main', 'doga-title-bar', TH.c.surface0) end
end
set_theme(1)

---------------------------------------------------------------------------
-- State
---------------------------------------------------------------------------
local st = {
  w = 0, h = 0, s = 1, mx = -1, my = -1, inside = false, last_move = 0,
  idle = true, paused = false, pos = 0, dur = 0, cache = 0, volume = 100, mute = false, fs = false,
  title = '', path = nil, tracks = {}, chapters = {}, playlist = {},
  menu = nil, panel = false, scroll = 0, info = false,
  drag = nil, osd = nil, osd_until = 0, series = nil,
  last_click = { t = 0, id = nil },
  vh = 0, panel_y = 0, -- height above the portrait sheet, and where the panel starts
}
local settings_path = OPT.datadir ~= '' and utils.join_path(OPT.datadir, 'settings.json') or nil
local recent_path = OPT.datadir ~= '' and utils.join_path(OPT.datadir, 'recent.json') or nil
local recent = {}
local CW = {} -- the playlist panel's Continue watching tab (filled in further down)
-- recent by path. The index is rebuilt when the list changed: every change either swaps the
-- table (load) or puts a new entry first (remember).
local recent_for
do
  local idx, of, head
  recent_for = function(path)
    if of ~= recent or head ~= recent[1] then
      idx, of, head = {}, recent, recent[1]
      for _, r0 in ipairs(recent) do
        if r0.path ~= nil and idx[r0.path] == nil then idx[r0.path] = r0 end
      end
    end
    return idx[path]
  end
end

-- For the problem log: one of the fixed words the host knows (src/trouble.rs), never a name or a text.
function st.problem(word) mp.commandv('script-message-to', 'main', 'doga-problem', word) end

local function parse_file(p)
  local f, _, code = io.open(p, 'rb')
  if not f then return nil, code ~= 2 end -- 2: there is none. Anything else (a backup program holds it) is not "deleted"
  local s = f:read('*a'); f:close()
  return s and (utils.parse_json(s)), true -- no s: the disk couldn't read it
end
local function read_json(p)
  if not p then return nil end
  local t, there = parse_file(p)
  if t then return t end
  -- Damaged, or a save was cut short: take the copy that was being written, else the one
  -- before it. (A file that was simply deleted stays deleted: that is how settings are reset.)
  local tmp, has_tmp = parse_file(p .. '.tmp')
  if not there and not has_tmp then return nil end
  st.problem('load')
  return tmp or (parse_file(p .. '.bak'))
end
-- Never leaves the file half-written: the new one is written beside it and swapped in, and the
-- previous one stays as .bak.
local function write_json(p, t)
  if not p then return end
  local s = utils.format_json(t); if not s then return end
  local f = io.open(p .. '.tmp', 'wb'); if not f then st.problem('save'); return end
  local ok = f:write(s)
  ok = f:close() and ok -- a full disk only shows here
  if not ok then os.remove(p .. '.tmp'); st.problem('save'); return end
  os.remove(p .. '.bak'); os.rename(p, p .. '.bak')
  ok = os.rename(p .. '.tmp', p)
  if not ok then st.problem('save') end
  return ok
end
-- Everything the Settings page edits. Defaults are what Dōga does out of the box.
local cfg = {
  seek_step = 5,          -- seconds for ← →
  hwdec = true,           -- hardware decoding (picture is identical either way)
  sub_scale = 1.0,        -- subtitle size
  lift_subs = true,       -- move subtitles above the controls while they show
  resume = true,          -- resume where you stopped
  autoplaylist = true,    -- build the playlist from the opened file's folder
  skip_button = true,     -- "Skip opening/ending" button
  updates = true,         -- quiet daily update check
  volume_mode = 'remember', -- 'remember' | 'reset' (always 100%)
  audio_device = 'auto',
  audio_delay = 0,        -- seconds; remembered (it's the headphones', not the file's)
  display = '',           -- monitor the window was last on (applied by the host at launch)
  series_tracks = true,   -- the audio and subtitles picked in one episode follow to the rest
  ontop = false,          -- keep the window above other windows
  web_streams = false,    -- playlists opened by hand may play from the internet
  recents = true,         -- list Continue and Recent on the start screen
  cw_backup = true,       -- Continue watching: Clear keeps a copy first (under Previous)
  cw_sort = 'recent',     -- Continue watching order: 'recent' | 'name' | 'left'
  click_one = 'none',     -- the mouse on the picture: 'none' | 'pause' | 'full' (and 'mute' for the middle button)
  click_two = 'pause',
  click_mid = 'none',
  lib = {},               -- Library: sort, what is shown, closed folders (see "Library and Directories")
  lang = '',              -- the language Dōga speaks, as in K.words.NAMES; '' = the one of Windows or the phone
  keys = {},              -- hotkey overrides: action id → key ('' = unassigned)
}

local function save_settings()
  write_json(settings_path, {
    theme = THEMES[theme_i].id, panel = st.panel, volume = st.volume, maximized = st.maximized and true or false,
    alang = st.alang or '', slang = st.slang or '',
    seek_step = cfg.seek_step, hwdec = cfg.hwdec, sub_scale = cfg.sub_scale, lift_subs = cfg.lift_subs,
    resume = cfg.resume, autoplaylist = cfg.autoplaylist, skip_button = cfg.skip_button, updates = cfg.updates,
    volume_mode = cfg.volume_mode, audio_device = cfg.audio_device, keys = cfg.keys,
    audio_delay = cfg.audio_delay, display = cfg.display, placement = st.placement,
    series_tracks = cfg.series_tracks, ontop = cfg.ontop, recents = cfg.recents,
    lang = cfg.lang, web_streams = cfg.web_streams, cw_backup = cfg.cw_backup, cw_sort = cfg.cw_sort, lib = cfg.lib,
    click_one = cfg.click_one, click_two = cfg.click_two, click_mid = cfg.click_mid,
  })
end

---------------------------------------------------------------------------
-- Text helpers
---------------------------------------------------------------------------
local function r(x) return math.floor(x + 0.5) end
local function esc(s)
  s = tostring(s or '')
  return (s:gsub('\\', '\\\239\187\191'):gsub('{', '\\{'):gsub('\n', ' '))
end
-- rough advance width (px) and ellipsis: the kit's, shared with the installer
local text_w, fit = K.text_w, K.fit
local function fmt_time(t)
  t = math.max(0, math.floor(t or 0))
  return string.format('%02d:%02d:%02d', math.floor(t / 3600), math.floor(t / 60) % 60, t % 60)
end
local function short_time(t)
  t = math.max(0, math.floor(t or 0))
  if t >= 3600 then return fmt_time(t) end
  return string.format('%02d:%02d', math.floor(t / 60), t % 60)
end

---------------------------------------------------------------------------
-- Drawing (ASS). \p3 → coordinates are in quarter pixels for crisp small icons.
---------------------------------------------------------------------------
local out, zones = {}, {}
local function P(v) return r(v * 4) end
local A = K.A
local function poly(pts)
  local t = { 'm', P(pts[1]), P(pts[2]) }
  for i = 3, #pts, 2 do t[#t + 1] = (i == 3) and 'l' or ''; t[#t + 1] = P(pts[i]); t[#t + 1] = P(pts[i + 1]) end
  return table.concat(t, ' ') .. ' '
end
local function fill(cmds, color, alpha, extra)
  out[#out + 1] = '{\\an7\\pos(0,0)\\bord0\\shad0\\1c&H' .. color .. '&\\1a&H' .. A(alpha) .. '&' .. (extra or '') .. '\\p3}' .. cmds .. '{\\p0}'
end
local function stroke(cmds, color, width, alpha, extra)
  out[#out + 1] = string.format('{\\an7\\pos(0,0)\\bord%.2f\\shad0\\1a&HFF&\\3c&H%s&\\3a&H%s&%s\\p3}%s{\\p0}',
    width / 2, color, A(alpha), extra or '', cmds)
end
local function rect(x, y, w, h) return poly({ x, y, x + w, y, x + w, y + h, x, y + h }) end
local function cut(x, y, w, h, c)
  return poly({ x + c, y, x + w, y, x + w, y + h - c, x + w - c, y + h, x, y + h, x, y + c })
end
local function circle(cx, cy, rad)
  local k = rad * 0.5523
  return string.format('m %d %d b %d %d %d %d %d %d b %d %d %d %d %d %d b %d %d %d %d %d %d b %d %d %d %d %d %d ',
    P(cx - rad), P(cy),
    P(cx - rad), P(cy - k), P(cx - k), P(cy - rad), P(cx), P(cy - rad),
    P(cx + k), P(cy - rad), P(cx + rad), P(cy - k), P(cx + rad), P(cy),
    P(cx + rad), P(cy + k), P(cx + k), P(cy + rad), P(cx), P(cy + rad),
    P(cx - k), P(cy + rad), P(cx - rad), P(cy + k), P(cx - rad), P(cy))
end
local function diamond(cx, cy, rad) return poly({ cx, cy - rad, cx + rad, cy, cx, cy + rad, cx - rad, cy }) end
-- kit's drawing context on this frame, for the pieces a theme shapes (motif, thumb, trim)
local function kctx() return K.new({ out = out, s = st.s, T = T, theme = TH, ui = OPT.ui, mono = OPT.mono }) end

-- CSS px → ASS \fs (libass sizes by full line height)
-- (measured: Chakra Petch needs ~1.6, JetBrains Mono ~1.2 to match CSS px)
-- (another language's font has its own: K.fs). font, fs: a word of another language; brand: Dōga's name
local FSK_UI, FSK_MONO = 1.6, 1.2
local function txt(x, y, s, o)
  o = o or {}
  local px = (o.size or 14) * st.s
  s = o.raw and s or esc(s)
  if o.mono then s = K.mono_mix(s, OPT.mono, px) end
  out[#out + 1] = string.format('{\\an%d\\pos(%d,%d)\\bord0\\shad0\\fn%s\\fs%d\\b%d\\1c&H%s&\\1a&H%s&\\q2%s}%s',
    o.an or 4, r(x), r(y), o.mono and OPT.mono or o.font or not o.brand and K.font or OPT.ui,
    r(px * (o.mono and FSK_MONO or o.fs or o.brand and FSK_UI or K.fs)), o.weight or 400,
    o.color or T.ink, A(o.alpha), o.extra or '', s)
end

-- Icons on a 24 grid: 'f' filled polygon, 's' open stroke, 'c' closed stroke.
local ICONS = {
  play = { { 'f', { 7, 4.5, 19, 12, 7, 19.5 } } },
  pause = { { 'f', { 6, 4.5, 10, 4.5, 10, 19.5, 6, 19.5 } }, { 'f', { 14, 4.5, 18, 4.5, 18, 19.5, 14, 19.5 } } },
  back = { { 'f', { 11.5, 6, 4, 12, 11.5, 18 } }, { 'f', { 20, 6, 12.5, 12, 20, 18 } } },
  fwd = { { 'f', { 4, 6, 11.5, 12, 4, 18 } }, { 'f', { 12.5, 6, 20, 12, 12.5, 18 } } },
  vol = { { 'f', { 4, 9, 8, 9, 13, 5, 13, 19, 8, 15, 4, 15 } },
    { 's', { 16.5, 9, 17.7, 10.4, 18.1, 12, 17.7, 13.6, 16.5, 15 } },
    { 's', { 19, 6.5, 20.9, 9, 21.6, 12, 20.9, 15, 19, 17.5 } } },
  mute = { { 'f', { 4, 9, 8, 9, 13, 5, 13, 19, 8, 15, 4, 15 } }, { 's', { 16.5, 9.5, 20.5, 14.5 } }, { 's', { 20.5, 9.5, 16.5, 14.5 } } },
  subs = { { 'c', { 3.5, 5.5, 20.5, 5.5, 20.5, 18.5, 3.5, 18.5 } }, { 's', { 7, 15, 11, 15 } }, { 's', { 13.5, 15, 17, 15 } }, { 's', { 7, 11.5, 17, 11.5 } } },
  audio = { { 's', { 4, 10.5, 4, 13.5 } }, { 's', { 8, 7.5, 8, 16.5 } }, { 's', { 12, 4.5, 12, 19.5 } }, { 's', { 16, 8.5, 16, 15.5 } }, { 's', { 20, 11, 20, 13 } } },
  full = { { 's', { 4, 9, 4, 4, 9, 4 } }, { 's', { 15, 4, 20, 4, 20, 9 } }, { 's', { 20, 15, 20, 20, 15, 20 } }, { 's', { 9, 20, 4, 20, 4, 15 } } },
  exitfull = { { 's', { 9, 4, 9, 9, 4, 9 } }, { 's', { 20, 9, 15, 9, 15, 4 } }, { 's', { 15, 20, 15, 15, 20, 15 } }, { 's', { 4, 15, 9, 15, 9, 20 } } },
  open = { { 'c', { 3.5, 5.5, 10, 5.5, 12, 8, 20.5, 8, 20.5, 18.5, 3.5, 18.5 } } },
  info = { { 'c', { 12, 3.5, 20.5, 12, 12, 20.5, 3.5, 12 } }, { 's', { 12, 11, 12, 16 } }, { 'f', { 11.1, 7.3, 12.9, 7.3, 12.9, 9.1, 11.1, 9.1 } } },
  close = { { 's', { 6, 6, 18, 18 } }, { 's', { 18, 6, 6, 18 } } },
  chev = { { 's', { 9, 5.5, 15.5, 12, 9, 18.5 } } },
  list = { { 's', { 4, 6.5, 20, 6.5 } }, { 's', { 4, 12, 14, 12 } }, { 's', { 4, 17.5, 14, 17.5 } }, { 'f', { 17, 14.5, 21.5, 17.5, 17, 20.5 } } },
}
local function icon(name, x, y, size, color)
  local k = size / 24
  for _, part in ipairs(ICONS[name] or {}) do
    local kind, src = part[1], part[2]
    local pts = {}
    for i = 1, #src, 2 do pts[#pts + 1] = x + src[i] * k; pts[#pts + 1] = y + src[i + 1] * k end
    if kind == 'f' then
      fill(poly(pts), color)
    else
      if kind == 's' and #pts > 4 then -- retrace so the implicit close adds nothing
        for i = #src - 3, 1, -2 do pts[#pts + 1] = x + src[i] * k; pts[#pts + 1] = y + src[i + 1] * k end
      end
      stroke(poly(pts), color, 1.75 * k)
    end
  end
end

local function zone(id, x, y, w, h, data) zones[#zones + 1] = { id = id, x = x, y = y, w = w, h = h, data = data } end
local function within(x, y, w, h) return st.mx >= x and st.mx < x + w and st.my >= y and st.my < y + h end
local function hit()
  for i = #zones, 1, -1 do
    local z = zones[i]
    if st.mx >= z.x and st.mx < z.x + z.w and st.my >= z.y and st.my < z.y + z.h then return z end
  end
end

-- For screen readers (access.lua). While one listens, what is drawn is also noted in words, and st.ax is
-- there; st.telling says that this drawing is one of those. Otherwise these stay as they are above.
do
  local txt0, zone0, fit0 = txt, zone, fit
  function st.listen(A)
    st.ax = A
    if not A then txt, zone, fit = txt0, zone0, fit0; return end
    st.say = A.say -- stays: a message is also said when the page rests again
    txt = function(x, y, s, o)
      if x < st.w then A.text(x, y, s, o, st.s) end -- (a very small window has no room for all of it)
      txt0(x, y, s, o)
    end
    zone = function(...) zone0(...); A.zone(zones[#zones]) end
    fit = function(s, ...)
      local cut = fit0(s, ...)
      if cut ~= s then A.whole[cut] = s end
      return cut
    end
  end
  -- What nobody sees right now: told, not drawn. soon: it comes as soon as the pointer moves there.
  function st.aside(draw, soon)
    local o, z, th = out, zones, st.thumb_want
    out, zones = {}, {}
    st.ax.away(soon and 'soon' or true)
    draw()
    st.ax.away(false)
    out, zones, st.thumb_want = o, z, th
  end
end

---------------------------------------------------------------------------
-- Tracks
---------------------------------------------------------------------------
local LANGS = { jpn = phrase('Japanese'), ja = 'Japanese', jp = 'Japanese', eng = phrase('English'), en = 'English', spa = phrase('Spanish'), es = 'Spanish',
  fre = phrase('French'), fra = 'French', fr = 'French', ger = phrase('German'), deu = 'German', de = 'German', ita = phrase('Italian'), it = 'Italian',
  por = phrase('Portuguese'), pt = 'Portuguese', rus = phrase('Russian'), ru = 'Russian', chi = phrase('Chinese'), zho = 'Chinese', zh = 'Chinese',
  kor = phrase('Korean'), ko = 'Korean', ara = phrase('Arabic'), ar = 'Arabic', hin = phrase('Hindi'), tha = phrase('Thai'), vie = phrase('Vietnamese'),
  ind = phrase('Indonesian'), may = phrase('Malay'), msa = 'Malay', pol = phrase('Polish'), tur = phrase('Turkish'), nld = phrase('Dutch'), dut = 'Dutch',
  swe = phrase('Swedish'), nor = phrase('Norwegian'), dan = phrase('Danish'), fin = phrase('Finnish'), und = nil }
local CODECS = { flac = 'FLAC', aac = 'AAC', ac3 = 'AC-3', eac3 = 'E-AC-3', truehd = 'TrueHD', dts = 'DTS', opus = 'Opus',
  vorbis = 'Vorbis', mp3 = 'MP3', alac = 'ALAC', pcm_s16le = 'PCM', pcm_s24le = 'PCM', pcm_bluray = 'PCM',
  ass = 'ASS', ssa = 'SSA', subrip = 'SRT', webvtt = 'VTT', hdmv_pgs_subtitle = 'PGS', dvd_subtitle = 'VobSub',
  mov_text = phrase('Text||kind of subtitles'), dvb_subtitle = 'DVB', text = 'Text||kind of subtitles' }
local CHANNELS = { [1] = '1.0', [2] = '2.0', [3] = '2.1', [6] = '5.1', [7] = '6.1', [8] = '7.1' }

local function lang_name(l) if not l or l == '' then return nil end return LANGS[l:lower()] and tr(LANGS[l:lower()]) or l:upper() end
local function track_name(t)
  local l, title = lang_name(t.lang), t.title
  if title == '' then title = nil end
  -- a title that only names the language, in English or in the one Dōga speaks, is said once
  local plain = l and title and title:lower()
  if plain and plain ~= l:lower() and plain ~= (LANGS[t.lang:lower()] or ''):lower() then return l .. ' — ' .. title end
  return l or title or tr(t.type == 'sub' and phrase('Subtitles {n}') or phrase('Audio {n}'), { n = t.id })
end
local function track_meta(t)
  local p = {}
  local c = t.codec and (CODECS[t.codec] and tr(CODECS[t.codec]) or t.codec:upper())
  if c then p[#p + 1] = c end
  if t.type == 'audio' then
    local ch = t['demux-channel-count']
    if ch then p[#p + 1] = CHANNELS[ch] or (ch .. 'ch') end
    if t['demux-samplerate'] then p[#p + 1] = K.words.num(string.format('%g', t['demux-samplerate'] / 1000)) .. ' kHz' end
  else
    if t.codec == 'ass' or t.codec == 'ssa' then p[#p + 1] = tr('styled||subtitles') elseif t.image then p[#p + 1] = tr('image||subtitles') end
    if t.forced then p[#p + 1] = tr('forced||subtitles') end
  end
  if t.external then p[#p + 1] = tr('external||a track in a file of its own') end
  return table.concat(p, ' · ')
end
local function tracks_of(kind)
  local res = {}
  for _, t in ipairs(st.tracks) do if t.type == kind then res[#res + 1] = t end end
  return res
end
local function selected(kind)
  for _, t in ipairs(st.tracks) do if t.type == kind and t.selected then return t end end
end
local function chip_label(kind)
  if kind == 'audio' and st.mix and not st.idle then return tr('All tracks') end
  local t = selected(kind)
  if not t then return kind == 'sub' and tr('Off||subtitles') or '—' end
  local code = (t.lang and t.lang ~= '' and t.lang:sub(1, 3):upper()) or ((kind == 'audio' and 'A' or 'S') .. t.id)
  if kind == 'audio' then
    local ch = t['demux-channel-count']
    if ch then return code .. ' ' .. (CHANNELS[ch] or ch .. 'ch') end
  end
  return code
end

---------------------------------------------------------------------------
-- OSD message
---------------------------------------------------------------------------
local render -- forward
local open_settings -- forward (Settings page, defined further down)
local hotkey_label = function(id) return '' end -- forward: current key for an action, as shown to people
local nudge_audio, delay_text -- forward: audio delay (Settings section)
local function osd(icon_name, lead, value, meta, opts)
  st.osd = { icon = icon_name, lead = lead, value = value, meta = meta, bar = opts and opts.bar, off = opts and opts.off }
  st.osd_until = mp.get_time() + 1.2
  if st.say then st.say_osd() end
  render()
end

-- A track picked by hand belongs to this file only. What carries it to the next episode is
-- the series memory (further down), which matches by language and title, not by number.
local function pick_track(kind, id)
  if kind == 'audio' and st.mix then st.mix_off(true) end -- picking one track ends "all together"
  mp.set_property('file-local-options/' .. (kind == 'audio' and 'aid' or 'sid'), tostring(id))
end
local series_keep = function() return false end -- forward: remember a pick for the series

local function show_track_osd(kind, t)
  local function note(meta, kept)
    if not kept then return meta end
    return (meta ~= '' and (meta .. ' · ') or '') .. tr('whole series')
  end
  if kind == 'audio' then
    if #tracks_of('audio') == 1 then
      osd('audio', tr('Audio'), track_name(t), note(track_meta(t), false) .. ' · ' .. tr('only track'))
    else
      osd('audio', tr('Audio'), track_name(t), note(track_meta(t), series_keep('audio', t)))
    end
  elseif t then
    osd('subs', tr('Subtitles'), track_name(t), note(track_meta(t), series_keep('sub', t)))
  else
    osd('subs', nil, tr('Subtitles off'), series_keep('sub', nil) and tr('whole series') or nil, { off = true })
  end
end

local function cycle(kind, dir)
  local list = tracks_of(kind)
  local cur
  for i, t in ipairs(list) do if t.selected then cur = i end end
  if kind == 'audio' then
    if #list == 0 then osd('audio', tr('Audio'), tr('none in this file||tracks'), nil, { off = true }); return end
    if st.mix then -- every track is playing: step on from the one picked before
      cur = nil
      for i, t in ipairs(list) do if t.id == st.mix.prev then cur = i end end
    end
    local n =(((cur or 1) - 1 + dir) % #list) + 1
    pick_track('audio', list[n].id)
    show_track_osd('audio', list[n])
  else
    if #list == 0 then osd('subs', tr('Subtitles'), tr('none in this file||tracks'), nil, { off = true }); return end
    local total = #list + 1 -- the extra slot is Off
    local n = ((((cur or total) - 1 + dir) % total) + 1)
    if n == total then
      pick_track('sub', 'no'); show_track_osd('sub', nil)
    else
      pick_track('sub', list[n].id); show_track_osd('sub', list[n])
    end
  end
end

-- "Play all tracks together": every audio track of this file at once, each at its own volume,
-- for commentary over the show, or game and mic recorded on separate tracks. It belongs to
-- this file only (remembered with its resume position). The tracks are summed as they are:
-- at 100% each is untouched, nothing is turned down to make room for the others.
do
  local rebuild -- pending graph update after a volume step
  local function audio_ids()
    local ids = {}
    for _, t in ipairs(mp.get_property_native('track-list') or {}) do
      if t.type == 'audio' then ids[#ids + 1] = t.id end
    end
    return ids
  end
  local function apply()
    if not st.mix then return end
    local ids = audio_ids()
    local pre, ins = {}, {}
    for _, id in ipairs(ids) do
      local v = st.mix.vols[tostring(id)] or 100
      if v == 100 then
        ins[#ins + 1] = '[aid' .. id .. ']'
      else
        pre[#pre + 1] = string.format('[aid%d]volume=%.2f[mix%d]', id, v / 100, id)
        ins[#ins + 1] = '[mix' .. id .. ']'
      end
    end
    pre[#pre + 1] = table.concat(ins) .. 'amix=inputs=' .. #ids .. ':normalize=0[ao]'
    mp.set_property('file-local-options/lavfi-complex', table.concat(pre, ';'))
  end
  function st.mix_on(vols, quiet, prev)
    local ids = audio_ids()
    if #ids < 2 then return end
    local v = {}
    for k, n in pairs(vols or {}) do
      if tonumber(n) then v[tostring(k)] = math.max(0, math.min(200, tonumber(n))) end
    end
    st.mix = { path = mp.get_property('path'), vols = v, prev = prev or mp.get_property_number('current-tracks/audio/id') }
    apply()
    if not quiet then osd('audio', tr('Audio'), tr('All tracks together'), trn('{n} tracks', #ids)) end
  end
  function st.mix_off(quiet)
    local m = st.mix
    if not m then return end
    st.mix = nil
    if rebuild then rebuild:kill(); rebuild = nil end
    mp.set_property('file-local-options/lavfi-complex', '')
    mp.set_property('file-local-options/aid', m.prev and tostring(m.prev) or 'auto')
    if not quiet then
      for _, t in ipairs(tracks_of('audio')) do if t.id == m.prev then show_track_osd('audio', t) end end
    end
  end
  function st.mix_vol(id) return st.mix and (st.mix.vols[tostring(id)] or 100) or 100 end
  -- d: percentage points; nil toggles the track silent and back
  function st.mix_step(id, d)
    if not st.mix then return end
    local k = tostring(id)
    local v = st.mix.vols[k] or 100
    if d then
      v = math.max(0, math.min(200, v + d))
      st.mix.muted = st.mix.muted or {}
      st.mix.muted[k] = nil
    elseif v > 0 then
      st.mix.muted = st.mix.muted or {}
      st.mix.muted[k] = v
      v = 0
    else
      v = st.mix.muted and st.mix.muted[k] or 100
    end
    st.mix.vols[k] = v
    -- the filter graph is rebuilt once the clicks settle
    if rebuild then rebuild:kill() end
    rebuild = mp.add_timeout(d and 0.35 or 0, function() rebuild = nil; apply() end)
  end
end

---------------------------------------------------------------------------
-- Playlist helpers (index token + clean title, mirrors src/folder.rs)
---------------------------------------------------------------------------
local TAGS = {}
for _, t in ipairs({ '2160p', '1440p', '1080p', '1080i', '720p', '576p', '480p', '360p', '4k', 'uhd', 'hdr', 'hdr10', 'hdr10+', 'dovi',
  'x264', 'x265', 'h264', 'h265', 'h.264', 'h.265', 'hevc', 'avc', 'av1', 'vp9', 'xvid', 'aac', 'flac', 'opus', 'ac3', 'eac3',
  'ddp5.1', 'dd5.1', 'truehd', 'atmos', '10bit', '10-bit', '8bit', '8-bit', 'hi10p', 'web-dl', 'webdl', 'webrip', 'bluray',
  'blu-ray', 'bdrip', 'brrip', 'remux', 'hdtv', 'dvdrip', 'repack', 'proper' }) do TAGS[t] = true end

local function basename(p)
  p = p or ''
  local b = p:match('^.*[/\\](.*)$') -- anchored: one pass, however long the path
  return b and b ~= '' and b or p
end
local function trim_seps(s)
  local changed = true
  while changed do
    changed = false
    for _, sep in ipairs({ ' ', '-', '_', '.', '—', '–', '·', ':', '~', '|' }) do
      if s:sub(1, #sep) == sep then s = s:sub(#sep + 1); changed = true end
      if #s >= #sep and s:sub(-#sep) == sep then s = s:sub(1, -#sep - 1); changed = true end
    end
  end
  return s
end
-- Titles and tokens are worked out once per name: the playlist asks for them on every redraw.
local clean_title, guess_token
do
  local TITLES, TOKENS, memo_n = {}, {}, 0
  local function memo_room()
    memo_n = memo_n + 1
    if memo_n > 40000 then TITLES, TOKENS, memo_n = {}, {}, 0 end
  end
  local function clean_title_of(name)
    local s = basename(name):sub(-512):gsub('%.%w%w?%w?%w?%w?$', '') -- (the patterns below crawl on endless names)
    s = s:gsub('%b[]', ' '):gsub('%b()', ' '):gsub('%b{}', ' '):gsub('【.-】', ' ')
    s = s:gsub('_', ' '):gsub('(%d)%.(%d%d?)%f[^%w]', '%1\1%2'):gsub('%.', ' '):gsub('\1', '.')
    local words = {}
    for w in s:gmatch('%S+') do
      local lw = w:lower()
      if TAGS[lw] or (lw:find('-', 1, true) and TAGS[lw:match('^[^-]+')]) then break end
      words[#words + 1] = w
    end
    local t = trim_seps(table.concat(words, ' '))
    return t ~= '' and t or basename(name)
  end
  function clean_title(name)
    if name == nil then return clean_title_of(name) end
    local t = TITLES[name]
    if not t then
      memo_room()
      t = clean_title_of(name)
      TITLES[name] = t
    end
    return t
  end
  local function guess_token_of(title)
    local s, e = title:match('[Ss](%d+)[Ee](%d+)')
    if s then
      s, e = tonumber(s), tonumber(e)
      return s <= 1 and string.format('E%02d', e) or string.format('S%02dE%02d', s, e)
    end
    local last
    for num in title:gmatch('%f[%w]%a*(%d+%.?%d*)%f[^%w.]') do last = num end
    if last then return last end
    local letter = title:match('[%s%-](%a)$')
    return letter and letter:upper() or nil
  end
  function guess_token(title)
    local t = TOKENS[title]
    if t == nil then
      memo_room()
      t = guess_token_of(title) or false
      TOKENS[title] = t
    end
    return t or nil
  end
end
local function entry_info(e)
  local path = e.filename
  local title = clean_title(path)
  local token = st.series and st.series.entries and st.series.entries[path]
  if token == nil or token == '' then token = guess_token(title) end
  return title, token
end

---------------------------------------------------------------------------
-- Tracks per series: the audio and subtitles picked in one episode follow to the rest.
-- A pick is kept as what the track is (language, title, position), never as a bare number,
-- so an episode laid out differently gets the matching track or is left to its default.
---------------------------------------------------------------------------
local series_path = OPT.datadir ~= '' and utils.join_path(OPT.datadir, 'series.json') or nil
local series_db   -- newest first: { dir, name, stem, audio = sig, sub = sig | { off = true } }
local series_done -- the file the memory was last applied to
local function series_all()
  if not series_db then
    local t = read_json(series_path)
    series_db = type(t) == 'table' and t or {}
  end
  return series_db
end
local function dir_key(path)
  return (((path or ''):gsub('/', '\\')):match('^(.*)\\[^\\]*$') or ''):lower()
end
-- "Show - 03 [1080p].mkv" → "show": what the file names of one series share
local function stem_key(path)
  local t = clean_title(path):lower():gsub('%d+', ' '):gsub('[%s%p]+', ' ')
  return (t:gsub('^ ', ''):gsub(' $', ''))
end
-- The series a file is part of: the host's detection when it covers the file, otherwise
-- other playlist entries from the same folder whose names differ only by a number.
local function series_id(path)
  if not path then return nil end
  local dir, stem = dir_key(path), stem_key(path)
  local sr = st.series
  if sr and sr.name and (sr.matched or 0) > 1 and sr.entries and sr.entries[path] ~= nil then return dir, sr.name, stem end
  if stem ~= '' then
    for _, e in ipairs(st.playlist) do
      if e.filename ~= path and dir_key(e.filename) == dir and stem_key(e.filename) == stem then return dir, nil, stem end
    end
  end
  return nil
end
local function series_choice(path)
  local dir, stem = dir_key(path), stem_key(path)
  local sr = st.series
  local name = sr and sr.entries and sr.entries[path] ~= nil and sr.name or nil
  for i, c in ipairs(series_all()) do
    if c.dir == dir and ((name and c.name == name) or (stem ~= '' and c.stem == stem)) then return c, i end
  end
end
local function track_sig(t, list)
  local n = 0
  for i, x in ipairs(list) do if x.id == t.id then n = i end end
  return { lang = (t.lang or ''):lower(), title = t.external and '' or (t.title or ''), n = n, of = #list,
    forced = t.forced and true or false, ext = t.external and true or false }
end
-- The track in `list` that is the same thing as the remembered one, or nil. The language has
-- to agree; among those, the same title wins, then the same position.
local function series_match(list, w)
  local best, best_score
  for i, t in ipairs(list) do
    local lang = (t.lang or ''):lower()
    local title = t.external and '' or (t.title or '')
    local ok = lang == (w.lang or '')
    if ok and lang == '' then ok = (title ~= '' and title == w.title) or (i == w.n and #list == w.of) end
    if ok then
      local sc = 0
      if title == (w.title or '') then sc = sc + (title ~= '' and 8 or 2) end
      if i == w.n then sc = sc + (#list == w.of and 4 or 2) end
      if (t.forced and true or false) == (w.forced and true or false) then sc = sc + 1 end
      if (t.external and true or false) == (w.ext and true or false) then sc = sc + 1 end
      if not best or sc > best_score then best, best_score = t, sc end
    end
  end
  return best
end
series_keep = function(kind, t)
  if not cfg.series_tracks then return false end
  local dir, name, stem = series_id(st.path)
  if not dir then return false end
  local list = tracks_of(kind)
  local db = series_all()
  local c, i = series_choice(st.path)
  if c then table.remove(db, i) else c = { dir = dir } end
  c.name, c.stem = name or c.name, stem
  c[kind] = t and track_sig(t, list) or { off = true }
  table.insert(db, 1, c)
  while #db > 100 do table.remove(db) end
  write_json(series_path, db)
  return true
end
local function series_apply(path, tracks)
  if not cfg.series_tracks or not path then return end
  local c = series_choice(path)
  if not c then return end
  for _, kind in ipairs({ 'audio', 'sub' }) do
    local w = c[kind]
    if type(w) == 'table' then
      local id
      if w.off then
        id = 'no'
      else
        local list = {}
        for _, t in ipairs(tracks) do if t.type == kind then list[#list + 1] = t end end
        local t = series_match(list, w)
        id = t and t.id
      end
      if id then pick_track(kind, id) end
    end
  end
  series_done = path
end
-- Before mpv chooses this file's tracks, so nothing is heard or seen switching.
mp.add_hook('on_preloaded', 50, function()
  series_done = nil
  series_apply(mp.get_property('path'), mp.get_property_native('track-list') or {})
end)

---------------------------------------------------------------------------
-- Layout constants (CSS px, multiplied by st.s)
---------------------------------------------------------------------------
local BAR_H, TOP_H, PANEL_W, ROW_H = 80, 48, 320, 48
-- A phone held upright is too narrow for one row of controls: the bar gets a second row
function st.narrow_bar() return OPT.android and st.w < 600 * st.s end
function st.bar_h() return st.narrow_bar() and BAR_H + 44 or BAR_H end

-- A phone held upright has no room beside the video: the panel becomes a sheet under it,
-- full width, and the video with its controls keeps the top (st.vh tall).
function st.sheet_top()
  if not (OPT.android and st.panel and st.h > st.w) then return nil end
  return r(math.min(st.h * 0.5, st.w * 9 / 16 + st.bar_h() * st.s))
end
local function panel_w()
  if not st.panel or st.sheet_top() then return 0 end
  return r(math.min(PANEL_W * st.s, st.w * 0.5))
end
local function apply_margin()
  -- opening the panel brings the playing entry to the middle of the list
  if st.panel and not st.panel_was then st.follow = 'center' end
  st.panel_was = st.panel
  local top = st.sheet_top()
  st.vh, st.panel_y = top or st.h, top or 0
  local ratio = (st.panel and st.w > 0) and (panel_w() / st.w) or 0
  mp.set_property_number('video-margin-ratio-right', ratio)
  mp.set_property_number('video-margin-ratio-bottom', (top and st.h > 0) and (st.h - top) / st.h or 0)
  -- plain-text subtitles may sit in the black bars; with the panel open (beside the picture or
  -- under it) the margins include the panel, so they stay on the picture then
  if OPT.android then mp.set_property_bool('sub-use-margins', not st.panel) end
end

-- the keyboard is on one of the controls (access.lua)
function st.keys_on_bar()
  if not st.reader then return false end
  local n, layer = st.reader.thing()
  return n and layer == 'video' and not n.key:find('^pl%-') and not n.key:find('^cw%-') or false
end
local function controls_visible(now)
  if st.idle then return false end
  if st.drag or st.menu or st.cm or st.paused or st.info then return true end
  if st.keys_on_bar() then return true end
  if OPT.android then return now < (st.touch_until or 0) end -- touch: a tap shows them for a while
  if not st.inside then return false end
  if now - st.last_move < 1.5 then return true end
  local vw = st.w - panel_w()
  return st.mx < vw and (st.my > st.vh - st.bar_h() * st.s or st.my < TOP_H * st.s)
end

---------------------------------------------------------------------------
-- Pieces
---------------------------------------------------------------------------
local function ibtn(id, x, y, name, o)
  o = o or {}
  local s = st.s
  local size = 40 * s
  local hov = within(x, y, size, size)
  if o.primary then
    if hov then
      stroke(cut(x, y, size, size, 8 * s), T.accent, 10 * s, 0x90, '\\blur6')
    end
    fill(cut(x, y, size, size, 8 * s), (st.drag and st.drag.id == id) and T.accentStrong or T.accent)
    icon(name, x + 10 * s, y + 10 * s, 20 * s, T.onAccent)
  else
    if hov then fill(rect(x, y, size, size), 'FFFFFF', 0xEB) end
    icon(name, x + 10 * s, y + 10 * s, 20 * s, o.on and T.accent or (hov and T.ink or T.muted))
  end
  zone(id, x, y, size, size, o.data)
end

local function chip_w(label, key)
  local s = st.s
  local tw = text_w(label, 12 * s)
  -- the key box fits whatever key is assigned (and disappears if none is)
  local kw = (key and key ~= '') and math.max(14 * s, text_w(key, 10 * s, true) + 6 * s) or 0
  return 8 * s + 16 * s + 4 * s + tw + (kw > 0 and (6 * s + kw) or 0) + 8 * s, tw, kw
end

local function chip(id, right_x, cy, icon_name, label, key)
  local s = st.s
  local w, tw, kw = chip_w(label, key)
  local x, y, h = right_x - w, cy - 14 * s, 28 * s
  local hov = within(x, y, w, h) or st.menu == id
  fill(cut(x, y, w, h, 4 * s), hov and T.line or T.surface2)
  icon(icon_name, x + 8 * s, cy - 8 * s, 16 * s, T.muted)
  txt(x + 28 * s, cy, label, { size = 12, weight = 600, color = label == tr('Off||subtitles') and T.muted or T.ink })
  if kw > 0 then
    local kx = x + 28 * s + tw + 6 * s
    stroke(rect(kx, cy - 7 * s, kw, 14 * s), T.lineStrong, 1 * s)
    txt(kx + kw / 2, cy + 0.5 * s, key, { size = 10, mono = true, an = 5, color = T.muted })
  end
  zone(id, x, y, w, h)
  return w
end

local function draw_top(vw)
  local s = st.s
  fill(rect(0, 0, vw, TOP_H * s), T.scrim, SCRIM_A)
  zone('topbar', 0, 0, vw, TOP_H * s)
  -- the theme's signature closes the bar on the right
  local sig = vw >= 420 * s and 72 * s or 0
  if sig > 0 then kctx():motif(vw - 16 * s - sig, 20 * s, sig, 8 * s, T.lineStrong) end
  txt(16 * s, 24 * s, fit(st.title, vw - 32 * s - (sig > 0 and sig + 16 * s or 0), 18 * s), { size = 18, weight = 600 })
end

local function seek_time_at(sx, sw)
  return math.max(0, math.min(1, (st.mx - sx) / sw)) * st.dur
end

---------------------------------------------------------------------------
-- Scrub thumbnails (generated by the host's hidden decoder, shown with overlay-add)
---------------------------------------------------------------------------
local THUMB_ID = 7
local thumbs = { path = nil, map = {}, requested = nil, shown = nil }

-- Android: a video another app only lends as a handle ("fdclose://57"). Opening it a second time
-- would close it under the player, and the number says nothing about which video it is.
function st.handle(path) return path and path:match('^fd') ~= nil end
function st.web(path) return path and path:lower():match('^https?://') ~= nil end

local function thumb_step() return math.max(1, st.dur / 300) end

local function thumb_geometry()
  if not st.video or st.dur <= 0 then return nil end
  local w = r(192 * st.s / 2) * 2
  local h = r(w / st.video.aspect / 2) * 2
  if h > w then h = w; w = r(h * st.video.aspect / 2) * 2 end
  return { w = w, h = h }
end

local function thumb_reset()
  thumbs.map, thumbs.requested = {}, nil
  if thumbs.shown then mp.command_native({ 'overlay-remove', THUMB_ID }); thumbs.shown = nil end
end

-- after each render: show the right thumbnail (or none), ask the host for missing ones
local function thumb_sync()
  local want = st.thumb_want
  st.thumb_want = nil
  if not want or not st.path or st.handle(st.path) then
    if thumbs.shown then mp.command_native({ 'overlay-remove', THUMB_ID }); thumbs.shown = nil end
    return
  end
  -- another file, or another preview size (the window moved to a display with another scale)
  if thumbs.path ~= st.path or thumbs.w ~= want.w or thumbs.h ~= want.h then
    thumb_reset()
    thumbs.path, thumbs.w, thumbs.h = st.path, want.w, want.h
  end
  local step = thumb_step()
  local key = math.floor(want.t / step)
  local th = thumbs.map[key]
  if not (th and th.w == want.w and th.h == want.h) then
    if thumbs.requested ~= key then
      thumbs.requested = key
      mp.commandv('script-message-to', 'main', 'doga-thumb', st.path, tostring(key), string.format('%.4f', step), tostring(want.w), tostring(want.h))
    end
    -- nearest ready neighbour keeps the preview alive while the exact one decodes
    th = nil
    for d = 1, 3 do
      for _, k in ipairs({ key - d, key + d }) do
        local c = thumbs.map[k]
        if not th and c and c.w == want.w and c.h == want.h then th = c end
      end
    end
  end
  if not th then
    if thumbs.shown then mp.command_native({ 'overlay-remove', THUMB_ID }); thumbs.shown = nil end
    return
  end
  local sig = th.addr .. '@' .. want.x .. ',' .. want.y
  if thumbs.shown ~= sig then
    mp.command_native({ 'overlay-add', THUMB_ID, want.x, want.y, '&' .. th.addr, 0, 'bgra', th.w, th.h, th.w * 4 })
    thumbs.shown = sig
  end
end

mp.register_script_message('doga-thumb-ready', function(path, key, addr, w, h)
  if path ~= st.path then return end
  thumbs.path = path
  thumbs.map[tonumber(key)] = { addr = addr, w = tonumber(w), h = tonumber(h) }
  render()
end)

-- the host made room: that picture's memory is about to go
mp.register_script_message('doga-thumb-gone', function(path, key)
  if path ~= thumbs.path then return end
  key = tonumber(key)
  thumbs.map[key] = nil
  if thumbs.requested == key then thumbs.requested = nil end
end)

local function chapter_at(t)
  local name
  for _, c in ipairs(st.chapters) do if t >= c.time then name = c.title end end
  return name
end

local function draw_bar(vw)
  local s, h = st.s, st.vh
  local by = h - st.bar_h() * s
  fill(rect(0, by, vw, st.bar_h() * s), T.scrim, SCRIM_A)
  zone('bar', 0, by, vw, st.bar_h() * s)

  -- seek bar
  local sx, sw, sy = 16 * s, vw - 32 * s, by + 8 * s
  local dragging = st.drag and st.drag.id == 'seek'
  local active = dragging or (not st.settings and not st.cm and within(sx - 8 * s, sy, sw + 16 * s, 24 * s))
  local th = (active and 8 or 4) * s
  local ty = sy + 12 * s - th / 2
  fill(rect(sx, ty, sw, th), T.line)
  if st.dur > 0 then
    local played = (dragging and st.drag.t or st.pos) / st.dur
    local buf = math.min(1, math.max(played, (st.cache or 0) / st.dur))
    -- whole pixels: the bar is redrawn when it moves a pixel, not four times per pixel
    local pw = r(sw * played)
    fill(rect(sx, ty, r(sw * buf), th), T.lineStrong)
    fill(rect(sx, ty, pw, th), T.accent)
    local last -- marks closer than three pixels are one: a file may have thousands of chapters
    for _, c in ipairs(st.chapters) do
      local x = sx + sw * c.time / st.dur
      if c.time > 0 and c.time < st.dur and (not last or x - last >= 3 * s) then
        fill(rect(x - 1 * s, ty, 2 * s, th), T.surface0)
        last = x
      end
    end
    if active then
      kctx():thumb(sx + pw, ty + th / 2, 7 * s, T.accentBright)
      local hx = math.max(sx, math.min(sx + sw, st.mx))
      fill(rect(hx - 1 * s, ty - 2 * s, 2 * s, th + 4 * s), T.signal)
      local t = dragging and st.drag.t or seek_time_at(sx, sw)
      local label = fmt_time(t)
      local lw = text_w(label, 15 * s, true) + 16 * s
      local lx = math.max(sx, math.min(sx + sw - lw, hx - lw / 2))
      local ly = sy - 32 * s
      fill(cut(lx, ly, lw, 26 * s, 4 * s), T.scrim, 0x10)
      txt(lx + lw / 2, ly + 13 * s, label, { size = 15, mono = true, weight = 600, an = 5, color = T.accentBright })
      local top = ly
      -- scrub preview: framed thumbnail of the nearest keyframe
      local pv = thumb_geometry()
      if pv then
        local px = r(math.max(sx, math.min(sx + sw - pv.w, hx - pv.w / 2)))
        local py = r(ly - 6 * s - pv.h)
        local b = 2 * s
        fill(cut(px - b, py - b, pv.w + 2 * b, pv.h + 2 * b, 8 * s), T.accentBright)
        fill(rect(px, py, pv.w, pv.h), '000000')
        st.thumb_want = { t = t, x = px, y = py, w = pv.w, h = pv.h }
        top = py - b
      end
      local ch = chapter_at(t)
      if ch and ch ~= '' then
        local cw = math.min(320 * s, text_w(ch, 12 * s) + 16 * s)
        local cx = math.max(sx, math.min(sx + sw - cw, hx - cw / 2))
        fill(rect(cx, top - 26 * s, cw, 20 * s), T.scrim, 0x10)
        txt(cx + cw / 2, top - 16 * s, fit(ch, cw - 16 * s, 12 * s), { size = 12, weight = 500, an = 5 })
      end
    end
  end
  zone('seek', sx - 8 * s, sy, sw + 16 * s, 24 * s, { sx = sx, sw = sw })

  -- controls row. A narrow window sheds what it can do without, in this order: the key hints
  -- on the chips, the total time, the volume slider (the wheel still works), then the chips
  -- (B, V and the right-click menu still work).
  local ry = by + 32 * s
  local cy = ry + 20 * s
  local now_s = fmt_time(st.drag and st.drag.id == 'seek' and st.drag.t or st.pos)
  local dur_s = fmt_time(st.dur)
  local sub_l, aud_l = chip_label('sub'), chip_label('audio')
  local sub_k, aud_k = hotkey_label('sub'), hotkey_label('audio')
  if OPT.android then sub_k, aud_k = nil, nil end -- no keyboard on a phone
  if st.narrow_bar() then
    -- upright phone: play, skip, mute and the time on the first row; the track chips (left)
    -- and the panel buttons (right) on the second. Hardware keys do the volume.
    local x = 16 * s
    ibtn('play', x, ry, st.paused and 'play' or 'pause', { primary = true }); x = x + 44 * s
    ibtn('back', x, ry, 'back'); x = x + 40 * s
    ibtn('fwd', x, ry, 'fwd'); x = x + 44 * s
    ibtn('mute', x, ry, st.mute and 'mute' or 'vol'); x = x + 48 * s
    local with_dur = x + text_w(now_s .. ' / ' .. dur_s, 13 * s, true) + 16 * s <= vw
    txt(x, cy, now_s .. (with_dur and ('{\\1c&H' .. T.muted .. '&}\\h/\\h' .. dur_s) or ''), { size = 13, mono = true, weight = 500, raw = true })
    local ry2 = ry + 44 * s
    local rx = vw - 16 * s - 40 * s
    ibtn('playlist', rx, ry2, 'list', { on = st.panel })
    rx = rx - 40 * s; ibtn('info', rx, ry2, 'info', { on = st.info })
    local aw, sw2 = chip_w(aud_l), chip_w(sub_l)
    if 16 * s + aw + 8 * s + sw2 + 8 * s <= rx then
      chip('chip-audio', 16 * s + aw, ry2 + 20 * s, 'audio', aud_l)
      chip('chip-sub', 16 * s + aw + 8 * s + sw2, ry2 + 20 * s, 'subs', sub_l)
    end
    return
  end
  local show_dur, show_vol, show_chips = true, true, true
  local function need()
    local left = (16 + 44 + 40 + 44 + 44 + (show_vol and 88 or 0)) * s
      + text_w(show_dur and (now_s .. ' / ' .. dur_s) or now_s, 13 * s, true)
    local right = (16 + 120) * s
    if show_chips then right = right + 8 * s + chip_w(sub_l, sub_k) + 8 * s + chip_w(aud_l, aud_k) end
    return left + 16 * s + right
  end
  if need() > vw then sub_k, aud_k = nil, nil end
  if need() > vw then show_dur = false end
  if need() > vw then show_vol = false end
  if need() > vw then
    show_chips = false
    -- with the chips gone there may be room for the slider again
    show_vol = true
    if need() > vw then show_vol = false end
  end
  local x = 16 * s
  ibtn('play', x, ry, st.paused and 'play' or 'pause', { primary = true }); x = x + 44 * s
  ibtn('back', x, ry, 'back'); x = x + 40 * s
  ibtn('fwd', x, ry, 'fwd'); x = x + 44 * s
  ibtn('mute', x, ry, st.mute and 'mute' or 'vol'); x = x + 44 * s
  if show_vol then
    local vtw = 72 * s
    fill(rect(x, cy - 2 * s, vtw, 4 * s), T.line)
    fill(rect(x, cy - 2 * s, vtw * math.min(1, st.volume / 100), 4 * s), st.mute and T.muted or T.ink)
    if st.volume > 100 then fill(rect(x + vtw - 2 * s, cy - 5 * s, 2 * s, 10 * s), T.accent) end
    zone('vol', x - 4 * s, cy - 10 * s, vtw + 8 * s, 20 * s, { x = x, w = vtw })
    x = x + vtw + 16 * s
  end
  txt(x, cy, now_s .. (show_dur and ('{\\1c&H' .. T.muted .. '&}\\h/\\h' .. dur_s) or ''), { size = 13, mono = true, weight = 500, raw = true })

  local rx = vw - 16 * s
  if not OPT.android then rx = rx - 40 * s; ibtn('full', rx, ry, st.fs and 'exitfull' or 'full') end -- a phone is always fullscreen
  rx = rx - 40 * s; ibtn('playlist', rx, ry, 'list', { on = st.panel })
  rx = rx - 40 * s; ibtn('info', rx, ry, 'info', { on = st.info })
  if show_chips then
    rx = rx - 8 * s
    local w2 = chip('chip-sub', rx, cy, 'subs', sub_l, sub_k)
    rx = rx - w2 - 8 * s
    chip('chip-audio', rx, cy, 'audio', aud_l, aud_k)
  end
end

local function draw_menu(vw)
  local s = st.s
  local function head(name, id) return OPT.android and name or (name .. ' · ' .. hotkey_label(id)) end -- no keys on a phone
  local cols = { { kind = 'audio', label = head(tr('Audio'), 'audio'), items = tracks_of('audio') },
                 { kind = 'sub', label = head(tr('Subtitles'), 'sub'), items = tracks_of('sub') } }
  table.insert(cols[2].items, 1, { off = true, id = 'no', type = 'sub', selected = not selected('sub') })
  -- Android without file access: .ass, .vtt and the like beside the video can't be seen at all
  if OPT.android and st.files == false then cols[2].items[#cols[2].items + 1] = { files = true } end
  local colw, pad, gap = 248 * s, 16 * s, 24 * s
  if pad * 2 + colw * 2 + gap > vw - 16 * s then
    -- too narrow for both lists: only the one whose chip was tapped, as wide as there is room
    cols = { st.menu == 'chip-sub' and cols[2] or cols[1] }
    colw = math.min(360 * s, vw - 16 * s - pad * 2)
  end
  local names, tags = {}, {}
  local tag = K.upper(tr('Default||the file marks this track so'))
  local details = {}
  local function row_h(t)
    if t.files then
      names[t] = st.lines(tr('Subtitle files from other apps'), colw - 48 * s, 14 * s, 3)
      details[t] = st.lines(tr('.ass, .vtt and more · allow file access'), colw - 48 * s, 12 * s, 3)
      return (ROW_H + 18 * (#names[t] - 1) + 16 * (#details[t] - 1)) * s
    end
    if not names[t] then
      tags[t] = t.default and text_w(tag, 10 * s) + 16 * s or 0
      names[t] = st.lines(t.off and tr('Off||subtitles') or track_name(t), colw - 52 * s - tags[t], 14 * s, 64)
    end
    details[t] = not t.off and track_meta(t) ~= '' and st.lines(track_meta(t), colw - 48 * s, 12 * s, 3) or {}
    local base = #details[t] == 0 and 36 or ROW_H + 16 * (#details[t] - 1)
    return (base + 18 * (#names[t] - 1)) * s
  end
  local heights = {}
  for ci, c in ipairs(cols) do
    local hsum = 0
    for _, t in ipairs(c.items) do hsum = hsum + row_h(t) end
    heights[ci] = hsum
  end
  local ph = pad + 22 * s + math.max(heights[1], heights[2] or 0, 36 * s) + pad
  -- more tracks than fit: the right-click menu's list, which scrolls
  if ph > st.vh - 16 * s then
    local kind = st.menu
    st.menu = nil
    st.tracks_cm(kind)
    return
  end
  local pw = pad * 2 + colw * #cols + gap * (#cols - 1)
  local px = math.max(8 * s, vw - 16 * s - pw)
  local py = math.max(8 * s, st.vh - st.bar_h() * s - 8 * s - ph) -- too tall: it may cover the bar
  fill(rect(px, py, pw, ph), '000000', 0x66, '\\blur12')
  fill(cut(px, py, pw, ph, 8 * s), T.surface1)
  stroke(cut(px, py, pw, ph, 8 * s), T.lineStrong, 1 * s)
  kctx():trim(px, py, pw, ph, 8 * s)
  zone('menu', px, py, pw, ph)
  for ci, c in ipairs(cols) do
    local cx = px + pad + (ci - 1) * (colw + gap)
    if st.telling then st.ax.open(c.kind == 'audio' and tr('Audio') or tr('Subtitles'), #c.items == 0 and tr('None in this file||tracks') or nil) end
    txt(cx + 12 * s, py + pad + 7 * s, K.upper(c.label), { size = 11, weight = 600, color = T.muted, extra = '\\fsp1.5' })
    local y = py + pad + 22 * s
    if #c.items == 0 then
      txt(cx + 12 * s, y + 18 * s, tr('None in this file||tracks'), { size = 14, color = T.muted })
    end
    for _, t in ipairs(c.items) do
      local rh = row_h(t)
      if t.files then
        if within(cx, y, colw, rh) then fill(rect(cx, y, colw, rh), T.surface2) end
        fill(rect(cx + 12 * s, y, colw - 24 * s, 1 * s), T.line)
        for i, l in ipairs(names[t]) do txt(cx + 36 * s, y + 18 * i * s, l, { size = 14, color = T.accentBright }) end
        for i, l in ipairs(details[t]) do txt(cx + 36 * s, y + (1 + 18 * #names[t] + 16 * i) * s, l, { size = 12, weight = 500, color = T.muted }) end
        zone('files-access', cx, y, colw, rh)
        y = y + rh
      else
      local sel = t.selected
      if sel or within(cx, y, colw, rh) then fill(rect(cx, y, colw, rh), T.surface2) end
      local my = y + (rh == 36 * s and rh / 2 or 18 * s)
      if sel then fill(diamond(cx + 19 * s, my, 5.5 * s), T.accent)
      else stroke(diamond(cx + 19 * s, my, 5 * s), T.lineStrong, 1.5 * s) end
      local tagw, nm = tags[t], names[t][1]
      for i, line in ipairs(names[t]) do
        txt(cx + 36 * s, my + (i - 1) * 18 * s, line, { size = 14 })
      end
      if tagw > 0 then
        local tx = cx + 36 * s + text_w(nm, 14 * s) + 8 * s
        stroke(rect(tx, my - 7 * s, tagw - 8 * s, 14 * s), T.lineStrong, 1 * s)
        txt(tx + (tagw - 8 * s) / 2, my, tag, { size = 9, weight = 600, an = 5, color = T.muted })
      end
      for i, l in ipairs(details[t]) do
        txt(cx + 36 * s, y + (19 + 18 * (#names[t] - 1) + 16 * i) * s, l, { size = 12, weight = 500, color = T.muted })
      end
      zone('trk', cx, y, colw, rh, { kind = c.kind, id = t.id })
      y = y + rh
      end
    end
    if st.telling then st.ax.close() end
  end
end

local function draw_panel()
  local s = st.s
  local pw = panel_w()
  local x0, y0 = st.w - pw, st.panel_y
  if st.sheet_top() then pw, x0 = st.w, 0 end
  fill(rect(x0, y0, pw, st.h - y0), T.surface1)
  if y0 > 0 then fill(rect(0, y0, pw, 1 * s), T.lineStrong) else fill(rect(x0, 0, 1 * s, st.h), T.lineStrong) end
  zone('panel', x0, y0, pw, st.h - y0)
  -- head: the two tabs, the current one underlined
  local tab = st.tab or 'playlist'
  local tx = x0 + 16 * s
  local tabs = { { 'playlist', K.upper(tr('Playlist')) }, { 'continue', K.upper(tr('Continue watching')) } }
  local all = tabs[1][2] .. tabs[2][2]
  local k = math.min(1, (pw - 132 * s - 1.5 * K.len(all)) / text_w(all, 11 * s))
  for _, tb in ipairs(tabs) do
    local on = tab == tb[1]
    local tw = text_w(tb[2], 11 * k * s) + 1.5 * K.len(tb[2])
    local hov = within(tx - 8 * s, y0, tw + 16 * s, TOP_H * s)
    txt(tx, y0 + 24 * s, tb[2], { size = 11 * k, weight = 600, color = (on or hov) and T.ink or T.muted, extra = '\\fsp1.5' })
    if on then fill(rect(tx, y0 + TOP_H * s - 2 * s, tw, 2 * s), T.accent) end
    zone('pl-tab', tx - 8 * s, y0, tw + 16 * s, TOP_H * s, { tab = tb[1] })
    tx = tx + tw + 24 * s
  end
  if tx + 48 * s < st.w - 92 * s then kctx():motif(st.w - 92 * s - 48 * s, y0 + 20 * s, 48 * s, 8 * s, T.lineStrong) end
  ibtn('pl-open', st.w - 84 * s, y0 + 4 * s, 'open')
  ibtn('pl-close', st.w - 44 * s, y0 + 4 * s, 'close')
  fill(rect(x0, y0 + TOP_H * s, pw, 1 * s), T.line)
  -- foot
  local n = #st.playlist
  local line1, line2
  if tab == 'continue' then
    line1, line2 = CW.footer()
  elseif st.series and st.series.name and st.series.matched and st.series.matched > 1 and st.series.matched == n
    and (not st.path or st.series.entries and st.series.entries[st.path]) then -- (else it's the series of a list before this one)
    line1 = trn('Auto · {part} of {n} videos in this folder', st.series.total or st.series.matched, { part = st.series.matched })
    line2 = tr('Series: {name}', { name = st.series.name })
  else
    line1 = trn('{n} videos', n)
    line2 = n > 0 and tr('Drag to reorder') or OPT.android and tr('Open a file to start') or tr('Open a file, or drop one here')
  end
  local foot = { st.lines(line1, pw - 32 * s, 12 * s, 2), st.lines(line2, pw - 32 * s, 12 * s, 3) }
  local fy = st.h - (56 + 17 * (#foot[1] + #foot[2] - 2)) * s
  fill(rect(x0, fy, pw, 1 * s), T.line)
  for i, l in ipairs(foot[1]) do txt(x0 + 16 * s, fy + (1 + 17 * i) * s, l, { size = 12, color = T.muted }) end
  for i, l in ipairs(foot[2]) do txt(x0 + 16 * s, fy + (20 + 17 * (#foot[1] + i - 2)) * s + 17 * s, l, { size = 12, color = T.ink }) end
  if tab == 'continue' then CW.draw(x0, pw, y0 + TOP_H * s, fy); return end
  -- rows
  local ly, lh = y0 + TOP_H * s + 4 * s, fy - y0 - TOP_H * s - 8 * s
  local rh = ROW_H * s
  local max_scroll = math.max(0, n * rh - lh)
  -- Follow the playing entry: when it changes (or the panel has just opened) and it isn't in
  -- view with a row to spare on each side, put it in the middle. Scrolling by hand is left
  -- alone until the next change.
  if st.follow and not st.drag then
    local c = st.pl_cur
    if c then
      local top = (c - 1) * rh
      if st.follow == 'center' or top - rh < st.scroll or top + 2 * rh > st.scroll + lh then
        st.scroll = math.floor((top - (lh - rh) / 2) / rh + 0.5) * rh
      end
    end
    st.follow = nil
  end
  st.scroll = math.max(0, math.min(st.scroll, max_scroll))
  zone('pl-list', x0, ly, pw, lh)
  if st.telling then st.tell_rows('pl-row', st.playlist, rh, lh) end
  local clip = string.format('\\clip(%d,%d,%d,%d)', r(x0), r(ly), r(st.w), r(ly + lh))
  local drag = st.drag and st.drag.id == 'row' and st.drag.moved and st.drag
  -- only the rows in view (one spare each side; the test below is the exact one)
  local first = math.max(1, math.floor(st.scroll / rh))
  local last = math.min(n, math.ceil((st.scroll + lh) / rh) + 1)
  for i = first, last do
    local e = st.playlist[i]
    local y = ly + (i - 1) * rh - st.scroll
    if y + rh > ly and y < ly + lh then
      local title, token = entry_info(e)
      local cur = e.current or e.playing
      local hov
      if st.cm then hov = st.cm.row_id == e.id -- a menu is open: only its own entry is marked
      else hov = within(x0, math.max(y, ly), pw, rh) and not drag end
      if drag and drag.from == i then
        -- leave a gap where the dragged row was
        fill(rect(x0 + 1 * s, y, pw - 1 * s, rh), T.surface0, 0, clip)
      else
        if cur or hov then fill(rect(x0 + 1 * s, y, pw - 1 * s, rh), T.surface2, 0, clip) end
        local tok = token or tostring(i)
        txt(x0 + 16 * s, y + 18 * s, fit(tok, 44 * s, 13 * s, true), { size = 13, mono = true, weight = 600, color = cur and T.accent or T.muted, extra = clip })
        local rec = not cur and recent_for(e.filename) or nil
        local seen = rec and (rec.watched or rec.seen)
        txt(x0 + 64 * s, y + 18 * s, fit(title, pw - (seen and 108 or 80) * s, 14 * s), { size = 14, color = seen and T.muted or T.ink, extra = clip })
        local meta, part
        if cur then
          meta = K.upper(tr('Now||this video is playing')) .. ' · ' .. short_time(st.pos) .. (st.dur > 0 and (' / ' .. short_time(st.dur)) or '')
          part = st.dur > 0 and st.pos / st.dur or nil
        elseif seen then
          meta = tr('Watched')
        elseif rec and rec.pos and rec.pos > 5 then
          meta = tr('Stopped at {time}', { time = short_time(rec.pos) })
          part = rec.dur and rec.dur > 0 and rec.pos / rec.dur or nil
        else
          meta = ((e.filename or ''):match('%.(%w+)$') or ''):upper()
        end
        txt(x0 + 64 * s, y + 35 * s, meta, { size = 12, mono = true, weight = 500, color = cur and T.accent or T.muted, extra = clip })
        if seen then
          -- finished: a quiet tick at the row's right edge
          local k, tx, ty = 18 * s / 24, x0 + pw - 36 * s, y + 9 * s
          stroke(poly({ tx + 5 * k, ty + 12.5 * k, tx + 9.5 * k, ty + 17 * k, tx + 19 * k, ty + 7.5 * k, tx + 9.5 * k, ty + 17 * k }),
            T.muted, 1.75 * k, 0, clip)
        elseif part then
          -- started: how far it got, as a hairline under the row (accent for the one playing)
          local lx, lw = x0 + 64 * s, pw - 80 * s
          fill(rect(lx, y + rh - 2 * s, lw, 2 * s), T.line, 0, clip)
          fill(rect(lx, y + rh - 2 * s, r(lw * math.max(0, math.min(1, part))), 2 * s), cur and T.accent or T.muted, 0, clip)
        end
        zone('pl-row', x0, math.max(y, ly), pw, math.min(rh, ly + lh - math.max(y, ly)), { i = i })
      end
    end
  end
  if drag then
    -- accent line marks the drop slot; the lifted row follows the pointer above it
    local slot = drag.to or drag.from
    local dy = ly + (slot - 1) * rh - st.scroll
    fill(rect(x0 + 16 * s, dy - 1 * s, pw - 28 * s, 2 * s), T.accent)
    local e = st.playlist[drag.from]
    if e then
      local title, token = entry_info(e)
      local y = math.max(ly, math.min(ly + lh - rh, st.my - drag.grab))
      stroke(rect(x0 + 4 * s, y, pw - 8 * s, rh), T.accent, 8 * s, 0xA0, '\\blur6')
      fill(rect(x0 + 4 * s, y, pw - 8 * s, rh), T.surface2)
      stroke(rect(x0 + 4 * s, y, pw - 8 * s, rh), T.accent, 1 * s)
      txt(x0 + 16 * s, y + rh / 2, fit(token or tostring(drag.from), 44 * s, 13 * s, true), { size = 13, mono = true, weight = 600, color = T.accent })
      txt(x0 + 64 * s, y + rh / 2, fit(title, pw - 80 * s, 14 * s), { size = 14 })
    end
  end
end

-- Skip button: offered when a chapter that is an opening or ending (by its title) starts. A bar
-- along its bottom fills for SKIP_KINDS.show seconds, then the button leaves the picture; for
-- the rest of that chapter it only comes back together with the controls.
-- Files without chapters never show it.
local SKIP_KINDS = {
  show = 8,
  { label = phrase('Skip opening'), pats = { '^op$', '^op[%s%d%-_:]', '^opening', '^intro', '^avant', 'opening$', 'オープニング' } },
  { label = phrase('Skip ending'), pats = { '^ed$', '^ed[%s%d%-_:]', '^ending', '^outro', '^credits', 'ending$', 'エンディング' } },
}
local function skip_label(title)
  local t = (title or ''):lower():gsub('^%s+', '')
  for _, k in ipairs(SKIP_KINDS) do
    for _, p in ipairs(k.pats) do if t:find(p) then return tr(k.label) end end
  end
end

local function draw_skip(vw, vis, now)
  local c = cfg.skip_button and not st.idle and st.dur > 0 and st.chapter and st.chapter >= 0 and st.chapters[st.chapter + 1]
  local label = c and skip_label(c.title)
  st.skip_up = nil
  if not label then st.skip_key = nil; return end
  -- the countdown starts when the chapter does (again if it is entered again)
  local key = (st.path or '') .. '#' .. st.chapter
  if key ~= st.skip_key then
    st.skip_key, st.skip_t0 = key, now
    if not st.skip_timer then -- redraws while the bar fills, and once more to take the button away
      st.skip_timer = mp.add_periodic_timer(1 / 30, function()
        if not st.skip_key or mp.get_time() - st.skip_t0 > SKIP_KINDS.show + 0.1 then
          st.skip_timer:kill(); st.skip_timer = nil
        end
        render()
      end)
    end
  end
  local p = (now - st.skip_t0) / SKIP_KINDS.show
  if p >= 1 and not vis then return end
  local s = st.s
  local bw, bh = text_w(label, 14 * s) + 66 * s, 44 * s
  local x = vw - 24 * s - bw
  local y = vis and (st.vh - st.bar_h() * s - 16 * s - bh) or (st.vh - 32 * s - bh)
  st.skip_up = st.resumed_y(vis, now) and x < 32 * s + st.resumed_w() or nil
  if st.skip_up then y = y - bh - 8 * s end
  local hov = within(x, y, bw, bh)
  if hov then
    fill(cut(x, y, bw, bh, 8 * s), T.accent)
  else
    fill(cut(x, y, bw, bh, 8 * s), T.scrim, SCRIM_A)
  end
  if p < 1 then -- the button's own shape, cut down to a strip that grows from the left
    fill(cut(x, y, bw, bh, 8 * s), hov and T.onAccent or T.accent, nil,
      string.format('\\clip(%d,%d,%d,%d)', r(x), r(y + bh - 4 * s), r(x + bw * p), r(y + bh)))
  end
  if not hov then stroke(cut(x, y, bw, bh, 8 * s), T.accent, 1.5 * s) end
  txt(x + 20 * s, y + bh / 2, label, { size = 14, weight = 600, color = hov and T.onAccent or T.ink })
  icon('chev', x + bw - 36 * s, y + bh / 2 - 9 * s, 18 * s, hov and T.onAccent or T.accent)
  zone('skip', x, y, bw, bh, { i = st.chapter })
end

-- "Resumed at 12:34 · Start over" for a few seconds after a file picks up where it left off.
-- Its top edge (nil when it is not showing): subtitles are lifted above it (lift_subs).
function st.resumed_y(vis, now)
  local rs = st.resumed
  if not rs or now > rs.until_t or st.idle then return nil end
  local s = st.s
  return vis and (st.vh - st.bar_h() * s - 16 * s - 44 * s) or (st.vh - 32 * s - 44 * s)
end
-- how wide it is, and the size of its letters
function st.resumed_w()
  local s, key = st.s, OPT.android and '' or hotkey_label('start-over') -- no keyboard on a phone
  local words = tr('Resumed at {time}', { time = short_time(st.resumed.pos) }) .. tr('Start over')
  local rest = (key ~= '' and text_w(key, 12 * s) + 22 * s or 0) + 50 * s
  local z = st.small(words, st.w - 48 * s - rest, 14)
  return text_w(words, z * s) + rest, z
end
local function draw_resumed(vw, vis, now)
  local rs = st.resumed
  if not rs or now > rs.until_t or st.idle then return end
  local s = st.s
  local lead = tr('Resumed at {time}', { time = short_time(rs.pos) })
  local action = tr('Start over')
  local key = OPT.android and '' or hotkey_label('start-over') -- no keyboard on a phone
  local bw, z = st.resumed_w()
  local bh = 44 * s
  local x = 24 * s
  local y = st.resumed_y(vis, now)
  local hov = within(x, y, bw, bh)
  fill(cut(x, y, bw, bh, 8 * s), hov and T.surface2 or T.scrim, hov and 0 or SCRIM_A)
  stroke(cut(x, y, bw, bh, 8 * s), hov and T.accent or T.lineStrong, 1.5 * s)
  txt(x + 18 * s, y + bh / 2, lead, { size = z })
  local ax = x + 18 * s + text_w(lead, z * s) + 18 * s
  txt(ax, y + bh / 2, action, { size = z, weight = 600, color = T.accentBright })
  if key ~= '' then
    local kx = ax + text_w(action, z * s) + 10 * s
    local kw = text_w(key, 12 * s) + 12 * s
    stroke(rect(kx, y + bh / 2 - 10 * s, kw, 20 * s), T.lineStrong, 1 * s)
    txt(kx + kw / 2, y + bh / 2, key, { size = 11, weight = 600, an = 5, color = T.muted })
  end
  zone('start-over', x, y, bw, bh)
end

-- "Dōga didn't close properly last time", for a while after the next start. A click opens Problems.
function st.draw_ended(vis, now)
  if not st.ended_until or now > st.ended_until then return end
  local s = st.s
  local lead, action = tr('Dōga didn’t close properly last time'), tr('See Problems')
  local w1, w2 = text_w(lead, 14 * s), text_w(action, 14 * s)
  local lines = { lead }
  if w1 + w2 + 76 * s > st.w then -- a narrow window
    lines, action, w1 = K.lines(lead, st.w - 84 * s, 14 * s, 4), '', 0
    for _, l in ipairs(lines) do w1 = math.max(w1, text_w(l, 14 * s)) end
  end
  w2 = action == '' and 0 or w2 + 16 * s
  local bw, bh = w1 + w2 + 36 * s, (44 + 18 * (#lines - 1)) * s
  local x, y = 24 * s, (vis and (st.vh - st.bar_h() * s - 16 * s) or (st.vh - 32 * s)) - bh
  if st.idle or st.demo_idle then -- on the start screen under what may stand at the top left
    local u = math.min(st.w / 1280, st.h / 720)
    x, y = 42 * u, math.max(28 * u + 40 * s, 74 * u + (st.update and 44 * s or 0), (st.lib_bottom or 0) + 8 * s)
  elseif st.resumed_y(vis, now) then
    y = y - (st.skip_up and 104 or 52) * s
  end
  local hov = within(x, y, bw, bh)
  fill(cut(x, y, bw, bh, 8 * s), hov and T.surface2 or T.surface1)
  stroke(cut(x, y, bw, bh, 8 * s), hov and T.accent or T.lineStrong, 1.5 * s)
  for i, l in ipairs(lines) do txt(x + 18 * s, y + (4 + 18 * i) * s, l, { size = 14 }) end
  txt(x + 18 * s + w1 + 16 * s, y + bh / 2, action, { size = 14, weight = 600, color = T.accentBright })
  zone('ended', x, y, bw, bh)
end

-- A file that couldn't be played: say which one and why, in plain words (a phrase, and what goes into
-- it). Also the problem log's word.
local function friendly_error(err)
  local e = (err or ''):lower()
  if e:find('unrecognized') or e:find('format') then return phrase('This isn’t a format Dōga can read, or the file is damaged.'), 'format' end
  if e:find('loading failed') or e:find('open') then return phrase('The file couldn’t be opened. It may be missing, damaged or still downloading.'), 'open' end
  if e:find('no audio or video') or e:find('nothing to play') then return phrase('The file has no video or audio that can be played.'), 'format' end
  if e:find('denied') or e:find('permission') then
    return OPT.android and phrase('Android didn’t allow Dōga to read this file.') or phrase('Windows didn’t allow Dōga to read this file.'), 'open'
  end
  if (err or '') == '' then return phrase('Playback failed.') end
  return phrase('Playback failed ({why}).'), nil, { why = err }
end

st.lines = K.lines
local wrap = st.lines

local function draw_osd(now)
  if not st.osd or now > st.osd_until then return end
  local s, o = st.s, st.osd
  local x = 24 * s
  local y = (controls_visible(now) and TOP_H * s or 0) + 24 * s
  local parts = {}
  local w = 12 * s + 18 * s + 8 * s
  if o.lead then parts[#parts + 1] = { o.lead, T.ink, 600 } end
  if o.value then
    if o.lead then parts[#parts + 1] = { ' · ', T.muted, 400 } end
    parts[#parts + 1] = { o.value, T.ink, 400 }
  end
  if o.bar then parts[#parts + 1] = { '  ', T.ink, 400 } end
  if o.meta and o.meta ~= '' then parts[#parts + 1] = { ' · ' .. o.meta, T.muted, 400 } end
  for _, p in ipairs(parts) do w = w + text_w(p[1], 14 * s) end
  if o.bar then w = w + 96 * s + 8 * s + 40 * s end
  w = w + 12 * s
  -- Track titles come from the file. Keep the message inside the picture, even upright.
  if w > st.w - 2 * x then
    w = st.w - 2 * x
    local room = w - 56 * s
    local words = {}
    for _, p in ipairs(parts) do words[#words + 1] = p[1] end
    local lines = wrap(table.concat(words), room, 14 * s, 3)
    local h = (16 + 20 * #lines + (o.bar and 20 or 0)) * s
    fill(cut(x, y, w, h, 4 * s), T.scrim, SCRIM_A)
    icon(o.icon, x + 12 * s, y + 9 * s, 18 * s, o.off and T.muted or T.accent)
    -- every letter keeps the weight and colour of its part; wrapping only moves the spaces
    local look, k = {}, 0
    for _, p in ipairs(parts) do
      for ch in p[1]:gmatch('[%z\1-\127\194-\244][\128-\191]*') do if ch ~= ' ' then look[#look + 1] = p end end
    end
    for i, line in ipairs(lines) do
      local rich, now_p = {}, nil
      for ch in line:gmatch('[%z\1-\127\194-\244][\128-\191]*') do
        if ch ~= ' ' then
          k = k + 1
          local p = look[k] or now_p
          if p and p ~= now_p then
            rich[#rich + 1] = '{\\1c&H' .. p[2] .. '&\\b' .. p[3] .. '}'
            now_p = p
          end
        end
        rich[#rich + 1] = esc(ch)
      end
      txt(x + 38 * s, y + (18 + 20 * (i - 1)) * s, table.concat(rich), { size = 14, raw = true })
    end
    if o.bar then
      local by, bw = y + h - 18 * s, math.max(0, room - 44 * s)
      fill(rect(x + 38 * s, by - 2 * s, bw, 4 * s), T.line)
      fill(rect(x + 38 * s, by - 2 * s, bw * math.min(1, o.bar / 100), 4 * s), T.accent)
      txt(x + w - 12 * s, by, string.format('%d%%', o.bar), { size = 13, mono = true, weight = 500, an = 6 })
    end
    return
  end
  fill(cut(x, y, w, 36 * s, 4 * s), T.scrim, SCRIM_A)
  icon(o.icon, x + 12 * s, y + 9 * s, 18 * s, o.off and T.muted or T.accent)
  local tx = x + 38 * s
  local rich = {}
  for _, p in ipairs(parts) do
    rich[#rich + 1] = '{\\1c&H' .. p[2] .. '&\\b' .. p[3] .. '}' .. esc(p[1]):gsub(' ', '\\h')
    tx = tx + text_w(p[1], 14 * s)
  end
  txt(x + 38 * s, y + 18 * s, table.concat(rich), { size = 14, raw = true })
  if o.bar then
    fill(rect(tx, y + 16 * s, 96 * s, 4 * s), T.line)
    fill(rect(tx, y + 16 * s, 96 * s * math.min(1, o.bar / 100), 4 * s), T.accent)
    txt(tx + 96 * s + 40 * s, y + 18 * s, string.format('%d%%', o.bar), { size = 13, mono = true, weight = 500, an = 6 })
  end
end

local function signal_state()
  local vp = mp.get_property_native('video-params') or {}
  local tp = mp.get_property_native('video-target-params') or {}
  local hdr = vp.gamma == 'pq' or vp.gamma == 'hlg'
  local out_hdr = tp.gamma == 'pq' or tp.gamma == 'hlg'
  local state = hdr and (out_hdr and phrase('Passthrough||HDR colours') or phrase('Tone-mapped')) or phrase('Exact||colours, as in the file')
  local parts = {}
  if vp.w then parts[#parts + 1] = vp.w .. '×' .. vp.h end
  local codec = (mp.get_property('video-format') or ''):upper()
  local depth = (vp.pixelformat or ''):match('p(%d%d)') or (vp.pixelformat and vp.pixelformat:match('^nv12') and '8') or nil
  if codec ~= '' then parts[#parts + 1] = codec .. (depth and (' ' .. tr('{n}-bit', { n = depth })) or '') end
  if hdr then
    parts[#parts + 1] = (vp.gamma == 'pq' and 'HDR10 PQ' or 'HLG') .. (out_hdr and '' or ' → SDR')
    parts[#parts + 1] = out_hdr and (vp.primaries or ''):upper() or 'BT.2390'
  else
    if vp.colormatrix then parts[#parts + 1] = vp.colormatrix:upper() end
    if vp.colorlevels then parts[#parts + 1] = vp.colorlevels == 'limited' and tr('Limited||colour range') or vp.colorlevels == 'full' and tr('Full||colour range') or vp.colorlevels end
  end
  return state, table.concat(parts, ' · ')
end

local function draw_info(vw)
  local s = st.s
  local state, detail = signal_state()
  local x, y = 16 * s, TOP_H * s + 16 * s
  local conv = state == 'Tone-mapped'
  state = K.upper(tr(state))
  local sw = text_w(state, 11 * s) + 0.8 * K.len(state)
  local w = 12 * s + 16 * s + sw + 12 * s + text_w(detail, 12 * s) + 16 * s
  local under = w > vw - 32 * s and st.lines(detail, vw - 74 * s, 12 * s, 3) or nil -- too narrow for one line
  if under then w = vw - 32 * s end
  local bh = (28 + 18 * (under and #under or 0)) * s
  fill(cut(x, y, w, bh, 4 * s), T.surface1)
  stroke(cut(x, y, w, bh, 4 * s), T.line, 1 * s)
  fill(diamond(x + 14 * s, y + 14 * s, 4.5 * s), conv and T.danger or T.signal)
  txt(x + 26 * s, y + 14 * s, state, { size = 11, weight = 600, color = conv and T.danger or T.ink, extra = '\\fsp0.8' })
  for i, l in ipairs(under or { detail }) do
    txt(under and x + 26 * s or x + 26 * s + sw + 12 * s, y + (14 + (under and 18 * i or 0)) * s, l, { size = 12, weight = 500, color = T.muted })
  end
  local a = selected('audio')
  local lines = {
    tr('Audio') .. '  ' .. (a and (track_name(a) .. ' · ' .. track_meta(a)) or tr('none||audio')),
    tr('File') .. '  ' .. basename(st.path or ''),
  }
  for i, l in ipairs(lines) do
    local ly = y + bh + 10 * s + (i - 1) * 24 * s
    fill(rect(x, ly, math.min(vw - 32 * s, text_w(l, 12 * s) + 20 * s), 22 * s), T.scrim, SCRIM_A)
    txt(x + 10 * s, ly + 11 * s, fit(l, vw - 52 * s, 12 * s), { size = 12, weight = 500 })
  end
end

---------------------------------------------------------------------------
-- Startup animation. Never blocks anything: the start screen assembles itself
-- (skippable by any click or a dropped file); a launch with a file gets only a
-- neon frame trace over the already-playing video.
---------------------------------------------------------------------------
local intro = { idle_t0 = nil, frame_t0 = nil, timer = nil, until_t = 0 }

local function animate(seconds)
  intro.until_t = math.max(intro.until_t, mp.get_time() + seconds)
  if intro.timer then return end
  intro.timer = mp.add_periodic_timer(1 / 60, function()
    render()
    if mp.get_time() > intro.until_t then intro.timer:kill(); intro.timer = nil end
  end)
end

local function skip_intro()
  if intro.idle_t0 and mp.get_time() - intro.idle_t0 < K.INTRO_LEN then intro.idle_t0 = mp.get_time() - 10 end
end

local function draw_idle(vw)
  local s, h = st.s, st.h
  fill(rect(0, 0, vw, h), T.surface0)
  zone('idle', 0, 0, vw, h)
  -- launched with a file: stay a quiet frame until it arrives (no start-screen flash)
  if OPT.hasfile and not st.error and mp.get_time() - SCRIPT_T0 < 2 and not st.demo_idle then
    -- it may never come (the phone couldn't open it): nothing else draws the start screen then
    intro.late = intro.late or mp.add_timeout(SCRIPT_T0 + 2.05 - mp.get_time(), function() render() end)
    return
  end
  if not intro.idle_t0 then intro.idle_t0 = mp.get_time(); animate(K.INTRO_LEN + 0.1) end
  local t = mp.get_time() - intro.idle_t0
  local ctx = K.new({ out = out, s = s, T = T, theme = TH, ui = OPT.ui, mono = OPT.mono })

  -- Everything here is laid out on a 1280×720 design canvas scaled to the window (u = px
  -- per design px), so a small window, a maximized one and fullscreen 4K look the same.
  local u = math.min(vw / 1280, h / 720)

  local bw = 620 * u
  local bh = bw * 0.6
  ctx:intro_blocks(t, { x = vw - bw, y = 0, w = bw, h = bh })
  ctx:intro_hud(t, vw, h, u, 'DŌGA  //  動画 PLAYER', 'v' .. OPT.version .. '  ·  GPU-NEXT  ·  ' .. (OPT.android and 'OPENGL ES' or 'D3D11'))

  local gx = 76 * u
  local name_y = h - 210 * u
  ctx:intro_name(t, 'Dōga', gx, name_y, 128 * u / s, 0.35)
  ctx:intro_rule(t, gx + 4 * u, name_y + 30 * u, 460 * u, u, 0.75)
  local a1 = 255 - K.span(t, 0.85, 1.15) * 255
  local isz = math.max(13, 16 * u / s)
  local l1, l2 = name_y + 74 * u, name_y + 104 * u
  if isz * s > 22 * u then
    -- the canvas is too small for readable text (a phone): the text keeps its size, so the
    -- lines are spaced by it instead
    l1 = name_y + 30 * u + 10 * s + isz * s
    l2 = l1 + isz * s * 1.5
  end
  local says = tr('Plays the file exactly as it was made.')
  -- the recent files have the right half to themselves
  local room = (vw >= 860 * s and cfg.recents and (st.cont or #recent > 0) and vw / 2 or vw) - gx - 4 * u - 12 * s
  txt(gx + 4 * u, l1, says, { size = isz * math.min(1, room / text_w(says, isz * s)), color = T.ink, an = 1, alpha = a1 })
  local instr = OPT.android and tr('Tap here to open a video.')
    or tr('Drop a file anywhere, or press  {key}  to open one.', { key = hotkey_label('open') })
  txt(gx + 4 * u, l2, instr, { size = isz * math.min(1, room / text_w(instr, isz * s)), color = T.muted, an = 1, alpha = a1 })
  zone('idle-open', gx, l2 - isz * s - 6 * s, text_w(instr, isz * s), isz * s + 12 * s)
  local by = h - 64 * u

  -- a newer Dōga is out: one quiet chip, top-left
  if st.update then
    local label = st.update.state == 'downloading' and tr('Downloading {version}… {n}%', { version = st.update.version, n = st.update.pct or 0 })
      or tr('Update to {version}', { version = st.update.version })
    local uw, uh = text_w(label, 13 * s) + 52 * s, 36 * s
    local ux, uy = 42 * u, 28 * u + 46 * u -- under the top-left HUD label
    local hov = within(ux, uy, uw, uh) and st.update.state ~= 'downloading'
    local ua = 255 - K.span(t, 1.0, 1.3) * 255
    fill(cut(ux, uy, uw, uh, 6 * s), hov and T.accent or T.surface1, ua)
    stroke(cut(ux, uy, uw, uh, 6 * s), T.accent, 1.5 * s, ua)
    txt(ux + 16 * s, uy + uh / 2, label, { size = 13, weight = 600, color = hov and T.onAccent or T.ink, alpha = ua })
    ctx:icon('chev', ux + uw - 30 * s, uy + uh / 2 - 8 * s, 16 * s, hov and T.onAccent or T.accent, ua)
    zone('update', ux, uy, uw, uh)
  end

  -- Library and Directories: along the top beside the cover, or under it where the window is too
  -- narrow for that (a phone held upright)
  local lib_bottom = 0
  do
    local dh = 32 * s
    local dx, dy = vw - 588 * u, 28 * u
    if dx < 180 * u + 250 * s then
      dx, dy = vw - 28 * u, bh + 30 * u
      lib_bottom = dy + dh
    end
    local da = 255 - K.span(t, 0.95, 1.3) * 255
    for _, b in ipairs({ { 'directories', tr('Directories'), 'open' }, { 'library', tr('Library'), 'play' } }) do
      local dw = text_w(b[2], 13 * s) + 52 * s
      dx = dx - dw
      local hov = within(dx, dy, dw, dh)
      fill(cut(dx, dy, dw, dh, 6 * s), hov and T.surface2 or T.surface1, da)
      stroke(cut(dx, dy, dw, dh, 6 * s), hov and T.accent or T.lineStrong, 1.5 * s, da)
      ctx:icon(b[3], dx + 12 * s, dy + dh / 2 - 9 * s, 18 * s, T.accent, da)
      txt(dx + 37 * s, dy + dh / 2, b[2], { size = 13, weight = 600, alpha = da })
      zone('lib-open', dx - 4 * s, dy - 4 * s, dw + 8 * s, dh + 8 * s, { tab = b[1] })
      dx = dx - 8 * s
    end
    -- the last file couldn't be played: beside the cover, or upright under these buttons over the full width
    st.lib_bottom = lib_bottom -- the notice about the last time goes under both
    if st.error and lib_bottom > 0 and h > vw then
      lib_bottom = st.draw_error_card(28 * u, lib_bottom + 8 * s, vw - 56 * u)
      st.lib_bottom = lib_bottom
    elseif st.error then
      local ey = 74 * u + (st.update and 44 * s or 0) -- under the top-left label and the chip
      if lib_bottom == 0 then ey = math.max(ey, 28 * u + 40 * s) end -- and the buttons
      st.lib_bottom = math.max(lib_bottom, st.draw_error_card(42 * u, ey, vw * 0.5))
    end
  end

  -- Continue (one row: the file you stopped in, or the next episode of the series you
  -- finished one of) above Recent. The Continue row is never repeated under Recent.
  local cont = cfg.recents and st.cont or nil
  if cfg.recents and (cont or #recent > 0) then
    -- scales with the window like the rest, but never smaller than normal UI text
    local k = math.max(s, u)
    local f = k / s -- font multiplier (txt sizes are css px × s)
    local rh = ROW_H * k
    local gap = 34 * k -- between the Continue row and Recent's first row (holds the header)
    local split = vw >= 860 * s
    local rx = split and (vw / 2) or gx
    local rows = {}
    for _, rr in ipairs(recent) do
      if rr.hide or #rows >= (cont and 4 or 5) then break end -- cleared entries: see clear_recent
      if not (cont and rr.path == cont.path) then rows[#rows + 1] = rr end
    end
    local n = #rows
    local bottom = split and by or (by - 150 * k)
    local limit = math.max(bh + 40 * u + 20 * k, lib_bottom + 22 * k)
    local function top_of() return bottom - n * rh - (cont and (rh + (n > 0 and gap or 0)) or 0) end
    while n > 0 and top_of() < limit do n = n - 1 end
    if cont and top_of() < limit then cont = nil end
    if cont or n > 0 then
      local a2 = 255 - K.span(t, 0.95, 1.3) * 255
      local y = top_of() + (1 - K.out_cubic(K.span(t, 0.95, 1.3))) * 8 * k
      local rw = vw - rx - 32 * k
      local clear_done, clear = false, K.upper(tr('Clear||a list, to empty it'))
      local function head(label)
        txt(rx + 12 * k, y - 14 * k, label, { size = 11 * f, weight = 600, color = T.muted, extra = '\\fsp1.5', alpha = a2 })
        if clear_done then return end
        clear_done = true -- once, beside the first header; it goes away with the list
        local cw, chh = text_w(clear, 11 * k) + 1.5 * K.len(clear) + 24 * k, 24 * k
        local cx, cy = rx + rw - cw, y - 14 * k - chh / 2
        txt(rx + rw - 12 * k, y - 14 * k, clear, { size = 11 * f, weight = 600, an = 6,
          color = within(cx, cy, cw, chh) and T.ink or T.muted, extra = '\\fsp1.5', alpha = a2 })
        zone('recent-clear', cx, cy, cw, chh)
      end
      local function line(icon_name, color, title, meta, path)
        if within(rx, y, rw, rh) then fill(rect(rx, y, rw, rh), T.surface2) end
        ctx:icon(icon_name, rx + 12 * k, y + 8 * k, 18 * k, color, a2)
        txt(rx + 40 * k, y + 17 * k, fit(title, rw - 52 * k, 14 * k), { size = 14 * f, alpha = a2 })
        txt(rx + 40 * k, y + 35 * k, fit(meta, rw - 52 * k, 12 * k), { size = 12 * f, weight = 500, color = T.muted, alpha = a2 })
        zone('recent', rx, y, rw, rh, { path = path })
        y = y + rh
      end
      local function stopped(e)
        local with = { time = short_time(e.pos), length = short_time(e.dur) }
        return e.dur and e.dur > 0 and tr('Stopped at {time} of {length}', with) or tr('Stopped at {time}', with)
      end
      if cont then
        head(K.upper(tr('Continue||watching')))
        local meta = (cont.pos or 0) > 5 and stopped(cont) or cont.series and tr('Next in {series}', { series = cont.series }) or tr('Next episode')
        line('play', T.accent, clean_title(cont.path), meta, cont.path)
        if n > 0 then y = y + gap end
      end
      if n > 0 then
        head(K.upper(tr('Recent||files')))
        for i = 1, n do
          local rr = rows[i]
          line('open', T.muted, basename(rr.path), st.done(rr) and tr('Watched') or stopped(rr), rr.path)
        end
      end
    end
  end
  ctx:intro_scan(t, vw, h)
end

---------------------------------------------------------------------------
-- Context menu (right click): one level of submenus, opened by hover.
---------------------------------------------------------------------------
local CM_W, CM_SUB_W, CM_ROW, CM_HEAD, CM_SEP, CM_PAD = 248, 300, 32, 26, 9, 6

local function radio(label, on, fn, meta) return { label = label, radio = true, on = on, fn = fn, meta = meta } end

-- The size of the letters where a short text has only `room`: smaller, down to 6 tenths, before it's cut.
function st.small(s, room, size, mono, spaced)
  local k = (room - (spaced or 0) * K.len(s)) / math.max(1, text_w(s, size * st.s, mono))
  return size * math.max(0.6, math.min(1, k * 0.998))
end

-- "For every file": a preferred language for audio / subtitles, stored in settings and
-- applied through mpv's alang / slang, so new files pick it automatically.
local function pref_items(kind)
  local key, prop = kind == 'audio' and 'alang' or 'slang', kind == 'audio' and 'alang' or 'slang'
  local cur = selected(kind)
  local cur_lang = cur and cur.lang and cur.lang ~= '' and cur.lang:lower() or nil
  local pref = st[key]
  local function set(v)
    st[key] = v
    mp.set_property(prop, v or '')
    save_settings()
    osd(kind == 'audio' and 'audio' or 'subs', kind == 'audio' and tr('Audio') or tr('Subtitles'),
      v and tr('prefer {language} in every file', { language = lang_name(v) }) or tr('use each file’s default'))
  end
  local it = { { sep = true }, { header = K.upper(tr('For every file')) } }
  it[#it + 1] = radio(tr('Each file’s default'), pref == nil, function() set(nil) end)
  it[#it].keep = true
  if pref then
    it[#it + 1] = radio(tr('Prefer {language}', { language = lang_name(pref) }), true, function() end)
    it[#it].keep = true
  end
  if cur_lang and cur_lang ~= pref then
    it[#it + 1] = radio(tr('Prefer {language}', { language = lang_name(cur_lang) }), false, function() set(cur_lang) end)
    it[#it].keep = true
  end
  return it
end

-- Every line selects the same track, even when a single name fills the screen.
function st.track_rows(items, item)
  local tail = item.vol and 102 or item.meta and math.min(94, text_w(item.meta, 12)) + 12 or 0
  if item.meta then item.meta = fit(item.meta, 94, 12) end
  local lines = st.lines(item.label, CM_W - 54 - tail, 14, 64)
  item.label = lines[1]
  items[#items + 1] = item
  for j = 2, #lines do
    items[#items + 1] = { label = lines[j], fn = item.fn, keep = item.keep, step = item.step,
                          continuation = true, on = item.on }
  end
end

local function cm_audio()
  local it = {}
  local list = tracks_of('audio')
  if #list == 0 then it[1] = { header = K.upper(tr('No audio tracks')) } end
  if st.mix and #list > 1 then
    -- every track plays; each row is that track's own volume (click the name to silence it)
    it[1] = { header = K.upper(tr('Playing together||these audio tracks')) }
    for _, t in ipairs(list) do
      local v = st.mix_vol(t.id)
      st.track_rows(it, { label = track_name(t), vol = v, check = v > 0, keep = true,
        fn = function() st.mix_step(t.id) end, step = function(d) st.mix_step(t.id, d) end })
    end
    it[#it + 1] = { sep = true }
    it[#it + 1] = { label = tr('Play all tracks together'), check = true, fn = function() st.mix_off() end }
  else
    for _, t in ipairs(list) do
      st.track_rows(it, radio(track_name(t), t.selected, function() pick_track('audio', t.id); show_track_osd('audio', t) end, track_meta(t)))
    end
    if #list > 1 then
      it[#it + 1] = { sep = true }
      it[#it + 1] = { label = tr('Play all tracks together'), check = false, keep = true, fn = function() st.mix_on() end }
    end
  end
  local d = cfg.audio_delay or 0
  it[#it + 1] = { sep = true }
  it[#it + 1] = { header = K.upper(tr('Delay')) .. '  ' .. delay_text(d) }
  it[#it + 1] = { label = tr('Earlier by 50 ms'), key = hotkey_label('audio-minus'), keep = true, fn = function() nudge_audio(-0.05) end }
  it[#it + 1] = { label = tr('Later by 50 ms'), key = hotkey_label('audio-plus'), keep = true, fn = function() nudge_audio(0.05) end }
  it[#it + 1] = { label = tr('Reset delay'), keep = true, disabled = math.abs(d) < 0.001, fn = function() nudge_audio(0) end }
  for _, p in ipairs(pref_items('audio')) do it[#it + 1] = p end
  return it
end

local function cm_subs()
  local it = { radio(tr('Off||subtitles'), not selected('sub'), function() pick_track('sub', 'no'); show_track_osd('sub', nil) end) }
  for _, t in ipairs(tracks_of('sub')) do
    st.track_rows(it, radio(track_name(t), t.selected, function() pick_track('sub', t.id); show_track_osd('sub', t) end, track_meta(t)))
  end
  local d = mp.get_property_number('sub-delay') or 0
  it[#it + 1] = { sep = true }
  it[#it + 1] = { header = K.upper(tr('Delay')) .. '  ' .. st.seconds(d) }
  it[#it + 1] = { label = tr('Earlier by 50 ms'), key = hotkey_label('sub-minus'), keep = true, fn = function() mp.commandv('add', 'sub-delay', -0.05) end }
  it[#it + 1] = { label = tr('Later by 50 ms'), key = hotkey_label('sub-plus'), keep = true, fn = function() mp.commandv('add', 'sub-delay', 0.05) end }
  it[#it + 1] = { label = tr('Reset delay'), keep = true, disabled = math.abs(d) < 0.001, fn = function() mp.set_property_number('sub-delay', 0) end }
  for _, p in ipairs(pref_items('sub')) do it[#it + 1] = p end
  return it
end

local ASPECTS = { { phrase('Auto||aspect ratio'), 'no', -1 }, { '16:9', '16:9', 16 / 9 }, { '4:3', '4:3', 4 / 3 }, { '21:9', '2.333', 2.333 }, { '2.39:1', '2.39', 2.39 } }
local function cm_video()
  local it = {}
  local vt = tracks_of('video')
  if #vt > 1 then
    it[#it + 1] = { header = K.upper(tr('Track||of the video')) }
    for _, t in ipairs(vt) do
      st.track_rows(it, radio(track_name(t), t.selected, function() mp.set_property_number('vid', t.id) end, track_meta(t)))
    end
  end
  it[#it + 1] = { header = K.upper(tr('Aspect ratio')) }
  local cur = mp.get_property_number('video-aspect-override') or -1
  for _, a in ipairs(ASPECTS) do
    local on = (a[3] < 0 and cur <= 0) or (a[3] > 0 and math.abs(cur - a[3]) < 0.01)
    it[#it + 1] = radio(tr(a[1]), on, function() mp.set_property('video-aspect-override', a[2]) end, a[3] < 0 and tr('from the file||aspect ratio') or nil)
    it[#it].keep = true
  end
  it[#it + 1] = { header = K.upper(tr('Rotate||the picture')) }
  local rot = mp.get_property_number('video-rotate') or 0
  for _, d in ipairs({ 0, 90, 180, 270 }) do
    it[#it + 1] = radio(d .. '°', rot == d, function() mp.set_property_number('video-rotate', d) end)
    it[#it].keep = true
  end
  it[#it + 1] = { sep = true }
  local di = mp.get_property('deinterlace') == 'yes'
  it[#it + 1] = { label = tr('Deinterlace'), check = di, keep = true, meta = tr('only for interlaced sources'),
    fn = function() mp.set_property('deinterlace', di and 'no' or 'yes') end }
  it[#it + 1] = { label = tr('Screenshot'), key = hotkey_label('shot'), fn = function() mp.commandv('script-binding', 'doga/screenshot') end }
  it[#it + 1] = { label = tr('Copy frame'), key = hotkey_label('copy'), fn = function() mp.commandv('script-binding', 'doga/copy-frame') end }
  return it
end

local function cm_speed()
  local it = {}
  local sp = mp.get_property_number('speed') or 1
  for _, v in ipairs({ 0.5, 0.75, 1, 1.25, 1.5, 2 }) do
    it[#it + 1] = radio(K.words.num(string.format('%g×', v)), math.abs(sp - v) < 0.001, function()
      mp.set_property_number('speed', v)
      osd('play', tr('Speed'), K.words.num(string.format('%g×', v)))
    end, v == 1 and tr('normal||speed') or nil)
    it[#it].keep = true
  end
  return it
end

local function cm_theme()
  local it = {}
  for i, t in ipairs(THEMES) do
    it[#it + 1] = radio(t.name, i == theme_i, function() set_theme(i); save_settings(); osd('info', tr('Theme'), t.name) end, t.kanji)
    it[#it].keep = true
  end
  return it
end

local function set_ontop(v)
  cfg.ontop = v and true or false
  mp.set_property_bool('ontop', cfg.ontop)
  save_settings()
  osd('info', tr('Always on top'), cfg.ontop and tr('on||is switched on') or tr('off||is switched off'), nil, { off = not cfg.ontop })
end

local function start_update()
  if not st.update or st.update.state == 'downloading' then return end
  if OPT.portable then
    -- a portable folder is replaced by hand: show where the new zip is
    mp.commandv('script-message-to', 'main', 'doga-open-url', 'https://github.com/invictus-1/Doga/releases/latest')
    osd('info', tr('Update||a newer Dōga'), st.update.version, tr('opening the download page'))
    return
  end
  st.update.state, st.update.pct = 'downloading', 0
  mp.commandv('script-message-to', 'main', 'doga-update-install')
  osd('info', tr('Update||a newer Dōga'), tr('downloading {version}', { version = st.update.version }))
end

local function cm_main()
  local nofile = st.idle
  local sp = mp.get_property_number('speed') or 1
  local top = {}
  if st.update then
    if st.update.state == 'downloading' then
      top = { { label = tr('Downloading update… {n}%', { n = st.update.pct or 0 }), disabled = true }, { sep = true } }
    else
      top = { { label = tr('Update to {version}', { version = st.update.version }), value = tr('new||update'), fn = start_update }, { sep = true } }
    end
  end
  local items = {
    { label = tr('Open file…'), key = hotkey_label('open'), fn = function() mp.commandv('script-message-to', 'main', 'doga-open') end },
    { label = tr('Library…'), fn = function() st.L.open('library') end },
    { label = tr('Directories…'), fn = function() st.L.open('directories') end },
    { sep = true },
    { label = tr('Audio'), sub = cm_audio, value = not nofile and chip_label('audio') or nil, disabled = nofile },
    { label = tr('Subtitles'), sub = cm_subs, value = not nofile and chip_label('sub') or nil, disabled = nofile },
    { label = tr('Video'), sub = cm_video, disabled = nofile },
    { label = tr('Speed'), sub = cm_speed, value = math.abs(sp - 1) > 0.001 and K.words.num(string.format('%g×', sp)) or nil, disabled = nofile },
    { label = tr('Theme'), sub = cm_theme, value = THEMES[theme_i].name },
    { sep = true },
    { label = tr('Playlist'), key = hotkey_label('playlist'), check = st.panel, fn = function() st.show_panel(not st.panel) end },
    { label = tr('Info'), key = hotkey_label('info'), check = st.info, disabled = nofile, fn = function() st.show_info(not st.info) end },
    { label = tr('Fullscreen'), key = hotkey_label('full'), check = st.fs, desktop = true, fn = function() mp.commandv('cycle', 'fullscreen') end },
    { label = tr('Always on top'), key = hotkey_label('ontop'), check = cfg.ontop, desktop = true, fn = function() set_ontop(not cfg.ontop) end },
    { sep = true },
    { label = tr('Settings…'), key = hotkey_label('settings'), fn = function() open_settings() end },
  }
  for i = #top, 1, -1 do table.insert(items, 1, top[i]) end
  if OPT.android then -- a phone is always fullscreen and has no windows to stay above
    for i = #items, 1, -1 do if items[i].desktop then table.remove(items, i) end end
  end
  return items
end

function st.tracks_cm(kind)
  local build = kind == 'chip-sub' and cm_subs or cm_audio
  st.cm = { x = st.mx, y = st.my, items = build(), build = build }
end

local function cm_height(items)
  local h = CM_PAD * 2
  for _, it in ipairs(items) do h = h + (it.sep and CM_SEP or it.header and CM_HEAD or CM_ROW) end
  return h * st.s
end

-- How wide a menu is: w (css px), or as much more as its longest line needs in this language.
function st.cm_width(items, w)
  local s = st.s
  if items.w_s ~= s then
    local need = 0
    for _, it in ipairs(items) do
      if it.header then need = math.max(need, text_w(it.header, 10) + 1.5 * K.len(it.header) / s + 28)
      elseif it.label then
        local tail = not OPT.android and it.key or it.value or it.meta
        tail = it.vol and 102 or tail and tail ~= '' and text_w(tail, 12) + 12 or 0
        need = math.max(need, 46 + text_w(it.label, 14) + tail + (it.sub and 22 or 0))
      end
    end
    items.w, items.w_s = need, s
  end
  return math.min(math.max(w, math.min(math.ceil(items.w), 560)) * s, st.w - 8 * s)
end

local function cm_place(x, y, w, h)
  local m = 4 * st.s
  x = math.max(m, math.min(x, st.w - w - m))
  y = math.max(m, math.min(y, st.h - h - m))
  return x, y
end

-- The rows of a menu that show: all of them, or as many as fit a window lower than the menu,
-- from box.first on (the wheel or a swipe moves it). Returns first, last, height, space above.
function st.cm_window(box, items)
  local s = st.s
  local h, room = cm_height(items), st.h - 8 * s
  box.long = h > room
  if not box.long then box.first = 1; return 1, #items, h, CM_PAD * s end
  local pad = 16 * s
  local function high(i) local it = items[i]; return (it.sep and CM_SEP or it.header and CM_HEAD or CM_ROW) * s end
  local max, sum = #items, 0 -- the furthest start that still fills the panel
  while max > 1 and sum + high(max) + high(max - 1) <= room - 2 * pad do sum = sum + high(max); max = max - 1 end
  box.first = math.max(1, math.min(box.first or 1, max))
  local last = box.first
  sum = high(last)
  while last < #items and sum + high(last + 1) <= room - 2 * pad do last = last + 1; sum = sum + high(last) end
  return box.first, last, room, pad
end
-- the wheel (rows) or a swipe (px) with a menu open; false if the menu leaves it to what is below
function st.cm_scroll(rows, px)
  local cm = st.cm
  if not cm then return false end
  local b = cm.sub and st.cm_rects and st.cm_rects[2]
  local over = b and st.mx >= b[1] and st.mx < b[1] + b[3] and st.my >= b[2] and st.my < b[2] + b[4]
  local box = cm.sub and cm.sub.long and (over or not cm.long) and cm.sub or cm
  if px then
    box.acc = (box.acc or 0) + px / (CM_ROW * st.s)
    rows = box.acc < 0 and math.ceil(box.acc) or math.floor(box.acc)
    box.acc = box.acc - rows
  end
  if box.long then
    if rows ~= 0 and box == cm then cm.sub = nil end
    box.first = (box.first or 1) + rows
  end
  return box.long or st.L.on
end

-- draws one panel; returns the row geometry so hover can open submenus
local function cm_panel(items, x, y, w, level)
  local s = st.s
  local first, last, h, pad = st.cm_window(level == 1 and st.cm or st.cm.sub, items)
  fill(rect(x, y + 6 * s, w, h), '000000', 0x70, '\\blur14')
  fill(cut(x, y, w, h, 8 * s), T.surface1)
  stroke(cut(x, y, w, h, 8 * s), T.lineStrong, 1 * s)
  zone('cm', x, y, w, h)
  local rows = {}
  local ry = y + pad
  for _, e in ipairs({ { first > 1, y + 9 * s, -1 }, { last < #items, y + h - 9 * s, 1 } }) do -- more that way
    local mx, d = x + w / 2, 2.5 * s * e[3]
    if e[1] then stroke(poly({ mx - 6 * s, e[2] - d, mx, e[2] + d, mx + 6 * s, e[2] - d, mx, e[2] + d }), T.accent, 1.5 * s) end
  end
  for i = first, last do
    local it = items[i]
    local rh = (it.sep and CM_SEP or it.header and CM_HEAD or CM_ROW) * s
    if it.sep then
      fill(rect(x + 10 * s, ry + rh / 2, w - 20 * s, 1 * s), T.line)
    elseif it.header then
      txt(x + 14 * s, ry + rh / 2 + 2 * s, it.header, { size = st.small(it.header, w - 28 * s, 10, false, 1.5), weight = 600, color = T.muted, extra = '\\fsp1.5' })
    else
      local open = level == 1 and st.cm.sub and st.cm.sub.index == i
      local hov = (within(x, ry, w, rh) or open) and not it.disabled
      if hov then fill(rect(x + 4 * s, ry, w - 8 * s, rh), T.surface2) end
      local cy = ry + rh / 2
      if (it.radio and it.on) or it.check then fill(diamond(x + 18 * s, cy, 4.5 * s), T.accent)
      elseif it.check == false then stroke(diamond(x + 18 * s, cy, 4 * s), T.lineStrong, 1.2 * s) end
      local right = x + w - 14 * s
      if it.sub then icon('chev', right - 14 * s, cy - 7 * s, 14 * s, it.disabled and T.faint or T.muted); right = right - 22 * s end
      local steps
      if it.vol then -- a volume row: − 100% +
        local bw = 22 * s
        local px = x + w - 10 * s - bw
        local mx = px - 48 * s - bw
        for _, b in ipairs({ { mx, -5, '−' }, { px, 5, '+' } }) do
          local on = within(b[1], ry, bw, rh)
          fill(rect(b[1], cy - bw / 2, bw, bw), on and T.lineStrong or T.line)
          txt(b[1] + bw / 2, cy, b[3], { size = 15, weight = 600, an = 5, color = on and T.ink or T.muted })
        end
        txt((mx + bw + px) / 2, cy, tr('{n}%', { n = it.vol }), { size = 12, weight = 600, an = 5, color = it.vol == 0 and T.faint or T.ink })
        steps = { { mx, -5 }, { px, 5 } }
        right = mx - 10 * s
      end
      local k = not OPT.android and it.key or nil -- no keyboard on a phone: no shortcuts to show
      local tail = k or it.value or it.meta
      -- a remark is left out before the line itself is cut
      if tail and tail == it.meta and not it.radio and text_w(it.label, 14 * s) + text_w(tail, 12 * s) + 12 * s > right - x - 32 * s then tail = nil end
      if tail then
        local key = k ~= nil
        txt(right, cy, tail, { size = 12, weight = key and 600 or 400, an = 6, color = it.disabled and T.faint or T.muted })
        right = right - text_w(tail, 12 * s) - 12 * s
      end
      local z = st.small(it.label, right - x - 32 * s, 14)
      txt(x + 32 * s, cy, fit(it.label, right - x - 32 * s, z * s), { size = z, color = it.disabled and T.faint or (((it.radio or it.continuation) and it.on) and T.accentBright or T.ink) })
      zone('cm-item', x, ry, w, rh, { level = level, i = i })
      for _, b in ipairs(steps or {}) do zone('cm-step', b[1] - 3 * s, ry, 28 * s, rh, { level = level, i = i, d = b[2] }) end
      rows[i] = { y = ry, h = rh }
    end
    ry = ry + rh
  end
  kctx():trim(x, y, w, h, 8 * s)
  return rows
end

local function draw_context_menu()
  local cm = st.cm
  local s = st.s
  local w = st.cm_width(cm.items, CM_W)
  local first, last, h, pad = st.cm_window(cm, cm.items)
  local x, y = cm_place(cm.x, cm.y, w, h)
  -- hover on a main row decides the open submenu (on a touch screen a tap does: there is no hover)
  local ry = y + pad
  for i = first, OPT.android and 0 or last do
    local it = cm.items[i]
    local rh = (it.sep and CM_SEP or it.header and CM_HEAD or CM_ROW) * s
    if not it.sep and not it.header and within(x, ry, w, rh) then
      if it.sub and not it.disabled then
        if not cm.sub or cm.sub.index ~= i then cm.sub = { index = i, build = it.sub, items = it.sub(), y = ry } end
      else
        cm.sub = nil
      end
    end
    ry = ry + rh
  end
  cm_panel(cm.items, x, y, w, 1)
  st.cm_rects = { { x, y, w, h } }
  if cm.sub then
    local sw = st.cm_width(cm.sub.items, CM_SUB_W)
    local _, _, sh = st.cm_window(cm.sub, cm.sub.items)
    local sx = x + w - 4 * s
    if sx + sw > st.w - 4 * s then sx = x - sw + 4 * s end
    local sx2, sy = cm_place(sx, cm.sub.y - CM_PAD * s, sw, sh)
    cm_panel(cm.sub.items, sx2, sy, sw, 2)
    st.cm_rects[2] = { sx2, sy, sw, sh }
  end
end

local function cm_activate(z)
  local cm = st.cm
  local items = z.data.level == 1 and cm.items or (cm.sub and cm.sub.items)
  local it = items and items[z.data.i]
  if not it or it.disabled or it.sep or it.header then return end
  if it.sub then
    cm.sub = { index = z.data.i, build = it.sub, items = it.sub(), y = z.y }
    return
  end
  if it.fn then it.fn() end
  if it.keep and cm.sub then
    cm.sub.items = cm.sub.build()
  elseif it.keep and cm.build then
    cm.items = cm.build()
  else
    st.cm = nil
  end
end
-- − / + on a volume row, or the wheel over it (d in percentage points); true if it was one
function st.cm_step(z, d)
  local cm = st.cm
  if not (cm and z and (z.id == 'cm-step' or z.id == 'cm-item')) then return false end
  local items = z.data.level == 1 and cm.items or (cm.sub and cm.sub.items)
  local it = items and items[z.data.i]
  if not (it and it.step) then return false end
  it.step(d or z.data.d)
  if cm.sub and items == cm.sub.items then cm.sub.items = cm.sub.build() end
  return true
end

---------------------------------------------------------------------------
-- Settings: applying them, hotkeys, and the Settings page
---------------------------------------------------------------------------
local function apply_cfg()
  mp.set_property('hwdec', cfg.hwdec and (OPT.android and 'mediacodec,mediacodec-copy' or 'auto-safe') or 'no')
  mp.set_property_number('sub-scale', cfg.sub_scale)
  mp.set_property('save-position-on-quit', cfg.resume and 'yes' or 'no')
  mp.set_property('resume-playback', cfg.resume and 'yes' or 'no')
  if cfg.audio_device and cfg.audio_device ~= '' then mp.set_property('audio-device', cfg.audio_device) end
  mp.set_property_number('audio-delay', cfg.audio_delay or 0)
  mp.set_property_bool('ontop', cfg.ontop and true or false)
end

delay_text = function(d)
  d = d or 0
  return tr('{n} ms||milliseconds', { n = string.format('%+d', math.floor(d * 1000 + (d >= 0 and 0.5 or -0.5))) })
end
-- a subtitle delay: +0.50s
function st.seconds(d) return tr('{n}s||seconds', { n = K.words.num(string.format('%+.2f', d)) }) end
nudge_audio = function(delta)
  cfg.audio_delay = (delta == 0) and 0 or math.floor(((cfg.audio_delay or 0) + delta) * 1000 + 0.5) / 1000
  mp.set_property_number('audio-delay', cfg.audio_delay)
  save_settings()
  osd('audio', tr('Audio delay'), delay_text(cfg.audio_delay), cfg.audio_delay == 0 and tr('in sync with the video')
    or cfg.audio_delay > 0 and tr('sound later') or tr('sound earlier'))
end

-- Every remappable action, with its default key (from ui/input.conf) and what it runs.
local HOTKEYS = {
  { id = 'pause', label = phrase('Play / pause'), key = 'SPACE', cmd = 'script-binding doga/play-pause' },
  { id = 'audio', label = phrase('Next audio track'), key = 'b', cmd = 'script-binding doga/cycle-audio' },
  { id = 'audio-back', label = phrase('Previous audio track'), key = 'B', cmd = 'script-binding doga/cycle-audio-back' },
  { id = 'sub', label = phrase('Next subtitle track'), key = 'v', cmd = 'script-binding doga/cycle-sub' },
  { id = 'sub-back', label = phrase('Previous subtitle track'), key = 'V', cmd = 'script-binding doga/cycle-sub-back' },
  { id = 'seek-back', label = phrase('Seek back'), key = 'LEFT', cmd = 'script-binding doga/seek-back' },
  { id = 'seek-fwd', label = phrase('Seek forward'), key = 'RIGHT', cmd = 'script-binding doga/seek-fwd' },
  { id = 'vol-up', label = phrase('Volume up'), key = 'UP', cmd = 'script-binding doga/vol-up' },
  { id = 'vol-down', label = phrase('Volume down'), key = 'DOWN', cmd = 'script-binding doga/vol-down' },
  { id = 'mute', label = phrase('Mute'), key = 'm', cmd = 'script-binding doga/mute' },
  { id = 'full', label = phrase('Fullscreen'), key = 'ENTER', cmd = 'no-osd cycle fullscreen' },
  { id = 'ontop', label = phrase('Always on top'), key = 't', cmd = 'script-binding doga/toggle-ontop' },
  { id = 'playlist', label = phrase('Playlist'), key = 'p', cmd = 'script-binding doga/toggle-playlist' },
  { id = 'next', label = phrase('Next in playlist'), key = 'PGDWN', cmd = 'no-osd playlist-next' },
  { id = 'prev', label = phrase('Previous in playlist'), key = 'PGUP', cmd = 'no-osd playlist-prev' },
  { id = 'info', label = phrase('Info'), key = 'i', cmd = 'script-binding doga/toggle-info' },
  { id = 'open', label = phrase('Open file'), key = 'o', cmd = 'script-binding doga/open' },
  { id = 'sub-minus', label = phrase('Subtitles earlier'), key = 'z', cmd = 'script-binding doga/sub-delay-minus' },
  { id = 'sub-plus', label = phrase('Subtitles later'), key = 'x', cmd = 'script-binding doga/sub-delay-plus' },
  { id = 'audio-minus', label = phrase('Audio earlier'), key = 'Ctrl+z', cmd = 'script-binding doga/audio-delay-minus' },
  { id = 'audio-plus', label = phrase('Audio later'), key = 'Ctrl+x', cmd = 'script-binding doga/audio-delay-plus' },
  { id = 'start-over', label = phrase('Back to the start'), key = 'HOME', cmd = 'script-binding doga/start-over' },
  { id = 'shot', label = phrase('Screenshot (picture only)'), key = 's', cmd = 'script-binding doga/screenshot' },
  { id = 'shot-subs', label = phrase('Screenshot with subtitles'), key = 'S', cmd = 'script-binding doga/screenshot-subs' },
  { id = 'copy', label = phrase('Copy frame to clipboard'), key = 'Ctrl+c', cmd = 'script-binding doga/copy-frame' },
  { id = 'frame-back', label = phrase('Previous frame'), key = ',', cmd = 'no-osd frame-back-step' },
  { id = 'frame-fwd', label = phrase('Next frame'), key = '.', cmd = 'no-osd frame-step' },
  { id = 'theme', label = phrase('Next theme'), key = 'Ctrl+t', cmd = 'script-binding doga/cycle-theme' },
  { id = 'settings', label = phrase('Settings'), key = 'Ctrl+,', cmd = 'script-binding doga/settings' },
  { id = 'quit', label = phrase('Quit'), key = 'q', cmd = 'quit' },
}

local function key_of(h) local k = cfg.keys[h.id]; if k == nil then return h.key end; return k end
local HOTKEY_BY_ID = {}
for _, h in ipairs(HOTKEYS) do HOTKEY_BY_ID[h.id] = h end

local KEY_NAMES = { SPACE = phrase('Space||key'), ENTER = phrase('Enter||key'), LEFT = '←', RIGHT = '→', UP = '↑', DOWN = '↓', ESC = 'Esc', BS = phrase('Backspace||key'),
  DEL = phrase('Delete||key'), INS = phrase('Insert||key'), PGUP = phrase('Page Up||key'), PGDWN = phrase('Page Down||key'), HOME = phrase('Home||key'),
  END = phrase('End||key'), TAB = phrase('Tab||key'), Ctrl = phrase('Ctrl||key'), Shift = phrase('Shift||key'), Alt = phrase('Alt||key') }
local function key_label(k)
  if not k or k == '' then return '—' end
  local mods, base = k:match('^(.-%+)([^+]+)$')
  if not mods then mods, base = '', k end
  if base:match('^%u$') then mods = mods .. 'Shift+' end
  base = KEY_NAMES[base] and tr(KEY_NAMES[base]) or (#base == 1 and base:upper()) or base
  return mods:gsub('%a+', function(m) return KEY_NAMES[m] and tr(KEY_NAMES[m]) end) .. base
end
hotkey_label = function(id)
  local h = HOTKEY_BY_ID[id]
  if not h then return '' end
  local k = key_of(h)
  return k == '' and '' or key_label(k)
end

-- Hotkey overrides are forced bindings layered over ui/input.conf.
local applied_keys = {}
local function apply_keys()
  for _, n in ipairs(applied_keys) do mp.remove_key_binding(n) end
  applied_keys = {}
  local taken = {}
  for _, h in ipairs(HOTKEYS) do local k = key_of(h); if k ~= '' then taken[k] = true end end
  for _, h in ipairs(HOTKEYS) do
    local k = cfg.keys[h.id]
    if k ~= nil and k ~= h.key then
      if not taken[h.key] then -- the old default key now does nothing
        local n = 'kb-off-' .. h.id
        mp.add_forced_key_binding(h.key, n, function() end)
        applied_keys[#applied_keys + 1] = n
      end
      if k ~= '' then
        local n = 'kb-' .. h.id
        mp.add_forced_key_binding(k, n, function() mp.command(h.cmd) end, { repeatable = true })
        applied_keys[#applied_keys + 1] = n
      end
    end
  end
end

-- Key capture: while waiting, every ordinary key (with modifiers) is caught once.
local CAPTURE = {}
do
  local base = {}
  for c in ('abcdefghijklmnopqrstuvwxyz0123456789'):gmatch('.') do base[#base + 1] = c end
  for _, c in ipairs({ ',', '.', '/', ';', "'", '[', ']', '-', '=', '`' }) do base[#base + 1] = c end
  for i = 1, 12 do base[#base + 1] = 'F' .. i end
  for _, c in ipairs({ 'SPACE', 'ENTER', 'TAB', 'BS', 'DEL', 'INS', 'HOME', 'END', 'PGUP', 'PGDWN', 'LEFT', 'RIGHT', 'UP', 'DOWN', 'ESC' }) do base[#base + 1] = c end
  for _, b in ipairs(base) do
    CAPTURE[#CAPTURE + 1] = b
    for _, m in ipairs({ 'Ctrl+', 'Alt+', 'Ctrl+Shift+' }) do CAPTURE[#CAPTURE + 1] = m .. b end
    if b:match('^%l$') then CAPTURE[#CAPTURE + 1] = b:upper() -- Shift+letter
    elseif #b > 1 and b ~= 'ESC' then CAPTURE[#CAPTURE + 1] = 'Shift+' .. b end
  end
end
local capture_names = {}
local function stop_capture()
  for _, n in ipairs(capture_names) do mp.remove_key_binding(n) end
  capture_names = {}
  st.capture = nil
end
local function captured(k)
  local id = st.capture
  stop_capture()
  if k == 'ESC' or not id then render(); return end
  local moved
  for _, h in ipairs(HOTKEYS) do
    if h.id ~= id and key_of(h) == k then cfg.keys[h.id] = ''; moved = h.label end
  end
  for _, h in ipairs(HOTKEYS) do
    if h.id == id then cfg.keys[id] = k ~= h.key and k or nil end
  end
  apply_keys()
  save_settings()
  osd('info', tr('Hotkey'), key_label(k), moved and tr('taken from “{action}”', { action = tr(moved) }) or nil)
end
local function start_capture(id)
  stop_capture()
  st.capture = id
  for i, k in ipairs(CAPTURE) do
    local n = 'cap-' .. i
    mp.add_forced_key_binding(k, n, function() captured(k) end)
    capture_names[#capture_names + 1] = n
  end
  render()
end

-- The page ------------------------------------------------------------------
local SECTIONS = { phrase('General'), phrase('Playback'), phrase('Subtitles'), phrase('Audio'), phrase('Hotkeys'), phrase('Problems'), phrase('About') }
if not OPT.android then table.insert(SECTIONS, 5, phrase('Mouse')) end -- a phone has taps instead
local ENGINE = {}

open_settings = function(section)
  st.cm, st.menu = nil, nil
  st.settings = { section = section or (st.settings and st.settings.section) or 'General', scroll = 0 }
  ENGINE.mpv = ENGINE.mpv or (mp.get_property('mpv-version') or ''):gsub('^mpv ', '')
  ENGINE.ffmpeg = ENGINE.ffmpeg or mp.get_property('ffmpeg-version') or ''
  if st.settings.section == 'Problems' then st.ended_until = nil; st.ask_problems() end
  render()
end
local function close_settings() stop_capture(); st.settings = nil; render() end

-- control helpers (all drawn inside the content clip)
-- right-aligned row of chips { label, value, language of the label }; where the row is wider than the
-- page (maxw) they go on in the next line. Returns how wide it is.
local function seg(ctx_clip, id, x, y, opts, current, data, maxw)
  local s = st.s
  local h, gap = 32 * s, 6 * s
  maxw = maxw or st.set_w or math.huge
  local widths, lines, total = {}, { {} }, 0
  for i, o in ipairs(opts) do
    widths[i] = (o[3] and K.text_w_in(o[3], o[1], 13 * s) or text_w(o[1], 13 * s)) + 28 * s
    if total > 0 and total + widths[i] > maxw then lines[#lines + 1], total = {}, 0 end
    lines[#lines][#lines[#lines] + 1] = i
    total = total + widths[i] + gap
  end
  local wide = #lines > 1 and maxw or total - gap
  for l, line in ipairs(lines) do
    local cx, cy = x - wide, y + (l - 1) * (h + gap)
    for _, i in ipairs(line) do
      local o = opts[i]
      local on = o[2] == current
      local hov = within(cx, cy, widths[i], h)
      local font, fs = K.font_of(o[3], OPT.android)
      fill(cut(cx, cy, widths[i], h, 4 * s), on and T.accent or (hov and T.line or T.surface2), 0, ctx_clip)
      txt(cx + widths[i] / 2, cy + h / 2, o[1], { size = 13, weight = on and 600 or 500, an = 5, color = on and T.onAccent or T.ink, extra = ctx_clip, font = font, fs = fs })
      zone('set-seg', cx, cy, widths[i], h, { id = id, value = o[2], extra = data, on = on })
      cx = cx + widths[i] + gap
    end
  end
  return wide
end
local function sbutton(clip, id, x, y, label, data, primary)
  local s = st.s
  local w, h = text_w(label, 13 * s) + 32 * s, 32 * s
  local k = 1 -- smaller letters where even a page's whole width is too little
  if st.settings and w > (st.set_w or w) then k, w = (st.set_w - 32 * s) / (w - 32 * s), st.set_w end
  x = x - w
  local hov = within(x, y, w, h)
  if primary then
    fill(cut(x, y, w, h, 4 * s), hov and T.accentStrong or T.accent, 0, clip)
    txt(x + w / 2, y + h / 2, label, { size = 13 * k, weight = 600, an = 5, color = T.onAccent, extra = clip })
  else
    fill(cut(x, y, w, h, 4 * s), hov and T.line or T.surface2, 0, clip)
    stroke(cut(x, y, w, h, 4 * s), T.lineStrong, 1 * s, 0, clip)
    txt(x + w / 2, y + h / 2, label, { size = 13 * k, weight = 500, an = 5, extra = clip })
  end
  zone(id, x, y, w, h, data)
  return w
end

-- Buttons side by side from the right, { id, label, data, primary }; one that has no room left goes
-- under them. Returns where the next one would end: x, y.
function st.sbuttons(clip, x, y, list)
  local s, rx = st.s, x
  for _, b in ipairs(list) do
    local w = text_w(b[2], 13 * s) + 32 * s
    if rx < x and rx - w < x - (st.set_w or math.huge) then rx, y = x, y + 40 * s end
    sbutton(clip, b[1], rx, y, b[2], b[3], b[4])
    rx = rx - w - 8 * s
  end
  return rx, y
end

function st.onoff() return { { tr('On||switch'), true }, { tr('Off||switch'), false } } end

-- Each section returns rows: { h = height, draw = function(x, y, w, clip) }
-- The last file couldn't be played. Returns the card's bottom edge.
function st.draw_error_card(x, y, maxw)
  local er, s = st.error, st.s
  local title, why = tr('Couldn’t play “{file}”', { file = er.file or tr('this file') }), tr(er.msg, er.with)
  local w = math.min(maxw, math.max(text_w(title, 15 * s), text_w(why, 13 * s)) + 56 * s)
  local lines, head = wrap(why, w - 56 * s, 13 * s, 4), wrap(title, w - 56 * s, 15 * s, 3)
  local down = 20 * (#head - 1)
  local h = (54 + 18 * #lines + down) * s
  fill(cut(x, y, w, h, 8 * s), T.surface1)
  stroke(cut(x, y, w, h, 8 * s), T.danger, 1.5 * s)
  fill(diamond(x + 22 * s, y + 26 * s, 5 * s), T.danger)
  for i, l in ipairs(head) do txt(x + 38 * s, y + (6 + 20 * i) * s, l, { size = 15, weight = 600 }) end
  for i, l in ipairs(lines) do txt(x + 38 * s, y + (32 + down + 18 * i) * s, l, { size = 13, color = T.muted }) end
  zone('error-card', x, y, w, h)
  return y + h
end

-- How much room a control takes: drawn once beside the page, and what it left there is looked at.
function st.measure(control)
  local keep_out, keep_zones = out, zones
  out, zones = {}, {}
  if st.telling then st.ax.hush(true) end
  control(0, 0, '')
  if st.telling then st.ax.hush(false) end
  local w, h = 0, 32 * st.s
  for _, z in ipairs(zones) do w, h = math.max(w, -z.x), math.max(h, z.y + z.h) end
  out, zones = keep_out, keep_zones
  return w, h
end
-- A row of the page: label and description on the left, the control on the right. The texts go on in
-- the next line instead of being cut, so a row is as high as its texts are long in this language.
-- Where the control leaves them too little room (a phone held upright), it stands under them.
local function row(label, desc, control, h)
  local s, w = st.s, st.set_w
  local cw, ch = 0, 0
  if control then cw, ch = st.measure(control) end
  local dw = control and w - cw - 24 * s or w
  local under = control and (st.set_narrow or dw < 240 * s) or false
  if under then dw = w end
  local names = wrap(label, dw, 14 * s, 3)
  local lines = desc and desc ~= '' and wrap(desc, dw, 12 * s, 6) or {}
  local ty = #lines > 0 and 22 or 32
  local dy = ty + 18 * (#names - 1) + 22
  local bottom = #lines > 0 and dy + 18 * (#lines - 1) or dy - 22
  local cy = under and bottom + 16 or 16
  local rh = math.max(not st.set_narrow and h or not control and bottom + 24 or 0, not st.set_narrow and 64 or 0, bottom + 20, control and cy + ch / s + 16 or 0)
  return { h = rh, name = label, help = desc, draw = function(x, y, _, clip)
    for i, l in ipairs(names) do txt(x, y + (ty + 18 * (i - 1)) * s, l, { size = 14, weight = 500, extra = clip }) end
    for i, l in ipairs(lines) do txt(x, y + (dy + 18 * (i - 1)) * s, l, { size = 12, color = T.muted, extra = clip }) end
    if control then control(x + w, y + cy * s, clip) end
    fill(rect(x, y + rh * s - 1 * s, w, 1 * s), T.line, 0, clip)
  end }
end
-- what a key is called in a sentence
function st.key(id) local k = hotkey_label(id); return k == '' and '—' or k end
-- chips with numbers: { text, value } each; of: what the value is a part of
function st.numbers(text, list, of)
  local all = {}
  for i, n in ipairs(list) do all[i] = { tr(text, { n = n }), n / (of or 1) } end
  return all
end
local function onoff(key) return function(rx, y, clip) seg(clip, key, rx, y, st.onoff(), cfg[key]) end end

local function lang_line(kind)
  local pref = st[kind == 'audio' and 'alang' or 'slang']
  local how
  if pref then how = tr('Every file opens with {language} when it has it', { language = lang_name(pref) })
  elseif kind == 'audio' then
    how = OPT.android and tr('Each file’s default · set it from the long-press menu › Audio') or tr('Each file’s default · set it from right-click › Audio')
  else
    how = OPT.android and tr('Each file’s default · set it from the long-press menu › Subtitles') or tr('Each file’s default · set it from right-click › Subtitles')
  end
  return row(kind == 'audio' and tr('Preferred audio language') or tr('Preferred subtitle language'), how,
    pref and function(rx, y, clip)
      sbutton(clip, 'set-clear-lang', rx, y, tr('Clear {language}||no longer prefer it', { language = lang_name(pref) }), { kind = kind })
    end or nil)
end

-- Problems: what went wrong, in the host's own words (src/trouble.rs). It answers every question
-- with the whole page, which is kept in st.problems.
function st.ask_problems(word)
  mp.commandv('script-message-to', 'main', 'doga-problems', word or '')
end
-- "2026-12-13 14:05" in UTC, as the phone's own time
function st.local_time(when)
  local y, mo, d, h, mi = when:match('^(%d+)-(%d+)-(%d+) (%d+):(%d+)$')
  if not y then return when end
  -- counted by hand, because os.time() takes every time for a local one; the year starts in March,
  -- so that the leap day comes last
  y, mo = tonumber(y), tonumber(mo)
  if mo > 2 then mo = mo - 3 else y, mo = y - 1, mo + 9 end
  local days = 365 * y + math.floor(y / 4) - math.floor(y / 100) + math.floor(y / 400) + math.floor((153 * mo + 2) / 5) + d - 719469
  return os.date('%Y-%m-%d %H:%M', days * 86400 + h * 3600 + mi * 60)
end
mp.register_script_message('doga-problems', function(j)
  local d = utils.parse_json(j or '')
  if not d then return end
  if OPT.android then for _, p in ipairs(d.list) do p.when = st.local_time(p.when) end end
  if d.ok then d.said = ({ clear = phrase('Deleted.'), off = 'Deleted.', copy = phrase('Copied.') })[d.did]
  elseif d.did == 'copy' then d.failed = phrase('It couldn’t be copied. Wait a moment and try again.')
  else d.failed = phrase('That didn’t work, so nothing has changed. Another program may be using the file with the list. Wait a moment and try again.') end
  st.problems = d
  render()
end)

function st.problem_rows()
  local s, w, d = st.s, st.set_w, st.problems
  local rows = {}
  -- every line is a row of its own, so only what is in view is drawn
  local function say(text, size, color, o)
    o = o or {}
    for _, l in ipairs(wrap(text, w, size * s, 99, o.mono)) do
      rows[#rows + 1] = { h = size * 1.5, draw = function(x, y, _, clip)
        txt(x, y + size * 0.75 * s, l, { size = size, color = T[color], weight = o.weight, mono = o.mono, extra = clip })
      end }
    end
  end
  local function gap(h, line)
    rows[#rows + 1] = { h = h, draw = function(x, y, lw, clip)
      if line then fill(rect(x, y + h * s / 2, lw, 1 * s), T.line, 0, clip) end
    end }
  end
  gap(12)
  local about = OPT.android and tr('When something goes wrong, Dōga writes down what, in which part of Dōga, and when, so it’s easier to fix. It never writes down the name of a video, a folder or a subtitle file, or anything you type. The list stays on this phone for 30 days and is never sent anywhere. Except for crashes, the same problem is written down only once in a few days.')
    or tr('When something goes wrong, Dōga writes down what, in which part of Dōga, and when, so it’s easier to fix. It never writes down the name of a video, a folder or a subtitle file, or anything you type. The list stays on this PC for 30 days and is never sent anywhere. Except for crashes, the same problem is written down only once in a few days.')
  say(about, 13, 'muted')
  local first = rows[2] -- for a screen reader what it says belongs to the switch, or to the page where there is none
  first.name, first.help, first.goes_on = tr('Problems'), about, true
  rows[#rows].ends = true
  gap(8)
  if not d then return rows end
  if not d.kept then
    say(tr('This Dōga keeps no list: it runs as administrator, or another Dōga is open.'), 14, 'ink')
    return rows
  end
  local keep = row(tr('Keep a list of problems'), tr('Turning it off also deletes the list'), function(rx, y, clip)
    seg(clip, 'problems', rx, y, st.onoff(), d.on)
  end)
  rows[#rows - 1].ends = nil
  first.name, first.help, keep.name, keep.ends = keep.name, about .. ' ' .. keep.help, nil, true
  rows[#rows + 1] = keep
  if d.failed then gap(10); say(tr(d.failed), 13, 'danger') end
  local n = #d.list
  if n == 0 then
    gap(14)
    say((d.said and tr(d.said) .. ' ' or '') .. (d.on and tr('The list is empty.') or tr('Recording is off.')), 14, 'ink')
    return rows
  end
  rows[#rows + 1] = row(trn('{n} problems', n), tr(d.said or phrase('The report is below the list')), function(rx, y, clip)
    st.sbuttons(clip, rx, y, { { 'set-problems', tr('Copy report'), { word = 'copy' }, true }, { 'set-problems', tr('Delete all||problems'), { word = 'clear' } } })
  end)
  -- up to 200 of them: worked out once for this list and width
  if not d.rows or d.rows_w ~= w or d.rows_s ~= s then
    local head = rows
    rows = {}
    gap(10)
    for _, p in ipairs(d.list) do
      say(p.when .. '  Dōga ' .. p.version, 11, 'muted', { mono = true })
      say(p.place .. ': ' .. p.what, 14, 'ink', { weight = 500 })
      say(p.fix, 13, 'muted')
      say(p.code, 11, 'muted', { mono = true })
      gap(18, true)
    end
    gap(6)
    say(K.upper(tr('The report')), 11, 'muted', { weight = 600 })
    gap(6)
    for l in d.report:gmatch('([^\n]*)\n') do
      if l == '' then gap(10) else say(l, 11, 'ink', { mono = true }) end
    end
    gap(12)
    rows[1].name, rows[1].texts, rows[1].goes_on, rows[#rows].ends = trn('{n} problems', n), true, true, true
    d.rows, d.rows_w, d.rows_s = rows, w, s
    rows = head
  end
  for _, rw in ipairs(d.rows) do rows[#rows + 1] = rw end
  return rows
end

local function section_rows(name)
  if name == 'Problems' then return st.problem_rows() end
  local s = st.s
  local rows = {}
  if name == 'General' then
    local cols = st.set_narrow and 2 or #THEMES
    local th_h = 40 + math.ceil(#THEMES / cols) * 98 + 4
    rows[#rows + 1] = { h = th_h, name = tr('Theme'), draw = function(x, y, w, clip)
      txt(x, y + 22 * s, tr('Theme'), { size = 14, weight = 500, extra = clip })
      local tw = math.min(150 * s, (w - (cols - 1) * 12 * s) / cols)
      local ch = 86 * s
      for i, th in ipairs(THEMES) do
        local c = K.colors(i)
        local tx, ty = x + (i - 1) % cols * (tw + 12 * s), y + 40 * s + math.floor((i - 1) / cols) * (ch + 12 * s)
        local on = i == theme_i
        fill(cut(tx, ty, tw, ch, 6 * s), c.surface1, 0, clip)
        -- a miniature of the theme's cover: the slab with its kanji, the bright block, the
        -- signal, and its motif filling the rest
        local bx, by, bh = tx + 10 * s, ty + 10 * s, 30 * s
        local sw = r(tw * 0.3)
        fill(rect(bx, by, sw, bh), c.accent, 0, clip)
        txt(bx + sw / 2, by + bh / 2, th.kanji, { size = 15, weight = 600, an = 5, color = c.onAccent, extra = clip })
        local b2, b3 = r(tw * 0.14), r(tw * 0.07)
        fill(rect(bx + sw + 3 * s, by, b2, bh), c.accentBright, 0, clip)
        fill(rect(bx + sw + b2 + 6 * s, by, b3, bh), c.signal, 0, clip)
        local mx = bx + sw + b2 + b3 + 10 * s
        local mw = tx + tw - 10 * s - mx
        if mw >= 8 * s then fill(K.pattern(th.style.motif, mx, by, mw, bh, s, 10 * s), c.lineStrong, 0, clip) end
        -- its seek bar and thumb
        local ly, lw = ty + 52 * s, tw - 20 * s
        fill(rect(bx, ly - 1.5 * s, lw, 3 * s), c.line, 0, clip)
        fill(rect(bx, ly - 1.5 * s, lw * 0.62, 3 * s), c.accent, 0, clip)
        local body, dot = K.thumb(th.style.thumb, bx + lw * 0.62, ly, 4.5 * s)
        fill(body, c.accentBright, 0, clip)
        if dot then fill(dot, c.onAccent, 0, clip) end
        txt(bx, ty + 71 * s, th.name, { size = 12, weight = on and 600 or 400, color = c.ink, extra = clip })
        stroke(cut(tx, ty, tw, ch, 6 * s), on and T.accentBright or (within(tx, ty, tw, ch) and T.lineStrong or T.line), on and 2 * s or 1 * s, 0, clip)
        zone('set-theme', tx, ty, tw, ch, { i = i })
      end
      fill(rect(x, y + th_h * s - 1 * s, w, 1 * s), T.line, 0, clip)
    end }
    rows[#rows + 1] = row(tr('Language'), nil, function(rx, y, clip)
      local all = { { OPT.android and tr('Same as the phone||language') or tr('Same as Windows||language'), '' } }
      for i, n in ipairs(K.words.NAMES) do all[i + 1] = { n[2], n[1], n[1] } end
      seg(clip, 'lang', rx, y, all, K.words.known(cfg.lang) and cfg.lang or '')
    end)
    rows[#rows + 1] = row(tr('Resume where you stopped'), tr('Reopening a file continues from the same moment, with the same tracks'), onoff('resume'))
    rows[#rows + 1] = row(tr('Build the playlist from the folder'), tr('Opening one episode lines up the rest of its series'), onoff('autoplaylist'))
    rows[#rows + 1] = row(tr('“Skip opening / ending” button'), tr('Shown briefly when an opening or ending starts'), onoff('skip_button'))
    rows[#rows + 1] = row(tr('Recent files'), tr('Continue and Recent on the start screen'), onoff('recents'))
    if recent[1] and not recent[1].hide then -- nothing to clear: no row
      rows[#rows + 1] = row(tr('Clear recent files'), tr('Empties the start screen · watched marks and resume positions stay'),
        function(rx, y, clip) sbutton(clip, 'set-clear-recent', rx, y, tr('Clear||a list, to empty it')) end)
    end
    rows[#rows + 1] = row(tr('Back up Continue watching before Clear'), tr('Clear keeps a copy under Previous · Off clears it for good'), onoff('cw_backup'))
    if not OPT.android then -- windows, always-on-top and screenshot keys are desktop things
      rows[#rows + 1] = row(tr('Window||of Dōga'), tr('Remembers the size and position, and whether it was maximized. It never opens minimized. Fullscreen is always manual.'), nil)
      rows[#rows + 1] = row(tr('Always on top'), tr('Keeps Dōga above other windows') .. (hotkey_label('ontop') ~= '' and ' · ' .. hotkey_label('ontop') or ''), onoff('ontop'))
      rows[#rows + 1] = row(tr('Screenshots'), tr('{key} saves the exact frame · {key2} includes subtitles · Pictures › Dōga', { key = st.key('shot'), key2 = st.key('shot-subs') }),
        function(rx, y, clip) sbutton(clip, 'set-open-shots', rx, y, tr('Open folder')) end)
      if OPT.explorer ~= 'none' then
        rows[#rows + 1] = row(tr('Pictures of videos in Explorer'), tr('For the kinds Windows shows none for: .flv, .f4v, .rmvb, .mxf and .divx'),
          function(rx, y, clip) seg(clip, 'explorer', rx, y, st.onoff(), OPT.explorer == 'on') end)
      end
    end
  elseif name == 'Playback' then
    rows[#rows + 1] = row(tr('Seek step'), tr('How far ← and → jump'), function(rx, y, clip)
      seg(clip, 'seek_step', rx, y, st.numbers('{n}s||seconds', { 3, 5, 10, 15, 30 }), cfg.seek_step)
    end)
    rows[#rows + 1] = row(tr('Hardware decoding'), tr('Lighter on the CPU; the picture is identical either way'), onoff('hwdec'))
    rows[#rows + 1] = lang_line('audio')
    rows[#rows + 1] = lang_line('sub')
    rows[#rows + 1] = row(tr('Same tracks for a whole series'), tr('The audio and subtitles you pick follow to the next episodes'), onoff('series_tracks'))
    if not OPT.android then
      rows[#rows + 1] = row(tr('Web streams'), cfg.web_streams
        and tr('Dōga asks before the first stream. Sites can see your IP address and redirect to your home network.')
        or tr('Allow web streams in playlists you open. Dōga will ask before connecting.'), onoff('web_streams'))
    end
  elseif name == 'Subtitles' then
    rows[#rows + 1] = row(tr('Size||of subtitles'), tr('Scales plain and styled subtitles alike'), function(rx, y, clip)
      seg(clip, 'sub_scale', rx, y, st.numbers('{n}%', { 80, 90, 100, 115, 130 }, 100), cfg.sub_scale)
    end)
    rows[#rows + 1] = row(tr('Move above the controls'), tr('Dialogue steps up while the bar is showing; signs never move'), onoff('lift_subs'))
    if OPT.android and st.files ~= nil then
      rows[#rows + 1] = row(tr('Subtitle files from other apps'), st.files and tr('Allowed · .ass, .vtt and the rest load like .srt')
        or tr('Android lets Dōga read only the .srt files other apps saved. Allow file access to load .ass, .vtt and the rest too.'),
        function(rx, y, clip) sbutton(clip, 'set-files', rx, y, st.files and tr('Change') or tr('Allow||access to files')) end)
    end
  elseif name == 'Audio' then
    rows[#rows + 1] = row(tr('Volume on launch'), tr('Remember your last volume, or always start at 100%'), function(rx, y, clip)
      seg(clip, 'volume_mode', rx, y, { { tr('Remember||the volume'), 'remember' }, { tr('Always 100%'), 'reset' } }, cfg.volume_mode)
    end)
    rows[#rows + 1] = row(tr('Audio delay') .. '  ' .. delay_text(cfg.audio_delay),
      tr('For Bluetooth headphones or out-of-sync files · {key} / {key2}', { key = st.key('audio-minus'), key2 = st.key('audio-plus') }),
      function(rx, y, clip)
        st.sbuttons(clip, rx, y, { { 'set-adelay', tr('Reset||back to 0'), { d = 0 } }, { 'set-adelay', tr('{n} ms||milliseconds', { n = '+50' }), { d = 0.05 } },
          { 'set-adelay', tr('{n} ms||milliseconds', { n = '−50' }), { d = -0.05 } } })
      end)
    local heading = { h = 40, name = tr('Output device'), draw = function(x, y, w, clip)
      txt(x, y + 26 * s, K.upper(tr('Output device')), { size = 10, weight = 600, color = T.muted, extra = '\\fsp1.5' .. clip })
    end }
    rows[#rows + 1] = heading
    local cur = mp.get_property('audio-device') or 'auto'
    local devices = {}
    for _, d in ipairs(mp.get_property_native('audio-device-list') or {}) do
      -- the normal Windows devices only (skip duplicates mpv lists from other backends)
      if d.name == 'auto' or d.name:match('^wasapi/') then devices[#devices + 1] = d end
    end
    heading.goes_on = #devices > 0 -- for a screen reader they are one part with that name
    for i, d in ipairs(devices) do
      rows[#rows + 1] = { h = 40, ends = i == #devices, draw = function(x, y, w, clip)
        local on = d.name == cur
        if on or within(x, y, w, 40 * s) then fill(rect(x - 8 * s, y, w + 16 * s, 40 * s), T.surface2, 0, clip) end
        if on then fill(diamond(x + 8 * s, y + 20 * s, 5 * s), T.accent, 0, clip) end
        txt(x + 26 * s, y + 20 * s, fit(d.name == 'auto' and tr('System default||sound device') or (d.description or d.name), w - 40 * s, 14 * s),
          { size = 14, color = on and T.accentBright or T.ink, extra = clip })
        zone('set-device', x - 8 * s, y, w + 16 * s, 40 * s, { name = d.name })
      end }
    end
  elseif name == 'Mouse' then
    local what = { { tr('Nothing||a click does'), 'none' }, { tr('Play / pause'), 'pause' }, { tr('Fullscreen'), 'full' } }
    local function choice(key, opts) return function(rx, y, clip) seg(clip, key, rx, y, opts, cfg[key]) end end
    rows[#rows + 1] = { h = 40, goes_on = true, draw = function(x, y, w, clip)
      txt(x, y + 26 * s, K.upper(tr('On the picture')), { size = 10, weight = 600, color = T.muted, extra = '\\fsp1.5' .. clip })
    end }
    rows[#rows + 1] = row(tr('One click'), cfg.click_one ~= 'none' and cfg.click_two ~= 'none' and tr('Waits a moment, in case it becomes a double-click') or tr('A single click'),
      choice('click_one', what))
    do -- for a screen reader the heading belongs to the first of them
      local head, one = rows[#rows - 1], rows[#rows]
      head.name, head.help, one.name, one.ends = one.name, tr('On the picture') .. ', ' .. one.help, nil, true
    end
    rows[#rows + 1] = row(tr('Double-click'), tr('Two quick clicks'), choice('click_two', what))
    rows[#rows + 1] = row(tr('Middle click'), tr('Pressing the wheel'), choice('click_mid', { what[1], what[2], what[3], { tr('Mute'), 'mute' } }))
    rows[#rows + 1] = row(tr('Right-click'), tr('Opens the menu'), nil)
    rows[#rows + 1] = row(tr('Wheel||of the mouse'), tr('Volume up and down'), nil)
    rows[#rows + 1] = row(tr('On the keyboard'), tr('{key} plays and pauses · {key2} is fullscreen · change them under Hotkeys', { key = st.key('pause'), key2 = st.key('full') }), nil)
  elseif name == 'Hotkeys' then
    local reset = tr('Reset all||hotkeys')
    local rw = text_w(reset, 13 * s) + 32 * s
    local how = tr('Click a key, then press the new one. Esc cancels.')
    local lines = wrap(how, st.set_w - rw - 24 * s, 12 * s, 4)
    rows[#rows + 1] = { h = math.max(52, 34 + 18 * #lines), name = tr('Hotkeys'), help = how, goes_on = true, draw = function(x, y, w, clip)
      for i, l in ipairs(lines) do txt(x, y + 18 * i * s, l, { size = 12, color = T.muted, extra = clip }) end
      sbutton(clip, 'set-keys-reset', x + w, y + 2 * s, reset)
    end }
    for _, h in ipairs(HOTKEYS) do
      local waiting = st.capture == h.id
      local k = key_of(h)
      local custom = cfg.keys[h.id] ~= nil
      local label = waiting and tr('Press a key…') or key_label(k)
      local kw = text_w(label, 13 * s) + 24 * s
      local changed = custom and not waiting and tr('changed||hotkey') or nil
      -- what it does goes on in the next line; with little room beside the key it stands above it
      local room = st.set_w - kw - 12 * s - (changed and text_w(changed, 11 * s) + 12 * s or 0)
      local above = room < 130 * s
      local lines = wrap(tr(h.label), above and st.set_w or room, 14 * s, 4)
      local top = above and 18 * #lines + 4 or math.max(0, 9 * (#lines - 2))
      local rh = 44 + (above and top or 2 * top)
      rows[#rows + 1] = { h = rh, draw = function(x, y, w, clip)
        if within(x, y, w, rh * s) or waiting then fill(rect(x - 8 * s, y, w + 16 * s, rh * s), T.surface2, 0, clip) end
        local kx = x + w - kw
        for i, l in ipairs(lines) do txt(x, y + (above and 18 * i - 4 or rh / 2 + 18 * (i - 1) - 9 * (#lines - 1)) * s, l, { size = 14, extra = clip }) end
        zone('set-key', x - 8 * s, y, w + 16 * s, rh * s, { id = h.id })
        y = y + top * s
        fill(cut(kx, y + 7 * s, kw, 30 * s, 4 * s), waiting and T.accent or T.surface1, 0, clip)
        stroke(cut(kx, y + 7 * s, kw, 30 * s, 4 * s), waiting and T.accent or (custom and T.accent or T.lineStrong), 1 * s, 0, clip)
        txt(kx + kw / 2, y + 22 * s, label, { size = 13, weight = 600, an = 5, color = waiting and T.onAccent or (k == '' and T.faint or T.ink), extra = clip })
        if changed then txt(kx - 12 * s, y + 22 * s, changed, { size = 11, an = 6, color = T.accent, extra = clip }) end
      end }
    end
    rows[#rows].ends = true
  elseif name == 'About' then
    local claim = tr('Plays the file exactly as it was made.')
    local says = wrap(claim, st.set_w, 14 * s, 3)
    local ah = 132 + 18 * (#says - 1)
    rows[#rows + 1] = { h = ah, name = 'Dōga v' .. OPT.version, help = claim, draw = function(x, y, w, clip)
      txt(x, y + 76 * s, 'Dōga', { size = 48, weight = 600, brand = true, an = 1, extra = clip })
      txt(x + text_w('Dōga', 48 * s, false, true) + 16 * s, y + 70 * s, 'v' .. OPT.version, { size = 14, mono = true, an = 1, color = T.accentBright, extra = clip })
      for i, l in ipairs(says) do txt(x, y + (84 + 18 * i) * s, l, { size = 14, color = T.muted, extra = clip }) end
      fill(rect(x, y + ah * s - 1 * s, w, 1 * s), T.line, 0, clip)
    end }
    do
      local status = st.update_status or st.update and tr('Version {version} is available', { version = st.update.version })
        or cfg.updates and tr('Checks GitHub daily') or tr('Off · check by hand')
      rows[#rows + 1] = row(tr('Updates'), status, function(rx, y, clip)
        local days = { { tr('Daily||looks for updates'), true }, { tr('Never||looks for updates'), false } }
        local bx = st.sbuttons(clip, rx, y, { st.update and { 'update', tr('Update to {version}', { version = st.update.version }), nil, true }
          or { 'set-check-now', tr('Check now') } }) - 8 * s
        local sw = 22 * s
        for _, d in ipairs(days) do sw = sw + text_w(d[1], 13 * s) + 28 * s end
        if rx - bx + sw > st.set_w then bx, y = rx, y + 40 * s end
        seg(clip, 'updates', bx, y, days, cfg.updates)
      end)
    end
    rows[#rows + 1] = row(tr('Engine||what Dōga plays with'), 'mpv ' .. (ENGINE.mpv or '') .. ' · FFmpeg ' .. (ENGINE.ffmpeg or '') .. ' · libplacebo (gpu-next, ' .. (OPT.android and 'OpenGL ES' or 'D3D11') .. ')', nil)
    if OPT.android then
      rows[#rows + 1] = row(tr('Your settings'), tr('Settings, resume positions and recent files stay on this phone'), nil)
    else
      rows[#rows + 1] = row(tr('Your settings'), OPT.portable and tr('Portable · kept in the data folder beside doga.exe')
        or tr('Settings, resume positions and recent files stay on this PC, in {folder}', { folder = '%APPDATA%\\Doga' }), function(rx, y, clip)
        sbutton(clip, 'set-open-data', rx, y, tr('Open folder'))
      end)
    end
    rows[#rows + 1] = row(tr('Free, made by {name}', { name = 'invictus-1' }), tr('If you paid someone for it, the money didn’t go to the people who made it'), nil)
    rows[#rows + 1] = row(tr('Source & licenses'), tr('GPLv3 + terms, no warranty · uses libmpv'), function(rx, y, clip)
      st.sbuttons(clip, rx, y, { { 'set-open-url', tr('Licenses'), { url = 'https://github.com/invictus-1/Doga#licence' } },
        { 'set-open-url', 'GitHub', { url = 'https://github.com/invictus-1/Doga' } } })
    end)
  end
  return rows
end

local function draw_settings()
  local S = st.settings
  local s, W, H = st.s, st.w, st.h
  fill(rect(0, 0, W, H), '000000', 0x50)
  zone('set-backdrop', 0, 0, W, H)
  -- narrow (a phone held upright): the sections become two rows of tabs above the content
  local narrow = W < 600 * s
  local pw = narrow and W - 24 * s or math.min(W - 48 * s, 920 * s)
  local ph = math.min(H - (H < 480 * s and 8 or 48) * s, (narrow and 760 or 640) * s)
  local px, py = r((W - pw) / 2), r((H - ph) / 2)
  fill(rect(px, py + 10 * s, pw, ph), '000000', 0x60, '\\blur16')
  fill(cut(px, py, pw, ph, 10 * s), T.surface1)
  stroke(cut(px, py, pw, ph, 10 * s), T.lineStrong, 1 * s)
  kctx():trim(px, py, pw, ph, 10 * s)
  zone('set-panel', px, py, pw, ph)
  -- header
  txt(px + 28 * s, py + 34 * s, tr('Settings'), { size = 20, weight = 600 })
  local cx, cy = px + pw - 48 * s, py + 14 * s
  if within(cx, cy, 36 * s, 36 * s) then fill(rect(cx, cy, 36 * s, 36 * s), T.surface2) end
  icon('close', cx + 8 * s, cy + 8 * s, 20 * s, T.muted)
  zone('set-close', cx, cy, 36 * s, 36 * s)
  if pw >= 420 * s then kctx():motif(cx - 16 * s - 72 * s, py + 28 * s, 72 * s, 8 * s, T.lineStrong) end
  fill(rect(px, py + 64 * s, pw, 1 * s), T.line)
  -- nav
  local per = 3 -- tabs side by side where it's narrow: as many as this language's words allow
  for _, name in ipairs(narrow and SECTIONS or {}) do
    while per > 1 and st.small(tr(name), (pw - 24 * s) / per - 36 * s, 14) < 11 do per = per - 1 end
  end
  local nw = narrow and (pw - 24 * s) / per or 176 * s
  local nh = math.min(42 * s, (ph - 84 * s) / #SECTIONS) -- closer together on a phone held sideways
  local tabs = math.ceil(#SECTIONS / per) * 42 * s
  for i, name in ipairs(SECTIONS) do
    local nx, y = px + 12 * s, py + 76 * s + (i - 1) * nh
    if narrow then nx, y = nx + (i - 1) % per * nw, py + 72 * s + math.floor((i - 1) / per) * 42 * s end
    local on = S.section == name
    if on or within(nx, y, nw, 40 * s) then fill(rect(nx, y, nw, 40 * s), T.surface2) end
    if on then fill(diamond(nx + 16 * s, y + 20 * s, 4.5 * s), T.accent) end
    local z = st.small(tr(name), nw - 36 * s, 14)
    txt(nx + 32 * s, y + 20 * s, fit(tr(name), nw - 36 * s, z * s), { size = z, weight = on and 600 or 400, color = on and T.accentBright or T.ink })
    zone('set-nav', nx, y, nw, 40 * s, { name = name })
  end
  -- content (scrolls, clipped)
  local x0, y0, w0, h0
  if narrow then
    fill(rect(px, py + tabs + 80 * s, pw, 1 * s), T.line)
    x0, y0 = px + 20 * s, py + tabs + 88 * s
    w0, h0 = pw - 40 * s, ph - tabs - 100 * s
  else
    fill(rect(px + 200 * s, py + 65 * s, 1 * s, ph - 65 * s), T.line)
    x0, y0 = px + 228 * s, py + 72 * s
    w0, h0 = pw - 256 * s, ph - 84 * s
  end
  st.set_w, st.set_narrow = w0, narrow and w0 or nil -- read by row() while the rows are built
  local clip = string.format('\\clip(%d,%d,%d,%d)', r(x0 - 12 * s), r(y0), r(x0 + w0 + 12 * s), r(y0 + h0))
  local rows = section_rows(S.section)
  local total = 0
  for _, rw in ipairs(rows) do total = total + rw.h * s end
  S.max_scroll = math.max(0, total - h0)
  S.scroll = math.max(0, math.min(S.scroll or 0, S.max_scroll))
  zone('set-content', x0 - 12 * s, y0, w0 + 24 * s, h0)
  local y = y0 - S.scroll
  for _, rw in ipairs(rows) do
    local rh = rw.h * s
    if st.telling and rw.name then st.ax.open(rw.name, rw.help, rw.texts) end
    if y + rh > y0 and y < y0 + h0 then
      local nz = #zones
      rw.draw(x0, y, w0, clip)
      -- zones of rows cut by the clip must not catch clicks outside the visible area
      for i = nz + 1, #zones do
        local z = zones[i]
        local top, bot = math.max(z.y, y0), math.min(z.y + z.h, y0 + h0)
        if bot <= top then z.w = 0 else z.y, z.h = top, bot - top end
      end
    elseif st.telling then
      st.aside(function() rw.draw(x0, y, w0, clip) end)
    end
    if st.telling and (rw.name and not rw.goes_on or rw.ends) then st.ax.close() end
    y = y + rh
  end
  if S.max_scroll > 0 then -- thin scroll indicator
    local bh = h0 * h0 / (h0 + S.max_scroll)
    fill(rect(px + pw - 6 * s, y0 + (h0 - bh) * S.scroll / S.max_scroll, 3 * s, bh), T.lineStrong)
  end
end

local SET_ACT = {
  ['set-close'] = close_settings,
  ['set-backdrop'] = close_settings,
  ['set-nav'] = function(z)
    stop_capture(); st.settings.section = z.data.name; st.settings.scroll = 0
    if z.data.name == 'Problems' then st.ended_until = nil; st.ask_problems() end
  end,
  ['set-problems'] = function(z) st.ask_problems(z.data.word) end,
  ['set-theme'] = function(z) set_theme(z.data.i); save_settings() end,
  ['set-seg'] = function(z)
    local id, v = z.data.id, z.data.value
    if id == 'problems' then st.ask_problems(v and 'on' or 'off'); return end
    if id == 'explorer' then mp.commandv('script-message-to', 'main', 'doga-explorer', v and 'on' or 'off'); return end
    cfg[id] = v
    if id == 'updates' then st.update_status = nil end
    if id == 'lang' then st.speak() end
    apply_cfg(); save_settings()
  end,
  ['set-device'] = function(z) cfg.audio_device = z.data.name; apply_cfg(); save_settings() end,
  ['set-adelay'] = function(z) nudge_audio(z.data.d) end,
  ['set-open-shots'] = function() mp.commandv('script-message-to', 'main', 'doga-open-shots') end,
  ['set-clear-recent'] = function() st.clear_recent() end,
  ['set-clear-lang'] = function(z)
    local key = z.data.kind == 'audio' and 'alang' or 'slang'
    st[key] = nil; mp.set_property(key, ''); save_settings()
  end,
  ['set-key'] = function(z) start_capture(z.data.id) end,
  ['set-keys-reset'] = function() cfg.keys = {}; apply_keys(); save_settings(); osd('info', tr('Hotkeys'), tr('back to the defaults||hotkeys')) end,
  ['set-check-now'] = function()
    st.update_status = tr('Checking…')
    mp.commandv('script-message-to', 'main', 'doga-update-check')
  end,
  ['set-open-data'] = function() mp.commandv('script-message-to', 'main', 'doga-open-data') end,
  ['set-files'] = function() mp.commandv('script-message-to', 'main', 'doga-files-access') end,
  ['set-open-url'] = function(z) mp.commandv('script-message-to', 'main', 'doga-open-url', z.data.url) end,
}

---------------------------------------------------------------------------
-- Render
---------------------------------------------------------------------------
local ov = mp.create_osd_overlay('ass-events')
local was_visible = false

-- While the controls cover the bottom of the picture, lift dialogue above them, and above the
-- "Resumed at" note while it shows. Only the part that overlaps the video counts (a bottom
-- letterbox absorbs it).
local sub_pos_set = 100
local function lift_subs(vis, now)
  local pos = 100
  local note = st.resumed_y(vis, now)
  if cfg.lift_subs and (vis or note) and not st.idle then
    local mt, mb = st.mt or 0, st.mb or 0
    if OPT.android and not st.panel then
      -- plain-text subtitles use the whole window, black bars included (sub-use-margins);
      -- styled ones stay on the picture
      local codec = mp.get_property('current-tracks/sub/codec', '')
      if codec ~= '' and codec ~= 'ass' and codec ~= 'ssa' then mt, mb = 0, 0 end
    end
    local vid_h = st.h - mt - mb
    local floor = vis and (st.vh - st.bar_h() * st.s - 8 * st.s) or st.h
    if note then floor = math.min(floor, note - 8 * st.s) end
    local overlap = (st.h - mb) - floor
    if vid_h > 0 and overlap > 0 then pos = math.max(50, math.floor(100 - overlap / vid_h * 100)) end
  end
  if pos ~= sub_pos_set then
    sub_pos_set = pos
    mp.set_property_number('sub-pos', pos)
  end
end

-- The ring round what the keyboard is on (access.lua). The menu of the right mouse button is on no
-- control: its name comes up for as long as the keyboard is on it.
do
  local CORNER = { play = 8, ['chip-audio'] = 4, ['chip-sub'] = 4, ['set-theme'] = 6, ['set-seg'] = 4, skip = 4, update = 4 }
  local function corner(z) return CORNER[z.id] or z.id:find('^set%-') and not ({ ['set-nav'] = 1, ['set-close'] = 1, ['set-key'] = 1, ['set-device'] = 1 })[z.id] and 4 or nil end
  function st.draw_ring(vw)
    local n, s = st.reader.thing(), st.s
    if not n then return end
    local all = zones
    if n.key == 'more' then
      if st.cm or st.settings or st.menu then return end
      local name = tr('Menu')
      local w, h = text_w(name, 14 * s) + 32 * s, 32 * s
      local x, y = r(vw - 20 * s - w), TOP_H * s + 20 * s
      fill(cut(x, y, w, h, 4 * s), T.surface1)
      txt(x + w / 2, y + h / 2, name, { size = 14, weight = 500, an = 5 })
      all = { { id = 'set-more', key = 'more', x = x, y = y, w = w, h = h } }
    end
    st.reader.ring(all, corner, s, T, cut, stroke)
  end
end

local bench = { renders = 0, pushes = 0, t0 = 0 }
render = function()
  if st.w <= 0 or st.h <= 0 then return end
  bench.renders = bench.renders + 1
  out, zones = {}, {}
  st.cm_rects = nil
  local now = mp.get_time()
  local vw = st.w - panel_w()
  st.telling = st.ax and st.ax.begin()
  if st.L.on then
    was_visible = controls_visible(now)
    st.L.draw() -- covers everything
  elseif st.idle or st.demo_idle then
    was_visible = controls_visible(now)
    draw_idle(vw)
  else
    local vis = controls_visible(now)
    was_visible = vis
    lift_subs(vis, now)
    if vis then
      draw_top(vw)
      draw_bar(vw)
      if st.menu and not st.sheet_top() then draw_menu(vw) end
    elseif st.telling then
      st.aside(function() draw_top(vw); draw_bar(vw) end, true)
    end
    if st.info then draw_info(vw) end
    draw_skip(vw, vis, now)
    draw_resumed(vw, vis, now)
  end
  if not st.L.on then st.draw_ended(was_visible, now) end
  if st.panel and not st.L.on then draw_panel() end
  if st.menu and st.sheet_top() and not st.idle and was_visible and not st.L.on then draw_menu(vw) end
  if st.telling then st.ax.hush(true) end -- a message is said once, not told as a part of the page
  draw_osd(now)
  if st.telling then st.ax.hush(false) end
  if st.cm then draw_context_menu() end
  if st.settings then draw_settings() end
  if st.telling then st.ax.finish(); st.telling = nil end
  if st.reader then st.draw_ring(vw) end
  if intro.frame_t0 and not st.idle then
    local t = now - intro.frame_t0
    if t < 0.7 then kctx():intro_frame(t, st.w, st.h) else intro.frame_t0 = nil end
  end
  -- most renders (a time tick, a mouse move over the picture) draw exactly what is already up
  local data = table.concat(out, '\n')
  -- pictures first: copying them takes a few ms, so this way both reach the screen together
  CW.sync()
  if data ~= ov.data or ov.res_x ~= st.w or ov.res_y ~= st.h then
    ov.res_x, ov.res_y = st.w, st.h
    ov.data = data
    ov:update()
    bench.pushes = bench.pushes + 1
  end
  thumb_sync()
  st.L.preview_sync()
end

local pending = false
local last_render = 0
local function request_render()
  if pending then return end
  pending = true
  local wait = math.max(0, 0.016 - (mp.get_time() - last_render))
  mp.add_timeout(wait, function()
    pending = false
    last_render = mp.get_time()
    render()
  end)
end

-- hide controls / expire OSD without needing input
mp.add_periodic_timer(0.25, function()
  local now = mp.get_time()
  local vis = controls_visible(now)
  if st.reader then st.reader.tick(not st.paused and not st.idle) end
  if st.resumed and now > st.resumed.until_t then st.resumed = nil; render() end
  if st.ended_until and now > st.ended_until then st.ended_until = nil; render() end
  if vis ~= was_visible or (st.osd and now > st.osd_until and now < st.osd_until + 0.3) then render() end
end)

---------------------------------------------------------------------------
-- Recent files
---------------------------------------------------------------------------
-- `watched`: it was left at its end. `seen`: it was finished once, and that tick stays for good. Seen
-- again, a video only counts as started after two minutes: a short look changes nothing.
function st.partway(e)
  return not e.watched and (e.pos or 0) > (e.seen and 120 or 5) and (e.dur or 0) > 0
end
function st.done(e) return e and (e.watched or e.seen) and not st.partway(e) or false end
local function remember()
  local g = st.last_good
  if not g or not g.path or not g.dur or g.dur <= 0 or st.web(g.path) or g.asked then return end
  local entry = { path = g.path, pos = g.pos, dur = g.dur, watched = st.finished or g.pos / g.dur > 0.92, t = os.time() }
  local old = recent_for(g.path)
  if old and old.watched and not entry.watched and g.pos <= 120 then entry.pos, entry.dur, entry.watched = old.pos, old.dur, true end
  entry.seen = entry.watched or old and (old.watched or old.seen) or nil
  if g.path == st.hide_path then entry.hide = true end
  if g.path == st.cw_hide_path then entry.cw_hide = true end
  if st.mix and st.mix.path == g.path then entry.mix, entry.mix_aid = st.mix.vols, st.mix.prev end
  for i = #recent, 1, -1 do if recent[i].path == g.path then table.remove(recent, i) end end
  table.insert(recent, 1, entry)
  while #recent > 1000 do table.remove(recent) end -- the start screen lists five; the rest feed the watched marks
  write_json(recent_path, recent)
end

-- mpv keeps the place in a video (and its tracks) only on quit, and forgets the old one as soon as
-- it resumes. So it is also saved while playing and whenever a video is left for another. One that
-- is over starts from the beginning next time.
function st.keep_place()
  local path = mp.get_property('path')
  if not cfg.resume or not path or st.handle(path) or st.web(path) then return end
  local p, d = mp.get_property_number('time-pos'), mp.get_property_number('duration')
  if not (p and d and d > 0) then return end
  local over = st.finished or mp.get_property_bool('eof-reached') or d - p < math.min(60, d * 0.02)
  mp.command(over and 'delete-watch-later-config' or 'write-watch-later-config')
end
mp.add_hook('on_unload', 50, function() st.keep_place() end)
-- Keep the existing restrictions even after the person agrees to network use.
function st.leads_away(path, list)
  if not list or list == '' then return false end
  -- a file in an archive: where the archive is, with %5C and the like spelled out
  local zip = path:match('^archive://([^|]*)')
  if zip then return st.leads_away(zip:gsub('%%(%x%x)', function(h) return string.char(tonumber(h, 16)) end), list) end
  if path:find('^%a[%w+.-]+://') then return not path:find('^file:///%a:[/\\]') end
  if path:find('^[/\\]%?%?') then return true end
  local host = path:match('^[/\\][/\\]([^/\\]*)')
  if not host then return false end
  host = host:lower()
  if host:find('^%w') and host == (list:match('^[/\\][/\\]([^/\\]*)') or ''):lower() then return false end -- where the list itself is
  local a, b = host:match('^(%d+)%.(%d+)%.%d+%.%d+$')
  a, b = tonumber(a), tonumber(b)
  if a then return not (a == 10 or (a == 192 and b == 168) or (a == 172 and b >= 16 and b <= 31)) end
  if host:find('%.local$') or host:find('%.lan$') or host:find('%.home$') then return host:find('[^%w.-]') ~= nil end
  return not host:find('^%a[%w_-]*$')
end
-- Files can't refer to other files (access-references is off), or a "video" that is really a list
-- could lead anywhere unseen. Allowed again, each read only as what it says it is: playlists, archives
-- and folders, whose entries all come past leads_away, and Matroska, whose chapters can be in other
-- files of the same folder. Subtitles and sound beside such a file still can't lead on.
st.LISTS = { m3u = 'playlist', m3u8 = 'playlist', pls = 'playlist', zip = 'libarchive', rar = 'libarchive', ['7z'] = 'libarchive' }
function st.open_as(path)
  local as = st.LISTS[(path:match('%.([%w]+)$') or ''):lower()]
  if path:find('^%a[%w+.-]+://') then return nil end
  local info = utils.file_info(path)
  if info and info.is_dir then return 'directory' end
  if as then return as end
  local f = io.open(path, 'rb')
  local head = f and f:read(4)
  if f then f:close() end
  return head == '\26\69\223\163' and 'mkv' or nil
end
-- Web streams (Settings › Playback): only from a playlist opened by hand, and what comes from there
-- can't reach back into this PC: the engine may use the web for it, and no files.
st.hand = {}
function st.open_web()
  local FROM = 'http,https,tcp,tls,crypto,data,httpproxy'
  local allow = string.format('protocol_whitelist=%%%d%%%s', #FROM, FROM)
  local ok = {}
  for _, f in ipairs(mp.get_property_native('demuxer-lavf-list') or {}) do
    if not f:find('^concat') and not ({ imf = 1, sdp = 1, rtsp = 1, rtp = 1, sap = 1, avisynth = 1, vapoursynth = 1 })[f] then ok[#ok + 1] = f end
  end
  ok = table.concat(ok, ',')
  -- a stream is a list of its pieces; only FFmpeg reads it, within those limits
  mp.set_property('file-local-options/access-references', 'yes')
  mp.set_property('file-local-options/demuxer', 'lavf')
  mp.set_property('file-local-options/stream-lavf-o', allow)
  mp.set_property('file-local-options/demuxer-lavf-o', allow .. string.format(',format_whitelist=%%%d%%%s', #ok, ok))
end
function st.open_local(path, list)
  local as = st.open_as(path)
  if not as then return end
  if as == 'playlist' and list == '' and not OPT.android then st.hand[path] = {} end
  for k, v in pairs({ ['access-references'] = 'yes', demuxer = as, ['sub-demuxer'] = 'lavf', ['audio-demuxer'] = 'lavf', ['cover-art-auto'] = 'no' }) do
    mp.set_property('file-local-options/' .. k, v)
  end
end

-- The decision belongs to this opening, never to a saved URL or setting.
-- No metadata probe of a share and no web options before consent.
do
  local serial, pending = 0, nil
  local function refuse(why)
    st.blocked = why or phrase('Network access was not allowed for this playlist.')
    mp.set_property('stream-open-filename', 'not-allowed://')
  end
  -- where a path really is: a file in an archive is where the archive is, with %5C and the like spelled out
  local function outer(path)
    for _ = 1, 8 do
      local inner = path:match('^archive://([^|]*)')
      if not inner then return path end
      path = inner:gsub('%%(%x%x)', function(h) return string.char(tonumber(h, 16)) end)
    end
  end
  local function server(path)
    path = outer(path)
    return path and (path:match('^[/\\][/\\]([^/\\]*)') or ''):lower()
  end
  local function share(path)
    local host = server(path)
    return host == nil or host ~= ''
  end
  -- A folder, archive or playlist opened on a server leads to files on that same server: Windows is
  -- already connected there, so nothing new is reached and nothing is asked. Only another server asks.
  function st.same_server(path, list)
    local a, b = server(path), server(list)
    return a ~= nil and a ~= '' and a == b and a:find('^%w') ~= nil
  end
  local function play(q)
    if not q.choice[q.kind] then return refuse() end
    if q.web then
      if not cfg.web_streams then return refuse() end
      return st.open_web()
    end
    st.asked = q.path -- isn't listed anywhere, or Dōga would contact that computer again, unasked
    st.open_local(q.path, q.list)
  end
  function st.network_answer(id, answer)
    local q = pending
    if not q or q.id ~= id then return end
    pending = nil
    if q.timer then q.timer:kill() end
    q.choice[q.kind] = answer == 'yes' and st.hand[q.list] == q.choice
      and mp.get_property('path') == q.path and mp.get_property('playlist-path') == q.list
    local ok = pcall(play, q)
    if not ok then refuse() end
    q.hook:cont()
  end
  mp.register_script_message('doga-network-answer', st.network_answer)
  mp.add_hook('on_load', 40, function(hook)
    local path, list = mp.get_property('path') or '', mp.get_property('playlist-path') or ''
    st.blocked, st.asked = nil, nil
    if list == '' then return st.open_local(path, list) end
    local choice, web = st.hand[list], st.web(path)
    if web and choice then
      if not cfg.web_streams then
        return refuse(phrase('It plays from the internet. Settings › Playback › Web streams allows that.'))
      end
    elseif st.leads_away(path, list) then
      return refuse(phrase('It leads to another computer or website. Dōga only plays files.'))
    elseif not share(path) or (not web and st.same_server(path, list)) then
      return st.open_local(path, list)
    end
    if OPT.android or not choice or pending then return refuse() end
    local q = { hook = hook, choice = choice, path = path, list = list, web = web }
    q.kind = web and 'web' or 'share'
    if choice[q.kind] ~= nil then return play(q) end
    serial = serial + 1
    q.id = tostring(serial)
    hook:defer()
    pending = q
    q.timer = mp.add_timeout(120, function()
      st.network_answer(q.id, 'no')
      mp.commandv('script-message-to', 'main', 'doga-network-cancel', q.id) -- and close the question
    end)
    local ok, sent = pcall(mp.commandv, 'script-message-to', 'main', 'doga-network-ask', q.id, q.kind)
    if not ok or not sent then st.network_answer(q.id, 'no') end
  end)
end
mp.add_hook('on_load', 50, function()
  if st.handle(mp.get_property('path')) then mp.set_property('file-local-options/resume-playback', 'no') end
end)

-- Clear: the start screen's list is emptied. The entries stay, flagged, because they also hold
-- the watched marks of the playlist; a file opened again is listed again. Every clear flags the
-- whole list and new entries go in front, so "anything to clear" is just the first entry.
function st.clear_recent()
  for _, e in ipairs(recent) do e.hide = true end
  st.cont = nil
  st.hide_path = st.last_good and st.last_good.path -- the file open (or just closed) stays out too
  write_json(recent_path, recent)
end
-- The next file starts on its own tracks (lavfi-complex was file-local). Not cleared at
-- end-file: quitting saves once more after it, and that save must still see the mix.
-- (last_good goes too, or a file that fails to open would save the one before it without its mix)
mp.register_event('start-file', function() st.mix, st.last_good, st.finished, st.resumed = nil, nil, nil, nil end)
mp.register_event('file-loaded', function()
  st.hide_path, st.cw_hide_path = nil, nil
  st.tell_playing()
  -- a file last played with all its tracks together opens that way again, same volumes
  local path = mp.get_property('path')
  for _, e in ipairs(recent) do
    if e.path == path then
      if type(e.mix) == 'table' then st.mix_on(e.mix, true, tonumber(e.mix_aid)) end
      break
    end
  end
  -- While mixing, the resume memory stores "no audio track". Dōga never turns audio off
  -- itself, so a file that comes back that way without its mix gets its own track again.
  if not st.mix and mp.get_property('options/aid') == 'no' then
    mp.set_property('file-local-options/aid', 'auto')
  end
end)

-- The start screen's Continue row. Stopped partway: that file. Finished it: the host looks
-- up what follows it in its series (answer in doga-next) and the first one not yet watched is offered.
local function refresh_continue()
  st.cont = nil
  local r0 = recent[1]
  if not r0 or not r0.path or r0.hide or r0.cw_hide then return end
  if not st.done(r0) then
    if st.partway(r0) then st.cont = { path = r0.path, pos = r0.pos, dur = r0.dur } end
    return
  end
  mp.commandv('script-message-to', 'main', 'doga-next', r0.path)
end
mp.register_script_message('doga-next', function(j)
  local d = j and utils.parse_json(j)
  local r0 = recent[1]
  if type(d) ~= 'table' or not r0 or not st.done(r0) or r0.hide or d['for'] ~= r0.path then return end
  for _, e in ipairs(d.next or {}) do
    local rec = recent_for(e[1])
    if not st.done(rec) then
      st.cont = { path = e[1], pos = rec and rec.pos or 0, dur = rec and rec.dur or 0, series = d.name }
      break
    end
  end
  request_render()
end)

---------------------------------------------------------------------------
-- Continue watching: the playlist panel's second tab. Every file stopped partway (from the
-- recent list), with a poster of where it was left, sortable. Clear empties it and, unless
-- Settings says otherwise, keeps a copy first that "Previous" can bring back.
-- Clearing only flags the entries (cw_hide): they still carry the watched marks and resume
-- positions, and a file opened again is listed again.
---------------------------------------------------------------------------
do
  local backups_path = OPT.datadir ~= '' and utils.join_path(OPT.datadir, 'continue-backups.json') or nil
  local backups -- newest first: { t = os.time(), items = { { path, pos, dur, t } } }
  local KEEP = 10 -- backups kept; the oldest goes when there are more
  local ROW, PW, PH = 72, 96, 54 -- row height and poster box, css px
  local ID0 = 8 -- overlay ids 8 to 11: the poster sheet (7 is the scrub preview, 63 the Library one)
  local SORTS = { { 'recent', phrase('Last watched||order') }, { 'name', phrase('Name||order') }, { 'left', phrase('Time left||order') } }
  local shown = {}   -- overlay id → what it shows
  CW.ROW, CW.scroll, CW.gen = ROW, 0, 0

  function CW.backups()
    if not backups then
      local b = read_json(backups_path)
      backups = type(b) == 'table' and b or {}
    end
    return backups
  end

  local function in_progress(e)
    return type(e) == 'table' and e.path and not e.cw_hide and st.partway(e)
  end
  -- names compare with their numbers as numbers: "Ep 2" before "Ep 10"
  local function name_key(path)
    return (clean_title(path):lower():gsub('%d+', function(d) return #d < 12 and (('0'):rep(12 - #d) .. d) or d end))
  end

  CW.name_key = name_key

  local memo = {}
  function CW.list()
    if memo.of == recent and memo.head == recent[1] and memo.n == #recent and memo.sort == cfg.cw_sort and memo.gen == CW.gen then
      return memo.items
    end
    local items = {}
    for _, e in ipairs(recent) do if in_progress(e) then items[#items + 1] = e end end
    if cfg.cw_sort == 'name' then
      local k = {}
      for _, e in ipairs(items) do k[e] = name_key(e.path) end
      table.sort(items, function(a, b) return k[a] < k[b] end)
    elseif cfg.cw_sort == 'left' then
      table.sort(items, function(a, b) return (a.dur - a.pos) < (b.dur - b.pos) end)
    end -- 'recent': the list is newest first already
    memo = { of = recent, head = recent[1], n = #recent, sort = cfg.cw_sort, gen = CW.gen, items = items }
    return items
  end

  function CW.clear()
    local items = {}
    for _, e in ipairs(recent) do if in_progress(e) then items[#items + 1] = e end end
    if #items == 0 then return end
    if cfg.cw_backup then
      local copy = {}
      for _, e in ipairs(items) do copy[#copy + 1] = { path = e.path, pos = e.pos, dur = e.dur, t = e.t } end
      local b = CW.backups()
      table.insert(b, 1, { t = os.time(), items = copy })
      while #b > KEEP do table.remove(b) end
      if not write_json(backups_path, b) then
        table.remove(b, 1)
        osd('list', tr('Continue watching'), tr('not cleared'), tr('the copy could not be saved'))
        return
      end
    end
    for _, e in ipairs(items) do e.cw_hide = true end
    st.cw_hide_path = st.last_good and st.last_good.path -- the file open (or just closed) stays out too
    CW.gen, CW.scroll = CW.gen + 1, 0
    write_json(recent_path, recent)
    refresh_continue()
    osd('list', tr('Continue watching'), tr('cleared||the list was emptied'), cfg.cw_backup and tr('a copy is under Previous') or nil)
  end

  -- Puts a backup's files back in the list and drops the backup. Files still in the recent list
  -- are just unflagged (a file finished since stays out by itself); ones that fell off its end
  -- go back in by when they were watched, kept off the start screen.
  function CW.restore(i)
    local b = CW.backups()[i]
    if not b then return end
    local list, fresh, n = {}, {}, 0
    local before, hidden, hidden_path = recent, {}, st.cw_hide_path
    for k, e in ipairs(recent) do list[k] = e end
    for _, it in ipairs(b.items or {}) do
      if type(it) == 'table' and type(it.path) == 'string' then
        if it.path == st.cw_hide_path then st.cw_hide_path = nil end -- back for good, also once saved again
        local rec = recent_for(it.path)
        if rec then
          if rec.cw_hide then rec.cw_hide = nil; hidden[#hidden + 1] = rec; n = n + 1 end
        elseif (it.pos or 0) > 5 and (it.dur or 0) > 0 then
          local e = { path = it.path, pos = it.pos, dur = it.dur, t = it.t, watched = false, hide = true }
          local at = #list + 1
          if it.t then
            for k, o in ipairs(list) do if o.t and o.t < it.t then at = k; break end end
          end
          table.insert(list, at, e)
          fresh[e], n = true, n + 1
        end
      end
    end
    local k = #list
    while #list > 1000 and k > 0 do -- as many as remember() keeps
      if not fresh[list[k]] then table.remove(list, k) end
      k = k - 1
    end
    recent = list -- a new table, so the lookup by path is rebuilt
    -- the copy goes only once its videos are safely back
    if not write_json(recent_path, recent) then
      for _, e in ipairs(hidden) do e.cw_hide = true end
      recent, st.cw_hide_path = before, hidden_path
      osd('list', tr('Continue watching'), tr('not brought back'), tr('the list could not be saved'))
      return
    end
    table.remove(CW.backups(), i)
    write_json(backups_path, CW.backups())
    CW.gen, CW.scroll = CW.gen + 1, 0
    refresh_continue()
    osd('list', tr('Continue watching'), trn('{n} videos back', n))
  end

  function CW.forget(i)
    local b = table.remove(CW.backups(), i)
    if not write_json(backups_path, CW.backups()) then
      table.insert(CW.backups(), i, b)
      osd('list', tr('Continue watching'), tr('copy not deleted'), tr('the change could not be saved'))
    end
  end

  -- The toolbar's menus, opened under the link that was clicked.
  function CW.menu(kind, z)
    local s = st.s
    local items
    if kind == 'sort' then
      items = { { header = K.upper(tr('Sort by')) } }
      for _, o in ipairs(SORTS) do
        items[#items + 1] = { label = tr(o[2]), radio = true, on = cfg.cw_sort == o[1], fn = function()
          cfg.cw_sort, CW.scroll = o[1], 0
          save_settings()
        end }
      end
    elseif kind == 'clear' then
      local n = #CW.list()
      items = {
        { header = K.upper(tr('Clear Continue watching?')) },
        { label = cfg.cw_backup and tr('A copy goes to Previous') or tr('This can’t be undone'), disabled = true },
        { sep = true },
        { label = trn('Clear all {n} videos', n), fn = CW.clear },
        { label = tr('Cancel'), fn = function() end },
      }
    else
      items = { { header = K.upper(tr('Previous lists')) } }
      for i, b in ipairs(CW.backups()) do
        local n = type(b.items) == 'table' and #b.items or 0
        items[#items + 1] = {
          label = K.words.day(b.t or 0), value = trn('{n} videos', n),
          sub = function()
            return { { label = tr('Restore||an earlier list'), fn = function() CW.restore(i) end }, { label = tr('Delete||an earlier list'), fn = function() CW.forget(i) end } }
          end,
        }
      end
    end
    st.cm = { x = z.x + z.w - st.cm_width(items, CM_W), y = z.y + z.h, cw = kind, items = items }
    if kind == 'sort' then st.cm.x = z.x end
  end

  -- Posters. Lists don't show them one by one (see src/posters.rs): each draw says where they go
  -- (CW.sheet), the host puts them on one bitmap reaching at least half a screen past each edge, and
  -- scrolling only moves the part of it that shows. A new sheet is asked for before the old one
  -- runs out, and the old one stays up until it is there.
  --
  -- Which moment a file's poster shows: kept until the file has moved on by more than a minute
  -- (and never changed for the one playing now). pos -10 is "10% in".
  local moments = {}
  local stale = false
  function CW.moment(path, pos, cur)
    local t, old = math.floor(pos or 0), moments[path]
    if old and (cur or math.abs(old - t) <= 60) then return old end
    if old then stale = true end
    moments[path] = t
    return t
  end
  local sheet, coming, sheets = nil, nil, 0
  local function host(...) mp.commandv('script-message-to', 'main', ...) end
  local function free(sh) if sh then host('doga-sheet-free', tostring(sh.id)) end end
  -- o: key (what is listed), x, w, y, h (the list on screen), scroll, total, cw, ch (a poster on
  -- screen), pw, ph (the same in the sheet, which may be smaller), list(from, to) → the posters
  -- between two heights of the whole list: { path, t, x, y }
  function CW.sheet(o)
    o.key = table.concat({ o.key, r(o.w), r(o.total), o.cw, o.pw, o.ph }, '|')
    CW.want = o
  end
  -- how close to a sheet's edge the list may come: one starting above the sheet isn't on it at all,
  -- so never less than a poster
  local function near(o) return math.max(o.h / 8, o.ch + 2) end
  local function ask(o, q)
    local reach = math.max(o.h / 2, near(o) * 2)
    local from = math.max(0, math.floor((o.scroll - reach) * q))
    local to = math.ceil(math.min(o.total, o.scroll + o.h + reach) * q)
    if to <= from then return end
    local now, later = {}, {} -- the ones on screen are made first
    for _, it in ipairs(o.list(from / q, to / q)) do
      local y = r(it.y * q) - from
      if y >= 0 and not it.path:find('\n', 1, true) then
        local seen = it.y + o.ch > o.scroll and it.y < o.scroll + o.h
        local l = seen and now or later
        l[#l + 1] = it.t .. '\t' .. r(it.x * q) .. '\t' .. y .. '\t' .. it.path
      end
    end
    for _, l in ipairs(later) do now[#now + 1] = l end
    sheets = sheets + 1
    coming = { id = sheets, key = o.key, from = from, rows = to - from, w = math.ceil(o.w * q), rev = 0 }
    stale = false
    host('doga-sheet', tostring(sheets), tostring(coming.w), tostring(coming.rows), tostring(o.pw), tostring(o.ph), table.concat(now, '\n'))
  end
  mp.register_script_message('doga-sheet-ready', function(id, addr)
    if not coming or tostring(coming.id) ~= id then return end
    free(sheet)
    sheet, coming = coming, nil
    sheet.addr = addr
    request_render()
  end)
  mp.register_script_message('doga-sheet-more', function(id)
    if sheet and tostring(sheet.id) == id then sheet.rev = sheet.rev + 1; request_render()
    elseif coming and tostring(coming.id) == id then coming.rev = coming.rev + 1 end
  end)

  -- small-caps link in the toolbar, right edge at rx; returns its left edge
  local function link(id, rx, cy, label)
    local s = st.s
    local w = text_w(label, 11 * s) + 1.5 * K.len(label)
    local zx, zy, zw, zh = rx - w - 6 * s, cy - 14 * s, w + 12 * s, 28 * s
    local on = within(zx, zy, zw, zh) or (st.cm and st.cm.cw == id:sub(4))
    txt(rx, cy, label, { size = 11, weight = 600, an = 6, color = on and T.ink or T.muted, extra = '\\fsp1.5' })
    zone(id, zx, zy, zw, zh)
    return rx - w
  end

  function CW.footer()
    local n = #CW.list()
    if n == 0 then return tr('Nothing to continue'), tr('Files you stop partway show up here') end
    return trn('{n} videos stopped partway', n), OPT.android and tr('Tap one to pick up where you left off') or tr('Click one to pick up where you left off')
  end

  function CW.draw(x0, pw, top, bottom)
    local s = st.s
    local items = CW.list()
    local n = #items
    -- toolbar: sort on the left; Previous and Clear on the right, each only when it has something to do
    local cy, bar_h = top + 20 * s, 40 * s
    do
      local cur = SORTS[1][2]
      for _, o in ipairs(SORTS) do if o[1] == cfg.cw_sort then cur = o[2] end end
      local label, sort = K.upper(tr(cur)), K.upper(tr('Sort||order of a list'))
      local lx = x0 + 16 * s
      local z = st.small(sort .. label, pw - 60 * s, 11, false, 1.5)
      local w1 = text_w(sort, z * s) + 1.5 * K.len(sort)
      local w2 = text_w(label, z * s) + 1.5 * K.len(label)
      local zx, zy, zw, zh = lx - 6 * s, cy - 14 * s, w1 + 8 * s + w2 + 26 * s, 28 * s
      -- the links on the right go under it where both don't fit into one line in this language
      local links = 0
      for _, l in ipairs({ n > 0 and tr('Clear||a list, to empty it') or '', #CW.backups() > 0 and tr('Previous||earlier lists') or '' }) do
        l = K.upper(l)
        if l ~= '' then links = links + text_w(l, 11 * s) + 1.5 * K.len(l) + 20 * s end
      end
      if links > 0 and zx + zw + links + 8 * s > x0 + pw - 16 * s then bar_h = 68 * s end
      local on = within(zx, zy, zw, zh) or (st.cm and st.cm.cw == 'sort')
      txt(lx, cy, sort, { size = z, weight = 600, color = T.muted, extra = '\\fsp1.5' })
      txt(lx + w1 + 8 * s, cy, label, { size = z, weight = 600, color = on and T.accentBright or T.ink, extra = '\\fsp1.5' })
      local cx = lx + w1 + 8 * s + w2 + 10 * s
      stroke(poly({ cx - 3.5 * s, cy - 1.5 * s, cx, cy + 2 * s, cx + 3.5 * s, cy - 1.5 * s, cx, cy + 2 * s }), on and T.accentBright or T.muted, 1.5 * s)
      zone('cw-sort', zx, zy, zw, zh)
      cy = cy + bar_h - 40 * s
    end
    local rx = x0 + pw - 16 * s
    if n > 0 then rx = link('cw-clear', rx, cy, K.upper(tr('Clear||a list, to empty it'))) - 20 * s end
    if #CW.backups() > 0 then link('cw-prev', rx, cy, K.upper(tr('Previous||earlier lists'))) end
    fill(rect(x0, top + bar_h, pw, 1 * s), T.line)
    -- rows
    local ly = top + bar_h + 4 * s
    local lh = bottom - ly - 4 * s
    local rh = ROW * s
    CW.scroll = math.max(0, math.min(CW.scroll, math.max(0, n * rh - lh)))
    local clip = string.format('\\clip(%d,%d,%d,%d)', r(x0), r(ly), r(st.w), r(ly + lh))
    if st.telling then st.tell_rows('cw-row', items, rh, lh) end
    local bw, bh = r(PW * s / 2) * 2, r(PH * s / 2) * 2
    local first = math.max(1, math.floor(CW.scroll / rh))
    local last = math.min(n, math.ceil((CW.scroll + lh) / rh) + 1)
    for i = first, last do
      local e = items[i]
      local y = ly + (i - 1) * rh - CW.scroll
      local vy0, vy1 = math.max(y, ly), math.min(y + rh, ly + lh)
      if vy1 > vy0 then
        local cur = not st.idle and e.path == st.path
        local pos, dur = e.pos, e.dur
        if cur and st.dur > 0 then pos, dur = st.pos, st.dur end
        local hov = not st.cm and within(x0, vy0, pw, vy1 - vy0)
        if hov or cur then fill(rect(x0 + 1 * s, y, pw - 1 * s, rh), T.surface2, 0, clip) end
        -- the poster's place (and what shows until it arrives), and how far it got under it
        local px, py = r(x0 + 16 * s), r(y + 7 * s)
        fill(rect(px, py, bw, bh), T.surface0, 0, clip)
        local part = dur > 0 and math.max(0, math.min(1, pos / dur)) or 0
        fill(rect(px, py + bh + 3 * s, bw, 2 * s), T.line, 0, clip)
        fill(rect(px, py + bh + 3 * s, r(bw * part), 2 * s), T.accent, 0, clip)
        local tx = px + bw + 12 * s
        local tw = x0 + pw - 16 * s - tx
        txt(tx, y + 18 * s, fit(clean_title(e.path), tw, 14 * s), { size = 14, extra = clip })
        local far = (cur and K.upper(tr('Now||this video is playing')) .. ' · ' or '') .. short_time(pos) .. ' / ' .. short_time(dur)
        txt(tx, y + 38 * s, far, { size = st.small(far, tw, 12, true), mono = true, weight = 500, color = cur and T.accent or T.muted, extra = clip })
        txt(tx, y + 56 * s, tr('{time} left', { time = short_time(dur - pos) }), { size = 12, color = T.muted, extra = clip })
        zone('cw-row', x0, vy0, pw, vy1 - vy0, { path = e.path })
        CW.moment(e.path, pos, cur)
      end
    end
    if n == 0 then return end
    if items ~= CW.keyed then -- the list is rebuilt with every save: what counts is what is in it
      local k = {}
      for i, e in ipairs(items) do k[i] = e.path end
      CW.keyed, CW.key = items, table.concat(k, '\n')
    end
    CW.sheet({ key = CW.key, x = r(x0 + 16 * s), w = bw, y = r(ly), h = lh, scroll = CW.scroll, total = n * rh,
      cw = bw, ch = bh, pw = bw, ph = bh, list = function(from, to)
        local l = {}
        for i = math.max(1, math.floor(from / rh)), math.min(n, math.ceil(to / rh)) do
          local e = items[i]
          l[#l + 1] = { path = e.path, t = CW.moment(e.path, e.pos, e.path == st.path), x = 0, y = (i - 1) * rh + 7 * s }
        end
        return l
      end })
  end

  -- With each render: the sheet is a bitmap over the drawing, so it is taken down for Settings
  -- and shown in pieces around an open menu.
  function CW.sync()
    local o = CW.want
    CW.want = nil
    local pieces = {}
    if not o then
      free(sheet); free(coming)
      sheet, coming = nil, nil
    else
      local q = o.pw / o.cw
      if sheet and sheet.key ~= o.key then free(sheet); sheet = nil end
      if coming and coming.key ~= o.key then free(coming); coming = nil end
      if not coming then
        local ok = sheet and not stale
          and sheet.from <= math.max(0, (o.scroll - near(o)) * q)
          and sheet.from + sheet.rows >= math.min(o.total, o.scroll + o.h + near(o)) * q
        if not ok then ask(o, q) end
      end
      if sheet and not st.settings then
        local top = math.max(0, math.ceil(o.scroll * q) - sheet.from) -- the sheet's first row in view
        local y = o.y + r((top + sheet.from) / q - o.scroll)
        local n = math.min(sheet.rows - top, math.floor((o.y + o.h - y) * q))
        local function piece(x0, y0, x1, y1) -- in the sheet's pixels, rows counted from the first in view
          x0, y0, x1, y1 = math.max(0, x0), math.max(0, y0), math.min(sheet.w, x1), math.min(n, y1)
          if x1 <= x0 or y1 <= y0 then return end
          local dx, dy = r(x0 / q), r(y0 / q)
          pieces[#pieces + 1] = { r(o.x) + dx, r(y) + dy, '&' .. sheet.addr, ((top + y0) * sheet.w + x0) * 4, 'bgra',
            x1 - x0, y1 - y0, sheet.w * 4, math.max(1, r(x1 / q) - dx), math.max(1, r(y1 / q) - dy) }
        end
        local m -- the open menu, with its submenu
        for _, c in ipairs(st.cm_rects or {}) do
          m = m or { c[1], c[2], c[1] + c[3], c[2] + c[4] }
          m = { math.min(m[1], c[1]), math.min(m[2], c[2]), math.max(m[3], c[1] + c[3]), math.max(m[4], c[2] + c[4]) }
        end
        if m then
          local x0, y0 = math.floor((m[1] - o.x) * q), math.max(0, math.floor((m[2] - y) * q))
          local x1, y1 = math.ceil((m[3] - o.x) * q), math.max(0, math.ceil((m[4] - y) * q))
          piece(0, 0, sheet.w, y0)
          piece(0, y0, x0, y1)
          piece(x1, y0, sheet.w, y1)
          piece(0, y1, sheet.w, n)
        else
          piece(0, 0, sheet.w, n)
        end
      end
    end
    for k = 1, 4 do
      local id, p = ID0 + k - 1, pieces[k]
      local sig = p and (sheet.id .. '.' .. sheet.rev .. ':' .. table.concat(p, ',')) or nil
      if sig ~= shown[id] then
        if p then mp.command_native({ 'overlay-add', id, (table.unpack or unpack)(p) })
        else mp.command_native({ 'overlay-remove', id }) end
        shown[id] = sig
      end
    end
  end
end

---------------------------------------------------------------------------
-- Library and Directories: the folders the user added, scanned for videos by the host
-- (src/library.rs), as a page over the whole window with two tabs. Library shows every video as
-- a big picture, folder by folder; the one under the pointer (on a phone: held) plays there,
-- silent (src/preview.rs). A folder closes and opens at its heading, and the bar on top sorts and
-- narrows down what is listed. Directories lists the folders themselves, to add, remove and look
-- through one by one. Nothing is scanned until a folder is added, and removing one only takes it
-- off the list.
-- (A function of its own: this file is at Lua's limit of 200 locals.)
---------------------------------------------------------------------------
;(function()
  local L = { on = false, tab = 'library', scroll = 0, stack = {}, moved = 0, kept = {} }
  st.L = L
  local SEP = OPT.android and '/' or '\\'
  local HEAD, ROW, PW, PH = 64, 72, 96, 54 -- header, list row and its poster box, css px
  local PREVIEW_ID, PREVIEW_WAIT = 63, 0.35 -- overlay id (above the posters); rest this long to start one
  local dirs_path = OPT.datadir ~= '' and utils.join_path(OPT.datadir, 'directories.json') or nil
  local lib_path = OPT.datadir ~= '' and utils.join_path(OPT.datadir, 'library.json') or nil
  local dirs   -- the folders added: { { path, name } }
  local found  -- by folder: { ok, files } from the last scan
  local memo, groups = {}, nil
  local function host(...) mp.commandv('script-message-to', 'main', ...) end
  local function count(n) return trn('{n} videos', n) end

  -- what the Library lists has changed: work it out again at the next draw
  local function regroup() groups, L.gen = nil, (L.gen or 0) + 1 end
  L.regroup = regroup
  local function load_found()
    found, memo = {}, {}
    regroup()
    local d = read_json(lib_path)
    for _, e in ipairs(type(d) == 'table' and type(d.roots) == 'table' and d.roots or {}) do
      if type(e) == 'table' and e.path and type(e.files) == 'table' then found[e.path] = e end
    end
  end
  local function load()
    if dirs then return end
    dirs = {}
    local d = read_json(dirs_path)
    for _, e in ipairs(type(d) == 'table' and d or {}) do
      if type(e) == 'table' and type(e.path) == 'string' then dirs[#dirs + 1] = e end
    end
    load_found()
  end

  function L.scan()
    load()
    L.scanned = true
    local paths = {}
    for i, d in ipairs(dirs) do paths[i] = d.path end
    L.scanning = #paths > 0 and 0 or nil
    host('doga-scan', (table.unpack or unpack)(paths))
  end
  mp.register_script_message('doga-lib-progress', function(n)
    if L.scanning then L.scanning = tonumber(n) or 0 end
    if L.on then request_render() end
  end)
  mp.register_script_message('doga-lib-done', function(state)
    L.scanning = nil
    if state == 'ok' then load_found()
    else osd('open', tr('Library'), tr('the scan couldn’t be saved'), nil, { off = true }) end
    if L.on then request_render() end
  end)

  function L.show(tab)
    if tab and tab ~= L.tab then
      L.kept[L.tab] = L.scroll
      L.tab, L.scroll = tab, L.kept[tab] or 0
    end
    L.held, L.pick = nil, nil
  end
  function L.open(tab)
    load()
    st.cm, st.menu, st.drag = nil, nil, nil
    L.show(tab)
    regroup() -- videos were watched since
    L.on = true
    if OPT.android then host('doga-lib-query') end
    if #dirs > 0 and not L.scanned then L.scan() end -- once per launch; after that, Scan does it
    render()
  end
  function L.close() L.on, L.pick, L.after, L.held, L.down = false, nil, nil, nil, nil end

  -- What is in a folder: subfolders with the number of videos under each, then its own videos.
  -- The scan lists them in that order already.
  local function inside(root, dir)
    local key = root .. '\n' .. dir
    if memo[key] then return memo[key] end
    local pre = dir:sub(-1) == SEP and dir or (dir .. SEP)
    local items, files, by, n = {}, {}, {}, 0
    for _, f in ipairs(found[root] and found[root].files or {}) do
      if f:sub(1, #pre) == pre then
        n = n + 1
        local at = f:find(SEP, #pre + 1, true)
        if at then
          local name = f:sub(#pre + 1, at - 1)
          if not by[name] then
            by[name] = { kind = 'dir', name = name, path = pre .. name, n = 0 }
            items[#items + 1] = by[name]
          end
          by[name].n = by[name].n + 1
        else
          files[#files + 1] = { kind = 'file', path = f }
        end
      end
    end
    local v = { items = items, n = n, only = #files == 0 and #items == 1 and items[1] or nil }
    for _, f in ipairs(files) do items[#items + 1] = f end
    memo[key] = v
    return v
  end
  -- into a folder; one that holds nothing but another folder is passed through
  local function enter(root, dir, name)
    local v = inside(root, dir)
    while v.only do dir, name = v.only.path, v.only.name; v = inside(root, dir) end
    L.stack[#L.stack + 1] = { root = root, dir = dir, name = name, back = L.scroll }
    L.scroll = 0
  end
  ------------------------------------------------------------------ what the Library lists
  local SORTS = { { 'folder', phrase('Folder||order') }, { 'name', 'Name||order' }, { 'new', phrase('Newest||order') }, { 'last', 'Last watched||order' } }
  local STATUS = { { 'new', phrase('Not started||video') }, { 'part', phrase('Started||video') }, { 'seen', phrase('Watched') } }
  -- The choices, kept in the settings: sort; dirs, types and status as sets of what to show (an
  -- empty one shows all); closed, the folders closed at their heading.
  -- (An empty table read from JSON stays a list for good and would lose its names when saved, so
  -- empty ones are made anew.)
  local function opt()
    if next(cfg.lib) == nil then cfg.lib = {} end
    local o = cfg.lib
    for _, k in ipairs({ 'dirs', 'types', 'status', 'closed' }) do
      if type(o[k]) ~= 'table' or next(o[k]) == nil then o[k] = {} end
    end
    for _, e in ipairs(SORTS) do if o.sort == e[1] then return o end end
    o.sort = 'folder'
    return o
  end
  local function progress(path)
    local rec = recent_for(path)
    if not rec then return 'new' end
    return (rec.watched or rec.seen) and 'seen' or (rec.pos or 0) > 5 and (rec.dur or 0) > 0 and 'part' or 'new'
  end
  -- Every folder with videos of its own, in order, or sorted otherwise one group without a name.
  -- A video in two added folders is listed once. n: listed, total: all there are. has: what can
  -- be picked in each menu, { key, name, count }. sel: what is picked (only what still exists).
  local function all_groups()
    if groups then return groups end
    local o = opt()
    groups = { n = 0, total = 0, has = { dirs = {}, types = {}, status = {} }, sel = {} }
    local count_of = { types = {}, status = {} }
    local seen = {}
    local function ext(f) return (f:match('%.(%w+)$') or '?'):upper() end
    for i, d in ipairs(dirs) do
      local fs = found[d.path] and found[d.path].files or {}
      groups.has.dirs[i] = { d.path, d.name or basename(d.path), #fs }
      for _, f in ipairs(fs) do
        if not seen[f] then
          seen[f] = true
          groups.total = groups.total + 1
          local e, p = ext(f), progress(f)
          count_of.types[e] = (count_of.types[e] or 0) + 1
          count_of.status[p] = (count_of.status[p] or 0) + 1
        end
      end
    end
    for e, n in pairs(count_of.types) do table.insert(groups.has.types, { e, e, n }) end
    table.sort(groups.has.types, function(a, b) return a[3] > b[3] or a[3] == b[3] and a[1] < b[1] end)
    for i, e in ipairs(STATUS) do groups.has.status[i] = { e[1], tr(e[2]), count_of.status[e[1]] or 0 } end
    for k, list in pairs(groups.has) do
      local names
      for _, e in ipairs(list) do if o[k][e[1]] then names = names or {}; names[#names + 1] = e[2] end end
      groups.sel[k] = names
    end
    local sel = groups.sel
    seen = {}
    local flat = o.sort ~= 'folder' and { files = {} } or nil
    for _, d in ipairs(dirs) do
      local g, gdir
      local fd = found[d.path] or {}
      for k, f in ipairs((not sel.dirs or o.dirs[d.path]) and fd.files or {}) do
        if not seen[f] and (not sel.types or o.types[ext(f)]) and (not sel.status or o.status[progress(f)]) then
          seen[f] = true
          local dir = f:match(OPT.android and '^(.*)/' or '^(.*)\\') or ''
          if dir ~= gdir then
            g, gdir = { name = (dir == d.path or #dir < #d.path) and d.name or basename(dir), dir = dir, closed = o.closed[dir], files = {} }, dir
            if not flat then groups[#groups + 1] = g end
          end
          groups.n = groups.n + 1
          local to = flat or g
          to.files[#to.files + 1] = { kind = 'file', path = f, i = groups.n, dir = flat and g.name, t = type(fd.times) == 'table' and fd.times[k] or 0 }
        end
      end
    end
    if flat and groups.n > 0 then
      groups[1] = flat
      if o.sort ~= 'new' then
        local at = {} -- the recent files are newest first
        if o.sort == 'last' then for i = #recent, 1, -1 do if recent[i].path then at[recent[i].path] = i end end end
        for _, it in ipairs(flat.files) do it.key = o.sort == 'name' and CW.name_key(it.path) or at[it.path] or math.huge end
      end
      table.sort(flat.files, function(a, b)
        if a.key ~= b.key then return a.key < b.key end
        if not a.key and a.t ~= b.t then return a.t > b.t end
        return a.i < b.i
      end)
    end
    return groups
  end
  local function chosen() L.scroll = 0; regroup(); save_settings() end
  function L.show_all()
    local o = opt()
    o.dirs, o.types, o.status = {}, {}, {}
    chosen()
  end
  local function close_all(v)
    local o = opt()
    if not v then o.closed = {} end
    for _, g in ipairs(v and all_groups() or {}) do o.closed[g.dir] = true end
    chosen()
  end
  -- the menus of the bar; all but Sort stay open, to pick several
  function L.menu(kind, z)
    local function build()
      local o, items = opt(), {}
      if kind == 'sort' then
        items[1] = { header = K.upper(tr('Sort by')) }
        for _, e in ipairs(SORTS) do
          items[#items + 1] = { label = tr(e[2]), radio = true, on = o.sort == e[1], fn = function() o.sort = e[1]; chosen() end }
        end
        return items
      end
      local has, sel = all_groups().has[kind], groups.sel[kind]
      items[1] = { label = kind == 'dirs' and tr('All directories') or kind == 'types' and tr('All types||of files') or tr('All videos'),
        radio = true, on = not sel, keep = true, fn = function() o[kind] = {}; chosen() end }
      items[2] = { sep = true }
      for _, e in ipairs(has) do
        items[#items + 1] = { label = e[2], value = tostring(e[3]), check = o[kind][e[1]] or false, keep = true, fn = function()
          o[kind][e[1]] = not o[kind][e[1]] or nil
          local all = true
          for _, x in ipairs(has) do all = all and o[kind][x[1]] end
          if all then o[kind] = {} end -- every one picked is the same as none
          chosen()
        end }
      end
      if kind == 'dirs' and o.sort == 'folder' then
        items[#items + 1] = { sep = true }
        items[#items + 1] = { label = tr('Close all folders'), fn = function() close_all(true) end }
        items[#items + 1] = { label = tr('Open all folders'), fn = function() close_all(false) end }
      end
      return items
    end
    st.cm = { x = z.data.x, y = z.y + z.h, lib = kind, items = build(), build = build }
  end

  local function save_dirs()
    if not write_json(dirs_path, dirs) then osd('open', tr('Directories'), tr('could not be saved'), tr('the change lasts until Dōga closes')) end
  end
  local function add(path, name)
    load()
    if #path > 3 and path:sub(-1) == SEP then path = path:sub(1, -2) end
    for _, d in ipairs(dirs) do
      if d.path == path then osd('open', tr('Directories'), tr('already there||folder'), name); return end
    end
    dirs[#dirs + 1] = { path = path, name = name }
    save_dirs()
  end
  mp.register_script_message('doga-lib-picked', function(...) -- from the Explorer window
    for _, path in ipairs({ ... }) do add(path, basename(path)) end
    L.stack = {}
    L.scan(); render()
  end)
  function L.remove_menu(it, x, y)
    st.cm = { x = x, y = y, items = {
      { header = K.upper(tr('Remove from Directories?')) },
      { label = tr('The videos stay where they are'), disabled = true },
      { sep = true },
      { label = tr('Remove'), fn = function()
        for i = #dirs, 1, -1 do if dirs[i].path == it.path then table.remove(dirs, i) end end
        opt().dirs[it.path] = nil
        regroup()
        save_dirs()
        L.scan()
      end },
      { label = tr('Cancel'), fn = function() end },
    } }
  end

  -- Android: the phone asks before Dōga may see its videos. `fn` runs once it may.
  local function allowed(fn)
    if L.access then fn() else L.after = fn; host('doga-lib-ask') end
  end
  mp.register_script_message('doga-lib-access', function(v, vols)
    local was = L.access
    L.access = v == 'yes'
    local t = vols and utils.parse_json(vols)
    L.vols = type(t) == 'table' and t or {}
    local fn = L.after
    if L.access and fn then L.after = nil; fn()
    elseif L.access and was == false and L.on then L.scan() end
    request_render()
  end)
  -- Android: a folder is picked here. (The system's folder picker refuses Download and the
  -- storage itself, which is where most videos are.)
  local function browse(path, name, up)
    L.pick = { path = path, name = name, up = up, back = L.scroll }
    L.scroll = 0
    if path then host('doga-dirs', path); return end
    L.pick.items = {}
    for i, v in ipairs(L.vols) do L.pick.items[i] = { kind = 'pick', name = v.name, path = v.path } end
  end
  mp.register_script_message('doga-dirs', function(j)
    local d, p = j and utils.parse_json(j), L.pick
    if type(d) ~= 'table' or not p or p.path ~= d.path then return end
    p.items, p.videos = {}, d.videos
    for i, n in ipairs(d.dirs or {}) do p.items[i] = { kind = 'pick', name = n, path = d.path .. '/' .. n } end
    request_render()
  end)

  -- one step back: out of the folder, then out of the page
  function L.up()
    L.held = nil
    local s
    if L.pick then s = L.pick; L.pick = s.up
    elseif L.tab == 'directories' and #L.stack > 0 then s = table.remove(L.stack)
    else L.close() end
    if s then L.scroll = s.back end
    render()
  end

  local ACT = {
    ['lib-up'] = function() L.up() end,
    ['lib-tab'] = function(z) L.show(z.data.tab) end,
    ['lib-scan'] = function() if not L.scanning then L.scan() end end,
    ['lib-add'] = function()
      if not OPT.android then host('doga-lib-add'); return end
      allowed(function()
        if #L.vols == 1 then browse(L.vols[1].path, L.vols[1].name) else browse(nil, tr('Storage||of the phone')) end
      end)
    end,
    ['lib-all'] = function()
      allowed(function()
        for _, v in ipairs(L.vols) do add(v.path, v.name) end
        L.scan()
      end)
    end,
    ['lib-here'] = function()
      add(L.pick.path, L.pick.name)
      L.pick, L.stack, L.scroll = nil, {}, 0
      L.scan()
    end,
    ['lib-menu'] = function(z) L.menu(z.data.kind, z) end,
    ['lib-reset'] = function() L.show_all() end,
    ['lib-group'] = function(z)
      local g = z.data.g
      g.closed = not g.closed or nil
      opt().closed[g.dir] = g.closed
      L.gen = L.gen + 1
      save_settings()
    end,
    ['lib-allow'] = function() allowed(L.scan) end,
    ['lib-files'] = function() host('doga-files-access') end,
    ['lib-remove'] = function(z) L.remove_menu(z.data.it, z.x + z.w - CM_W * st.s, z.y + z.h) end,
    ['lib-row'] = function(z)
      local it = z.data.it
      if it.kind == 'pick' then browse(it.path, it.name, L.pick)
      elseif it.kind == 'root' then
        if (it.n or 0) > 0 then enter(it.path, it.path, it.name) end
      elseif it.kind == 'dir' then enter(L.stack[#L.stack].root, it.path, it.name)
      else
        L.came = it.path
        L.close()
        if st.idle or it.path ~= st.path then mp.commandv('loadfile', it.path, 'replace') end
      end
    end,
  }
  -- A row acts when the button or finger lifts where it went down, so a swipe that turns out to
  -- be sideways opens nothing.
  function L.left(e, z)
    if e.event ~= 'up' then L.down = z and { z = z, x = st.mx, y = st.my } end
    if e.event == 'down' then return end
    local d = L.down
    L.down = nil
    if not d then return end
    if math.abs(st.mx - d.x) > 12 * st.s or math.abs(st.my - d.y) > 12 * st.s then return end
    L.held = nil
    if ACT[d.z.id] then ACT[d.z.id](d.z) end
  end
  -- right click, or a finger held: a folder's Remove; on a phone, a video's preview
  function L.hold(z)
    local it = z and z.data and z.data.it
    if not it then L.held = nil
    elseif it.kind == 'root' then L.remove_menu(it, st.mx, st.my)
    elseif OPT.android and it.kind == 'file' and z.data.card then L.held = it.path end
  end
  function L.by(d) L.scroll = L.scroll + d; L.moved = mp.get_time(); L.held = nil end

  -- A file opened from outside (another app, Explorer, a drop) shows itself; the playlist moving
  -- on by itself under the page does not.
  local ended
  mp.register_event('end-file', function(e) ended = e.reason end)
  mp.register_event('start-file', function()
    if L.on and ended ~= 'eof' then L.close() end
    ended = nil
    -- An open right-click menu was about what was there before. A playlist entry's is still right.
    if st.cm and not st.cm.row_id and not L.on then st.cm = nil; render() end
  end)
  -- Back from a video picked here returns here, as long as it is still that folder's
  function L.back_here()
    return L.came and st.path and dir_key(L.came) == dir_key(st.path)
  end

  ------------------------------------------------------------------ the moving preview
  -- L.card: the card to play in, set by each draw. pv: the one playing or about to. Its number
  -- goes up with every change, and frames of any other number are ignored: their memory may be
  -- gone (see src/preview.rs).
  local pv, pv_n = nil, 0
  local function pv_stop()
    if not pv then return end
    if pv.timer then pv.timer:kill() else host('doga-preview-stop') end
    if pv.up then mp.command_native({ 'overlay-remove', PREVIEW_ID }) end
    pv, pv_n = nil, pv_n + 1
  end
  function L.preview_sync()
    local c = L.card
    L.card = nil
    if not c or st.settings or st.cm then pv_stop(); return end
    if pv and pv.path == c.path and pv.w == c.w and pv.h == c.h and pv.y == c.y and pv.x == c.x then return end
    pv_stop()
    pv_n = pv_n + 1
    local me = c
    me.n, pv = pv_n, c
    me.timer = mp.add_timeout(PREVIEW_WAIT, function()
      if pv ~= me then return end
      me.timer = nil
      host('doga-preview', me.path, tostring(me.t), tostring(me.pw), tostring(me.ph), tostring(me.n))
    end)
  end
  mp.register_script_message('doga-preview-frame', function(n, addr)
    if not pv or pv.timer or tonumber(n) ~= pv.n then return end
    pv.up = true
    local q = pv.pw / pv.w
    local top = math.min(pv.ph - 1, math.ceil(pv.top * q))
    mp.command_native({ 'overlay-add', PREVIEW_ID, pv.x, pv.y, '&' .. addr, top * pv.pw * 4, 'bgra',
      pv.pw, math.max(1, math.min(pv.ph - top, r(pv.vh * q))), pv.pw * 4, pv.w, pv.vh })
    host('doga-preview-next', n)
  end)
  -- It has shown enough (see src/preview.rs): the still picture again. `pv` stays, or it would begin anew.
  mp.register_script_message('doga-preview-end', function(n)
    if not pv or tonumber(n) ~= pv.n or not pv.up then return end
    mp.command_native({ 'overlay-remove', PREVIEW_ID })
    pv.up = false
  end)
  -- Android: the app left the screen
  mp.register_script_message('doga-away', function()
    L.held = nil
    if L.on then render() end
    st.save_all() -- Android may end the app any time now
  end)

  ------------------------------------------------------------------ drawing
  -- how far a video got: is it playing now, watched, the part seen (nil if not started), a line of text
  local function state(path)
    local rec = recent_for(path)
    local cur = not st.idle and path == st.path
    local seen = rec and (rec.watched or rec.seen) and not cur
    local pos, dur = rec and rec.pos or 0, rec and rec.dur or 0
    if cur and st.dur > 0 then pos, dur = st.pos, st.dur end
    local part = not seen and pos > 5 and dur > 0 and math.min(1, pos / dur) or nil
    local times = short_time(pos) .. ' / ' .. short_time(dur)
    local meta = cur and K.upper(tr('Now||this video is playing')) .. ' · ' .. times or seen and tr('Watched') or part and times or (path:match('%.(%w+)$') or ''):upper()
    return cur, seen, part, meta, part and math.floor(pos) or -10
  end
  local function tick(x, y, clip)
    local k = 18 * st.s / 24
    stroke(poly({ x + 5 * k, y + 12.5 * k, x + 9.5 * k, y + 17 * k, x + 19 * k, y + 7.5 * k, x + 9.5 * k, y + 17 * k }), T.muted, 1.75 * k, 0, clip)
  end

  -- The Library's bar: a button per menu, in the accent colour where it narrows the list down. A
  -- wide window spells out what is picked.
  local function draw_bar(y, h)
    local s, W = st.s, st.w
    local narrow = W < 600 * s
    local o, sel = opt(), all_groups().sel
    local pad, gap, bh = (narrow and 9 or 12) * s, (narrow and 6 or 8) * s, 30 * s
    local x, by = (narrow and 12 or 24) * s, y + (h - 30 * s) / 2
    local sort
    for _, e in ipairs(SORTS) do if e[1] == o.sort then sort = tr(e[2]) end end
    local any = false
    local menus = { { 'sort', tr('Sort||order of a list') }, { 'dirs', tr('Directories') }, { 'types', tr('Type||of files') }, { 'status', tr('Status||watched or not') } }
    local need = 0
    for _, b in ipairs(menus) do
      local p = sel[b[1]]
      if not narrow then b[2] = b[1] == 'sort' and tr('Sort: {order}', { order = sort }) or p and fit(table.concat(p, ', '), 240 * s, 13 * s) or b[2] end
      need = need + text_w(b[2], 13 * s)
    end
    -- the letters are smaller where there's no room for all four
    local z = 13 * math.min(1, (W - 2 * x - 4 * (2 * pad + 13 * s) - 3 * gap) / need)
    for _, b in ipairs(menus) do
      local kind, label, p = b[1], b[2], sel[b[1]]
      any = any or p ~= nil
      local tw = text_w(label, z * s)
      local w = tw + 2 * pad + 13 * s
      local on = p or kind == 'sort' and o.sort ~= 'folder'
      local hot = (not st.cm and within(x, y, w, h)) or (st.cm and st.cm.lib == kind)
      fill(cut(x, by, w, bh, 4 * s), hot and T.surface2 or T.surface1)
      stroke(cut(x, by, w, bh, 4 * s), on and T.accent or hot and T.lineStrong or T.line, 1 * s)
      txt(x + pad, by + bh / 2, label, { size = z, weight = 500, color = on and T.accentBright or T.ink })
      local cx, cy = x + w - pad - 2 * s, by + bh / 2
      stroke(poly({ cx - 3.5 * s, cy - 1.5 * s, cx, cy + 2 * s, cx + 3.5 * s, cy - 1.5 * s, cx, cy + 2 * s }), on and T.accentBright or T.muted, 1.5 * s)
      zone('lib-menu', x - gap / 2, y, w + gap, h, { kind = kind, x = x })
      x = x + w + gap
    end
    if not any then return end
    local label = not narrow and tr('Show all||videos') or nil
    local w = label and text_w(label, 13 * s) + 32 * s or 28 * s
    if x + w > W - 4 * s then return end -- each menu's first line does it too
    local col = not st.cm and within(x, y, w, h) and T.ink or T.muted
    icon('close', x + 4 * s, by + bh / 2 - 8 * s, 16 * s, col)
    if label then txt(x + 26 * s, by + bh / 2, label, { size = 13, weight = 500, color = col }) end
    zone('lib-reset', x - gap / 2, y, w + gap, h)
  end

  -- everything below the header is drawn into a = { x0, w, y, h, clip, resting }
  -- Library: big pictures. Returns the height of it all.
  local function draw_cards(a)
    local s = st.s
    local g = 16 * s
    local cols = a.w < 600 * s and 2 or math.max(2, math.min(5, math.floor(a.w / (260 * s))))
    if a.w < 300 * s then cols = 1 end
    local pad = (a.w < 600 * s and 12 or 24) * s
    if a.w < 600 * s then g = 10 * s end
    local w = math.min(1024, math.floor((a.w - 2 * pad - (cols - 1) * g) / cols / 2) * 2)
    local h = r(w * 9 / 32) * 2
    -- a phone's pixels are tiny: pictures at up to 480 across look the same and scroll lighter
    local pw, ph = w, h
    if OPT.android and w > 480 then pw, ph = 480, 270 end
    local rh = h + 68 * s
    local function head_of(grp) return (grp.name and 44 or 8) * s end
    local function files_of(grp) return grp.closed and {} or grp.files end
    local total = 0
    local tops = {}
    for i, grp in ipairs(all_groups()) do
      tops[i] = total
      total = total + head_of(grp) + math.ceil(#files_of(grp) / cols) * rh
    end
    total = total + 16 * s
    L.scroll = math.max(0, math.min(L.scroll, math.max(0, total - a.h)))
    if st.telling then
      local all = {}
      for i, grp in ipairs(groups) do
        if grp.name then all[#all + 1] = { group = grp, top = tops[i], h = head_of(grp) } end
        for k, it in ipairs(files_of(grp)) do
          all[#all + 1] = { it = it, top = tops[i] + head_of(grp) + math.floor((k - 1) / cols) * rh, h = rh, meta = select(4, state(it.path)) }
        end
      end
      st.tell_rows('lib-row', all, 0, a.h)
    end
    for i, grp in ipairs(groups) do
      local gy = a.y + tops[i] - L.scroll
      local files, head = files_of(grp), head_of(grp)
      local n = math.ceil(#files / cols)
      if gy >= a.y + a.h then break end
      if gy + head + n * rh > a.y then
        local hy0, hy1 = math.max(gy, a.y), math.min(gy + head, a.y + a.h)
        if grp.name and hy1 > hy0 then -- the heading, which closes and opens the folder
          local hot = not st.cm and within(a.x0, hy0, a.w, hy1 - hy0)
          local cx, cy, d = a.x0 + pad + 5 * s, gy + 26 * s, 4 * s
          stroke(grp.closed and poly({ cx - d / 2, cy - d, cx + d / 2, cy, cx - d / 2, cy + d, cx + d / 2, cy })
            or poly({ cx - d, cy - d / 2, cx, cy + d / 2, cx + d, cy - d / 2, cx, cy + d / 2 }), hot and T.accentBright or T.muted, 1.75 * s, 0, a.clip)
          local nx = a.x0 + pad + 20 * s
          local name = fit(grp.name, a.w - 2 * pad - 80 * s, 15 * s)
          txt(nx, cy, name, { size = 15, weight = 600, color = grp.closed and not hot and T.muted or T.ink, extra = a.clip })
          txt(nx + text_w(name, 15 * s) + 12 * s, cy, tostring(#grp.files), { size = 12, mono = true, weight = 500, color = T.muted, extra = a.clip })
          zone('lib-group', a.x0, hy0, a.w, hy1 - hy0, { g = grp })
        end
        local first = math.max(0, math.floor((a.y - gy - head) / rh))
        local last = math.min(n - 1, math.floor((a.y + a.h - gy - head) / rh))
        for k = first * cols + 1, math.min(#files, (last + 1) * cols) do
          local it = files[k]
          local x = r(a.x0 + pad + (k - 1) % cols * (w + g))
          local y = r(gy + head + math.floor((k - 1) / cols) * rh)
          local vy0, vy1 = math.max(y, a.y), math.min(y + rh - 8 * s, a.y + a.h)
          if vy1 > vy0 then
            local cur, seen, part, meta, t = state(it.path)
            if it.dir then meta = meta .. ' · ' .. it.dir end -- no heading says where it is
            local hov = not st.cm and st.inside and within(x, vy0, w, vy1 - vy0)
            if OPT.android then hov = L.held == it.path end
            if hov or cur then
              local b = 2 * s
              fill(rect(x - b, y - b, w + 2 * b, h + 2 * b), T.accent, 0, a.clip)
            end
            fill(rect(x, y, w, h), T.surface1, 0, a.clip)
            zone('lib-row', x, vy0, w, vy1 - vy0, { it = it, card = true })
            if part then
              fill(rect(x, y + h + 3 * s, w, 3 * s), T.line, 0, a.clip)
              fill(rect(x, y + h + 3 * s, r(w * part), 3 * s), T.accent, 0, a.clip)
            end
            if seen then tick(x + w - 18 * s, y + h + 8 * s, a.clip) end
            local tw = w - (seen and 24 or 0) * s
            txt(x, y + h + 20 * s, fit(clean_title(it.path), tw, 14 * s), { size = 14, weight = 500, color = seen and T.muted or T.ink, extra = a.clip })
            txt(x, y + h + 40 * s, fit(meta, w, 12 * s, true), { size = 12, mono = true, weight = 500, color = cur and T.accent or T.muted, extra = a.clip })
            t = CW.moment(it.path, t, cur)
            if hov and a.resting then
              local top = math.max(0, r(a.y) - y)
              local vh = math.min(h, r(a.y + a.h) - y) - top
              if vh > 0 then L.card = { path = it.path, t = t, w = w, h = h, pw = pw, ph = ph, x = x, y = y + top, top = top, vh = vh } end
            end
          end
        end
      end
    end
    local x0 = r(a.x0 + pad)
    CW.sheet({ key = 'cards' .. L.gen, x = x0, w = cols * (w + g) - g, y = r(a.y), h = a.h, scroll = L.scroll, total = total,
      cw = w, ch = h, pw = pw, ph = ph, list = function(from, to)
        local l = {}
        for i, grp in ipairs(groups) do
          local top, files = tops[i] + head_of(grp), files_of(grp)
          if top > to then break end
          local n = math.ceil(#files / cols)
          if top + n * rh > from then
            local k0 = math.max(0, math.floor((from - top) / rh)) * cols + 1
            for k = k0, math.min(#files, (math.floor((to - top) / rh) + 1) * cols) do
              local path = files[k].path
              local cur, _, _, _, t = state(path)
              l[#l + 1] = { path = path, t = CW.moment(path, t, cur), x = (k - 1) % cols * (w + g), y = top + math.floor((k - 1) / cols) * rh }
            end
          end
        end
        return l
      end })
    return total
  end

  -- Directories: a list. Returns the height of it all.
  local function draw_list(a, items, tail)
    local s = st.s
    local cw = math.min(a.w, 1200 * s) -- two comfortable columns at most
    local x0 = r(a.x0 + (a.w - cw) / 2)
    local cols = cw >= 700 * s and 2 or 1
    local rw, rh = cw / cols, ROW * s
    local total = math.ceil(#items / cols) * rh + tail
    L.scroll = math.max(0, math.min(L.scroll, math.max(0, total - a.h)))
    local bw, bh = r(PW * s / 2) * 2, r(PH * s / 2) * 2
    local pics = false
    if st.telling then
      local all = {}
      for i, it in ipairs(items) do
        all[i] = { it = it, top = math.floor((i - 1) / cols) * rh, h = rh, meta = it.kind == 'file' and select(4, state(it.path))
          or it.gone and tr('Can’t be reached right now') or it.n and count(it.n) or nil }
      end
      st.tell_rows('lib-row', all, 0, a.h)
    end
    local first = math.floor(L.scroll / rh) * cols + 1
    local last = math.min(#items, math.ceil((L.scroll + a.h) / rh) * cols)
    for i = first, last do
      local it = items[i]
      local x, y = r(x0 + (i - 1) % cols * rw), a.y + math.floor((i - 1) / cols) * rh - L.scroll
      local vy0, vy1 = math.max(y, a.y), math.min(y + rh, a.y + a.h)
      if vy1 > vy0 then
        local cur, seen, part, meta, t
        if it.kind == 'file' then cur, seen, part, meta, t = state(it.path) end
        if cur or (not st.cm and within(x, vy0, rw, vy1 - vy0)) then fill(rect(x + 4 * s, y, rw - 8 * s, rh), T.surface2, 0, a.clip) end
        zone('lib-row', x, vy0, rw, vy1 - vy0, { it = it })
        local px, py = r(x + 16 * s), r(y + 7 * s)
        local tx, right = px + bw + 12 * s, x + rw - 16 * s -- where the text starts and ends
        if it.kind == 'file' then
          fill(rect(px, py, bw, bh), T.surface1, 0, a.clip)
          if part then
            fill(rect(px, py + bh + 3 * s, bw, 2 * s), T.line, 0, a.clip)
            fill(rect(px, py + bh + 3 * s, r(bw * part), 2 * s), T.accent, 0, a.clip)
          end
          if seen then tick(right - 18 * s, y + 27 * s, a.clip); right = right - 28 * s end
          txt(tx, y + 26 * s, fit(clean_title(it.path), right - tx, 14 * s), { size = 14, color = seen and T.muted or T.ink, extra = a.clip })
          txt(tx, y + 47 * s, meta, { size = 12, mono = true, weight = 500, color = cur and T.accent or T.muted, extra = a.clip })
          CW.moment(it.path, t, cur)
          pics = true
        else
          fill(cut(px, py, bw, bh, 6 * s), T.surface1, 0, a.clip)
          local ix, iy = px + bw / 2 - 12 * s, py + bh / 2 - 12 * s
          stroke(poly({ ix + 3.5 * s, iy + 5.5 * s, ix + 10 * s, iy + 5.5 * s, ix + 12 * s, iy + 8 * s, ix + 20.5 * s, iy + 8 * s,
            ix + 20.5 * s, iy + 18.5 * s, ix + 3.5 * s, iy + 18.5 * s }), it.gone and T.muted or T.accent, 1.75 * s, 0, a.clip)
          right = right - 28 * s
          local cy = y + rh / 2
          if it.kind == 'root' then
            local cx = right + 18 * s
            for _, d in ipairs({ 1, -1 }) do
              stroke(poly({ cx - 5 * s, cy - 5 * s * d, cx + 5 * s, cy + 5 * s * d }), T.muted, 1.5 * s, 0, a.clip)
            end
            zone('lib-remove', x + rw - 56 * s, vy0, 56 * s, vy1 - vy0, { it = it })
          else
            stroke(poly({ right + 14 * s, cy - 5 * s, right + 19 * s, cy, right + 14 * s, cy + 5 * s, right + 19 * s, cy }), T.muted, 1.5 * s, 0, a.clip)
          end
          meta = it.gone and tr('Can’t be reached right now') or it.n and count(it.n) or nil
          if it.kind == 'root' then meta = (meta and meta .. ' · ' or '') .. it.path end
          txt(tx, y + (meta and 26 or 36) * s, fit(it.name, right - tx, 14 * s), { size = 14, weight = 500, extra = a.clip })
          local z = it.gone and st.small(meta, right - tx, 12) or 12
          if meta then txt(tx, y + 47 * s, fit(meta, right - tx, z * s), { size = z, color = T.muted, extra = a.clip }) end
        end
      end
    end
    if pics then
      local at = L.stack[#L.stack]
      CW.sheet({ key = 'list' .. L.gen .. at.dir, x = r(x0 + 16 * s), w = (cols - 1) * r(rw) + bw, y = r(a.y), h = a.h, scroll = L.scroll, total = total,
        cw = bw, ch = bh, pw = bw, ph = bh, list = function(from, to)
          local l = {}
          for i = math.max(0, math.floor(from / rh)) * cols + 1, math.min(#items, math.ceil(to / rh) * cols) do
            local it = items[i]
            if it.kind == 'file' then
              local cur, _, _, _, t = state(it.path)
              l[#l + 1] = { path = it.path, t = CW.moment(it.path, t, cur), x = (i - 1) % cols * rw, y = math.floor((i - 1) / cols) * rh + 7 * s }
            end
          end
          return l
        end })
    end
    return total, x0, cw
  end

  function L.draw()
    local s, W, H = st.s, st.w, st.h
    fill(rect(0, 0, W, H), T.surface0)
    zone('lib', 0, 0, W, H)
    -- a folder that is gone since the last scan: back to one that isn't
    while not L.pick and not L.scanning and #L.stack > 0 do
      local c = L.stack[#L.stack]
      if inside(c.root, c.dir).n > 0 then break end
      table.remove(L.stack)
      L.scroll = c.back
    end
    local pick = L.pick
    local at = not pick and L.tab == 'directories' and L.stack[#L.stack] or nil
    local items, title, sub
    if pick then
      items, title = pick.items or {}, pick.path and pick.name or tr('Add a directory')
      sub = not pick.path and tr('Where is it?||the folder to add') or not pick.items and ''
        or (pick.videos or 0) > 0 and trn('{n} videos here', pick.videos) or tr('Open a folder, or add this one')
    elseif at then
      local v = inside(at.root, at.dir)
      items, title, sub = v.items, at.name, count(v.n)
    else
      items = {}
      for i, d in ipairs(dirs) do
        local f = found[d.path]
        items[i] = { kind = 'root', name = d.name or basename(d.path), path = d.path, n = f and #f.files, gone = f and not f.ok }
      end
      local g = all_groups()
      sub = #dirs == 0 and tr('Your own folders, all in one place')
        or L.tab == 'library' and g.n < g.total and trn('{part} of {n} videos', g.total, { part = g.n }) or count(g.total)
    end
    if L.scanning and not pick then sub = L.scanning > 0 and trn('Scanning… {n} found', L.scanning) or tr('Scanning…') end

    -- header: back, the two tabs (or the folder's name), what can be done here
    fill(rect(0, 0, W, HEAD * s), T.surface1)
    fill(rect(0, HEAD * s, W, 1 * s), T.line)
    if within(8 * s, 12 * s, 40 * s, 40 * s) then fill(rect(8 * s, 12 * s, 40 * s, 40 * s), T.surface2) end
    local ax, ay = 28 * s, 32 * s
    stroke(poly({ ax + 3 * s, ay - 7 * s, ax - 4 * s, ay, ax + 3 * s, ay + 7 * s, ax - 4 * s, ay }), T.ink, 1.75 * s)
    zone('lib-up', 0, 0, 52 * s, HEAD * s)
    local rx, by = W - 16 * s, 16 * s
    -- the two buttons go under the header where the tabs leave them no room (a phone held upright)
    if not pick and not at and #dirs > 0 then
      local px = W < 600 * s and 15 or 18
      local need = text_w(tr('Library') .. tr('Directories'), px * s) + text_w(tr('Add||a folder') .. tr('Scan||folders for videos'), 13 * s) + (56 + 32 + 20 + 64 + 32) * s
      if need > W then by = HEAD * s + 8 * s end
    elseif pick and pick.path then
      local room = W - (56 + 16 + 32 + 12) * s - text_w(tr('Add this folder'), 13 * s)
      if text_w(title, 18 * s) > room or text_w(sub, 12 * s) > room then by = HEAD * s + 8 * s end
    end
    if pick then
      if pick.path then rx = rx - sbutton('', 'lib-here', rx, by, tr('Add this folder'), nil, true) - 12 * s end
      if by > HEAD * s then rx = W - 16 * s end
    elseif #dirs > 0 then
      if not at then rx = rx - sbutton('', 'lib-add', rx, by, tr('Add||a folder'), nil, true) - 8 * s end
      rx = rx - sbutton('', 'lib-scan', rx, by, tr('Scan||folders for videos')) - 12 * s
      if by > HEAD * s then rx = W - 16 * s end
    end
    local tx = 56 * s
    if title then
      txt(tx, 23 * s, fit(title, rx - tx, 18 * s), { size = 18, weight = 600 })
      tx = tx + text_w(title, 18 * s)
    else
      local px = W < 600 * s and 15 or 18
      for _, tb in ipairs({ { 'library', tr('Library') }, { 'directories', tr('Directories') } }) do
        local on = L.tab == tb[1]
        local tw = text_w(tb[2], px * s)
        local hov = within(tx - 8 * s, 0, tw + 16 * s, HEAD * s)
        txt(tx, 22 * s, tb[2], { size = px, weight = 600, color = (on or hov) and T.ink or T.muted })
        if on then fill(rect(tx, 34 * s, tw, 2 * s), T.accent) end
        zone('lib-tab', tx - 8 * s, 0, tw + 16 * s, HEAD * s, { tab = tb[1] })
        tx = tx + tw + 20 * s
      end
    end
    local z = st.small(sub, rx - 56 * s, 12)
    txt(56 * s, 48 * s, fit(sub, rx - 56 * s, z * s), { size = z, color = T.muted })
    if rx - tx > 120 * s then kctx():motif(rx - 84 * s, 28 * s, 72 * s, 8 * s, T.lineStrong) end

    local y = HEAD * s + 8 * s + (by > HEAD * s and 40 * s or 0)
    -- a text with a button under it; returns the button's right edge, and how much higher than 80 px
    -- the two are where the text needs more lines
    local function note(x, ny, w, line, id, label, primary)
      local lines = wrap(line, w, 14 * s, 4)
      for i, l in ipairs(lines) do txt(x, ny + (18 * i - 2) * s, l, { size = 14, color = T.muted }) end
      local bw = text_w(label, 13 * s) + 32 * s
      sbutton('', id, x + bw, ny + (18 + 18 * #lines) * s, label, nil, primary)
      return x + bw, 18 * (#lines - 1) * s
    end
    if not pick and #dirs == 0 then
      local bx, more = note(16 * s, y + 8 * s, W - 32 * s, tr('Add a folder and Dōga shows every video in it.'), 'lib-add', tr('Add a directory'), true)
      if OPT.android then
        local all = tr('Scan the whole phone')
        local right, ay = bx + 8 * s + text_w(all, 13 * s) + 32 * s, y + 44 * s + more
        if right > W - 16 * s then right, ay = 16 * s + text_w(all, 13 * s) + 32 * s, ay + 40 * s end
        sbutton('', 'lib-all', right, ay, all)
      end
      return
    end
    if OPT.android and L.access == false and not pick then
      local _, more = note(16 * s, y, W - 32 * s, tr('Android isn’t letting Dōga see your videos.'), 'lib-allow', tr('Allow||access to files'), true)
      y = y + 80 * s + more
    end

    if not pick and L.tab == 'library' and all_groups().total > 0 then
      draw_bar(y - 4 * s, 44 * s)
      y = y + 44 * s
    end

    -- nothing starts to play under the pointer while the list moves
    local resting = mp.get_time() - L.moved > 0.15
    if not resting and not L.timer then
      L.timer = mp.add_timeout(0.2, function() L.timer = nil; if L.on then render() end end)
    end
    local a = { x0 = 0, w = W, y = y, h = H - y, resting = resting,
      clip = string.format('\\clip(%d,%d,%d,%d)', 0, r(y), r(W), r(H)) }
    local total
    if not pick and L.tab == 'library' then
      if all_groups().n == 0 then
        if groups.total > 0 then note(16 * s, y + 8 * s, W - 32 * s, tr('No videos like that here.'), 'lib-reset', tr('Show all||videos'), true)
        elseif not L.scanning then txt(16 * s, y + 24 * s, fit(tr('No videos found in your directories.'), W - 32 * s, 14 * s), { size = 14, color = T.muted }) end
        L.scroll = 0
        return
      end
      total = draw_cards(a)
    else
      -- last thing on the first page: what the Videos permission alone doesn't show
      local more = OPT.android and not at and not pick and L.access and st.files == false
      local missing = tr('Some videos missing? Android hides a few kinds.')
      local tail = more and (78 + 18 * #wrap(missing, math.min(a.w, 1200 * s) - 32 * s, 14 * s, 4)) * s or 16 * s
      local x0, cw
      total, x0, cw = draw_list(a, items, tail)
      local ny = y + total - tail - L.scroll + 12 * s
      if more and ny >= y and ny + tail - 24 * s <= H then
        note(x0 + 16 * s, ny, cw - 32 * s, missing, 'lib-files', tr('Allow all files'))
      end
    end
    if total > a.h then -- thin scroll indicator
      local sh = math.max(24 * s, a.h * a.h / total)
      fill(rect(W - 5 * s, y + (a.h - sh) * L.scroll / (total - a.h), 3 * s, sh), T.lineStrong)
    end
  end
end)()

---------------------------------------------------------------------------
-- Input
---------------------------------------------------------------------------
local function seek_drag_update(final)
  local d = st.drag
  local t = math.max(0, math.min(1, (st.mx - d.sx) / d.sw)) * st.dur
  d.t = t
  local now = mp.get_time()
  if final then
    mp.commandv('seek', t, 'absolute+exact')
  elseif now - (d.last or 0) > 0.04 then
    d.last = now
    mp.commandv('seek', t, 'absolute+keyframes')
  end
end

local function vol_drag_update(d)
  local v = math.max(0, math.min(1, (st.mx - d.x) / d.w)) * 100
  mp.set_property_number('volume', r(v))
end

local function row_slot()
  local s = st.s
  local ly = st.panel_y + TOP_H * s + 4 * s
  local slot = math.floor((st.my - ly + st.scroll) / (ROW_H * s) + 0.5) + 1
  return math.max(1, math.min(#st.playlist + 1, slot))
end

-- The playlist and the details open and close; a screen reader says so, and where the keyboard goes.
function st.show_panel(open)
  st.panel = open; apply_margin(); save_settings()
  if not st.say then return end
  if open then st.reader.into('pl-') else st.reader.out('playlist') end
  st.say(open and tr('Playlist open. Tab goes into it.') or tr('Playlist closed'))
end
function st.show_info(open)
  st.info = open
  if not st.say or st.idle then return end
  if not open then st.say(tr('Info closed')); return end
  local state, detail = signal_state()
  st.say(tr('Info open. The keys stay with the video.') .. ' ' .. tr(state) .. (detail ~= '' and ', ' .. detail or ''))
end
-- A jump by hand: a screen reader says where the video is now, once the last of several is over.
do
  local timer, n = nil, 0
  function st.jumped()
    if not st.say or st.idle then return end
    if timer then timer:kill() end
    local waits = 0
    local function tell()
      timer = nil
      if mp.get_property_bool('seeking') and waits < 20 then
        waits = waits + 1
        timer = mp.add_timeout(0.1, tell)
        return
      end
      local at = mp.get_property_number('time-pos')
      if st.idle or not at then return end
      at, n = math.max(0, math.floor(at)), n + 1
      st.say(at >= 3600 and string.format('%d:%02d:%02d', math.floor(at / 3600), math.floor(at / 60) % 60, at % 60)
        or string.format('%d:%02d', math.floor(at / 60), at % 60), 'at ' .. n)
      render()
    end
    timer = mp.add_timeout(0.35, tell) -- (a key that is held comes again sooner)
  end
end
function st.seek(by) mp.commandv('no-osd', 'seek', by); st.jumped() end

local ACTIONS = {
  play = function() st.play_pause() end,
  back = function() st.seek(-cfg.seek_step) end,
  fwd = function() st.seek(cfg.seek_step) end,
  mute = function() mp.commandv('cycle', 'mute') end,
  full = function() mp.commandv('cycle', 'fullscreen') end,
  info = function() st.show_info(not st.info) end,
  playlist = function() st.show_panel(not st.panel) end,
  ['pl-close'] = function() st.show_panel(false) end,
  ['pl-open'] = function() mp.commandv('script-message-to', 'main', 'doga-open') end,
  ['idle-open'] = function() mp.commandv('script-message-to', 'main', 'doga-open') end,
  ['chip-audio'] = function() st.menu = st.menu ~= 'chip-audio' and 'chip-audio' or nil end,
  ['chip-sub'] = function() st.menu = st.menu ~= 'chip-sub' and 'chip-sub' or nil end,
  ['files-access'] = function() st.menu = nil; mp.commandv('script-message-to', 'main', 'doga-files-access') end,
  trk = function(z)
    if z.data.kind == 'audio' then
      pick_track('audio', z.data.id)
      for _, t in ipairs(tracks_of('audio')) do if t.id == z.data.id then show_track_osd('audio', t) end end
    else
      if z.data.id == 'no' then pick_track('sub', 'no'); show_track_osd('sub', nil)
      else
        pick_track('sub', z.data.id)
        for _, t in ipairs(tracks_of('sub')) do if t.id == z.data.id then show_track_osd('sub', t) end end
      end
    end
  end,
  recent = function(z) mp.commandv('loadfile', z.data.path, 'replace') end,
  ['lib-open'] = function(z) st.L.open(z.data.tab) end,
  ['recent-clear'] = function() st.clear_recent() end,
  ['pl-tab'] = function(z) st.tab = z.data.tab end,
  ['cw-row'] = function(z)
    if st.idle or z.data.path ~= st.path then mp.commandv('loadfile', z.data.path, 'replace') end
  end,
  ['cw-sort'] = function(z) CW.menu('sort', z) end,
  ['cw-clear'] = function(z) CW.menu('clear', z) end,
  ['cw-prev'] = function(z) CW.menu('prev', z) end,
  update = function() start_update() end,
  ['start-over'] = function() st.resumed = nil; mp.commandv('seek', 0, 'absolute') end,
  ['error-card'] = function() st.error = nil end,
  ['ended'] = function() open_settings('Problems') end,
  skip = function(z)
    local nxt = st.chapters[z.data.i + 2]
    if nxt then
      mp.commandv('seek', nxt.time, 'absolute')
      st.jumped()
    elseif (mp.get_property_number('playlist-pos') or 0) + 1 < (mp.get_property_number('playlist-count') or 0) then
      -- the ending was all that was left: this one counts as watched
      st.finished = true
      if st.last_good then st.last_good.pos = st.last_good.dur end
      mp.commandv('playlist-next')
    else
      mp.commandv('seek', math.max(0, st.dur - 0.5), 'absolute')
    end
  end,
}

-- Clicks on the picture itself do what Settings › Mouse says.
function st.click(what)
  if what == 'pause' then st.play_pause()
  elseif what == 'full' then mp.commandv('cycle', 'fullscreen')
  elseif what == 'mute' then mp.command('script-binding doga/mute') end
end
function st.double_gap() return (mp.get_property_number('input-doubleclick-time', 300) or 300) / 1000 end
function st.one_click()
  if OPT.android or st.idle or cfg.click_one == 'none' then return end
  if st.click_timer then st.click_timer:kill(); st.click_timer = nil end
  if cfg.click_two == 'none' then return st.click(cfg.click_one) end
  -- Only once it's clear that no second click follows: a double-click mustn't do both.
  st.click_timer = mp.add_timeout(st.double_gap() + 0.02, function()
    st.click_timer = nil
    if not (st.idle or st.settings or st.cm or st.menu or st.L.on) then st.click(cfg.click_one) end
  end)
end

local function on_left(e)
  msg.debug('left', e.event, st.mx, st.my)
  if e.event == 'down' then
    skip_intro()
    if st.say then st.reader.leave() end -- the mouse is used: Enter and the arrows are the video's again
  end
  if e.event == 'down' or e.event == 'press' then
    render() -- make sure zones match what's on screen
    local z = hit()
    local now = mp.get_time()
    -- a click that closes or uses a menu must not count as half of a double click
    if st.settings or st.cm or st.menu or st.L.on then st.menu_click = now end
    if st.settings then
      if st.capture and not (z and z.id == 'set-key') then stop_capture() end
      if z and SET_ACT[z.id] then SET_ACT[z.id](z)
      elseif z and ACTIONS[z.id] then ACTIONS[z.id](z) end
      render()
      return
    end
    if st.cm then
      if z and z.id == 'cm-step' then st.cm_step(z)
      elseif z and z.id == 'cm-item' then cm_activate(z)
      elseif not (z and z.id == 'cm') then st.cm = nil end -- click outside just closes it
      render()
      return
    end
    if st.L.on then st.L.left(e, z); render(); return end
    if st.menu and not (z and (z.id == 'trk' or z.id == 'menu' or z.id == 'chip-audio' or z.id == 'chip-sub' or z.id == 'files-access')) then
      st.menu = nil; render(); return
    end
    if OPT.android and not st.idle then
      -- touch: a tap on the picture shows the controls, another hides them; using them keeps them up
      if not z then
        st.touch_until = controls_visible(now) and 0 or now + 4
        render()
        return
      end
      st.touch_until = now + 4
    end
    if not z then st.one_click(); return end
    if z.id == 'seek' and st.dur > 0 then
      st.drag = { id = 'seek', sx = z.data.sx, sw = z.data.sw, t = st.pos }
      seek_drag_update(false)
    elseif z.id == 'vol' then
      st.drag = { id = 'vol', x = z.data.x, w = z.data.w }
      vol_drag_update(st.drag)
    elseif z.id == 'pl-row' then
      local s = st.s
      local ly = st.panel_y + TOP_H * s + 4 * s
      local row_y = ly + (z.data.i - 1) * ROW_H * s - st.scroll
      st.drag = { id = 'row', from = z.data.i, y0 = st.my, grab = st.my - row_y, moved = false }
      if st.last_click.id == z.data.i and now - st.last_click.t < 0.4 then
        st.drag = nil
        mp.commandv('playlist-play-index', z.data.i - 1)
      end
      st.last_click = { t = now, id = z.data.i }
    elseif ACTIONS[z.id] then
      ACTIONS[z.id](z)
    end
    if e.event == 'press' and st.drag then
      if st.drag.id == 'seek' then seek_drag_update(true) end
      st.drag = nil
    end
    render()
  elseif e.event == 'up' then
    if st.L.on then st.L.left(e); render(); return end
    local d = st.drag
    st.drag = nil
    if d and d.id == 'seek' then
      st.drag = d; seek_drag_update(true); st.drag = nil
    elseif OPT.android and d and d.id == 'row' and not d.moved then
      -- touch: a tap on an episode plays it (a mouse double-clicks)
      if d.from - 1 ~= mp.get_property_number('playlist-pos', -1) then mp.commandv('playlist-play-index', d.from - 1) end
    elseif d and d.id == 'row' and d.moved and d.to then
      local from, to = d.from, d.to
      if to ~= from and to ~= from + 1 then
        mp.commandv('playlist-move', from - 1, to - 1)
      end
    end
    render()
  end
end

mp.add_forced_key_binding('MBTN_LEFT', 'doga-left', on_left, { complex = true })

mp.observe_property('mouse-pos', 'native', function(_, m)
  if not m then return end
  local moved = m.x ~= st.mx or m.y ~= st.my
  st.mx, st.my, st.inside = m.x, m.y, m.hover
  if moved then st.last_move = mp.get_time() end
  local d = st.drag
  if d then
    if d.id == 'seek' then seek_drag_update(false)
    elseif d.id == 'vol' then vol_drag_update(d)
    elseif d.id == 'row' then
      if math.abs(st.my - d.y0) > 4 * st.s then d.moved = true end
      if d.moved then d.to = row_slot() end
    end
  end
  request_render()
end)

local function in_panel()
  if not st.panel then return false end
  if st.sheet_top() then return st.my >= st.panel_y end
  return st.mx >= st.w - panel_w()
end
local function change_volume(delta)
  local v = math.max(0, math.min(150, (mp.get_property_number('volume') or 100) + delta))
  mp.set_property_number('volume', v)
  if mp.get_property_bool('mute') then mp.set_property_bool('mute', false) end
  osd('vol', tr('Volume'), nil, nil, { bar = r(v) })
end

st.change_volume = change_volume

mp.add_key_binding(nil, 'cycle-audio', function() cycle('audio', 1) end)
mp.add_key_binding(nil, 'cycle-audio-back', function() cycle('audio', -1) end)
mp.add_key_binding(nil, 'cycle-sub', function() cycle('sub', 1) end)
mp.add_key_binding(nil, 'cycle-sub-back', function() cycle('sub', -1) end)
mp.add_key_binding(nil, 'vol-up', function() change_volume(5) end, { repeatable = true })
mp.add_key_binding(nil, 'vol-down', function() change_volume(-5) end, { repeatable = true })
-- Touch: a vertical swipe scrolls what is under the finger by the distance it moved (pixels).
-- Over the picture it does nothing (no hidden volume gesture).
-- A flick keeps going by itself; it is told to stop once there is nothing left to scroll.
-- Steps that arrive while a redraw is running are added up, so the list never lags behind the
-- finger working through them one by one.
do
  local sum, flicked, timer = 0, false, nil
  local function at() return (st.settings and st.settings.scroll or 0) + st.L.scroll + CW.scroll + st.scroll end
  local function apply()
    local dy, flick, was = sum, flicked, at()
    sum, flicked, timer = 0, false, nil
    local function stop() if flick then mp.commandv('script-message-to', 'main', 'doga-scroll-end') end end
    if st.settings then st.settings.scroll = (st.settings.scroll or 0) - dy
    elseif st.cm and st.cm_scroll(0, -dy) then -- an open menu takes it
    elseif st.L.on then st.L.by(-dy)
    elseif in_panel() and st.tab == 'continue' then CW.scroll = CW.scroll - dy
    elseif in_panel() then st.scroll = st.scroll - dy
    else stop(); return end
    render()
    if dy ~= 0 and at() == was then stop() end
  end
  mp.register_script_message('doga-scroll', function(dy, flick)
    sum, flicked = sum + (tonumber(dy) or 0), flicked or flick ~= nil
    timer = timer or mp.add_timeout(0, apply) -- timers wait until no message is left
  end)
end
mp.add_key_binding(nil, 'wheel-up', function()
  if st.cm and (st.cm_step(hit(), 5) or st.cm_scroll(-2)) then render(); return end
  if st.settings then st.settings.scroll = (st.settings.scroll or 0) - 56 * st.s; render(); return end
  if st.L.on then st.L.by(-96 * st.s); render(); return end
  if in_panel() and st.tab == 'continue' then CW.scroll = CW.scroll - CW.ROW * st.s; render()
  elseif in_panel() then st.scroll = st.scroll - ROW_H * st.s; render() else change_volume(5) end
end, { repeatable = true })
mp.add_key_binding(nil, 'wheel-down', function()
  if st.cm and (st.cm_step(hit(), -5) or st.cm_scroll(2)) then render(); return end
  if st.settings then st.settings.scroll = (st.settings.scroll or 0) + 56 * st.s; render(); return end
  if st.L.on then st.L.by(96 * st.s); render(); return end
  if in_panel() and st.tab == 'continue' then CW.scroll = CW.scroll + CW.ROW * st.s; render()
  elseif in_panel() then st.scroll = st.scroll + ROW_H * st.s; render() else change_volume(-5) end
end, { repeatable = true })
mp.add_key_binding(nil, 'mute', function()
  mp.commandv('cycle', 'mute')
  local m = mp.get_property_bool('mute')
  osd(m and 'mute' or 'vol', tr('Volume'), m and tr('muted') or nil, nil, (not m) and { bar = r(mp.get_property_number('volume') or 100) } or { off = true })
end)
-- Play / pause. A video that has played to its end stays open on its last frame, paused;
-- playing it then starts it over from the beginning.
function st.play_pause(only_play)
  if (only_play or mp.get_property_bool('pause')) and mp.get_property_bool('eof-reached') then
    mp.commandv('no-osd', 'seek', 0, 'absolute')
    mp.set_property_bool('pause', false)
  elseif only_play then
    mp.set_property_bool('pause', false)
  else
    mp.commandv('no-osd', 'cycle', 'pause')
  end
end
mp.add_key_binding(nil, 'play-pause', function() st.play_pause() end)
mp.add_key_binding(nil, 'play', function() st.play_pause(true) end)
mp.add_key_binding(nil, 'toggle-playlist', function()
  st.show_panel(not st.panel); render()
end)
-- From the host's updater (src/update.rs).
mp.register_script_message('doga-update', function(state, version, extra)
  msg.info('update:', state, version or '', extra or '')
  if state == 'available' then
    st.update = { state = 'available', version = version }
    st.update_status = nil
  elseif state == 'downloading' and st.update then
    st.update.state, st.update.pct = 'downloading', tonumber(extra) or 0
    osd('info', tr('Update||a newer Dōga'), tr('downloading {version}', { version = version }), nil, { bar = st.update.pct })
  elseif state == 'verifying' then
    osd('info', tr('Update||a newer Dōga'), tr('checking the signature'))
  elseif state == 'verified' then
    osd('info', tr('Update||a newer Dōga'), version .. ' downloaded and verified (dry run)')
    if st.update then st.update.state = 'available' end
  elseif state == 'current' then
    st.update = nil
    st.update_status = tr('Up to date (checked just now)')
    osd('info', tr('Update||a newer Dōga'), tr('Dōga is up to date'))
  elseif state == 'error' then
    local loading = st.update and st.update.state == 'downloading'
    local why = { why = version or tr('unknown error') }
    st.update_status = loading and tr('Couldn’t update: {why}', why) or tr('Couldn’t check: {why}', why)
    osd('info', tr('Update||a newer Dōga'), version or tr('failed||the update'), nil, { off = true })
    if st.update then st.update.state = 'available' end
  end
  render()
end)

mp.register_script_message('doga-panel', function(v)
  st.panel = v == 'open'; apply_margin(); save_settings(); render()
end)
mp.add_key_binding(nil, 'toggle-info', function() st.show_info(not st.info); render() end)
mp.add_key_binding(nil, 'open', function() mp.commandv('script-message-to', 'main', 'doga-open') end)
mp.add_key_binding(nil, 'cycle-theme', function()
  set_theme(theme_i + 1); save_settings()
  osd('info', tr('Theme'), THEMES[theme_i].name)
end)
mp.add_key_binding(nil, 'sub-delay-minus', function()
  mp.commandv('add', 'sub-delay', -0.05)
  osd('subs', tr('Subtitle delay'), st.seconds(mp.get_property_number('sub-delay') or 0))
end, { repeatable = true })
mp.add_key_binding(nil, 'sub-delay-plus', function()
  mp.commandv('add', 'sub-delay', 0.05)
  osd('subs', tr('Subtitle delay'), st.seconds(mp.get_property_number('sub-delay') or 0))
end, { repeatable = true })
-- A double click on the picture. Not on a control, a menu or a playlist row (rows have their own
-- double-click timer), and not when its first click closed a menu.
mp.add_key_binding(nil, 'dblclick', function()
  if OPT.android or st.idle or st.settings or st.cm or st.menu or st.L.on or st.drag or hit() then return end
  if st.menu_click and mp.get_time() - st.menu_click <= st.double_gap() then return end
  if cfg.click_two == 'none' then return end -- its two clicks have each done their own already
  if st.click_timer then st.click_timer:kill(); st.click_timer = nil end
  st.click(cfg.click_two)
end)
mp.add_key_binding(nil, 'midclick', function()
  if OPT.android or st.idle or st.settings or st.cm or st.menu or st.L.on or hit() then return end
  st.click(cfg.click_mid)
end)
mp.add_key_binding(nil, 'settings', function()
  if st.settings then close_settings() else open_settings() end
end)
mp.register_script_message('doga-settings', function() if not st.settings then open_settings() end end)
mp.add_key_binding(nil, 'audio-delay-minus', function() nudge_audio(-0.05) end, { repeatable = true })
mp.add_key_binding(nil, 'audio-delay-plus', function() nudge_audio(0.05) end, { repeatable = true })
mp.add_key_binding(nil, 'start-over', function()
  if st.idle then return end
  st.resumed = nil
  mp.commandv('seek', 0, 'absolute')
  osd('back', tr('Back to the start'), nil)
end)
-- Screenshots: the exact decoded frame (no controls; subtitles only with Shift), PNG,
-- into Pictures\Dōga (set by the host).
local function screenshot(mode)
  if st.idle then return end
  local r = mp.command_native({ 'screenshot', mode })
  local name = type(r) == 'table' and r.filename and basename(r.filename)
  if name then osd('open', tr('Screenshot'), name, tr('Pictures › Dōga'))
  else
    if mp.get_property('video-params/w') then st.problem('shot') end -- sound only has no picture to save
    osd('open', tr('Screenshot'), tr('couldn’t be saved'), nil, { off = true })
  end
end
mp.add_key_binding(nil, 'screenshot', function() screenshot('video') end)
mp.add_key_binding(nil, 'screenshot-subs', function() screenshot('subtitles') end)
-- Ctrl+C: the same exact frame (no controls, no subtitles) onto the clipboard. The host does
-- the copying and answers with doga-copied.
mp.add_key_binding(nil, 'copy-frame', function()
  if st.idle then return end
  mp.commandv('script-message-to', 'main', 'doga-copy-frame')
end)
mp.register_script_message('doga-copied', function(state, w, h)
  if state == 'ok' then osd('open', tr('Frame copied'), w .. ' × ' .. h, tr('paste it anywhere'))
  else osd('open', tr('Frame||one picture of the video'), tr('couldn’t be copied||picture'), nil, { off = true }) end
end)
-- The host switched the pictures in Explorer on or off: what is true now.
mp.register_script_message('doga-explorer', function(v)
  if v == OPT.explorer then osd('info', tr('Pictures in Explorer'), tr('couldn’t be switched'), nil, { off = true }) end
  OPT.explorer = v
  render()
end)
mp.add_key_binding(nil, 'toggle-ontop', function() set_ontop(not cfg.ontop) end)
mp.add_key_binding(nil, 'seek-back', function() st.seek(-cfg.seek_step) end, { repeatable = true })
mp.add_key_binding(nil, 'seek-fwd', function() st.seek(cfg.seek_step) end, { repeatable = true })
mp.add_key_binding(nil, 'jumped', function() st.jumped() end) -- after a jump that input.conf makes itself
mp.add_key_binding(nil, 'context-menu', function()
  if st.settings then return end
  skip_intro()
  st.menu, st.cm = nil, nil
  render() -- zones as they are without a menu, to see what is under the pointer
  local z = hit()
  if st.L.on then st.L.hold(z); render(); return end
  local e = z and z.id == 'pl-row' and st.playlist[z.data.i]
  if e then
    -- on a playlist entry: that entry's own menu. It is found again by id when clicked, in case
    -- the list changed while the menu was open. Only the list changes; the file is left alone.
    local id = e.id
    st.cm = { x = st.mx, y = st.my, row_id = id, items = {
      { label = tr('Remove from playlist'), fn = function()
        local at, newest = nil, 0
        for i, it in ipairs(st.playlist) do
          if it.id == id then at = i end
          newest = math.max(newest, it.id or 0)
        end
        if not at then return end
        -- tells the host this list was trimmed by hand, so it isn't filled from the folder again
        -- if a single entry is left (see fill_playlist)
        mp.set_property('user-data/doga/trimmed', tostring(newest))
        mp.commandv('playlist-remove', at - 1)
      end },
    } }
  else
    st.cm = { x = st.mx, y = st.my, items = cm_main() }
  end
  render()
end)
mp.add_key_binding(nil, 'escape', function()
  if st.settings then close_settings(); return end
  if st.cm then st.cm = nil
  elseif st.L.on then st.L.up()
  elseif st.menu then st.menu = nil
  elseif st.drag then st.drag = nil
  elseif st.info then st.show_info(false)
  elseif st.fs then mp.set_property_bool('fullscreen', false) end
  render()
end)
-- Android's Back: close what is open, the playlist panel last; then the video, back to the start
-- screen to pick another; on the start screen, leave the app.
mp.register_script_message('doga-back', function()
  if st.settings or st.cm or st.L.on or st.menu or st.drag or st.info then
    mp.command('script-binding doga/escape')
  elseif st.panel then
    st.panel = false; apply_margin(); save_settings(); render()
  elseif not st.idle then
    local here = st.L.back_here()
    mp.command('stop')
    if here then st.L.open() end -- picked in the Library or Directories: back there
  else
    mp.commandv('script-message-to', 'main', 'doga-leave')
  end
end)

---------------------------------------------------------------------------
-- Properties
---------------------------------------------------------------------------
-- Android: tell the app when playback starts or stops, with the title. It takes the phone's
-- audio while Dōga plays, pauses for calls and unplugged headphones, and answers media buttons.
function st.tell_playing()
  if not OPT.android then return end
  local playing = not st.idle and not st.paused
  local title = playing and (mp.get_property('media-title') or '') or (st.told_title or '')
  local key = (playing and 'yes' or 'no') .. title
  if key == st.told_playing then return end
  st.told_playing, st.told_title = key, title
  mp.commandv('script-message-to', 'main', 'doga-playing', playing and 'yes' or 'no', title)
end
-- Android: may Dōga read subtitle files other apps saved beyond .srt (.ass, .vtt…)? The app
-- answers "yes" or "no" (Android 11+; older ones never ask). Allowed while a video plays: its
-- subtitles are looked for again.
mp.register_script_message('doga-files', function(v)
  local was = st.files
  st.files = v == 'yes'
  if st.files and was == false and not st.idle then mp.commandv('rescan-external-files', 'reselect') end
  if st.files and was == false and st.L.on then st.L.scan() end
  render()
end)
if OPT.android then mp.commandv('script-message-to', 'main', 'doga-files-query') end
local function obs(name, kind, fn) mp.observe_property(name, kind, function(_, v) fn(v); request_render() end) end

obs('osd-dimensions', 'native', function(d)
  if not d then return end
  st.w, st.h = d.w, d.h
  st.mt, st.mb = d.mt or 0, d.mb or 0
  st.s = OPT.scale or math.max(1, mp.get_property_number('display-hidpi-scale') or 1)
  apply_margin()
end)
obs('display-hidpi-scale', 'number', function(v) st.s = OPT.scale or math.max(1, v or 1) end)
obs('idle-active', 'bool', function(v)
  st.idle = v and true or false
  if st.idle then refresh_continue() end
  st.tell_playing()
end)
obs('pause', 'bool', function(v)
  if st.say and v ~= nil and v ~= st.paused and not st.idle then st.say(v and tr('Paused||the video') or tr('Playing||the video')) end
  st.paused = v; st.tell_playing()
end)
obs('time-pos', 'number', function(v)
  st.pos = v or 0
  if v and st.path and not st.handle(st.path) then st.last_good = { path = st.path, pos = v, dur = st.dur, asked = st.path == st.asked } end
end)
obs('duration', 'number', function(v) st.dur = v or 0 end)
obs('demuxer-cache-time', 'number', function(v) st.cache = v or 0 end)
-- Saved once it has rested for a second, so it survives Windows shutting down with Dōga open.
do
  local timer, kept
  obs('volume', 'number', function(v)
    st.volume = v or 100
    kept = kept or st.volume -- the first one is what was read at the start
    if timer then timer:kill(); timer = nil end
    if st.volume ~= kept then timer = mp.add_timeout(1, function() timer, kept = nil, st.volume; save_settings() end) end
  end)
end
obs('mute', 'bool', function(v) st.mute = v end)
obs('fullscreen', 'bool', function(v)
  if st.say and v ~= nil and v ~= st.fs then st.say(v and tr('Fullscreen') or tr('Window||of Dōga')) end
  st.fs = v
end)
-- Save the latest rectangle on ordinary shutdown as well as after a settled move.
do
  local timer
  mp.register_script_message('doga-window', function(saved)
    if OPT.android or not saved or #saved > 160 or saved == st.placement then return end
    st.placement = saved
    if timer then timer:kill() end
    timer = mp.add_timeout(0.6, function() timer = nil; save_settings() end)
  end)
end
-- Remember maximized vs windowed for next launch (the host applies it before the window
-- exists). Fullscreen is never remembered, and changes while fullscreen don't count.
-- Debounced: closing the window briefly reports "not maximized" during teardown, so a
-- state only counts once it has held for half a second.
local max_timer
mp.observe_property('window-maximized', 'bool', function(_, v)
  if v == nil or st.fs or mp.get_property_bool('fullscreen') then return end
  local want = v and true or false
  if max_timer then max_timer:kill() end
  max_timer = mp.add_timeout(0.5, function()
    max_timer = nil
    if want ~= st.maximized and not mp.get_property_bool('fullscreen') then
      st.maximized = want
      save_settings()
    end
  end)
end)
obs('media-title', 'string', function(v) st.title = (v or ''):sub(1, 1024) end)
obs('path', 'string', function(v) st.path = v end)
obs('track-list', 'native', function(v) st.tracks = v or {} end)
obs('chapter-list', 'native', function(v) st.chapters = v or {} end)
obs('chapter', 'number', function(v) st.chapter = v end)

-- Files dropped on the window (routed by the host so we know where they landed):
-- on the playlist → inserted at that row; subtitle files → added to the current video;
-- anywhere else → they replace what's playing (and the series fills in as usual).
local SUB_EXT = { srt = true, ass = true, ssa = true, vtt = true, sub = true, sup = true, idx = true }
mp.register_script_message('doga-drop', function(x, y, list)
  local files = {}
  for f in (list or ''):gmatch('[^\n]+') do files[#files + 1] = f end
  x, y = tonumber(x) or 0, tonumber(y) or 0
  skip_intro()
  local subs, media = {}, {}
  for _, f in ipairs(files) do
    local ext = (f:match('%.([%w]+)$') or ''):lower()
    if SUB_EXT[ext] then subs[#subs + 1] = f else media[#media + 1] = f end
  end
  if #media == 0 then
    if #subs > 0 and not st.idle then
      for i, f in ipairs(subs) do mp.commandv('sub-add', f, i == 1 and 'select' or 'auto') end
      osd('subs', tr('Subtitles'), tr('added {file}', { file = basename(subs[1]) }))
    end
    return
  end
  if st.panel and not st.L.on and not st.settings and st.tab ~= 'continue' and x >= st.w - panel_w() and y >= st.panel_y and #st.playlist > 0 then
    st.mx, st.my = x, y
    local slot = row_slot()
    for i, f in ipairs(media) do mp.commandv('loadfile', f, 'insert-at', tostring(slot - 2 + i)) end
    osd('list', tr('Playlist'), #media == 1 and tr('added {file}', { file = clean_title(media[1]) }) or trn('{n} videos added', #media))
  else
    for i, f in ipairs(media) do mp.commandv('loadfile', f, i == 1 and 'replace' or 'append') end
  end
end)
obs('playlist', 'native', function(v)
  st.playlist = v or {}
  local cur
  for i, e in ipairs(st.playlist) do
    if e.current or e.playing then cur = i; break end
  end
  if cur ~= st.pl_cur then st.pl_cur = cur; st.follow = st.follow or true end
end)
mp.register_script_message('doga-series', function(j)
  st.series = j and utils.parse_json(j) or nil
  -- The series is only known now. If its remembered tracks couldn't be found by file name
  -- while the file was loading, apply them late.
  if st.path and series_done ~= st.path then series_apply(st.path, st.tracks) end
  request_render()
end)
obs('video-params', 'native', function(v)
  local img = mp.get_property_bool('current-tracks/video/image')
  if v and v.dw and v.dh and v.dh > 0 and not img then st.video = { aspect = v.dw / v.dh } else st.video = nil end
end)
mp.register_event('start-file', function() thumb_reset(); thumbs.path = nil end)
-- The launch intro runs once: on the first file-loaded, or right away if the file
-- finished loading before this script did (scripts load on their own thread).
local booted = false
local function boot_intro()
  if booted then return end
  booted = true
  if mp.get_time() - SCRIPT_T0 < 3 then
    intro.frame_t0 = mp.get_time()
    st.last_move = mp.get_time() -- show the chrome once on launch
    animate(0.75)
  end
end
mp.register_event('file-loaded', boot_intro)

-- Resume chip: the first playback-restart after a load tells us where playback began.
local check_resume = false
mp.register_event('file-loaded', function()
  st.error = nil
  st.follow = st.follow or true
  check_resume = true
end)
mp.register_event('playback-restart', function()
  if not check_resume then return end
  check_resume = false
  local p = mp.get_property_number('time-pos') or 0
  if cfg.resume and p > 5 then
    st.resumed = { pos = p, until_t = mp.get_time() + 6 }
    st.last_move = mp.get_time()
    render()
  end
end)

-- Android: a video handed over by another app without its folder can be read only once. Played, it
-- leaves the list, or "previous" would open nothing.
mp.register_event('end-file', function(e)
  for i, it in ipairs(OPT.android and mp.get_property_native('playlist') or {}) do
    if it.id == e.playlist_entry_id and st.handle(it.filename) and not it.current then
      mp.commandv('playlist-remove', i - 1)
      return
    end
  end
end)

-- A file that failed: remember which and why (the playlist carries on by itself).
mp.register_event('end-file', function(e)
  if e.reason ~= 'error' then return end
  local name
  for _, it in ipairs(st.playlist) do
    if it.id == e.playlist_entry_id then name = basename(it.filename) end
  end
  local why, word, with = friendly_error(e.file_error)
  if word and not st.blocked then st.problem(word) end
  st.error = { file = name, msg = st.blocked or why, with = with }
  msg.info('could not play a file:', e.file_error or '', '->', st.error.msg)
  osd('info', tr('Couldn’t play'), name or tr('this file'), nil, { off = true })
  if st.say then st.say(tr('Couldn’t play “{file}”', { file = name or tr('this file') }) .. '. ' .. tr(st.error.msg, with), 'error ' .. (e.playlist_entry_id or 0)) end
  render()
end)

-- Remember the monitor (debounced; the host opens the next window there).
local display_timer
mp.observe_property('display-names', 'native', function(_, v)
  local d = type(v) == 'table' and v[1] or nil
  if not d or d == '' then return end
  if display_timer then display_timer:kill() end
  display_timer = mp.add_timeout(1.0, function()
    display_timer = nil
    if d ~= cfg.display then cfg.display = d; save_settings() end
  end)
end)
mp.register_script_message('doga-demo-idle', function(v)
  st.demo_idle = v == 'on'
  intro.idle_t0 = nil
  render()
end)
-- Development: `script-message-to doga doga-bench 300 <label>` logs how many redraws ran and how
-- many reached the screen since the last call, then times rebuilding the UI as it is right now.
mp.register_script_message('doga-bench', function(n, label)
  n = tonumber(n) or 200
  local now = mp.get_time()
  local span, renders, pushes = now - bench.t0, bench.renders, bench.pushes
  -- a label starting with "prof" also samples where the time goes (LuaJIT only)
  local okp, prof = pcall(require, 'jit.profile')
  local hits, total = {}, 0
  if okp and (label or ''):find('^prof') then
    jit.off(); jit.flush() -- interpreted, so every sample lands on the function that ran
    prof.start('i1', function(th)
      local at = prof.dumpstack(th, 'f < ', 3)
      hits[at] = (hits[at] or 0) + 1; total = total + 1
    end)
  else okp = false end
  local t0 = mp.get_time()
  for _ = 1, n do render() end
  local ms = (mp.get_time() - t0) * 1000 / n
  if okp then
    prof.stop(); jit.on()
    local rows = {}
    for at, c in pairs(hits) do rows[#rows + 1] = { at, c } end
    table.sort(rows, function(a, b) return a[2] > b[2] end)
    for i = 1, math.min(25, #rows) do msg.info(string.format('  %5.1f%%  %s', rows[i][2] * 100 / total, rows[i][1])) end
  end
  msg.info(string.format('bench %s: %.3f ms per redraw (%d runs, %d bytes) · since last: %d redraws, %d drawn, %.1f s',
    label or '', ms, n, #(ov.data or ''), renders, pushes, span))
  bench.renders, bench.pushes, bench.t0 = 0, 0, mp.get_time()
end)
mp.register_event('seek', function() st.last_move = mp.get_time(); request_render() end)
mp.register_event('end-file', function()
  remember()
  if mp.get_property_bool('idle-active') then refresh_continue() end
end)
-- The host waits for this goodbye before it lets the engine go, so the last save always lands.
mp.register_event('shutdown', function()
  remember(); save_settings()
  mp.commandv('script-message-to', 'main', 'doga-bye')
end)
mp.add_periodic_timer(15, function() if not st.idle and not st.paused then remember(); st.keep_place() end end)
-- Paused, that timer rests: the place is saved once, soon after the pause and after a jump made meanwhile.
function st.keep_soon()
  if st.keep_timer then st.keep_timer:kill() end
  st.keep_timer = mp.add_timeout(2, function()
    st.keep_timer = nil
    if st.paused and not st.idle then remember(); st.keep_place() end
  end)
end
mp.register_event('seek', st.keep_soon)
mp.observe_property('pause', 'bool', function(_, v) if v then st.keep_soon() end end)
-- No quit on the way: Windows shuts down (the host waits for the answer), or Android's installer is about
-- to replace the app. Save now.
function st.save_all() if not st.idle then st.keep_place() end; remember(); save_settings() end
mp.register_script_message('doga-save', function(n)
  st.save_all()
  if n then mp.commandv('script-message-to', 'main', 'doga-saved', n) end
end)

-- The language chosen in Settings, or the one of Windows or the phone. The host speaks it as well.
function st.speak()
  K.words.speak(OPT.uidir, K.words.known(cfg.lang) and cfg.lang or OPT.syslang, OPT.android)
  -- what was put into words before
  st.update_status, st.cm, st.osd = nil, nil, nil
  st.L.regroup()
  if st.problems then st.problems.rows = nil end
  mp.commandv('script-message-to', 'main', 'doga-lang', K.words.lang)
  render()
end
mp.register_script_message('doga-syslang', function(tag) -- the phone's language was changed
  OPT.syslang = tag
  if not K.words.known(cfg.lang) then st.speak() end
end)

---------------------------------------------------------------------------
-- What a screen reader is told, and what its presses do (access.lua). Not on the phone.
---------------------------------------------------------------------------
if not OPT.android then (function() -- (a function: the page is close to the 200 locals Lua allows in one)
  local A = require 'access'
  local rows = {} -- the rows of the lists by their keys, to find each one's place when it is drawn
  local MOST = 500 -- rows told on each side of what is in sight

  -- One thing keeps its key while its place changes, and is found again by it.
  local function key_of_zone(z)
    local d, id = z.data or {}, z.id
    if id == 'pl-row' then
      local e = st.playlist[d.i]
      return id .. ' ' .. tostring(e and e.id or d.i)
    elseif id == 'cm-item' or id == 'cm-step' then
      local cm = st.cm
      local list = cm and (d.level == 1 and cm.items or d.level == 2 and cm.sub and cm.sub.items)
      return id .. d.level .. ' ' .. d.i .. ' ' .. (list and list[d.i] and list[d.i].label or '') .. (d.d or '')
    elseif d.it then return id .. ' ' .. d.it.kind .. ' ' .. (d.it.path or d.it.name)
    elseif d.g then return id .. ' ' .. d.g.dir end
    local t = { id }
    for _, k in ipairs({ 'i', 'path', 'tab', 'name', 'id', 'kind', 'value', 'word', 'url', 'd' }) do
      if d[k] ~= nil then t[#t + 1] = tostring(d[k]) end
    end
    return table.concat(t, ' ')
  end

  -- The rows of the playlist, of "Continue watching", of the Library and of Directories: each with its
  -- name and state, `h` high (or as it says itself), in a part `room` high.
  function st.tell_rows(id, list, h, room)
    local kids, first = {}, 1
    local scroll = id == 'pl-row' and st.scroll or id == 'cw-row' and CW.scroll or st.L.scroll
    if #list > 2 * MOST then
      if h > 0 then first = math.floor(scroll / h) + 1
      else for i, e in ipairs(list) do if e.top <= scroll then first = i else break end end end
      first = math.max(1, first - MOST)
    end
    for i = first, math.min(#list, first + 2 * MOST) do
      local e, n = list[i], { role = 'r', press = true, away = true, at = i, of = #list }
      local top, high = e.top or (i - 1) * h, e.h or h
      if id == 'pl-row' then
        local title, token = entry_info(e)
        local cur = e.current or e.playing
        local rec = not cur and recent_for(e.filename) or nil
        n.key, n.chosen = id .. ' ' .. tostring(e.id or i), cur and true or false
        n.name = (token and token ~= '' and token .. ' ' or '') .. title
        n.more = cur and tr('Now||this video is playing') or rec and (rec.watched or rec.seen) and tr('Watched')
          or rec and rec.pos and rec.pos > 5 and tr('Stopped at {time}', { time = short_time(rec.pos) }) or nil
      elseif id == 'cw-row' then
        n.key, n.name = id .. ' ' .. e.path, clean_title(e.path)
        n.chosen = not st.idle and e.path == st.path
        n.more = n.chosen and tr('Now||this video is playing') or tr('{time} left', { time = short_time(e.dur - e.pos) })
      elseif e.group then
        n.key, n.role = 'lib-group ' .. e.group.dir, 'b'
        n.name, n.more, n.open = e.group.name, trn('{n} videos', #e.group.files), not e.group.closed
      else
        local it = e.it
        n.key = id .. ' ' .. it.kind .. ' ' .. (it.path or it.name)
        n.name = it.kind == 'file' and clean_title(it.path) or it.name
        n.more, n.chosen = e.meta, not st.idle and it.kind == 'file' and it.path == st.path
        if n.chosen then n.more = tr('Now||this video is playing') end
        if it.kind == 'root' then
          n.kids = { { key = 'lib-remove root ' .. it.path, role = 'b', press = true, name = tr('Remove') .. ' ' .. it.name } }
          rows[n.kids[1].key] = n.kids[1]
        end
      end
      n.scroll = function()
        local to = math.max(0, top + high / 2 - room / 2)
        if id == 'pl-row' then st.scroll = to elseif id == 'cw-row' then CW.scroll = to else st.L.scroll = to end
      end
      rows[n.key] = n
      kids[#kids + 1] = n
    end
    st.ax.list({ key = 'list ' .. id, role = 'l', kids = kids,
      name = id == 'pl-row' and tr('Playlist') or id == 'cw-row' and tr('Continue watching') or st.L.tab == 'library' and tr('Library') or tr('Directories') })
  end

  -- a menu's lines, those out of sight too
  local function menu_rows(level)
    local cm = st.cm
    local box = level == 1 and cm or cm.sub
    local kids = {}
    for i, it in ipairs(box.items) do
      if it.sep or it.continuation then -- (a long name goes on in the next line)
      elseif it.header or it.disabled and not it.fn then
        -- (the first header and what a question adds to it are the menu's name)
        if not (level == 1 and cm.items[1].header and (i == 1 or it.disabled)) then
          kids[#kids + 1] = { key = 'cm-head' .. level .. ' ' .. i, role = 'x', name = it.header or it.label }
        end
      else
        local n = { key = 'cm-item' .. level .. ' ' .. i .. ' ' .. it.label, role = 'i', name = it.label, press = true, dead = it.disabled, away = true }
        if it.radio then n.role, n.chosen = 'c', it.on and true or false
        elseif it.check ~= nil then n.role, n.on = 'k', it.check and true or false
        elseif it.sub then n.open = cm.sub ~= nil and cm.sub.index == i end
        if it.vol then
          n.more = tr('{n}%', { n = it.vol })
          n.kids = {}
          for _, d in ipairs({ -5, 5 }) do
            local k = { key = 'cm-step' .. level .. ' ' .. i .. ' ' .. it.label .. d, role = 'b', press = true, name = d < 0 and tr('Volume down') or tr('Volume up') }
            n.kids[#n.kids + 1], rows[k.key] = k, k
          end
        else n.more, n.help = it.value or it.meta, it.key end
        for j = i + 1, #box.items do -- the whole name
          if not box.items[j].continuation then break end
          n.name = n.name .. ' ' .. box.items[j].label
        end
        n.scroll = function() box.first = i end
        rows[n.key] = n
        kids[#kids + 1] = n
        if level == 1 and n.open and cm.sub then
          n.kids = { { key = 'cm-sub', role = 'm', name = it.label, kids = menu_rows(2) } }
        end
      end
    end
    return kids
  end

  local function track(kind)
    if kind == 'audio' and st.mix then return tr('All tracks') end
    local t = selected(kind)
    return t and track_name(t) or kind == 'sub' and tr('Off||subtitles') or tr('none||audio')
  end
  local function b(name, o) o = o or {}; o.role, o.name, o.press = o.role or 'b', name, true; return o end

  -- What the place of a click is. nil: only a background. false: told elsewhere.
  local KIND = {
    play = function() return b(st.paused and tr('Play||the video') or tr('Pause||the video')) end,
    back = function() return b(tr('Seek back')) end,
    fwd = function() return b(tr('Seek forward')) end,
    mute = function() return b(tr('Mute'), { role = 'k', on = st.mute and true or false }) end,
    full = function() return b(tr('Fullscreen'), { role = 'k', on = st.fs and true or false }) end,
    info = function() return b(tr('Info'), { role = 'k', on = st.info and true or false }) end,
    playlist = function() return b(tr('Playlist'), { role = 'k', on = st.panel and true or false }) end,
    -- where the video is comes by itself (doga-access-at), or this would be another page every second
    seek = function() return st.dur > 0 and { role = 's', name = tr('Position||in the video'), at = 1 } or false end,
    vol = function() return { role = 's', name = tr('Volume'), at = 2, value = tostring(r(st.volume)) } end,
    ['chip-audio'] = function() return b(tr('Audio'), { more = track('audio'), open = st.menu == 'chip-audio' }) end,
    ['chip-sub'] = function() return b(tr('Subtitles'), { more = track('sub'), open = st.menu == 'chip-sub' }) end,
    trk = function(z)
      local on
      if z.data.id == 'no' then on = not selected('sub') else on = (selected(z.data.kind) or {}).id == z.data.id end
      return { role = 'c', press = true, chosen = on and true or false }
    end,
    ['pl-tab'] = function(z)
      return b(z.data.tab == 'playlist' and tr('Playlist') or tr('Continue watching'), { role = 't', chosen = (st.tab or 'playlist') == z.data.tab })
    end,
    ['pl-open'] = function() return b(tr('Open file')) end,
    ['pl-close'] = function() return b(tr('Close')) end,
    ['idle-open'] = function() return b(tr('Open file')) end,
    ['recent'] = function() return { role = 'r', press = true } end,
    ['recent-clear'] = function() return b(tr('Clear recent files')) end,
    update = function() return { role = 'b', press = true, dead = st.update and st.update.state == 'downloading' } end,
    ['lib-up'] = function() return b(tr('Back||to the page before')) end,
    ['lib-tab'] = function(z) -- (how many videos stands in its place too, and is no part of it)
      return b(z.data.tab == 'library' and tr('Library') or tr('Directories'), { role = 't', only = true, chosen = st.L.tab == z.data.tab })
    end,
    ['lib-reset'] = function() return b(tr('Show all||videos')) end,
    ['set-close'] = function() return b(tr('Close'), { late = true }) end,
    ['set-nav'] = function(z) return { role = 't', press = true, chosen = st.settings.section == z.data.name } end,
    ['set-theme'] = function(z) return b(THEMES[z.data.i].name, { role = 'c', chosen = z.data.i == theme_i }) end,
    ['set-seg'] = function(z) return { role = 'c', press = true, chosen = z.data.on and true or false } end,
    ['set-device'] = function(z) return { role = 'c', press = true, chosen = z.data.name == (mp.get_property('audio-device') or 'auto') } end,
    cm = function() -- the first is the menu, the second what opened beside it, which is told inside
      if rows.menu then return false end
      rows.menu = true
      return { bare = true, kids = menu_rows(1) }
    end,
  }
  for _, id in ipairs({ 'topbar', 'menu', 'panel', 'pl-list', 'idle', 'lib', 'set-panel', 'set-content', 'set-backdrop' }) do KIND[id] = function() end end
  for _, id in ipairs({ 'bar', 'pl-row', 'cw-row', 'lib-row', 'lib-group', 'lib-remove', 'cm-item', 'cm-step' }) do KIND[id] = function() return false end end

  local page = { render = render }
  -- For the keyboard: what is on top, whether keys are caught for something else (a new hotkey), and
  -- whether one is somebody's own hotkey.
  function page.layer()
    return st.settings and 'settings' or st.cm and 'menu' or st.menu and 'tracks' or st.L.on and 'library' or (st.idle or st.demo_idle) and 'idle' or 'video'
  end
  function page.key(z) return z.key or key_of_zone(z) end
  function page.busy() return st.capture ~= nil end
  function page.taken(k)
    for _, own in pairs(cfg.keys) do if own == k then return true end end
  end
  function page.kind(z)
    local key = key_of_zone(z)
    local row = rows[key]
    if row and z.w > 0 then row.x, row.y, row.w, row.h, row.away = z.x, z.y, z.w, z.h, false end
    local n
    if KIND[z.id] then n = KIND[z.id](z) else n = { role = 'b', press = true } end
    if n then n.key = key end
    return n
  end
  -- Only the layer on top is told: elsewhere a click would just close it.
  function page.front(all)
    local from, to = 1, #all
    local top = st.settings and 'set-backdrop' or st.cm and 'cm' or st.menu and 'menu'
    for i, it in ipairs(all) do if it.z and it.z.id == top then from = i; break end end
    if top == 'menu' then
      for i = from, #all do if all[i].close then to = i end end
    end
    return from, to
  end
  local function key(name) return function() mp.command('script-binding doga/' .. name) end end
  function page.over()
    if st.settings then return { key = 'settings', role = 'd', name = tr('Settings') } end
    if st.cm then
      local head, more = st.cm.items[1] and st.cm.items[1].header, nil
      for _, it in ipairs(st.cm.items) do if head and it.disabled and not it.fn then more = it.label end end -- what a question adds
      return { key = 'menu ' .. (head or ''), role = 'm', name = head or tr('Menu'), more = more, kids = { b(tr('Close'), { key = 'close', nowhere = true, act = key('escape') }) } }
    end
    if st.menu then return { key = 'tracks', role = 'm', name = tr('Audio') .. ', ' .. tr('Subtitles'), kids = { b(tr('Close'), { key = 'close', nowhere = true, act = key('escape') }) } } end
  end
  -- What nothing on the page shows: the menu of the right mouse button, and the volume where a narrow
  -- window has no room for it (the wheel sets it there).
  function page.more(all)
    if st.settings or st.cm or st.menu or st.L.on then return {} end
    local more, vol = { b(tr('Menu'), { key = 'more', act = key('context-menu') }) }, st.idle
    for _, it in ipairs(all) do vol = vol or it.z and it.z.id == 'vol' end
    if not vol then more[2] = KIND.vol(); more[2].key, more[2].nowhere = 'vol', true end
    return more
  end

  local function find(node)
    for i = #zones, 1, -1 do
      local z = zones[i]
      if z.w > 0 and z.h > 0 and key_of_zone(z) == node.key then return z end
    end
  end
  local function show(node)
    st.last_move, st.inside = mp.get_time(), true -- the controls come, as with the mouse
    render()
    local z = find(node)
    if z then return z end
    if node.scroll then node.scroll()
    elseif st.settings and node.mid then
      for _, c in ipairs(zones) do
        if c.id == 'set-content' then st.settings.scroll = page.scrolled + node.mid - (c.y + c.h / 2); break end
      end
    end
    render()
    return find(node)
  end
  -- the keyboard goes to a thing that is scrolled out of sight
  function page.reveal(node)
    if not node.away then return end
    local inside, last = st.inside, st.last_move
    show(node)
    st.inside, st.last_move = inside, last
  end
  function page.act(what, node, value)
    if what == 'set' then
      value = tonumber(value)
      if not value or value ~= value then return end
      if node.at == 1 and st.dur > 0 then
        mp.commandv('seek', math.max(0, math.min(st.dur, value)), 'absolute+exact')
        st.jumped()
      elseif node.at == 2 then
        st.change_volume(math.max(0, math.min(150, value)) - (mp.get_property_number('volume') or 100))
      end
      return
    end
    if node.act then
      if what == 'press' then node.act(); render() end
      return
    end
    local x, y, inside = st.mx, st.my, st.inside
    local z = show(node)
    if not z or what ~= 'press' or not node.press then st.inside = inside; return end
    st.mx, st.my = z.x + z.w / 2, z.y + z.h / 2
    render() -- what is under the pointer may have changed with it
    z = hit()
    if z and key_of_zone(z) == node.key then
      on_left({ event = 'press' })
      if z.id == 'pl-row' then on_left({ event = 'press' }) end -- a double click plays it
    end
    if not st.cm then st.mx, st.my, st.inside = x, y, inside end -- (a menu follows the pointer)
    render()
  end

  local clock
  function page.listen(on)
    st.listen(on and A or nil)
    if clock then clock:kill(); clock = nil end
    if on then
      local last
      local function at()
        local now = string.format('%.1f\t%.1f', st.idle and 0 or st.pos, st.idle and 0 or st.dur)
        if now ~= last then last = now; mp.commandv('script-message-to', 'main', 'doga-access-at', now) end
      end
      clock = mp.add_periodic_timer(0.5, at)
      at()
    end
  end
  function page.told() rows = {}; page.scrolled = st.settings and st.settings.scroll or 0 end

  function st.say_osd()
    local o, all = st.osd, {}
    for _, w in ipairs({ o.lead or '', o.value or '', o.meta or '' }) do if w ~= '' then all[#all + 1] = w end end
    local words = table.concat(all, ', ')
    -- a volume is said each time; how far a download is only once
    A.say(o.bar and words .. ' ' .. tr('{n}%', { n = o.bar }) or words, (o.value or o.lead == tr('Update||a newer Dōga')) and words or nil)
  end
  st.reader = A
  A.start(page)
end)() end

---------------------------------------------------------------------------
-- Startup
---------------------------------------------------------------------------
K.words.speak(OPT.uidir, OPT.syslang, OPT.android)
do
  local s = read_json(settings_path)
  if s then
    for i, t in ipairs(THEMES) do if t.id == s.theme then set_theme(i) end end
    st.panel = s.panel and true or false
    if not OPT.android and type(s.placement) == "string" and not st.placement then st.placement = s.placement end
    st.maximized = s.maximized and true or false
    st.alang = (s.alang and s.alang ~= '') and s.alang or nil
    st.slang = (s.slang and s.slang ~= '') and s.slang or nil
    for k, v in pairs(cfg) do
      if s[k] ~= nil and type(s[k]) == type(v) then cfg[k] = s[k] end
    end
    if cfg.lang ~= '' then st.speak() end
    if next(cfg.keys) == nil then cfg.keys = {} end -- one read as an empty list would lose its names when saved
    if cfg.volume_mode == 'remember' and s.volume then mp.set_property_number('volume', s.volume) end
  end
  apply_cfg()
  apply_keys()
  recent = read_json(recent_path) or {}
  for i = #recent, 1, -1 do if st.handle(recent[i].path) then table.remove(recent, i) end end
  refresh_continue()
  if mp.get_property('path') and mp.get_property_native('duration') then boot_intro() end
  if OPT.ended then st.ended_until = mp.get_time() + 20 end
  if OPT.settings then open_settings() end
end
