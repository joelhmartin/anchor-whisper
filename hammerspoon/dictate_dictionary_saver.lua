-- Dictionary save queue. Saving the dictionary reloads Hammerspoon (the config
-- watcher), which would kill an in-flight dictation, so a change made mid-dictation
-- waits for idle and all queued changes are applied together (the first write
-- reloads, so later writes would be lost). A "just added" marker file carries the
-- message across that reload: written BEFORE each store write, shown by the next
-- boot. Pure Lua (everything hs-specific is injected through configure) so the
-- tests run under plain lua.
--
-- change = { kind = "term", term } | { kind = "mishearing", term, heard }
local M = {}

local deps = {
  phase = function() return "idle" end,  -- current dictate phase
  store = nil,                           -- dictate_dictionary_store
  path = nil,                            -- the dictionary file
  marker = nil,                          -- the just-added marker file
  notice = function() end,               -- overlay.notice(msg, secs)
  log = { i = function() end, w = function() end },
  before_reload = function() end,        -- called once after a save succeeded, before the reload lands
}
local pending = {}

function M.configure(d)
  for k, v in pairs(d or {}) do deps[k] = v end
  pending = {}
end

-- The one-line message shown after the reload a save causes. added/failed are
-- lists of words.
function M.change_message(added, failed)
  local parts = {}
  if #added > 0 then parts[#parts + 1] = "Added " .. table.concat(added, ", ") end
  if #failed > 0 then parts[#parts + 1] = "couldn't add " .. table.concat(failed, ", ") end
  local msg = table.concat(parts, " \xc2\xb7 ")
  return (msg:gsub("^%l", string.upper))
end

local function write_marker(added, failed)
  os.execute("mkdir -p '" .. deps.marker:match("^(.*)/") .. "'")
  local f = io.open(deps.marker, "w")
  if f then f:write(M.change_message(added, failed), "\n"); f:close() end
end

-- Reads and removes the marker; returns its message or nil.
function M.take_marker()
  local f = io.open(deps.marker, "r")
  if not f then return nil end
  local msg = f:read("*l"); f:close(); os.remove(deps.marker)
  return msg ~= "" and msg or nil
end

-- state = { added = {words}, failed = {words}, why = first failure text }.
-- Only the fixed failure class is logged: the store's message can quote dictionary text.
local function apply_one(change, state)
  local with = { table.unpack(state.added) }; with[#with + 1] = change.term
  write_marker(with, state.failed)
  local ok, why, class
  if change.kind == "mishearing" then ok, why, class = deps.store.add_mishearing(deps.path, change.term, change.heard)
  else ok, why, class = deps.store.add_term(deps.path, change.term) end
  if ok then state.added[#state.added + 1] = change.term; deps.log.i("dictionary: added " .. change.term); return end
  deps.log.w("dictionary save failed: " .. tostring(class or "io error"))
  state.failed[#state.failed + 1] = change.term
  state.why = state.why or (why == "exists" and (change.term .. " is already in your dictionary")
    or ("Could not save: " .. tostring(why)))
  if #state.added > 0 then write_marker(state.added, state.failed) else os.remove(deps.marker) end
end

-- Applies changes in order. A reload is coming only if something was saved; with
-- no success the failure shows now, otherwise it rides in the post-reload message.
local function apply_all(changes)
  local state = { added = {}, failed = {} }
  for _, c in ipairs(changes) do apply_one(c, state) end
  if #state.added == 0 then
    if state.why then deps.notice(state.why, 4) end
  else
    deps.before_reload()
  end
end

-- Batch entry: one call = one apply_all = one marker and one before_reload, however
-- many changes. A multi-term add must come through here, not as N save() calls (each
-- idle save() would overwrite the marker and fire its own reload spinner).
function M.save_all(changes)
  if #changes == 0 then return end
  if deps.phase() ~= "idle" then
    for _, c in ipairs(changes) do pending[#pending + 1] = c end
    deps.notice("Saves after this dictation", 2) -- queued work says what happens next
    return
  end
  apply_all(changes)
end

function M.save(change) M.save_all({ change }) end

function M.flush()
  if #pending == 0 then return end
  local changes = pending
  pending = {}
  apply_all(changes)
end

return M
