-- Tests for hammerspoon/dictate_dictionary_store.lua. Temp files only; never the real dictionary.
local store = require("dictate_dictionary_store")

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

local FIXTURE = [[
-- Hand-edited dictionary. KEEP THIS COMMENT.
return {
  -- Names and vocabulary.
  terms = {
    "Claude",
    "Joel",
  },
  -- Spoken phrase -> written form.
  replacements = {
    ["my email"] = "you@example.com",
  },
}
]]

local function fixture(text)
  local p = os.tmpname()
  local f = assert(io.open(p, "w")); f:write(text or FIXTURE); f:close()
  return p
end
local function slurp(p) local f = assert(io.open(p, "rb")); local s = f:read("a"); f:close(); return s end

test("add_term inserts and the file still loads", function()
  local p = fixture()
  local ok = store.add_term(p, "Gawlas")
  eq(ok, true, "ok")
  local d = store.load(p)
  local found = false
  for _, t in ipairs(d.terms) do if t == "Gawlas" then found = true end end
  eq(found, true, "term present")
  eq(d.replacements["my email"], "you@example.com", "replacements kept")
  local text = slurp(p)
  eq(text:find("KEEP THIS COMMENT", 1, true) ~= nil, true, "header comment kept")
  eq(text:find("-- Spoken phrase", 1, true) ~= nil, true, "inner comment kept")
  os.remove(p)
end)

test("add_term is case-insensitive idempotent", function()
  local p = fixture()
  eq(store.add_term(p, "Gawlas"), true)
  local ok, why = store.add_term(p, "gawlas")
  eq(ok, false, "ok"); eq(why, "exists", "why")
  eq(#store.load(p).terms, 3, "count")
  os.remove(p)
end)

test("add_mishearing creates the table when missing", function()
  local p = fixture()
  local ok = store.add_mishearing(p, "Claude", "Flawed")
  eq(ok, true, "ok")
  eq(store.load(p).mishearings.Claude[1], "flawed", "lowercased")
  eq(#store.load(p).terms, 2, "term not duplicated")
  os.remove(p)
end)

test("add_mishearing appends to an existing entry", function()
  local p = fixture()
  store.add_mishearing(p, "Claude", "flawed")
  local ok = store.add_mishearing(p, "Claude", "clawed")
  eq(ok, true, "ok")
  local m = store.load(p).mishearings.Claude
  eq(#m, 2, "len")
  local set = {}
  for _, h in ipairs(m) do set[h] = true end
  eq(set.flawed and set.clawed, true, "both present")
  local ok2, why = store.add_mishearing(p, "claude", "CLAWED")
  eq(ok2, false); eq(why, "exists", "dup why")
  os.remove(p)
end)

test("add_mishearing adds the term when absent", function()
  local p = fixture()
  eq(store.add_mishearing(p, "Zed", "said"), true)
  local d = store.load(p)
  eq(store.find_term(d, "zed"), "Zed", "find_term")
  eq(d.mishearings.Zed[1], "said", "heard")
  os.remove(p)
end)

test("strings with quotes and backslashes round-trip", function()
  local p = fixture()
  local weird = 'He said "hi"\\'
  eq(store.add_term(p, weird), true)
  local d = store.load(p)
  eq(store.find_term(d, weird), weird, "round-trip")
  eq(store.add_mishearing(p, weird, 'a"b\\'), true)
  eq(store.load(p).mishearings[weird][1], 'a"b\\', "heard round-trip")
  os.remove(p)
end)

test("add_mishearing adds a second term into an existing mishearings table", function()
  local p = fixture()
  store.add_mishearing(p, "Claude", "flawed")
  eq(store.add_mishearing(p, "Joel", "jole"), true)
  local m = store.load(p).mishearings
  eq(m.Claude[1], "flawed"); eq(m.Joel[1], "jole", "second term")
  os.remove(p)
end)

test("single-quoted existing mishearing key gets the new heard word", function()
  local p = fixture("return {\n  terms = {\n    \"Claude\",\n  },\n  mishearings = {\n    ['Claude'] = { 'flawed' },\n  },\n}\n")
  eq(store.add_mishearing(p, "Claude", "clawed"), true)
  local m = store.load(p).mishearings.Claude
  local set = {}
  for _, h in ipairs(m) do set[h] = true end
  eq(set.flawed and set.clawed, true, "both kept")
  os.remove(p)
end)

test("an edit that does not take effect is a clean false and restores the file", function()
  local p = fixture("return {\n  terms = {\n    \"Claude\",\n  },\n  mishearings = {\n    [ [=[Claude]=] ] = { 'flawed' },\n  },\n}\n")
  local before = slurp(p)
  local ok, why = store.add_mishearing(p, "Claude", "clawed")
  eq(ok, false, "ok"); eq(type(why), "string", "why")
  eq(slurp(p), before, "bytes restored")
  os.remove(p)
end)

test("a block-commented terms decoy never reports a silent success", function()
  local p = fixture("return {\n--[[\nterms = {\n]]\n  terms = {\n    \"A\",\n  },\n}\n")
  local before = slurp(p)
  local ok = store.add_term(p, "Gawlas")
  if ok then eq(store.find_term(store.load(p), "Gawlas"), "Gawlas", "really inserted")
  else eq(slurp(p), before, "restored") end
  os.remove(p)
end)

test("load tolerates missing tables and unreadable files", function()
  local p = fixture("return { terms = { \"A\" } }\n")
  local d = store.load(p)
  eq(#d.replacements, 0); eq(next(d.mishearings), nil, "mishearings empty")
  local e = store.load("/nonexistent/dict.lua")
  eq(#e.terms, 0); eq(next(e.replacements), nil); eq(next(e.mishearings), nil)
  os.remove(p)
end)

local function mtime(p)
  local h = assert(io.popen("stat -f %m '" .. p .. "'")); local m = h:read("l"); h:close(); return m
end

test("a write that breaks the file is rejected before anything is written", function()
  local p = fixture()
  local before = slurp(p)
  local m0 = mtime(p)
  os.execute("sleep 1") -- so an unwanted write would show in the mtime
  store._test_transform = function() return "return {" end -- test-only seam: corrupt the new text
  local ok, why, class = store.add_term(p, "Gawlas")
  store._test_transform = nil
  eq(ok, false, "ok"); eq(type(why), "string", "why"); eq(why ~= "exists", true)
  eq(class, "would not load", "class")
  eq(slurp(p), before, "bytes unchanged")
  eq(mtime(p), m0, "file untouched")
  eq(io.open(p .. ".bak"), nil, "no backup for a rejected edit")
  os.remove(p)
end)

test("an edit that loads but did not take effect is rejected untouched", function()
  local p = fixture()
  local before, m0 = slurp(p), mtime(p)
  os.execute("sleep 1")
  store._test_transform = function(t) return (t:gsub('"Gawlas"', '"Other"')) end
  local ok, _, class = store.add_term(p, "Gawlas")
  store._test_transform = nil
  eq(ok, false, "ok"); eq(class, "did not take effect", "class")
  eq(slurp(p), before, "bytes unchanged"); eq(mtime(p), m0, "file untouched")
  os.remove(p)
end)

test("a good write leaves a .bak of the original and no temp file", function()
  local p = fixture()
  local before = slurp(p)
  eq(store.add_term(p, "Gawlas"), true, "ok")
  eq(slurp(p .. ".bak"), before, "bak holds the original")
  eq(io.open(p .. ".tmp"), nil, "no temp file left")
  os.remove(p); os.remove(p .. ".bak")
end)

test("exists carries its class", function()
  local p = fixture()
  local ok, why, class = store.add_term(p, "claude")
  eq(ok, false, "ok"); eq(why, "exists", "why"); eq(class, "exists", "class")
  os.remove(p)
end)

print(string.format("store: %d passed, %d failed", passed, failed))
os.exit(failed == 0 and 0 or 1)
