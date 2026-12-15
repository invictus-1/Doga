-- SPDX-License-Identifier: GPL-3.0-only
-- Isolated review harness only. All paths, file lookups and player commands are stubs.
local path, list, asks, opened, local_files, block, continues = '', '', 0, 0, 0, 0, 0
local deferred, token, deadline
local hook = {
  defer = function() assert(not deferred); deferred = true end,
  cont = function() assert(deferred); deferred = false; continues = continues + 1 end,
}
mp.get_property = function(k) if k == 'path' then return path elseif k == 'playlist-path' then return list end end
mp.set_property = function(k, v)
  if k == 'stream-open-filename' then assert(v == 'not-allowed://'); block = block + 1 end
end
mp.add_timeout = function(_, fn) deadline = fn; return { kill = function() end } end
mp.commandv = function(cmd, target, name, id, kind)
  assert(kind == (st.web(path) and "web" or "share"))
  assert(cmd == 'script-message-to' and target == 'main' and name == 'doga-network-ask')
  asks, token = asks + 1, id
  return true
end
st.open_as = function(p)
  if p == 'week.m3u' then return 'playlist' end
  local_files = local_files + 1
end
st.open_web = function() opened = opened + 1 end
local function start(p, parent)
  path, list = p, parent or 'week.m3u'
  hooks.on_load40(hook)
end
local web = 'https://video.invalid/sample'
local share = [[\\sample\films\one.mkv]]
local function fresh() start('week.m3u', '') end
fresh()
start('one.mkv')
assert(local_files == 1 and asks == 0)
start(web)
assert(asks == 0 and opened == 0 and block == 1)
cfg.web_streams = true
start(web)
assert(asks == 1 and opened == 0 and deferred)
st.network_answer('wrong', 'yes')
assert(deferred and opened == 0)
st.network_answer(token, 'no')
start(web); start(web)
assert(asks == 1 and block == 4 and not deferred and continues == 1)
fresh(); start(web)
assert(asks == 2 and opened == 0)
st.network_answer(token, 'yes')
start(web)
assert(asks == 2 and opened == 2 and local_files == 1 and continues == 2)
start([[\\example.invalid\movies\one.mkv]])
start(web, 'nested.m3u')
assert(asks == 2 and opened == 2 and local_files == 1 and block == 6)
fresh(); start(share)
assert(asks == 3 and local_files == 1 and deferred)
deadline(); st.network_answer(token, 'yes')
assert(continues == 3 and local_files == 1 and block == 7)
fresh(); start(web); path = 'changed'
st.network_answer(token, 'yes')
assert(continues == 4 and opened == 2 and block == 8)
fresh(); start(web); cfg.web_streams = false
st.network_answer(token, 'yes')
assert(continues == 5 and opened == 2 and block == 9)
fresh(); start(share)
st.network_answer(token, 'yes')
assert(continues == 6 and local_files == 2)
cfg.web_streams = true
start(web)
assert(asks == 7 and deferred and opened == 2)
st.network_answer(token, 'yes')
start(share); start(web)
assert(asks == 7 and local_files == 3 and opened == 4 and not deferred)
fresh(); start(share); st.network_answer(token, 'no')
start(share); start(web)
assert(asks == 9 and deferred and local_files == 3 and block == 11)
st.network_answer(token, 'yes')
assert(opened == 5 and not deferred)
