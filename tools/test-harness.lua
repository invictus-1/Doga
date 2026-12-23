-- SPDX-License-Identifier: GPL-3.0-only
-- What src/lua_test.rs runs first, in an engine without a window or sound: it notes what the page
-- registers, so a test (tools/test-*.lua, which runs as the last part of the page itself) can press a
-- key, end a file or change a property without any of it happening.
local getenv = os.getenv
os.getenv = function(name) if name ~= 'APPDATA' then return getenv(name) end end -- nobody's own settings
bindings, hooks, events, messages, observers = {}, {}, {}, {}, {}
local function note(name, fn)
  local real = mp[name]
  mp[name] = function(...) fn(...); return real(...) end
end
local function into(list, name, fn) list[name] = list[name] or {}; table.insert(list[name], fn) end
for _, kind in ipairs({ 'add_key_binding', 'add_forced_key_binding' }) do
  note(kind, function(_, name, fn) bindings[name] = fn end)
end
note('add_hook', function(name, priority, fn) hooks[name .. priority] = fn end)
note('register_script_message', function(name, fn) messages[name] = fn end)
note('register_event', function(name, fn) into(events, name, fn) end)
note('observe_property', function(name, _, fn) into(observers, name, fn) end)
function fire(name, e) for _, fn in ipairs(events[name]) do fn(e or { event = name }) end end
function tell(name, value) for _, fn in ipairs(observers[name]) do fn(name, value) end end
