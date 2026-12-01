-- Fresh-install check: a ~/.hammerspoon holding ONLY the symlinks setup.sh makes
-- (paste, dictate_dictionary_store, dictate) must still resolve every require in the
-- load chain, because dictate.lua prepends the repo's hammerspoon/ dir to package.path
-- before its first repo require. No Hammerspoon needed: hs.fs.pathToAbsolute is
-- modelled with `realpath`, and the require graph is scanned from source.
local passed, failed = 0, 0
local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then passed = passed + 1 else failed = failed + 1; print("FAIL " .. name .. ": " .. tostring(err)) end
end
local function sh(cmd) local p = io.popen(cmd); local o = p:read("a"); p:close(); return (o:gsub("%s+$", "")) end
local function slurp(p) local f = assert(io.open(p, "rb")); local s = f:read("a"); f:close(); return s end

local repo = sh("pwd")
local src_dir = repo .. "/hammerspoon"
local fake_hs = sh("mktemp -d")
local setup = slurp(repo .. "/setup.sh")

-- Link exactly what setup.sh links (parsed from it, so the test follows the script).
local linked = {}
for name in (setup:match("for f in ([^;]-); do\n%s*ln %-sfn") or ""):gmatch("%S+") do
  linked[#linked + 1] = name
  os.execute(string.format("ln -s '%s/%s' '%s/%s'", src_dir, name, fake_hs, name))
end

local function module_dir_for(entry)  -- what dictate.lua computes at its top
  local real = sh(string.format("realpath '%s/%s'", fake_hs, entry))
  return real:match("^(.*)/")
end

-- Repo modules load by name and the require chain (static scan, transitively).
local function requires_of(file)
  local out = {}
  for name in slurp(file):gmatch('require%(?%s*"([%w_%.]+)"') do
    if not name:match("^hs%.") then out[name] = true end
  end
  return out
end

test("setup.sh links paste, store and dictate (init.lua requires paste first)", function()
  local set = {}
  for _, n in ipairs(linked) do set[n] = true end
  for _, n in ipairs({ "paste.lua", "dictate_dictionary_store.lua", "dictate.lua" }) do
    assert(set[n], n .. " not linked by setup.sh")
  end
end)

test("dictate.lua sets package.path before its first repo require", function()
  local text = slurp(src_dir .. "/dictate.lua")
  local path_at = text:find("package.path = module_dir", 1, true)
  local first_req = text:find('require%("[%w_]+"%)')
  assert(path_at, "no package.path prepend")
  assert(path_at < first_req, "a require runs before package.path is set")
end)

test("every require in the chain resolves through the computed package.path alone", function()
  local dir = assert(module_dir_for("dictate.lua"))
  assert(dir == src_dir, "module_dir " .. dir .. " is not the repo dir")
  local path = dir .. "/?.lua"  -- only what dictate.lua adds; nothing from fake_hs
  local seen, queue = {}, { "dictate" }
  while #queue > 0 do
    local mod = table.remove(queue)
    if not seen[mod] then
      seen[mod] = true
      local file = package.searchpath(mod, path)
      -- dictate_local is optional by design (pcall'd, user-provided).
      if not file and mod ~= "dictate_local" then error("require(\"" .. mod .. "\") does not resolve") end
      if file then for dep in pairs(requires_of(file)) do queue[#queue + 1] = dep end end
    end
  end
  for _, m in ipairs({ "dictate_core", "json", "paste", "dictate_config", "dictate_overlay",
    "dictate_dictionary_store", "dictate_dictionary_saver", "dictate_server_err" }) do
    assert(seen[m], m .. " not reached from dictate.lua")
  end
end)

test("modules loaded via optional() (learn, quickadd) resolve too", function()
  local path = module_dir_for("dictate.lua") .. "/?.lua"
  for _, m in ipairs({ "dictate_learn", "dictate_quickadd" }) do
    local file = assert(package.searchpath(m, path), m .. " missing")
    for dep in pairs(requires_of(file)) do assert(package.searchpath(dep, path), m .. " requires " .. dep) end
  end
end)

os.execute("rm -rf '" .. fake_hs .. "'")
print(string.format("requires: %d passed, %d failed", passed, failed))
os.exit(failed == 0 and 0 or 1)
