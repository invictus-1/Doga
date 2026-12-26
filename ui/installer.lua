-- SPDX-License-Identifier: GPL-3.0-only
-- Copyright (c) 2026 invictus-1. Additional terms under section 7: see ADDITIONAL-TERMS.md

-- Dōga Setup: drawn by the same engine and kit as the player.
-- Screens: welcome (where + options) → installing (seek-bar progress) → done | error.

local mp = require 'mp'
local utils = require 'mp.utils'

local OPT = {
  uidir = mp.get_opt('doga-uidir') or '',
  ui = mp.get_opt('doga-uifont') or 'Segoe UI',
  mono = mp.get_opt('doga-monofont') or 'Consolas',
  dir = mp.get_opt('setup-dir') or '',
  version = mp.get_opt('setup-version') or '',
  existing = mp.get_opt('setup-existing') == 'yes',
  dry = mp.get_opt('setup-dryrun') == 'yes',
  auto = mp.get_opt('setup-auto') == 'yes',
  open = mp.get_opt('setup-open') ~= 'no', -- after an update: open Dōga, or just close (Seikatsu's updates)
  desktop = mp.get_opt('setup-desktop') ~= 'no',
  assoc = mp.get_opt('setup-assoc') ~= 'no',
  thumbs = mp.get_opt('setup-thumbs') ~= 'no',
}
package.path = OPT.uidir .. '/?.lua;' .. package.path
local K = require 'kit'
require 'words' -- tr: what is said, in Windows' language
K.words.speak(OPT.uidir, mp.get_opt('doga-lang') or 'en')

-- Setup wears the theme Dōga is already set to (Nightshade on a first install).
local function read_theme()
  local base = os.getenv('APPDATA')
  if not base then return 1 end
  for _, name in ipairs({ 'settings.json', 'settings.json.bak' }) do
    local f = io.open(base .. '\\Doga\\' .. name, 'rb')
    if f then
      local t = utils.parse_json(f:read('*a'))
      f:close()
      if type(t) == 'table' and type(t.theme) == 'string' then return K.theme_index(t.theme) end
    end
  end
  return 1
end
local theme_i = read_theme()
local TH = K.THEMES[theme_i]
local T = K.colors(theme_i)
mp.set_property('background-color', '#' .. TH.c.surface0)
mp.commandv('script-message-to', 'main', 'setup-title-bar', TH.c.surface0)

local st = {
  w = 0, h = 0, s = 1, mx = -1, my = -1,
  screen = 'welcome', screen_t0 = 0, t0 = mp.get_time(),
  dir = OPT.dir, desktop = OPT.desktop, assoc = OPT.assoc, thumbs = OPT.thumbs,
  target = 0, shown = 0, label = '', err = nil,
  press = nil,
}
local zones = {}
local ov = mp.create_osd_overlay('ass-events')

local function hit()
  for i = #zones, 1, -1 do
    local z = zones[i]
    if st.mx >= z.x and st.mx < z.x + z.w and st.my >= z.y and st.my < z.y + z.h then return z end
  end
end
local function hovering(id) local z = hit(); return z and z.id == id end

local A = require 'access' -- screen readers
local function go(screen)
  st.screen, st.screen_t0 = screen, mp.get_time()
  A.say(screen == 'installing' and (OPT.existing and tr('Updating') or tr('Installing'))
    or screen == 'done' and (OPT.existing and tr('Dōga is up to date.') or tr('Dōga is installed.'))
    or screen == 'error' and tr('Setup couldn’t finish') .. '. ' .. (st.err or '') or '')
end

---------------------------------------------------------------------------
-- pieces
---------------------------------------------------------------------------
-- how wide a button is: w (css px), or more where its label needs it in this language
local function wide(label, w) return math.max(w * st.s, K.text_w(label, 15 * st.s) + 32 * st.s) end

local function button(ctx, id, x, y, w, h, label, primary, alpha)
  local s = ctx.s
  local hov = hovering(id)
  if primary then
    if hov then ctx:stroke(K.cut(x, y, w, h, 8 * s), T.accent, 12 * s, 0x90 + alpha * 0.4, '\\blur7') end
    ctx:fill(K.cut(x, y, w, h, 8 * s), st.press == id and T.accentStrong or T.accent, alpha)
    ctx:txt(x + w / 2, y + h / 2, label, { size = 15, weight = 600, an = 5, color = T.onAccent, alpha = alpha })
  else
    if hov then ctx:fill(K.cut(x, y, w, h, 6 * s), T.surface2, alpha) end
    ctx:txt(x + w / 2, y + h / 2, label, { size = 14, weight = 500, an = 5, color = hov and T.ink or T.muted, alpha = alpha })
  end
  ctx:zone(id, x, y, w, h)
end

-- The caption stands behind the label, or under it where both are too long for one line.
local function checkbox(ctx, id, x, y, on, label, caption, alpha)
  local s = ctx.s
  local hov = hovering(id)
  local lw = 28 * s + K.text_w(label, 14 * s)
  local under = caption and lw + 12 * s + K.text_w(caption, 12 * s) > st.w - x - 40 * s
  local w = math.max(560 * s, math.min(st.w - x - 20 * s, lw + (caption and not under and 12 * s + K.text_w(caption, 12 * s) or 0) + 30 * s))
  if hov then ctx:fill(K.rect(x - 10 * s, y - 6 * s, w, 39 * s), T.surface1, alpha) end
  local cy = y + 14 * s
  if on then ctx:fill(K.diamond(x + 8 * s, cy, 6.5 * s), T.accent, alpha)
  else ctx:stroke(K.diamond(x + 8 * s, cy, 6 * s), hov and T.muted or T.lineStrong, 1.5 * s, alpha) end
  ctx:txt(x + 28 * s, under and cy - 7 * s or cy, label, { size = 14, alpha = alpha })
  if caption then
    ctx:txt(under and x + 28 * s or x + lw + 12 * s, under and cy + 9 * s or cy + 1 * s, caption, { size = 12, color = T.muted, alpha = alpha })
  end
  ctx:zone(id, x - 10 * s, y - 6 * s, w, 39 * s)
end

---------------------------------------------------------------------------
-- render
---------------------------------------------------------------------------
local function render()
  if st.w <= 0 then return end
  zones = {}
  local s, W, H = st.s, st.w, st.h
  local ctx = K.new({ s = s, T = T, theme = TH, ui = OPT.ui, mono = OPT.mono, zones = zones })
  local telling = A.on and A.begin() -- a screen reader listens: this drawing is also told in words
  if telling then A.wrap(ctx) end
  local now = mp.get_time()
  local t = now - st.t0
  local ts = now - st.screen_t0

  ctx:fill(K.rect(0, 0, W, H), T.surface0)
  local bw = math.min(W * 0.48, 420 * s)
  A.hush(telling) -- letters flying in, one by one: the window's title says the same
  ctx:intro_blocks(t, { x = W - bw, y = 0, w = bw, h = bw * 0.6 })

  local x0 = 48 * s
  ctx:intro_name(t, 'Dōga', x0, 118 * s, 56, 0.3)
  A.hush(false)
  local a_head = 255 - K.span(t, 0.8, 1.1) * 255
  ctx:txt(x0, 152 * s, tr('Plays the file exactly as it was made.'), { size = 14, color = T.muted, alpha = a_head })
  local tag = 'v' .. OPT.version .. (OPT.existing and '  ·  ' .. tr('update||setup brings a newer Dōga') or '') .. (OPT.dry and '  ·  dry run' or '')
  ctx:txt(x0, 178 * s, tag, { size = 11, mono = true, color = OPT.dry and T.signal or T.faint, alpha = a_head })

  -- each screen fades and rises in
  local enter = (st.screen == 'welcome') and K.span(t, 0.95, 1.35) or K.span(ts, 0, 0.3)
  local a = 255 - K.out_cubic(enter) * 255
  local rise = (1 - K.out_cubic(enter)) * 10 * s
  local y0 = 270 * s + rise
  local by, bh = H - 48 * s - 44 * s, 44 * s
  -- the two buttons at the bottom right; returns where they start
  local function buttons(id, label, id2, label2)
    local w, w2 = wide(label, 168), wide(label2, 100)
    local bx = W - 48 * s - w
    button(ctx, id, bx, by, w, bh, label, true, a)
    button(ctx, id2, bx - 12 * s - w2, by, w2, bh, label2, false, a)
    return bx - 12 * s - w2
  end
  -- a text over as many lines as it needs; (x, y) is the middle of its first line, or of its last (up)
  local function lines(x, y, text, w, size, color, up)
    local all = K.lines(text, w, size * s, 5)
    for i, l in ipairs(all) do ctx:txt(x, y + (i - (up and #all or 1)) * size * 1.35 * s, l, { size = size, color = color, alpha = a }) end
    return #all
  end

  if st.screen == 'welcome' then
    ctx:txt(x0, y0, K.upper(tr('Install to||folder')), { size = 11, weight = 600, color = T.muted, extra = '\\fsp1.5', alpha = a })
    local fy, fw, fh = y0 + 16 * s, math.min(W - x0 - 48 * s, 640 * s), 42 * s
    ctx:fill(K.cut(x0, fy, fw, fh, 6 * s), T.surface1, a)
    ctx:stroke(K.cut(x0, fy, fw, fh, 6 * s), hovering('browse') and T.lineStrong or T.line, 1 * s, a)
    ctx:txt(x0 + 14 * s, fy + fh / 2, K.fit((st.dir:gsub('/', '\\')), fw - 54 * s - K.text_w(tr('Change'), 13 * s), 13 * s, true), { size = 13, mono = true, alpha = a })
    ctx:txt(x0 + fw - 16 * s, fy + fh / 2, tr('Change'), { size = 13, weight = 600, an = 6, color = hovering('browse') and T.accentBright or T.accent, alpha = a })
    ctx:zone('browse', x0, fy, fw, fh)

    local oy = fy + fh + 24 * s
    checkbox(ctx, 'opt-desktop', x0 + 10 * s, oy, st.desktop, tr('Desktop shortcut'), nil, a)
    checkbox(ctx, 'opt-assoc', x0 + 10 * s, oy + 39 * s, st.assoc, tr('Open video files with Dōga'), tr('you confirm it in Default apps'), a)
    checkbox(ctx, 'opt-thumbs', x0 + 10 * s, oy + 78 * s, st.thumbs, tr('Pictures of videos in Explorer'), tr('for kinds Windows shows none for, like .flv'), a)

    local left = buttons('install', OPT.existing and tr('Update') or tr('Install'), 'cancel', tr('Cancel'))
    lines(x0, by + bh - 14 * s, tr('Just for you · no admin rights · Start menu shortcut included'), left - x0 - 12 * s, 12, T.faint, true)

  elseif st.screen == 'installing' then
    ctx:txt(x0, y0 + 10 * s, OPT.existing and tr('Updating') or tr('Installing'), { size = 22, weight = 600, alpha = a })
    local px, pw, py = x0, W - x0 * 2, y0 + 64 * s
    if telling then -- the bar and how far it is are one thing
      A.list({ key = 'progress', role = 'p', at = 3, value = tostring(math.floor(st.shown * 100 + 0.5)), name = st.label, x = px, y = py, w = pw, h = 6 * s })
      A.hush(true)
    end
    local th = 6 * s
    ctx:fill(K.rect(px, py, pw, th), T.line, a)
    local fw = pw * st.shown
    ctx:fill(K.rect(px, py, fw, th), T.accent, a)
    -- a glint runs along the filled part
    local g = (ts * 0.9) % 1
    local gx = px + (fw + 120 * s) * g - 120 * s
    local gl, gr = math.max(px, gx), math.min(px + fw, gx + 120 * s)
    if gr > gl then ctx:fill(K.rect(gl, py, gr - gl, th), T.accentBright, 0x80) end
    ctx:fill(K.rect(px + fw - 1 * s, py - 10 * s, 2 * s, th + 20 * s), T.signal, a)
    ctx:thumb(px + fw, py + th / 2, 8 * s, T.accentBright, a)
    ctx:txt(px, py + 36 * s, st.label, { size = 14, color = T.muted, alpha = a })
    ctx:txt(px + pw, py + 36 * s, tr('{n}%', { n = math.floor(st.shown * 100 + 0.5) }), { size = 15, mono = true, weight = 600, an = 6, color = T.accentBright, alpha = a })
    if telling then A.hush(false) end

  elseif st.screen == 'done' then
    ctx:fill(K.cut(x0, y0, 44 * s, 44 * s, 8 * s), T.accent, a)
    ctx:icon('check', x0 + 10 * s, y0 + 10 * s, 24 * s, T.onAccent, a)
    ctx:txt(x0 + 64 * s, y0 + 12 * s, OPT.existing and tr('Dōga is up to date.') or tr('Dōga is installed.'), { size = 22, weight = 600, alpha = a })
    local where = st.desktop and tr('Find it in the Start menu and on your desktop.') or tr('Find it in the Start menu.')
    ctx:txt(x0 + 64 * s, y0 + 36 * s, where, { size = 14, color = T.muted, alpha = a })
    local ly = y0 + 92 * s
    if OPT.auto then
      if OPT.open then ctx:txt(x0 + 64 * s, ly - 10 * s, tr('Reopening Dōga…'), { size = 14, color = T.accentBright, alpha = a }) end
    elseif st.assoc then
      local label = tr('Open Default apps')
      local cw, ow = math.min(W - x0 * 2, 700 * s), wide(label, 168)
      local tw = cw - 52 * s - ow - 28 * s
      local head = K.lines(tr('One more step to open videos with Dōga'), tw, 14 * s, 2)
      local why = K.lines(tr('Windows asks you to pick the default player yourself.'), tw, 12 * s, 3)
      local ch = (28 + 20 * #head + 16 * #why) * s
      if telling then A.open(tr('One more step to open videos with Dōga'), tr('Windows asks you to pick the default player yourself.')) end
      ctx:fill(K.cut(x0, ly, cw, ch, 6 * s), T.surface1, a)
      ctx:icon('info', x0 + 16 * s, ly + ch / 2 - 12 * s, 24 * s, T.signal, a)
      for i, l in ipairs(head) do ctx:txt(x0 + 52 * s, ly + (3 + 20 * i) * s, l, { size = 14, weight = 600, alpha = a }) end
      for i, l in ipairs(why) do ctx:txt(x0 + 52 * s, ly + (8 + 20 * #head + 16 * i) * s, l, { size = 12, color = T.muted, alpha = a }) end
      button(ctx, 'defaults', x0 + cw - ow - 12 * s, ly + ch / 2 - 20 * s, ow, 40 * s, label, false, a)
      if telling then A.close() end
    end
    if OPT.dry then
      ctx:txt(x0, by + bh / 2, 'Dry run: files were copied; shortcuts and registry were skipped.', { size = 12, color = T.signal, alpha = a })
    end
    buttons('launch', tr('Launch Dōga'), 'close', tr('Close'))

  elseif st.screen == 'error' then
    ctx:txt(x0, y0 + 10 * s, tr('Setup couldn’t finish'), { size = 22, weight = 600, color = T.danger, alpha = a })
    lines(x0, y0 + 46 * s, st.err or '', W - x0 * 2, 14, T.muted)
    buttons('retry', tr('Try again'), 'close', tr('Close'))
  end

  -- the ring round what the keyboard is on
  A.ring(zones, function(z) return (z.id == 'install' or z.id == 'launch' or z.id == 'retry') and 8 or not z.id:find('^opt%-') and 6 or nil end, s, T, K.cut,
    function(shape, color, w, alpha) ctx:stroke(shape, color, w, alpha) end)
  ctx:intro_scan(t, W, H)
  ov.res_x, ov.res_y = W, H
  ov.data = table.concat(ctx.out, '\n')
  ov:update()
  if telling then A.finish() end
end

local start_install -- defined below

-- 60 fps while something moves; otherwise render on input
mp.add_periodic_timer(1 / 60, function()
  local now = mp.get_time()
  if st.screen == 'installing' then
    -- ease the bar toward the real progress so short installs still read
    st.shown = st.shown + (st.target - st.shown) * 0.12
    if st.target >= 1 and st.shown > 0.995 and st.done_at and now - st.done_at > 0.35 then
      st.shown = 1
      go(st.final or 'done')
    end
  end
  -- update mode: install by itself after the intro, then reopen Dōga
  if OPT.auto then
    if st.screen == 'welcome' and not st.auto_started and now - st.t0 > 1.4 then
      st.auto_started = true
      start_install()
    elseif st.screen == 'done' and not st.auto_launched and now - st.screen_t0 > 1.2 then
      st.auto_launched = true
      if OPT.open then mp.commandv('script-message-to', 'main', 'setup-launch', st.dir) else mp.commandv('quit') end
    end
  end
  if now - st.t0 < 1.5 or now - st.screen_t0 < 0.4 or st.screen == 'installing' then render() end
end)

---------------------------------------------------------------------------
-- input
---------------------------------------------------------------------------
start_install = function()
  st.target, st.shown, st.label, st.done_at, st.final = 0, 0, tr('Preparing'), nil, nil
  go('installing')
  mp.commandv('script-message-to', 'main', 'setup-install', st.dir, st.desktop and '1' or '0', st.assoc and '1' or '0', st.thumbs and '1' or '0')
end

local ACT = {
  browse = function() mp.commandv('script-message-to', 'main', 'setup-browse') end,
  ['opt-desktop'] = function() st.desktop = not st.desktop end,
  ['opt-assoc'] = function() st.assoc = not st.assoc end,
  ['opt-thumbs'] = function() st.thumbs = not st.thumbs end,
  install = start_install,
  retry = start_install,
  cancel = function() mp.commandv('quit') end,
  close = function() mp.commandv('quit') end,
  launch = function() mp.commandv('script-message-to', 'main', 'setup-launch', st.dir) end,
  defaults = function() mp.commandv('script-message-to', 'main', 'setup-default-apps') end,
}

local function on_left(e)
  if e.event == 'down' then
    if not e.keys then A.leave() end
    if mp.get_time() - st.t0 < 1.2 then st.t0 = mp.get_time() - 10 end -- click skips the intro
    local z = hit()
    st.press = z and z.id
    render()
  elseif e.event == 'up' then
    local z = hit()
    local id = st.press
    st.press = nil
    if z and z.id == id and ACT[id] then ACT[id]() end
    render()
  end
end
mp.add_forced_key_binding('MBTN_LEFT', 'setup-left', on_left, { complex = true })

-- What a screen reader is told of each place, and what its presses do (access.lua): a click there.
A.start({
  render = render,
  listen = function() end,
  front = function(all) return 1, #all end,
  over = function() end,
  key = function(z) return z.id end,
  layer = function() return st.screen end, -- Tab goes through its places, Enter and Space press them
  kind = function(z)
    local n = { key = z.id, role = 'b', press = true }
    if z.id == 'browse' then n.name, n.more = tr('Install to||folder'), (st.dir:gsub('/', '\\')) end
    for id, on in pairs({ ['opt-desktop'] = st.desktop, ['opt-assoc'] = st.assoc, ['opt-thumbs'] = st.thumbs }) do
      if z.id == id then n.role, n.on = 'k', on and true or false end
    end
    return n
  end,
  act = function(what, node)
    if what ~= 'press' or not node.press then return end
    render()
    for _, z in ipairs(zones) do
      if z.id == node.key then
        local x, y = st.mx, st.my
        st.mx, st.my = z.x + z.w / 2, z.y + z.h / 2
        on_left({ event = 'down', keys = true })
        on_left({ event = 'up' })
        st.mx, st.my = x, y
        render()
        return
      end
    end
  end,
})

mp.add_forced_key_binding('ENTER', 'setup-enter', function()
  if st.screen == 'welcome' then start_install()
  elseif st.screen == 'done' then ACT.launch()
  elseif st.screen == 'error' then start_install() end
end)
mp.add_forced_key_binding('ESC', 'setup-esc', function()
  if st.screen ~= 'installing' then mp.commandv('quit') end
end)
-- the window's close button: the same, so files are never left half-copied
mp.add_forced_key_binding('CLOSE_WIN', 'setup-close', function()
  if st.screen ~= 'installing' then mp.commandv('quit') end
end)

mp.observe_property('mouse-pos', 'native', function(_, m)
  if not m then return end
  st.mx, st.my = m.x, m.y
  render()
end)
mp.observe_property('osd-dimensions', 'native', function(_, d)
  if not d then return end
  st.w, st.h = d.w, d.h
  -- the layout is designed at 880 × 560; scale it to the window, whatever the DPI
  st.s = math.max(0.75, math.min(d.w / 880, d.h / 560))
  render()
end)

---------------------------------------------------------------------------
-- messages from the host
---------------------------------------------------------------------------
mp.register_script_message('setup-dir', function(d) st.dir = d; render() end)
mp.register_script_message('setup-progress', function(f, label)
  st.target = math.max(st.target, tonumber(f) or 0)
  if label and label ~= '' then st.label = label end
end)
mp.register_script_message('setup-done', function(state, m)
  if state == 'ok' then
    st.target, st.done_at, st.final = 1, mp.get_time(), 'done'
  else
    st.err = m
    go('error')
  end
  render()
end)
