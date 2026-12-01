-- Learn from hand edits: after a dictation is pasted, watch the same text field
-- for a minute. If the owner replaces one word or short phrase of what was
-- dictated, offer (overlay.offer, 5 s, X cancels, expiry commits) to add it to
-- the dictionary. The diff and the "is it worth offering" decision are pure
-- functions in dictate_core; this file only reads the field and keeps time.
--
-- Privacy: field text is held in module locals for the watch window and never
-- logged. The only log lines are "learn: proposed term|mishearing" and
-- "learn: no field".
local core = require("dictate_core")
local paste = require("paste")
local overlay = require("dictate_overlay")

local M = {}

local cfg = { enabled = true, watch_s = 60, poll_s = 1, settle_s = 2, offer_s = 5 }
local hooks = { on_change = nil, log = nil, dictionary = nil }

local MAX_CHARS = 200000 -- never fetch a larger AXValue (code editors, long docs)

-- Timers live in module locals: Hammerspoon garbage-collects unreferenced ones
-- (see dictate.lua's `later()`).
local startTimer, pollTimer = nil, nil
local session = 0 -- bumped by stop(); a late callback from an old watch checks it

function M.configure(learn_cfg, h)
  for k, v in pairs(learn_cfg or {}) do cfg[k] = v end
  for k, v in pairs(h or {}) do hooks[k] = v end
end

local function note(msg)
  if hooks.log then hooks.log(msg) end
end

function M.stop()
  session = session + 1
  if startTimer then startTimer:stop(); startTimer = nil end
  if pollTimer then pollTimer:stop(); pollTimer = nil end
end

-- The field's text, or nil when it cannot or should not be read (gone, secure,
-- not text, or over the size cap). The character count is checked first because
-- fetching the value is the expensive call.
local function read_value(el)
  if hs.eventtap.isSecureInputEnabled() then return nil end
  local total = el:attributeValue("AXNumberOfCharacters")
  if type(total) ~= "number" or total > MAX_CHARS then return nil end -- unknown size: never fetch the value
  local v = el:attributeValue("AXValue")
  if type(v) ~= "string" or #v > MAX_CHARS * 4 then return nil end
  return v
end

-- Last plain (non-pattern) occurrence of needle in hay, as byte offsets.
local function find_last(hay, needle)
  local s, e, init = nil, nil, 1
  while true do
    local a, b = hay:find(needle, init, true)
    if not a then break end
    s, e, init = a, b, a + 1
  end
  return s, e
end

local function offer(change)
  local msg
  if change.kind == "mishearing" then
    msg = "Learn: " .. change.heard .. " → " .. change.term .. "?"
    note("learn: proposed mishearing")
  else
    msg = "Add " .. change.term .. "?"
    note("learn: proposed term")
  end
  overlay.offer(msg, cfg.offer_s, function()
    if hooks.on_change then hooks.on_change(change) end
  end)
end

-- One poll. st = { el, baseline, s, e, last, changed_at, evaluated, deadline }.
-- Returns false to end the watch.
local function poll(st)
  local now = hs.timer.secondsSinceEpoch()
  if now > st.deadline then return false end
  local ok, value = pcall(read_value, st.el)
  if not ok or not value then return false end
  if value == st.baseline then st.last = value; return true end
  if value ~= st.last then st.last, st.changed_at = value, now; return true end
  if now - st.changed_at < cfg.settle_s or value == st.evaluated then return true end
  st.evaluated = value
  local edit = core.find_edit(st.baseline, value, st.s, st.e)
  local change = edit and core.classify_edit(edit, hooks.dictionary or {})
  if change then offer(change); return false end
  -- Not (yet) a usable edit. If the change was elsewhere, carry on from the new
  -- state. If it touched the dictated text (a word deleted before its replacement
  -- is typed), keep the original baseline so the finished edit is still seen.
  local s2, e2 = core.rebase_span(st.baseline, value, st.s, st.e)
  if s2 then st.baseline, st.s, st.e = value, s2, e2 end
  return true
end

local function begin_watch(text, my_session)
  local value
  local ok, el = pcall(paste.focused_element)
  if ok and el then
    local rok, v = pcall(read_value, el)
    if rok then value = v end
  end
  if type(value) ~= "string" then note("learn: no field"); return end
  local s, e = find_last(value, text)
  if not s then note("learn: no field"); return end
  local now = hs.timer.secondsSinceEpoch()
  local st = { el = el, baseline = value, s = s, e = e, last = value, changed_at = now,
               deadline = now + cfg.watch_s }
  pollTimer = hs.timer.doEvery(cfg.poll_s, function()
    local alive, keep = pcall(poll, st)
    if my_session ~= session then return end
    if not alive or not keep then M.stop() end
  end)
end

-- text = what was just pasted. Starts (or restarts) a watch of the focused field.
function M.watch(text)
  M.stop()
  if not cfg.enabled or type(text) ~= "string" then return end
  text = text:match("^%s*(.-)%s*$")
  if text == "" then return end
  local my_session = session
  startTimer = hs.timer.doAfter(0.3, function()
    startTimer = nil
    begin_watch(text, my_session)
  end)
end

return M
