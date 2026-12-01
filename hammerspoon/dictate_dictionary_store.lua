-- Dictionary store: the one place that reads and edits dictate_dictionary.lua.
-- Pure Lua (io/os/loadfile only, no `hs`) so the Python skill script and tests can use it too.
-- Edits are textual insertions so the owner's comments and ordering survive; every write is
-- validated by loading the result, and the previous bytes are restored if it does not load.
local M = {}

-- Test-only seam: when set, called with the new file text before it is written.
M._test_transform = nil

local function read_file(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("a")
  f:close()
  return s
end

local function write_file(path, text)
  local f, err = io.open(path, "wb")
  if not f then return false, err end
  f:write(text)
  f:close()
  return true
end

local function q(s) return (string.format("%q", s):gsub("\\\n", "\\n")) end

local function list(t)
  local out = {}
  if type(t) == "table" then for _, v in ipairs(t) do out[#out + 1] = v end end
  return out
end

local function load_text(text, name)
  local fn, err = load(text, "=" .. (name or "dictionary"), "t", {})
  if not fn then return nil, err end
  local ok, d = pcall(fn)
  if not ok then return nil, d end
  if type(d) ~= "table" then return nil, "dictionary did not return a table" end
  return d
end

local function normalize(d)
  d = d or {}
  local out = { terms = list(d.terms), replacements = {}, mishearings = {} }
  if type(d.replacements) == "table" then for k, v in pairs(d.replacements) do out.replacements[k] = v end end
  if type(d.mishearings) == "table" then
    for k, v in pairs(d.mishearings) do out.mishearings[k] = list(v) end
  end
  return out
end

function M.load(path)
  local text = read_file(path)
  if not text then return normalize() end
  return normalize(load_text(text, path))
end

function M.find_term(dict, word)
  if type(word) ~= "string" then return nil end
  local lw = word:lower()
  for _, t in ipairs(dict.terms or {}) do
    if type(t) == "string" and t:lower() == lw then return t end
  end
  return nil
end

-- Writes `text` to path after a .bak copy; restores the original bytes if it does not load.
-- `verify(dict)` (normalized) must return true or a short reason; it proves the edit took effect.
local function commit(path, original, text, verify)
  if M._test_transform then text = M._test_transform(text) end
  local ok, err = write_file(path .. ".bak", original)
  if not ok then return false, "cannot write backup: " .. tostring(err) end
  ok, err = write_file(path, text)
  if not ok then write_file(path, original); return false, "cannot write: " .. tostring(err) end
  local d, lerr = load_text(read_file(path) or "", path)
  if not d then
    write_file(path, original)
    return false, "dictionary would not load, restored: " .. tostring(lerr)
  end
  local vok, reason = verify(normalize(d))
  if vok ~= true then
    write_file(path, original)
    return false, "edit did not take effect, restored: " .. tostring(reason)
  end
  return true
end

-- Insert `snippet` right after the `{` that ends the first match of `open_pattern` at or after `from`.
local function insert_after_open(text, open_pattern, snippet, from)
  local _, e = text:find(open_pattern, from or 1)
  if not e then return nil end
  return text:sub(1, e) .. snippet .. text:sub(e + 1), e
end

local function add_term_text(text, term)
  return insert_after_open(text, "\n%s*terms%s*=%s*{", "\n    " .. q(term) .. ",")
end

local function add_heard_text(text, dict, term, heard)
  local entry = "\n    " .. q(heard) .. ","
  local key
  for k in pairs(dict.mishearings) do if k:lower() == term:lower() then key = k end end
  local _, tbl_end = text:find("\n%s*mishearings%s*=%s*{")
  if not tbl_end then
    local last = text:match(".*()}")
    if not last then return nil end
    local block = "  mishearings = {\n    [" .. q(term) .. "] = { " .. q(heard) .. " },\n  },\n"
    return text:sub(1, last - 1) .. block .. text:sub(last)
  end
  if key then
    local spellings = { q(key) }
    if not key:find("[\\'\n]") then spellings[2] = "'" .. key .. "'" end
    for _, sp in ipairs(spellings) do
      local out = insert_after_open(text, "%[%s*" .. sp:gsub("%p", "%%%0") .. "%s*%]%s*=%s*{", entry, tbl_end)
      if out then return out end
    end
  end
  return text:sub(1, tbl_end) .. "\n    [" .. q(term) .. "] = { " .. q(heard) .. " }," .. text:sub(tbl_end + 1)
end

local function prepare(path)
  local original = read_file(path)
  if not original then return nil, nil, "cannot read dictionary" end
  local d, err = load_text(original, path)
  if not d then return nil, nil, "dictionary does not load: " .. tostring(err) end
  return original, normalize(d)
end

function M.add_term(path, term)
  term = type(term) == "string" and term:match("^%s*(.-)%s*$") or ""
  if term == "" then return false, "empty term" end
  local original, dict, err = prepare(path)
  if not original then return false, err end
  if M.find_term(dict, term) then return false, "exists" end
  local text = add_term_text(original, term)
  if not text then return false, "no terms table found" end
  return commit(path, original, text, function(d)
    return M.find_term(d, term) and true or "term not found after insert"
  end)
end

function M.add_mishearing(path, term, heard)
  term = type(term) == "string" and term:match("^%s*(.-)%s*$") or ""
  heard = type(heard) == "string" and heard:match("^%s*(.-)%s*$"):lower() or ""
  if term == "" or heard == "" then return false, "empty term or heard text" end
  local original, dict, err = prepare(path)
  if not original then return false, err end
  local canonical = M.find_term(dict, term)
  local text = original
  if not canonical then
    text = add_term_text(text, term)
    if not text then return false, "no terms table found" end
    canonical = term
  end
  for k, list_ in pairs(dict.mishearings) do
    if k:lower() == canonical:lower() then
      for _, h in ipairs(list_) do if h:lower() == heard then return false, "exists" end end
    end
  end
  text = add_heard_text(text, dict, canonical, heard)
  if not text then return false, "no place to insert mishearing" end
  return commit(path, original, text, function(d)
    if not M.find_term(d, canonical) then return "term not found after insert" end
    for k, l in pairs(d.mishearings) do
      if k:lower() == canonical:lower() then
        for _, h in ipairs(l) do if h == heard then return true end end
      end
    end
    return "heard text not under the term after insert"
  end)
end

-- The one-line message shown after the reload a save causes. added/failed are
-- lists of words; pure so the tests can pin the wording.
function M.change_message(added, failed)
  local parts = {}
  if #added > 0 then parts[#parts + 1] = "Added " .. table.concat(added, ", ") end
  if #failed > 0 then parts[#parts + 1] = "couldn't add " .. table.concat(failed, ", ") end
  local msg = table.concat(parts, " \xc2\xb7 ")
  return (msg:gsub("^%l", string.upper))
end

return M
