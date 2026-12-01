-- Tests for hammerspoon/dictate_dictionary_saver.lua. Temp files only; never the real dictionary.
local store = require("dictate_dictionary_store")
local saver = require("dictate_dictionary_saver")

local passed, failed = 0, 0
local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then passed = passed + 1 else failed = failed + 1; print("FAIL " .. name .. ": " .. tostring(err)) end
end
local function eq(actual, expected, label)
  if actual ~= expected then
    error(string.format("%s: expected %q, got %q", label or "value", tostring(expected), tostring(actual)), 2)
  end
end
local function slurp(p) local f = io.open(p, "rb"); if not f then return nil end local s = f:read("a"); f:close(); return s end

local FIXTURE = 'return {\n  terms = {\n    "Claude",\n  },\n  replacements = {},\n}\n'

-- A configured saver over temp files; returns the harness.
local function rig(phase)
  local h = { dict = os.tmpname(), marker = os.tmpname() .. ".marker", notices = {}, logs = {}, reloads = 0, phase = phase or "idle" }
  local f = assert(io.open(h.dict, "w")); f:write(FIXTURE); f:close()
  saver.configure({
    phase = function() return h.phase end, store = store, path = h.dict, marker = h.marker,
    notice = function(m, s) h.notices[#h.notices + 1] = m end,
    log = { i = function(m) h.logs[#h.logs + 1] = m end, w = function(m) h.logs[#h.logs + 1] = "W:" .. m end },
    before_reload = function() h.reloads = h.reloads + 1 end,
  })
  return h
end
local function cleanup(h) for _, p in ipairs({ h.dict, h.dict .. ".bak", h.marker }) do os.remove(p) end end

test("change_message joins successes and carries failures", function()
  eq(saver.change_message({ "A" }, {}), "Added A")
  eq(saver.change_message({ "A", "B" }, {}), "Added A, B")
  eq(saver.change_message({ "A" }, { "B" }), "Added A \xc2\xb7 couldn't add B")
  eq(saver.change_message({}, { "B", "C" }), "Couldn't add B, C")
end)

test("an idle save writes, leaves the marker and announces the reload", function()
  local h = rig()
  saver.save({ kind = "term", term = "Gawlas" })
  eq(store.find_term(store.load(h.dict), "Gawlas"), "Gawlas", "written")
  eq(slurp(h.marker), "Added Gawlas\n", "marker")
  eq(h.reloads, 1, "before_reload")
  eq(#h.notices, 0, "no notice")
  eq(saver.take_marker(), "Added Gawlas", "take_marker")
  eq(slurp(h.marker), nil, "marker consumed")
  cleanup(h)
end)

test("a busy save is queued with a visible notice and flushed together", function()
  local h = rig("recording")
  saver.save({ kind = "term", term = "Alpha" })
  saver.save({ kind = "mishearing", term = "Claude", heard = "clawed" })
  eq(h.notices[1], "Saves after this dictation", "notice")
  eq(slurp(h.dict), FIXTURE, "nothing written yet")
  h.phase = "idle"
  saver.flush()
  eq(h.reloads, 1, "one reload for the batch")
  eq(slurp(h.marker), "Added Alpha, Claude\n", "marker covers both")
  saver.flush(); eq(h.reloads, 1, "flush is a one-shot")
  cleanup(h)
end)

test("a failed save shows the reason now and logs only a fixed class", function()
  local h = rig()
  saver.save({ kind = "term", term = "claude" })
  eq(h.notices[1], "claude is already in your dictionary", "exists notice")
  eq(h.reloads, 0, "no reload")
  eq(slurp(h.marker), nil, "no marker")
  -- A term that makes the file unloadable: the Lua parse error quotes it.
  store._test_transform = function() return "return { SECRETTOKEN SECRETTOKEN" end
  saver.save({ kind = "term", term = "Zed" })
  store._test_transform = nil
  eq(h.notices[2]:find("^Could not save") ~= nil, true, "failure notice")
  local logged = table.concat(h.logs, "\n")
  eq(logged:find("SECRETTOKEN", 1, true), nil, "token not logged")
  eq(logged:find("would not load", 1, true) ~= nil, true, "class logged")
  eq(slurp(h.dict), FIXTURE, "file untouched")
  cleanup(h)
end)

test("save_all: two successes give one marker and one reload", function()
  local h = rig()
  saver.save_all({ { kind = "term", term = "Alpha" }, { kind = "term", term = "Beta" } })
  eq(slurp(h.marker), "Added Alpha, Beta\n", "marker")
  eq(h.reloads, 1, "one before_reload")
  cleanup(h)
end)

test("save_all: success then failure keeps the success in the marker", function()
  local h = rig()
  saver.save_all({ { kind = "term", term = "Alpha" }, { kind = "term", term = "claude" } })
  eq(slurp(h.marker), "Added Alpha \xc2\xb7 couldn't add claude\n", "marker")
  eq(h.reloads, 1, "one before_reload")
  cleanup(h)
end)

test("save_all: queued when busy, one notice, applied in one flush", function()
  local h = rig("recording")
  saver.save_all({ { kind = "term", term = "Alpha" }, { kind = "term", term = "Beta" } })
  eq(#h.notices, 1, "one notice")
  eq(h.notices[1], "Saves after this dictation", "notice")
  eq(slurp(h.dict), FIXTURE, "nothing written yet")
  h.phase = "idle"; saver.flush()
  eq(slurp(h.marker), "Added Alpha, Beta\n", "marker")
  eq(h.reloads, 1, "one reload")
  cleanup(h)
end)

test("failure classes are fixed labels, never the wrong one", function()
  local h = rig()
  saver.save({ kind = "term", term = "  " })
  local logged = table.concat(h.logs, "\n")
  eq(logged:find("invalid input", 1, true) ~= nil, true, "empty term class")
  eq(logged:find("io error", 1, true), nil, "not io error")
  cleanup(h)
end)

print(string.format("saver: %d passed, %d failed", passed, failed))
os.exit(failed == 0 and 0 or 1)
