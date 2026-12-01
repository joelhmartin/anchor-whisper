-- Hold-to-talk dictation: sox records, whisper-cli transcribes, a warm
-- headless Claude Code worker cleans up, paste.lua inserts.
-- Config: dictate_config.lua (repo defaults) + ~/.hammerspoon/dictate_local.lua
-- (overrides) + <repo>/.env (backend/model/key settings).
-- Dictionary: ~/.hammerspoon/dictate_dictionary.lua (hand-edited, gitignored; see dictate_dictionary.example.lua).
local core = require("dictate_core")
local paste = require("paste")

-- Logging ---------------------------------------------------------------------
-- hs.logger alone writes to the Hammerspoon console, which is an in-memory
-- buffer wiped by every reload. A week of "it was failing earlier" could not be
-- answered because of that, so every line also goes to a file that survives
-- reloads and reboots. The console stays as the live view; the file is the
-- record.
local console_log = hs.logger.new("dictate", "info")
local LOG_DIR = os.getenv("HOME") .. "/.local/share/dictate/logs"
local LOG_FILE = LOG_DIR .. "/dictate.log"
local LOG_MAX_BYTES = 5 * 1024 * 1024
hs.execute("mkdir -p '" .. LOG_DIR .. "'")

local function log_rotate_if_needed()
  local attrs = hs.fs.attributes(LOG_FILE)
  if attrs and attrs.size > LOG_MAX_BYTES then
    os.remove(LOG_FILE .. ".1")
    os.rename(LOG_FILE, LOG_FILE .. ".1")
  end
end

local function log_write(level, msg)
  log_rotate_if_needed()
  local fh = io.open(LOG_FILE, "a")
  if not fh then return end
  fh:write(string.format("%s %-5s %s\n", os.date("%Y-%m-%d %H:%M:%S"), level, tostring(msg)))
  fh:close()
end

-- Same shape as hs.logger so every existing call site keeps working.
local log = {
  i = function(msg) console_log.i(msg); log_write("INFO", msg) end,
  w = function(msg) console_log.w(msg); log_write("WARN", msg) end,
  e = function(msg) console_log.e(msg); log_write("ERROR", msg) end,
  d = function(msg) console_log.d(msg) end, -- debug stays console-only
}

-- Child stderr is multi-line and chatty (whisper-server alone emits a dozen
-- ggml/metal banner lines at every start), which buried the real entries: 184
-- of the first 630 lines in the log were continuation junk. Collapsed to one
-- line so every record stays greppable.
local function oneline(text, limit)
  if not text or text == "" then return "" end
  return (text:gsub("%s+", " "):gsub("^%s+", ""):sub(1, limit or 160))
end

-- One structured line per dictation, so timings can be grepped and compared
-- instead of reconstructed from prose. Written by finish paths via log_run().
local function log_run(fields)
  local order = { "outcome", "held_s", "audio_s", "transcribe_s", "cleanup_s", "chars", "app", "wav" }
  local parts = {}
  for _, k in ipairs(order) do
    local v = fields[k]
    if v ~= nil then parts[#parts + 1] = k .. "=" .. tostring(v) end
  end
  log_write("RUN", table.concat(parts, " "))
end

-- ~/.hammerspoon holds symlinks into the repo; hs.fs.pathToAbsolute resolves
-- them to the repo's hammerspoon/ directory. Computed once: used below for
-- the .env lookup, and at the bottom for the repo-edit reload watchers.
local module_dir
do
  local src = debug.getinfo(1, "S").source:sub(2)
  local real = hs.fs.pathToAbsolute(src)
  module_dir = real and real:match("^(.*)/")
end
local ENV_FILE = module_dir and hs.fs.pathToAbsolute(module_dir .. "/../.env")
local REPO_ROOT = module_dir and hs.fs.pathToAbsolute(module_dir .. "/..")

-- Config ---------------------------------------------------------------------
local cfg = require("dictate_config")

-- One level of nested-table merge, so e.g. dictate_local.lua's
-- `cleanup = { backend = ... }` overrides only the fields it sets instead of
-- replacing cfg.cleanup wholesale and dropping timeout_s/local_fallback.
local function merge_into(dst, src)
  for k, v in pairs(src) do
    if type(v) == "table" and type(dst[k]) == "table" then
      for kk, vv in pairs(v) do dst[k][kk] = vv end
    else
      dst[k] = v
    end
  end
end

local overrides = {} -- the dictate_local table, kept for M.compare's re-resolution
do
  local ok, o = pcall(require, "dictate_local")
  if ok and type(o) == "table" then
    overrides = o
    merge_into(cfg, overrides)
  end
end

-- Wispr Flow-style floating pill; see dictate_overlay.lua.
local overlay = require("dictate_overlay")
overlay.configure(cfg.overlay)
overlay.booting() -- spinner until the first whisper-server adopt() (see M._booted)

-- Cleanup backend resolution: <repo>/.env > dictate_local > dictate_config.
local CLEANUP
do
  local env = {}
  if ENV_FILE then
    local fh = io.open(ENV_FILE)
    if fh then
      env = core.parse_env_file(fh:read("a"))
      fh:close()
    end
  end
  CLEANUP = core.resolve_cleanup(cfg, env, overrides, os.getenv)
  if CLEANUP.reason then log.w("cleanup backend: " .. CLEANUP.reason .. "; using local") end
  cfg.claude_model = CLEANUP.local_model -- the worker section below reads this
end

-- Shared label for the menubar and the startup log.
local function cleanup_label()
  if CLEANUP.backend == "local" then return "local/" .. cfg.claude_model end
  return CLEANUP.backend .. "/" .. CLEANUP.model
end

-- Subtle start/stop/error sounds, like Wispr Flow. Names are macOS system
-- sounds (see /System/Library/Sounds). Set a name to false in config to mute.
local sounds = {}
local function load_sounds()
  for _, k in ipairs({ "start", "stop", "error" }) do
    local name = cfg.sounds and cfg.sounds[k]
    if name then
      local s = hs.sound.getByName(name)
      if s then sounds[k] = s:volume(cfg.sounds.volume or 0.25) else log.w("sound not found: " .. tostring(name)) end
    end
  end
end
local function play_sound(k)
  local s = sounds[k]
  if s then pcall(function() s:stop(); s:play() end) end
end
load_sounds()

local dictionary = { terms = {}, replacements = {}, mishearings = {} }
do
  local okStore, store = pcall(require, "dictate_dictionary_store")
  if okStore then
    local ok, d = pcall(store.load, os.getenv("HOME") .. "/.hammerspoon/dictate_dictionary.lua")
    if ok and type(d) == "table" then
      dictionary.terms = d.terms or {}
      dictionary.replacements = d.replacements or {}
      dictionary.mishearings = d.mishearings or {}
    end
  end
end

local SYSTEM_PROMPT = core.build_system_prompt(cfg.prompt, dictionary)
local WHISPER_PROMPT = core.build_whisper_prompt(dictionary.terms, cfg.whisper_prompt_max_chars)

hs.execute("mkdir -p '" .. cfg.work_dir .. "'")

local M = {}
M._booted = false -- true after the boot phase ends (ready or failed); never drops again
M.overlay_demo = overlay.demo

-- Environment for child processes. Hammerspoon's own env lacks ~/.local/bin
-- and /opt/homebrew/bin; the Claude CLI needs HOME for ~/.claude.
local function child_env()
  local home = os.getenv("HOME")
  return {
    HOME = home,
    USER = os.getenv("USER") or "",
    LANG = "en_US.UTF-8",
    TMPDIR = os.getenv("TMPDIR") or "/tmp",
    PATH = home .. "/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
  }
end

-- Claude worker ---------------------------------------------------------------
-- One long-lived `claude -p` in stream-json mode. Each request is one user
-- message on stdin; the reply is the `result` event on stdout.
local worker = nil          -- the warm worker serving requests
local pending_worker = nil  -- a replacement that is booting/warming
local worker_generation = 0
local respawn_attempts = 0
local last_used = os.time()

-- Hammerspoon garbage-collects unreferenced timers, so every one-shot timer
-- is held here until it fires.
local timers = {}
local function later(seconds, fn)
  local t
  t = hs.timer.doAfter(seconds, function()
    timers[t] = nil
    fn()
  end)
  timers[t] = true
  return t
end

local spawn_worker   -- forward declaration
local recycle_worker -- forward declaration

local function worker_args()
  return {
    "-p", "--model", cfg.claude_model,
    "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
    "--system-prompt", SYSTEM_PROMPT,
    "--tools", "", "--max-turns", "1",
    "--strict-mcp-config", "--mcp-config", '{"mcpServers":{}}',
    "--setting-sources", "", "--no-session-persistence",
  }
end

local function fail_pending(w, label)
  local p = w.pending
  if not p then return end
  w.pending = nil
  if p.timer then p.timer:stop() end
  p.cb(false, label)
end

local function handle_line(w, line)
  local ev = core.decode_event(line)
  if not ev then return end
  local status, payload = core.decode_result(ev)
  if not status then return end
  local p = w.pending
  if not p then return end
  w.pending = nil
  if p.timer then p.timer:stop() end
  w.requests = w.requests + 1
  if status == "success" then p.cb(true, payload) else p.cb(false, payload) end
end

local function send(w, text, cb)
  if w.pending then cb(false, "busy"); return end
  local p = { cb = cb }
  p.timer = hs.timer.doAfter(cfg.request_timeout_s, function()
    if w.pending == p then
      w.pending = nil
      w.ready = false -- stop routing to a worker that may be hung
      log.w("worker request timed out")
      cb(false, "timeout")
      recycle_worker("request timeout")
    end
  end)
  w.pending = p
  w.task:setInput(core.encode_request(text))
end

local function schedule_respawn(on_ready)
  respawn_attempts = respawn_attempts + 1
  if respawn_attempts > 3 then
    hs.alert.show("Dictation: Claude worker will not start. See Hammerspoon console.")
    return
  end
  later(2, function() spawn_worker(on_ready) end)
end

local function on_worker_exit(w, code, _, stderr)
  if w.pending then fail_pending(w, "exited") end
  if w ~= worker and w ~= pending_worker then return end -- retired worker; nothing to do
  log.w(string.format("worker gen %d exited (code %s): %s", w.gen, tostring(code), oneline(stderr, 160)))
  if w == worker then worker = nil end
  if w == pending_worker then pending_worker = nil end
  schedule_respawn(w.on_ready)
end

spawn_worker = function(on_ready)
  if pending_worker then
    if on_ready then
      local prev = pending_worker.on_ready
      pending_worker.on_ready = function(w) if prev then prev(w) end on_ready(w) end
    end
    return pending_worker
  end
  worker_generation = worker_generation + 1
  local w = { requests = 0, ready = false, pending = nil, buf = core.LineBuffer.new(),
              gen = worker_generation, on_ready = on_ready }
  w.task = hs.task.new(cfg.claude_bin,
    function(code, out, err) on_worker_exit(w, code, out, err) end,
    function(_, stdout, _)
      for _, line in ipairs(w.buf:push(stdout)) do handle_line(w, line) end
      return true
    end,
    worker_args())
  w.task:setEnvironment(child_env())
  w.task:setWorkingDirectory(cfg.work_dir)
  if not w.task:start() then
    log.e("could not start claude worker at " .. cfg.claude_bin)
    hs.alert.show("Dictation: could not start Claude worker")
    return nil
  end
  pending_worker = w
  -- Warm it so the first real request gets the fast path. The worker starts
  -- serving only once warm; until then `worker` keeps pointing at the old one.
  send(w, "warm up", function(ok, label)
    if not ok then
      log.w("warm-up failed (" .. tostring(label) .. ")")
      if pending_worker == w then pending_worker = nil end
      if w.task:isRunning() then w.task:terminate() end
      schedule_respawn(w.on_ready)
      return
    end
    w.ready = true
    w.requests = 0 -- the warm-up does not count toward the request cap
    respawn_attempts = 0
    pending_worker = nil
    worker = w
    log.i(string.format("worker gen %d ready (model %s)", w.gen, cfg.claude_model))
    if w.on_ready then w.on_ready(w) end
  end)
  return w
end

-- Boot and warm a replacement first, then retire the old one, so nobody waits
-- on startup. If the replacement never warms, the old worker keeps serving.
recycle_worker = function(reason)
  if pending_worker then return end
  local old = worker
  log.i("recycling worker: " .. reason)
  spawn_worker(function(neww)
    if old and old ~= neww and old.task:isRunning() then old.task:terminate() end
  end)
end

function M.restart_worker()
  respawn_attempts = 0
  recycle_worker("manual restart")
end

-- Public: clean up a transcript. cb(ok, text_or_error_label).
function M.cleanup(text, cb)
  last_used = os.time()
  if not worker or not worker.ready then
    cb(false, "worker not ready")
    if (not worker or not worker.ready) and not pending_worker then recycle_worker("stale worker") end
    return
  end
  local w = worker
  send(w, text, function(ok, result)
    cb(ok, result)
    if ok and w.requests >= cfg.worker_max_requests and w == worker then
      recycle_worker("request cap")
    end
  end)
end

-- Idle recycle so a stale worker does not hold hours-old context.
local idle_timer = hs.timer.doEvery(60, function()
  if worker and worker.requests > 0 and (os.time() - last_used) > cfg.worker_idle_seconds then
    recycle_worker("idle")
    last_used = os.time()
  end
end)
M._idle_timer = idle_timer -- keep a reference so it is not collected

-- The local worker is the default backend and the automatic fallback for the
-- others, so it spawns whenever either applies.
if CLEANUP.backend == "local" or cfg.cleanup.local_fallback then
  spawn_worker()
end

-- API cleanup -----------------------------------------------------------------
local json = require("json")

-- One transport for every provider adapter. cb(ok, text_or_label).
local function cleanup_api(backend_name, model, key, text, cb)
  local adapter = core.backends[backend_name]
  local req = adapter.build(model, key, SYSTEM_PROMPT, text)
  local done = false
  local started = hs.timer.secondsSinceEpoch()
  local timeout = cfg.cleanup.timeout_s or 10
  later(timeout, function()
    if done then return end
    done = true
    cb(false, "timeout")
  end)
  hs.http.asyncPost(req.url, json.encode(req.body), req.headers, function(status, body, _)
    if done then return end
    done = true
    if status ~= 200 then
      log.w(string.format("%s HTTP %s: %s", backend_name, tostring(status), (body or ""):sub(1, 200)))
      cb(false, "http " .. tostring(status))
      return
    end
    local out, label = adapter.parse(body)
    if not out then cb(false, label or "parse") return end
    log.i(string.format("cleanup via %s/%s in %.2fs", backend_name, model, hs.timer.secondsSinceEpoch() - started))
    cb(true, out)
  end)
end

-- Public: clean up a transcript with the configured backend. cb(ok, text_or_label).
function M.clean(text, cb)
  if CLEANUP.backend == "local" then return M.cleanup(text, cb) end
  cleanup_api(CLEANUP.backend, CLEANUP.model, CLEANUP.key, text, function(ok, out)
    if ok then return cb(true, out) end
    log.w(CLEANUP.backend .. " cleanup failed (" .. tostring(out) .. ")")
    if cfg.cleanup.local_fallback then
      log.i("falling back to local worker")
      return M.cleanup(text, cb)
    end
    cb(false, out)
  end)
end

-- Run one transcript through every backend that has a key, plus local, and
-- write timings and outputs to out_path (default /tmp/dictate-compare.txt).
function M.compare(text, out_path)
  out_path = out_path or "/tmp/dictate-compare.txt"
  local rows, pending = {}, 0
  local function finish_one(name, model, t0, ok, out)
    rows[#rows + 1] = string.format("%-10s %-24s %6.2fs  %s  %s", name, model or "-", hs.timer.secondsSinceEpoch() - t0, ok and "ok " or "ERR", tostring(out))
    pending = pending - 1
    if pending == 0 then
      local f = io.open(out_path, "w"); f:write(table.concat(rows, "\n") .. "\n"); f:close()
      log.i("compare written to " .. out_path) -- console only; never a screen alert
    end
  end
  local env = {}  -- reuse the same resolution as at load: read the .env file again
  if ENV_FILE then
    local fh = io.open(ENV_FILE); if fh then env = core.parse_env_file(fh:read("a")); fh:close() end
  end
  local jobs = { { "local", nil, nil } }
  for _, name in ipairs({ "anthropic", "openai", "gemini" }) do
    -- Force each candidate to resolve as `name` regardless of the globally
    -- configured DICTATE_BACKEND (which would otherwise win precedence for
    -- every candidate): strip DICTATE_BACKEND/DICTATE_MODEL from the env
    -- copy and `cleanup` from the locals copy, so every backend with a key
    -- gets raced, not only the one currently selected.
    local benv = {}
    for k, v in pairs(env) do
      if k ~= "DICTATE_BACKEND" and k ~= "DICTATE_MODEL" then benv[k] = v end
    end
    local blocals = {}
    for k, v in pairs(overrides) do if k ~= "cleanup" then blocals[k] = v end end
    local r = core.resolve_cleanup({ cleanup = { backend = name }, cleanup_models = cfg.cleanup_models }, benv, blocals, os.getenv)
    if r.backend == name then
      -- The actually-configured backend keeps its configured model; the
      -- others use their own provider default (r.model already is that,
      -- since DICTATE_MODEL/cleanup.model were stripped above).
      local model = (name == CLEANUP.backend) and CLEANUP.model or r.model
      jobs[#jobs + 1] = { name, model, r.key }
    end
  end
  pending = #jobs
  for _, j in ipairs(jobs) do
    local t0 = hs.timer.secondsSinceEpoch()
    if j[1] == "local" then M.cleanup(text, function(ok, out) finish_one("local", cfg.claude_model, t0, ok, out) end)
    else cleanup_api(j[1], j[2], j[3], text, function(ok, out) finish_one(j[1], j[2], t0, ok, out) end) end
  end
end

-- Whisper server --------------------------------------------------------------
-- A resident whisper-server keeps the model loaded. A replacement is always
-- booted on the other of two loopback ports and adopted only once it answers,
-- so a restart never leaves a window with no server (mirrors recycle_worker).
local whisper = { active = nil, pending = nil, ready = false, attempts = 0 }

-- Model/language/VAD flags shared by whisper-server and the whisper-cli
-- fallback so both transcribe identically.
local function whisper_model_args()
  local args = { "-m", cfg.whisper_model, "-l", "en", "-nt" }
  if cfg.whisper_vad_model and hs.fs.attributes(cfg.whisper_vad_model) then
    args[#args + 1] = "--vad"; args[#args + 1] = "--vad-model"; args[#args + 1] = cfg.whisper_vad_model
  else
    log.w("VAD model missing (" .. tostring(cfg.whisper_vad_model) .. "); silence may transcribe as text. Run setup.sh")
  end
  return args
end

local function whisper_url(path)
  local port = whisper.active and whisper.active.port or cfg.whisper_port
  return string.format("http://127.0.0.1:%d%s", port, path)
end

local function other_port()
  if whisper.active and whisper.active.port == cfg.whisper_port then return cfg.whisper_port + 1 end
  return cfg.whisper_port
end

local start_server -- forward declaration

-- Servers on their way out, held until the OS process is confirmed gone.
-- terminate() only sends SIGTERM and returns immediately; a whisper-server
-- still loading its 1.6 GB model can miss it. adopt() used to ask once and
-- then drop its only reference to the old entry, which left the process
-- tracked by nothing -- not active, not pending, so not even the shutdown
-- sweep could see it. Two servers, 1.7 GB each, were found alive on
-- 2026-09-16, one of them 41 minutes after being replaced.
local retiring = {}

-- SIGTERM went unanswered, so escalate. hs.task can only send SIGTERM, hence
-- the shelling out. Re-checking isRunning() first keeps us from SIGKILLing a
-- recycled pid, and comm is verified for the same reason: this is kill -9 on
-- a number that was only ever ours by assumption.
local function reap(entry, attempt)
  if not entry.task:isRunning() then retiring[entry] = nil return end
  local pid = entry.task:pid()
  if attempt > 3 or not pid or pid <= 0 then
    log.e(string.format("whisper-server (port %d, pid %s) outlived SIGKILL; giving up on it",
      entry.port, tostring(pid)))
    retiring[entry] = nil
    return
  end
  local comm = hs.execute("/bin/ps -p " .. pid .. " -o comm=") or ""
  if not comm:find("whisper-server", 1, true) then
    retiring[entry] = nil -- exited already; the pid now belongs to someone else
    return
  end
  log.w(string.format("whisper-server (port %d, pid %d) still up after terminate; sending SIGKILL",
    entry.port, pid))
  hs.execute("/bin/kill -9 " .. pid)
  later(2, function() reap(entry, attempt + 1) end)
end

local function retire(entry)
  if not entry then return end
  retiring[entry] = true
  if entry.task:isRunning() then entry.task:terminate() end
  later(2, function() reap(entry, 1) end)
end

local JUST_ADDED = os.getenv("HOME") .. "/.local/share/dictate/just-added"

-- Ends the boot phase exactly once: success (first adopt) or terminal failure
-- (server cannot start). Either way the spinner stops and chords are accepted
-- again, so a dead server shows its failure instead of a stuck spinner. The
-- just-added marker, if any, becomes the message.
local function finish_boot(ok)
  if M._booted then return end
  M._booted = true
  overlay.boot_done()
  local f = io.open(JUST_ADDED, "r")
  local msg = f and f:read("*l"); if f then f:close(); os.remove(JUST_ADDED) end
  if not ok then
    overlay.notice("Dictation server failed to start", 4)
  elseif msg and msg ~= "" then
    overlay.notice(msg, 2.5)
  end
end

local function adopt(entry)
  local old = whisper.active
  whisper.active = entry
  whisper.ready = true
  whisper.attempts = 0
  log.i("whisper-server ready on port " .. entry.port)
  if old and old ~= entry then retire(old) end
  finish_boot(true)
end

-- A 200 on the target port is not proof this entry's own process answered it:
-- something else (another server, a leftover process) may be squatting on the
-- port while whisper-server is still loading its model. whisper-server
-- identifies itself via a "Server: whisper.cpp" header and its HTML title, so
-- check that before trusting readiness.
local function is_whisper_server(status, body, headers)
  if status ~= 200 then return false end
  local server = headers and (headers.Server or headers.server)
  if server == "whisper.cpp" then return true end
  return type(body) == "string" and body:find("Whisper.cpp Server", 1, true) ~= nil
end

local function probe(entry, deadline)
  hs.http.asyncGet(string.format("http://127.0.0.1:%d/", entry.port), nil, function(status, body, headers)
    if not entry.task:isRunning() then return end
    if is_whisper_server(status, body, headers) then
      if whisper.pending == entry then whisper.pending = nil end
      adopt(entry)
      return
    end
    if hs.timer.secondsSinceEpoch() > deadline then
      log.e("whisper-server on port " .. entry.port .. " never became ready; giving up on it")
      if whisper.pending == entry then whisper.pending = nil end
      retire(entry) -- same reason as adopt(): a bare terminate() can go unheard
      if not whisper.active and not whisper.pending then finish_boot(false) end
      return
    end
    later(0.5, function() probe(entry, deadline) end)
  end)
end

local SERVER_ERR_FILE = LOG_DIR .. "/whisper-server.err"
local SERVER_ERR_KEEP = 256 * 1024

local function sh_quote(text)
  return "'" .. tostring(text):gsub("'", "'\\''") .. "'"
end

-- Last n bytes of the server's stderr file, for the exit log line.
local function server_err_tail(n)
  local fh = io.open(SERVER_ERR_FILE, "rb")
  if not fh then return "" end
  local size = fh:seek("end")
  fh:seek("set", math.max(0, size - n))
  local text = fh:read("a") or ""
  fh:close()
  return text
end

-- The file is append-only across servers; trim it once per Hammerspoon start
-- so it cannot grow forever.
do
  local attrs = hs.fs.attributes(SERVER_ERR_FILE)
  if attrs and attrs.size > SERVER_ERR_KEEP then
    hs.execute(string.format("/usr/bin/tail -c %d %s > %s.tmp && /bin/mv %s.tmp %s",
      SERVER_ERR_KEEP, sh_quote(SERVER_ERR_FILE), sh_quote(SERVER_ERR_FILE),
      sh_quote(SERVER_ERR_FILE), sh_quote(SERVER_ERR_FILE)))
  end
end

start_server = function(port)
  local entry = { port = port }
  local args = whisper_model_args()
  for _, a in ipairs({ "--host", "127.0.0.1", "--port", tostring(port) }) do args[#args + 1] = a end
  -- hs.task never drains a child's stderr pipe, and whisper-server writes
  -- ~1.6 KB of it per /inference. At ~64 KB (request ~40) the pipe is full and
  -- the server blocks in write(2) mid-request: "/" still answers, /inference
  -- hangs, SIGTERM is ignored. So stderr goes to a file instead; `exec` keeps
  -- the server as this shell's pid, so task:pid() and the comm check in reap()
  -- still describe whisper-server itself.
  local cmd = "exec " .. sh_quote(cfg.whisper_server_bin)
  for _, a in ipairs(args) do cmd = cmd .. " " .. sh_quote(a) end
  cmd = cmd .. " >>" .. sh_quote(SERVER_ERR_FILE) .. " 2>&1"
  entry.task = hs.task.new("/bin/sh", function(code)
    log.w(string.format("whisper-server (port %d) exited (code %s): %s", port, tostring(code),
      oneline(server_err_tail(300), 300)))
    local was_pending = (whisper.pending == entry)
    if was_pending then whisper.pending = nil end
    if whisper.active ~= entry then
      if was_pending then
        whisper.attempts = whisper.attempts + 1
        if whisper.attempts <= 3 then
          later(2, function() if not whisper.pending then whisper.pending = start_server(port) end end)
        else
          log.e("whisper-server keeps failing to start; using whisper-cli until 'Restart Whisper server'")
          finish_boot(false)
        end
      end
      return -- a retired server; nothing to do
    end
    whisper.active = nil
    whisper.ready = false
    whisper.attempts = whisper.attempts + 1
    if whisper.attempts <= 3 then
      later(2, function() if not whisper.pending then whisper.pending = start_server(port) end end)
    else
      log.e("whisper-server keeps dying; using whisper-cli until 'Restart Whisper server'")
    end
  end, { "-c", cmd })
  entry.task:setEnvironment(child_env())
  if not entry.task:start() then
    log.e("could not start whisper-server at " .. cfg.whisper_server_bin)
    later(0, function() finish_boot(false) end) -- overlay/notice need the module fully loaded
    return nil
  end
  probe(entry, hs.timer.secondsSinceEpoch() + cfg.whisper_server_boot_s)
  return entry
end

function M.restart_whisper()
  if whisper.pending then return end
  whisper.attempts = 0
  whisper.pending = start_server(other_port())
end

whisper.pending = start_server(cfg.whisper_port)

-- Menubar ---------------------------------------------------------------------
local menubar = hs.menubar.new()
local GLYPH = {
  idle = "◌",
  recording = hs.styledtext.new("●", { color = { red = 0.9, green = 0.15, blue = 0.15 } }),
  processing = "…",
}
local phase = "idle"

-- Assigned far below, once the recording state it has to tear down exists.
-- Declared here because set_phase's watchdog, the Esc hotkey and the menubar
-- item all reach for it.
local cancel
local cancel_hotkey

-- Fires only when a run will never finish on its own. It is deliberately
-- slack: the legitimate worst case chains the timeouts below it -- a
-- whisper-server request bounded by whisper_request_timeout_s, then
-- cleanup.timeout_s. A tighter watchdog would kill healthy long jobs, which is
-- the failure it is meant to prevent. Impatience is Esc's job, not this
-- timer's.
local stuck_timer = nil

local flush_dictionary_queue -- defined below set_phase; runs queued dictionary saves at idle

local function set_phase(p)
  phase = p
  if menubar then menubar:setTitle(GLYPH[p] or GLYPH.idle) end
  if stuck_timer then stuck_timer:stop(); stuck_timer = nil end
  -- Esc is live only while a dictation is: otherwise this would swallow
  -- Escape everywhere in macOS.
  if cancel_hotkey then
    if p == "idle" then cancel_hotkey:disable() else cancel_hotkey:enable() end
  end
  if p == "processing" then
    overlay.processing()
    stuck_timer = hs.timer.doAfter(cfg.stuck_timeout_s or 180, function()
      stuck_timer = nil
      cancel("stuck")
    end)
  elseif p == "idle" then
    overlay.hide() -- no-op while a done()/error() flash is in progress
    flush_dictionary_queue()
  end
  -- Recording has no branch here on purpose: the pill and the start sound
  -- are delayed by min_hold_ms (see start_recording) so a quick date-hotkey
  -- tap does not flicker or chirp.
end

-- Saving the dictionary reloads Hammerspoon (configWatcher), which would kill an
-- in-flight dictation, so a change made mid-dictation waits for idle.
-- change = { kind = "term", term } | { kind = "mishearing", term, heard }
local pending_dictionary = {}
local function write_marker(added, failed)
  local msg = require("dictate_dictionary_store").change_message(added, failed)
  hs.execute("mkdir -p '" .. JUST_ADDED:match("^(.*)/") .. "'")
  local f = io.open(JUST_ADDED, "w")
  if f then f:write(msg, "\n"); f:close() end
end

-- The marker always describes what the coming reload should announce, and is
-- written BEFORE each store write (the write itself triggers the reload).
-- state = { added = {words}, failed = {words}, why = first failure text }.
local function apply_dictionary_change(change, state)
  local store = require("dictate_dictionary_store")
  local path = os.getenv("HOME") .. "/.hammerspoon/dictate_dictionary.lua"
  local with = { table.unpack(state.added) }; with[#with + 1] = change.term
  write_marker(with, state.failed)
  local ok, why
  if change.kind == "mishearing" then ok, why = store.add_mishearing(path, change.term, change.heard)
  else ok, why = store.add_term(path, change.term) end
  if ok then state.added[#state.added + 1] = change.term; log.i("dictionary: added " .. change.term); return end
  log.w("dictionary save failed: " .. tostring(why))
  state.failed[#state.failed + 1] = change.term
  state.why = state.why or (why == "exists" and (change.term .. " is already in your dictionary")
    or ("Could not save: " .. tostring(why)))
  if #state.added > 0 then write_marker(state.added, state.failed) else os.remove(JUST_ADDED) end
end

-- Applies changes in order. A reload is coming only if something was saved; with
-- no success the failure shows now, otherwise it rides in the post-reload message.
local function apply_dictionary_changes(changes)
  local state = { added = {}, failed = {} }
  for _, c in ipairs(changes) do apply_dictionary_change(c, state) end
  if #state.added == 0 and state.why then overlay.notice(state.why, 4) end
end

function M.save_dictionary_change(change)
  if phase ~= "idle" then pending_dictionary[#pending_dictionary + 1] = change; return end
  apply_dictionary_changes({ change })
end

-- Watches the field after a paste for a hand-corrected word (dictate_learn.lua).
local learn = require("dictate_learn")
learn.configure(cfg.learn, { on_change = M.save_dictionary_change, log = log.i, dictionary = dictionary })
M._learn = learn

-- All queued changes at once: the first write reloads Hammerspoon, so later ones would be lost.
flush_dictionary_queue = function()
  if #pending_dictionary == 0 then return end
  local changes = pending_dictionary
  pending_dictionary = {}
  apply_dictionary_changes(changes)
end

local function open_console()
  hs.openConsole()
end

if menubar then
  menubar:setTitle(GLYPH.idle)
  menubar:setTooltip("Dictation: hold Control+Option+Command")
  menubar:setMenu(function()
    return {
      { title = "Dictation: " .. phase .. " (" .. cleanup_label() .. ")", disabled = true },
      { title = "-" },
      { title = "Cancel dictation", fn = function() cancel("menu") end, disabled = (phase == "idle") },
      { title = "Retry now", fn = function() M.retry_now() end },
      { title = "Restart Claude worker", fn = M.restart_worker },
      { title = "Restart Whisper server", fn = M.restart_whisper },
      { title = "Reload Hammerspoon config", fn = hs.reload },
      { title = "Show console", fn = open_console },
    }
  end)
end

local function alert(msg)
  hs.alert.show(msg, 2)
end

-- Cursor context for the dictation in flight: read when the chord is
-- released (the caret is where the text will land), fed to the cleanup
-- model, and used for the spacing of the paste. Never logged.
local insert_ctx = nil

-- Bumped by cancel() and by every new recording. A pipeline callback captures
-- it at the start of its run and bails if it no longer matches, so an
-- abandoned run cannot paste into the document minutes later. rec_seq cannot
-- serve here: it is declared with the recording state, below deliver().
local run_gen = 0

-- Timings for the dictation in flight, handed from transcription to the
-- delivery path so one line can report the whole run.
local run_stats = {}

local function capture_context()
  insert_ctx = nil
  if cfg.context and cfg.context.enabled then
    insert_ctx = paste.context(cfg.context.chars)
    -- Sizes only, never the text: enough to see which apps expose a caret.
    local app = hs.application.frontmostApplication()
    local name = app and app:name() or "?"
    if insert_ctx then
      log.i(string.format("context from %s: %d chars before, %d after", name, #insert_ctx.before, #insert_ctx.after))
    else
      log.i("context: none exposed by " .. name)
    end
  end
end

local function finish()
  insert_ctx = nil
  set_phase("idle")
end

-- Cleanup + paste -------------------------------------------------------------
-- skip_done: true when the caller already showed overlay.error() for this
-- delivery (the cleanup-API-failed-but-raw-text-still-pasted path) -- a
-- done() right after would just overwrite the error flash a moment later.
local function deliver(text, skip_done, gen)
  if gen and gen ~= run_gen then return end -- cancelled while we were working
  -- Context was read at chord release; if the user has since switched apps
  -- the paste lands somewhere else, so the spacing derived from it is wrong.
  if insert_ctx and insert_ctx.pid then
    local front = hs.application.frontmostApplication()
    if front and front:pid() ~= insert_ctx.pid then insert_ctx = nil end
  end
  local final = core.join_at_cursor(insert_ctx, core.apply_replacements(text, dictionary.replacements))
  if final ~= "" then
    if not paste.insert(final, { restore = false }) then
      hs.pasteboard.setContents(final)
      alert("Copied to clipboard instead")
    else
      learn.watch(final)
    end
  end
  if not skip_done then
    overlay.done() -- before finish() so the check-mark actually shows
  end
  local app = hs.application.frontmostApplication()
  log_run({
    outcome = skip_done and "delivered-raw" or "delivered",
    audio_s = run_stats.audio_s and string.format("%.1f", run_stats.audio_s),
    transcribe_s = run_stats.transcribe_s and string.format("%.2f", run_stats.transcribe_s),
    cleanup_s = run_stats.cleanup_s and string.format("%.2f", run_stats.cleanup_s),
    chars = #final,
    app = app and app:name() or "?",
  })
  run_stats = {}
  finish()
end

-- gen is the run this text belongs to; a caller starting a fresh run from the
-- console (debug_text) passes nothing and is guarded from here on. Anything
-- resuming after an async hop MUST pass the value it captured before that hop,
-- or a cancelled run will paste.
local function clean_and_paste(raw, gen)
  gen = gen or run_gen
  set_phase("processing")
  local cleanup_started = hs.timer.secondsSinceEpoch()
  M.clean(core.build_user_message(raw, insert_ctx), function(ok, result)
    run_stats.cleanup_s = hs.timer.secondsSinceEpoch() - cleanup_started
    if gen ~= run_gen then return end -- cancelled while the model was thinking
    if ok then
      -- The transcript had speech (run_pipeline gated it), so an empty answer is
      -- the model dropping everything. Paste the raw transcript rather than
      -- nothing: by this point the audio has already been deleted, so returning
      -- empty here silently destroys words the user definitely said. Seen for
      -- real on 2026-09-21 -- 290 characters transcribed, nothing delivered.
      if result == "" then
        log.w(string.format("cleanup returned nothing for a %d-char transcript; pasting it raw", #raw))
        deliver(raw, false, gen)
        return
      end
      if core.is_answer_not_cleanup(raw, result) then
        log.w(string.format("cleanup grew a %d-char transcript to %d chars (model answered it); pasting it raw", #raw, #result))
        deliver(raw, false, gen)
        return
      end
      deliver(result, false, gen)
    else
      log.w("cleanup failed (" .. tostring(result) .. "); pasting raw text")
      alert("Cleanup failed, pasted raw text")
      overlay.error("Cleanup failed")
      play_sound("error")
      deliver(raw, true, gen)
    end
  end)
end

-- Transcription ----------------------------------------------------------------

-- Audio is never thrown away while it still might be wanted. Until 2026-09-21 a
-- cancel or a failed transcription deleted the WAV, so a long recording could be
-- lost outright. Anything that did not make it to text is moved here instead and
-- can be re-run with dictate.retry_last().
local UNSENT_DIR = os.getenv("HOME") .. "/.local/share/dictate/unsent"
hs.execute("mkdir -p '" .. UNSENT_DIR .. "'")
local last_unsent = nil

local function wav_seconds(path)
  local attrs = path and hs.fs.attributes(path)
  if not attrs or attrs.size <= 44 then return 0 end
  return (attrs.size - 44) / 32000 -- 16 kHz, 16-bit mono
end

-- Keeps the directory from becoming a junk drawer. Retry is only ever wanted
-- for the last failure or two, while a 30-minute recording is about 55 MB, so
-- all three limits are needed: count for the common case, age for staleness,
-- bytes so a couple of long rants cannot run away. Whichever bites first wins.
local function prune_unsent()
  local files = {}
  for name in hs.fs.dir(UNSENT_DIR) do
    if name:sub(-4) == ".wav" then
      local full = UNSENT_DIR .. "/" .. name
      local attrs = hs.fs.attributes(full)
      if attrs then files[#files + 1] = { path = full, at = attrs.modification, size = attrs.size } end
    end
  end
  table.sort(files, function(a, b) return a.at > b.at end) -- newest first
  local max_files = cfg.unsent_max_files or 5
  local max_age = (cfg.unsent_max_age_min or 10) * 60
  local max_bytes = (cfg.unsent_max_mb or 250) * 1024 * 1024
  local now, running = os.time(), 0
  for i, f in ipairs(files) do
    running = running + f.size
    local why = (i > max_files and "count")
      or ((now - f.at) > max_age and "age")
      or (running > max_bytes and "size")
    if why then
      os.remove(f.path)
      log.i(string.format("pruned %s from unsent (%s limit)", f.path, why))
    end
  end
end

prune_unsent() -- whatever an earlier run or a looser limit left behind
-- Held on the module: an unreferenced timer is collected and stops silently.
M._prune_timer = hs.timer.doEvery(60, prune_unsent)

-- Returns the kept path, or nil when there was no audio worth keeping.
local function preserve_wav(path, why)
  if not path then return nil end
  if wav_seconds(path) < 0.3 then os.remove(path) return nil end
  local dest = string.format("%s/%s.wav", UNSENT_DIR, os.date("%Y%m%d-%H%M%S"))
  local ok = os.rename(path, dest)
  if not ok then -- different filesystem: copy, then drop the original
    hs.execute(string.format("cp '%s' '%s'", path, dest))
    os.remove(path)
  end
  last_unsent = dest
  log.w(string.format("recording kept at %s (%s); dictate.retry_last() re-runs it", dest, why))
  prune_unsent()
  return dest
end

-- curl tasks currently running, so cancel() can stop the work and not just
-- ignore its result.
local inflight = {}
local function track(t) if t then inflight[t] = true end return t end
local function untrack(t) if t then inflight[t] = nil end end

-- True while a request is outstanding against the resident server. Cancelling
-- kills our curl but tells the server nothing: it keeps transcribing audio
-- nobody wants, and whisper-server serves one request at a time (measured: a
-- 5s clip sent 1s behind a 5-minute one took 5.1s instead of 0.5s). So the
-- next dictation queues behind the abandoned job, looks stalled, gets
-- cancelled too, and the queue grows. cancel() reads this to decide whether
-- the server has to be replaced to get rid of that work.
local server_inflight = false

-- The recording the current run is transcribing, from hand-off until whisper
-- answers. Esc and the retry key both need it: by then wav_path has already
-- been cleared, so without this a cancel mid-transcription lost the audio.
local current_wav = nil

-- Budget for one /inference request, scaled to how much audio it carries.
-- Transcription runs far faster than realtime -- a 59s clip comes back in about
-- 1.4s -- so a flat timeout means a sick server holds a dictation for the whole
-- of it. whisper_request_timeout_s is the ceiling.
local function request_timeout_for(wav)
  local budget = (cfg.whisper_request_base_s or 8)
    + (cfg.whisper_request_per_s or 0.5) * wav_seconds(wav)
  return math.min(cfg.whisper_request_timeout_s or 300, budget)
end

-- The resident server is the only transcriber. whisper-cli used to back it up,
-- and that was the problem: when the server broke, the fallback absorbed it
-- silently, nothing logged an error, and dictation quietly ran for days on a
-- path that reloads a 1.6 GB model per utterance. A backup that hides the
-- failure it is backing up is worse than no backup -- now a failure is loud,
-- the audio is kept, and the server is replaced.
local function transcribe(wav, on_done, gen, waited)
  if gen and gen ~= run_gen then return end
  if not waited then set_phase("processing") end

  -- A replacement is booting because the active server was judged bad (a failed
  -- request, a failed health check, a cancel). The old one is SIGKILLed the
  -- moment the new one is ready, so a request sent to it now just dies with
  -- curl 52 -- which is what the first Retry hit on 2026-10-05. Boot is ~2s.
  waited = waited or 0
  if whisper.pending and not whisper.ready and waited < cfg.whisper_server_boot_s then
    if waited == 0 then log.i("waiting for the replacement whisper-server") end
    later(0.25, function() transcribe(wav, on_done, gen, waited + 0.25) end)
    return
  end

  local started = hs.timer.secondsSinceEpoch()

  if not (whisper.active and whisper.active.task and whisper.active.task:isRunning()) then
    log.e("no whisper-server to transcribe with; keeping the audio and restarting it")
    alert("Transcription server down. Recording kept.")
    M.restart_whisper()
    on_done(nil, "no-server")
    return
  end

  local args = { "-s", "-m", string.format("%.1f", request_timeout_for(wav)), "-X", "POST",
    whisper_url("/inference"),
    "-F", "file=@" .. wav, "--form-string", "response_format=json", "--form-string", "temperature=0.0" }
  if WHISPER_PROMPT ~= "" then
    args[#args + 1] = "--form-string"; args[#args + 1] = "prompt=" .. WHISPER_PROMPT
  end
  local done = false
  local target = whisper.active
  local t
  t = hs.task.new("/usr/bin/curl", function(code, stdout, stderr)
    if done then return end
    done = true
    untrack(t)
    server_inflight = false
    if gen and gen ~= run_gen then return end
    local text = (code == 0) and core.parse_server_response(stdout) or nil
    local took = hs.timer.secondsSinceEpoch() - started
    if text == nil then
      log.e(string.format("whisper-server request failed after %.1fs (curl %s): %s",
        took, tostring(code), oneline(stderr, 160)))
      play_sound("error")
      overlay.error("Transcription failed") -- red flash; the panel carries the words
      if whisper.active == target then
        whisper.ready = false -- so a retry waits for the replacement, not this one
        M.restart_whisper()
      end
      on_done(nil, "request-failed")
      return
    end
    log.i(string.format("transcribed via server in %.2fs", took))
    on_done(text, nil, took)
  end, args)
  t:setEnvironment(child_env())
  track(t)
  server_inflight = true
  if not t:start() then
    done = true
    untrack(t)
    server_inflight = false
    log.e("could not start curl for the transcription request")
    on_done(nil, "curl-start-failed")
  end
end

local function run_pipeline(wav)
  local gen = run_gen
  local audio_s = wav_seconds(wav)
  current_wav = wav
  transcribe(wav, function(text, err, took)
    if gen ~= run_gen then return end -- cancelled while whisper was working
    current_wav = nil
    if err then
      -- The recording outlives the failure: it is the only copy.
      local kept = preserve_wav(wav, err)
      log_run({ outcome = err, audio_s = string.format("%.1f", audio_s), wav = kept })
      -- Offer the retry where the failure happened. Without a kept recording
      -- there is nothing to re-run, so the panel says so rather than lying.
      overlay.failed("Transcription failed", kept ~= nil)
      finish()
      return
    end
    if not core.has_speech(text) then
      log.i("nothing transcribed")
      log_run({ outcome = "no-speech", audio_s = string.format("%.1f", audio_s),
                transcribe_s = took and string.format("%.2f", took) })
      os.remove(wav)
      finish()
      return
    end
    os.remove(wav) -- transcribed: the text is now the artefact worth keeping
    log.i("transcript: " .. #text .. " chars")
    run_stats = { audio_s = audio_s, transcribe_s = took }
    clean_and_paste(text, gen)
  end, gen)
end

-- Recording -------------------------------------------------------------------
local recorder = nil
local pressed_at = nil
local wav_path = nil
local discard = false
local stop_recording -- forward declaration; start_recording's watchdog calls it
local rec_seq = 0 -- bumped per recording so a stale watchdog/exit can recognize itself

local function wav_has_audio(path)
  local attrs = hs.fs.attributes(path)
  return attrs ~= nil and attrs.size > 44
end

-- Real microphone level for the overlay: RMS of the last 50 ms of the WAV
-- sox is writing. Cheap enough at 20 fps (1600 bytes per read).
local level_timer = nil
local function read_level(path)
  local f = io.open(path, "rb")
  if not f then return 0 end
  local size = f:seek("end")
  local n = 1600 -- 50 ms at 16 kHz, 16-bit mono
  if not size or size < 44 + n then f:close() return 0 end
  f:seek("set", size - n)
  local data = f:read(n) or ""
  f:close()
  local sum, count = 0, 0
  for i = 1, #data - 1, 2 do
    local s = string.unpack("<i2", data, i)
    sum = sum + s * s
    count = count + 1
  end
  if count == 0 then return 0 end
  local rms = math.sqrt(sum / count)          -- 0..32767
  -- Knee tuned against tests/fixtures/sample.wav: its last 50ms (a soft
  -- trailing breath, not full-volume speech) reads ~154 RMS and needs to
  -- land mid-range; 300 left it under 0.1. See debug_level().
  local KNEE = 15
  local level = math.log(1 + rms / KNEE) / math.log(1 + 32767 / KNEE) -- perceptual-ish 0..1
  if level > 1 then level = 1 end
  return level
end

local function start_level_meter(path, seq)
  if level_timer then level_timer:stop() end
  level_timer = hs.timer.doEvery(1 / cfg.overlay.fps, function()
    if rec_seq ~= seq or phase ~= "recording" then
      if level_timer then level_timer:stop(); level_timer = nil end
      return
    end
    overlay.level(read_level(path))
  end)
end
local function stop_level_meter()
  if level_timer then level_timer:stop(); level_timer = nil end
end

-- Stop the work itself, not just its result. On a loaded machine an abandoned
-- whisper run competes with the next dictation for the CPU.
-- Killing curl does not stop the server, which has no cancel API and takes one
-- request at a time, so the abandoned transcription would block the next one.
-- Replace the server instead: restart_whisper boots a fresh one on the other
-- port and SIGKILLs this one once it is ready, which is the only way to throw
-- that work away; transcribe() holds new requests until the swap.
local function abandon_work(why)
  for t in pairs(inflight) do
    if t:isRunning() then t:terminate() end
    inflight[t] = nil
  end
  if server_inflight then
    server_inflight = false
    log.i(why .. "; replacing the server to drop the abandoned job")
    whisper.ready = false
    M.restart_whisper()
  end
end

-- The single way out of a dictation that should not finish: Esc, the menubar
-- item, and the stuck watchdog all land here. Bumping both counters is the
-- point -- rec_seq retires the recording's own watchdogs and exit handler,
-- run_gen retires the transcribe/cleanup callbacks that are already in flight
-- and would otherwise paste into the document long after the user gave up.
cancel = function(reason)
  if phase == "idle" then return end
  log.w("dictation cancelled (" .. tostring(reason) .. ") from " .. phase)
  run_gen = run_gen + 1
  rec_seq = rec_seq + 1
  discard = true
  stop_level_meter()
  if recorder then
    if recorder:isRunning() then recorder:terminate() end
    recorder = nil
  end
  -- The recording is the one thing that cannot be regenerated, so a cancel
  -- files it instead of deleting it. Nothing was lost by giving up.
  local unsent = wav_path or current_wav
  wav_path, current_wav = nil, nil
  if unsent then
    local kept = preserve_wav(unsent, "cancelled")
    if kept then log_run({ outcome = "cancelled", wav = kept }) end
  end
  abandon_work("cancelled mid-transcription")
  overlay.error(reason)  -- red flash, so a cancel is visibly different from a paste
  play_sound("error")
  finish()               -- sets phase idle, which clears the watchdog and Esc
end

-- Clicking the pill cancels. Registered rather than reached for, so the overlay
-- stays a view that reports a click without knowing what a dictation is.
overlay.on_cancel(function() cancel("pill") end)

-- "Retry?" on the failure panel re-runs the recording that was kept.
overlay.on_retry(function() M.retry_now() end)

-- Created disabled: set_phase enables it only while a dictation is running, so
-- Escape keeps its normal meaning in every app the rest of the time.
cancel_hotkey = hs.hotkey.new({}, "escape", function() cancel("escape") end)
M._cancel_hotkey = cancel_hotkey -- keep a reference; unreferenced hotkeys are collected
M.cancel = function() cancel("api") end

local function on_record_exit(seq, code, _, stderr)
  if seq ~= rec_seq then return end -- a zombie rec from a reset recording; ignore
  -- NB: placed after the seq guard, not before it -- a zombie exit from a
  -- hard-reset recording (see the watchdog below) must not stop the level
  -- meter belonging to whatever NEW recording may already be running.
  stop_level_meter()
  recorder = nil
  local path = wav_path
  wav_path = nil
  if discard then
    if path then os.remove(path) end
    finish()
    return
  end
  if not path or not wav_has_audio(path) then
    log.e(string.format("rec produced no audio (code %s): %s", tostring(code), oneline(stderr, 160)))
    alert("Recording failed. Check Hammerspoon's microphone permission.")
    overlay.error("Recording failed")
    play_sound("error")
    if path then os.remove(path) end
    finish()
    return
  end
  run_pipeline(path)
end

local function start_recording(quiet)
  if not M._booted then play_sound("error"); return end -- spinner stays; see overlay.booting
  if phase ~= "idle" then
    if not quiet then alert("Still processing") end
    return
  end
  learn.stop()
  discard = false
  rec_seq = rec_seq + 1
  run_gen = run_gen + 1 -- a new dictation retires the previous one's callbacks
  local my_seq = rec_seq
  pressed_at = hs.timer.secondsSinceEpoch()
  wav_path = hs.fs.temporaryDirectory() .. string.format("dictate-%d.wav", os.time())
  recorder = hs.task.new(cfg.rec_bin,
    function(code, out, err) on_record_exit(my_seq, code, out, err) end,
    -- --buffer is a sox global option and must come first: it keeps rec's
    -- I/O buffer small so bytes hit the file promptly, for the level meter.
    -- 512 (and even 1024) reliably triggers CoreAudio "unhandled buffer
    -- overrun. Data discarded." on this Mac -- dropped audio, not just
    -- lower latency -- confirmed across repeated runs; 2048 showed zero
    -- overruns in the same testing and still keeps latency well under the
    -- meter's 50ms read window.
    { "--buffer", "2048", "-q", "-c", "1", "-r", "16000", "-b", "16", wav_path })
  recorder:setEnvironment(child_env())
  if not recorder:start() then
    recorder = nil
    alert("Could not start rec at " .. cfg.rec_bin)
    return
  end
  set_phase("recording")
  -- Delayed so a quick date-hotkey tap (well under min_hold_ms) never shows
  -- the pill or plays the start chirp.
  later(cfg.min_hold_ms / 1000, function()
    if rec_seq == my_seq and phase == "recording" and not discard then
      overlay.recording()
      play_sound("start")
      start_level_meter(wav_path, my_seq)
    end
  end)
  later(cfg.record_max_s, function()
    if rec_seq ~= my_seq or phase ~= "recording" or not recorder then return end
    log.w("recording exceeded " .. cfg.record_max_s .. "s; stopping")
    alert("Recording stopped: too long")
    -- Not an error: the recording is being capped, not failing, so no
    -- overlay.error()/error sound here. stop_recording() below still plays
    -- the normal stop chirp since real audio was captured (discard is
    -- false on this path).
    stop_recording()
    later(5, function()
      if rec_seq ~= my_seq or phase ~= "recording" then return end
      if recorder and recorder:isRunning() then recorder:terminate() end -- rec ignored SIGINT
      later(5, function()
        if rec_seq ~= my_seq or phase ~= "recording" then return end
        log.e("rec did not exit; resetting")
        stop_level_meter()
        recorder = nil
        if wav_path then os.remove(wav_path) end
        wav_path = nil
        finish()
      end)
    end)
  end)
end

stop_recording = function()
  if phase ~= "recording" or not recorder then return end
  local held_ms = (hs.timer.secondsSinceEpoch() - pressed_at) * 1000
  if held_ms < cfg.min_hold_ms then discard = true end
  if not discard then
    play_sound("stop")
    capture_context()
  end
  stop_level_meter() -- no point reading the tail once the mic has stopped
  recorder:interrupt() -- SIGINT lets sox finalize the WAV header
end

-- Trigger ---------------------------------------------------------------------
-- Keys pressed with the hotkey mods: retry, and the dictionary quick-add box.
local quickadd = require("dictate_quickadd")
quickadd.configure(cfg.overlay, { on_change = M.save_dictionary_change })
M._quickadd = quickadd
M._chord_actions = {}
if cfg.retry_key then M._chord_actions[cfg.retry_key] = function() M.retry_now() end end
if cfg.quickadd_key then M._chord_actions[cfg.quickadd_key] = quickadd.open end
if cfg.hotkey.key then
  M._hotkey = hs.hotkey.bind(cfg.hotkey.mods, cfg.hotkey.key, function() start_recording(false) end, stop_recording)
  M._chord_hotkeys = {}
  for key, fn in pairs(M._chord_actions) do
    M._chord_hotkeys[#M._chord_hotkeys + 1] = hs.hotkey.bind(cfg.hotkey.mods, key, fn)
  end
else
  -- Modifier-only hold: record while exactly cfg.hotkey.mods are down.
  local chord_down = false
  local want_mods = {}
  for _, m in ipairs(cfg.hotkey.mods) do want_mods[m] = true end

  -- "exact": only the configured modifiers are down. "superset": all of them
  -- plus at least one more (e.g. Shift added for a date hotkey) — abort, not
  -- release. "none": anything else.
  local function chord_state(flags)
    local all_wanted, extra = true, false
    for _, m in ipairs({ "cmd", "alt", "ctrl", "shift", "fn" }) do
      local wanted = want_mods[m] or false
      local down = flags[m] or false
      if wanted and not down then all_wanted = false end
      if down and not wanted then extra = true end
    end
    if all_wanted and not extra then return "exact" end
    if all_wanted and extra then return "superset" end
    return "none"
  end

  -- Armed only while the chord is held; catches a real key (e.g. the
  -- Ctrl+Alt+Cmd+Shift+D date hotkey) that means this was a shortcut, not
  -- dictation.
  -- The retry and quick-add keys are handled here rather than as hs.hotkeys
  -- because holding the mods alone starts a recording when idle: that
  -- recording has to be thrown away, and the action can only start once it
  -- has wound down.
  local function when_settled(fn, tries)
    -- The thrown-away recording ends when the mods are let go; 10s covers
    -- any plausible hold without leaving an action armed indefinitely.
    if phase == "recording" and tries < 200 then
      later(0.05, function() when_settled(fn, tries + 1) end)
      return
    end
    fn()
  end
  local chord_keys = {}
  for key, fn in pairs(M._chord_actions) do
    if hs.keycodes.map[key] then chord_keys[hs.keycodes.map[key]] = fn else log.w("no such chord key: " .. tostring(key)) end
  end
  M._chord_keys = chord_keys
  M._key_tap = hs.eventtap.new({ hs.eventtap.event.types.keyDown }, function(ev)
    if phase == "recording" then discard = true end
    local action = chord_keys[ev:getKeyCode()]
    if action then
      if ev:getProperty(hs.eventtap.event.properties.keyboardEventAutorepeat) == 0 then
        later(0, function() when_settled(action, 0) end)
      end
      return true -- the key was ours; do not type it into the focused app
    end
    return false
  end)

  M._flags_tap = hs.eventtap.new({ hs.eventtap.event.types.flagsChanged }, function(ev)
    local state = chord_state(ev:getFlags())
    if state == "exact" and not chord_down then
      chord_down = true
      M._key_tap:start()
      start_recording(true)
    elseif state ~= "exact" and chord_down then
      chord_down = false
      M._key_tap:stop()
      if state == "superset" then discard = true end
      stop_recording()
    end
    return false
  end):start()
end

-- Server health ---------------------------------------------------------------
-- A whisper-server can wedge in a way nothing else here notices: on 2026-09-17
-- one kept answering "/" with 200 while /inference blocked forever, and it
-- ignored SIGTERM when finally replaced. Readiness is probed against "/", so
-- the server looked healthy the whole time and every dictation hung.
--
-- The only honest check is the path that actually matters, so this asks it to
-- transcribe a fraction of a second of silence. With VAD that returns almost
-- immediately and costs nothing; an empty transcript is a pass, because what is
-- being tested is whether the endpoint answers at all.
-- The probe clip must contain real speech. A silent one is useless here: VAD
-- short-circuits it, so the request returns in ~0.03s against ~0.50s for real
-- audio and the 1.6 GB decoder is never touched, and a server whose decoder
-- was unwell would pass happily. (An earlier theory blamed decoder pages being
-- evicted under memory pressure; the real cause of the 30-40 daily failures
-- was the unread stderr pipe filling up -- see start_server.)
local SILENT_WAV = hs.fs.temporaryDirectory() .. "dictate-health.wav"
local SPEECH_WAV = module_dir and hs.fs.pathToAbsolute(module_dir .. "/../tests/fixtures/sample.wav")
local HEALTH_WAV = SPEECH_WAV or SILENT_WAV
local health_task = nil

local function write_silent_wav(path, ms)
  local data = string.rep("\0\0", math.floor(16000 * ms / 1000))
  local f = io.open(path, "wb")
  if not f then return false end
  f:write("RIFF", string.pack("<I4", 36 + #data), "WAVE")
  f:write("fmt ", string.pack("<I4", 16), string.pack("<I2", 1), string.pack("<I2", 1),
          string.pack("<I4", 16000), string.pack("<I4", 32000),
          string.pack("<I2", 2), string.pack("<I2", 16))
  f:write("data", string.pack("<I4", #data), data)
  f:close()
  return true
end

local function health_probe()
  -- Never compete with a real dictation, and never probe a server that is
  -- already being replaced: both would just queue behind the work that matters.
  if phase ~= "idle" then return end
  -- Deliberately NOT gated on whisper.ready. On 2026-09-21 the state was found
  -- at ready=false with pending=nil and a perfectly healthy server running:
  -- unrecoverable, because only adopt() sets ready=true and it only runs for a
  -- pending server. Probing regardless makes this the path that heals it.
  if whisper.pending or not whisper.active then return end
  if health_task and health_task:isRunning() then return end
  local args = { "-s", "-m", tostring(cfg.whisper_health_timeout_s or 8), "-X", "POST",
    whisper_url("/inference"), "-F", "file=@" .. HEALTH_WAV,
    "--form-string", "response_format=json", "--form-string", "temperature=0.0" }
  health_task = hs.task.new("/usr/bin/curl", function(code, stdout)
    health_task = nil
    local answer = (code == 0) and core.parse_server_response(stdout) or nil
    -- Against a speech clip an empty answer means the decoder produced nothing,
    -- which is a failure. Against the silence fallback any valid reply passes,
    -- because silence is supposed to come back empty.
    local healthy = answer ~= nil and (HEALTH_WAV == SILENT_WAV or answer ~= "")
    if healthy then
      if not whisper.ready then
        log.w("whisper-server answers again; clearing the stale not-ready flag")
        whisper.ready = true
      end
      return
    end
    -- Deliberately not retrying: a server that cannot transcribe a known clip
    -- is not going to manage a real dictation.
    log.e(string.format("whisper-server failed its inference health check (curl %s, answer %s); restarting it",
      tostring(code), answer and ("\"" .. answer:sub(1, 40) .. "\"") or "none"))
    whisper.ready = false
    M.restart_whisper()
  end, args)
  health_task:setEnvironment(child_env())
  if phase ~= "idle" or server_inflight then health_task = nil return end
  health_task:start()
end

if not SPEECH_WAV then
  log.w("no speech fixture for the health probe; falling back to silence, which "
    .. "cannot detect a sick decoder (see the note above HEALTH_WAV)")
  write_silent_wav(SILENT_WAV, 200)
end
if (cfg.whisper_health_every_s or 0) > 0 and hs.fs.attributes(HEALTH_WAV) then
  -- Held on the module: an unreferenced timer is collected and stops silently.
  M._health_timer = hs.timer.doEvery(cfg.whisper_health_every_s, health_probe)
end

-- Recovering a recording that never became text ------------------------------

-- Newest file in the unsent directory, so a retry still works after a reload
-- has cleared last_unsent.
local function newest_unsent()
  prune_unsent() -- the age limit, not the timer's cadence, decides what is retryable
  if last_unsent and hs.fs.attributes(last_unsent) then return last_unsent end
  local newest, newest_at = nil, 0
  for file in hs.fs.dir(UNSENT_DIR) do
    if file:sub(-4) == ".wav" then
      local full = UNSENT_DIR .. "/" .. file
      local attrs = hs.fs.attributes(full)
      if attrs and attrs.modification > newest_at then newest, newest_at = full, attrs.modification end
    end
  end
  return newest
end

-- Re-runs the most recent recording that did not make it to text. The file is
-- consumed on success and re-filed on another failure, so this is safe to call
-- repeatedly.
function M.retry_last()
  if phase ~= "idle" then return "busy: " .. phase end
  local path = newest_unsent()
  if not path then return "nothing to retry" end
  log.i(string.format("retrying %s (%.1fs of audio)", path, wav_seconds(path)))
  capture_context()
  run_gen = run_gen + 1
  last_unsent = nil
  run_pipeline(path)
  return "retrying " .. path
end

-- The impatient path, on the retry key. Mid-transcription it stops waiting out
-- the request budget: the request and the server are dropped and the same
-- audio goes to a fresh server, which is what a slow failure would have ended
-- in anyway. With nothing in flight it is retry_last().
function M.retry_now()
  overlay.dismiss_failure()
  local msg
  if phase == "processing" and current_wav then
    local wav = current_wav
    log.w(string.format("retry requested mid-transcription (%.1fs of audio)", wav_seconds(wav)))
    run_gen = run_gen + 1 -- retires the abandoned request's callback
    abandon_work("retry requested")
    run_pipeline(wav)
    msg = "retrying"
  elseif phase == "processing" then
    msg = "already transcribed; cleaning up" -- whisper is done, nothing to re-send
  else
    msg = M.retry_last()
  end
  if not msg:match("^retrying") then alert(msg) end
  return msg
end

-- Lists what is waiting, newest first, for the console.
function M.unsent()
  local rows = {}
  for file in hs.fs.dir(UNSENT_DIR) do
    if file:sub(-4) == ".wav" then
      local full = UNSENT_DIR .. "/" .. file
      rows[#rows + 1] = string.format("%s  %.1fs", full, wav_seconds(full))
    end
  end
  table.sort(rows)
  return table.concat(rows, "\n")
end

-- Debug entry points for the console ------------------------------------------

-- Runs the overlay's real level reader against a WAV file, for calibration
-- from `hs -c` (no microphone or paste involved). Returns a number 0..1.
function M.debug_level(wav)
  return read_level(wav)
end

function M.debug_run(wav)
  set_phase("processing")
  capture_context()
  -- Captured before the async hop for the same reason run_pipeline does it:
  -- without this a cancel mid-transcribe still pasted, and the continuation
  -- re-entered processing and re-armed the stuck watchdog.
  local gen = run_gen
  local audio_s = wav_seconds(wav)
  -- Unlike run_pipeline this never deletes or files the WAV: the caller passes
  -- a fixture or a kept recording it still wants afterwards.
  transcribe(wav, function(text, err, took)
    if gen ~= run_gen then return end
    if err then
      print("transcription failed: " .. tostring(err))
      log_run({ outcome = err, audio_s = string.format("%.1f", audio_s) })
      finish()
      return
    end
    print("transcript: " .. tostring(text))
    if not core.has_speech(text) then finish() return end
    run_stats = { audio_s = audio_s, transcribe_s = took }
    clean_and_paste(text, gen)
  end, gen)
end

function M.debug_text(text)
  capture_context()
  clean_and_paste(text)
end

-- Cursor context of the focused field, as the pipeline would see it; the
-- text is written to out_path (not printed) so nothing lands in the console.
function M.debug_context(out_path)
  local ctx = paste.context(cfg.context and cfg.context.chars)
  local f = io.open(out_path, "w")
  if not f then return "cannot write " .. tostring(out_path) end
  f:write(ctx and (ctx.before .. "\n---\n" .. ctx.after) or "nil")
  f:close()
  return ctx ~= nil
end

function M.debug_transcribe(wav, out_path)
  transcribe(wav, function(text)
    local f = io.open(out_path, "w")
    f:write(tostring(text))
    f:close()
    finish()
  end)
end

local startup_problems = {}
for _, p in ipairs({ cfg.rec_bin, cfg.whisper_server_bin, cfg.claude_bin, cfg.whisper_model }) do
  if not hs.fs.attributes(p) then startup_problems[#startup_problems + 1] = p end
end
if #startup_problems > 0 then
  log.e("missing: " .. table.concat(startup_problems, ", "))
  alert("Dictation setup incomplete. Run setup.sh. See console.")
else
  log.i("ready")
end
log.i("cleanup backend: " .. cleanup_label())

-- ~/.hammerspoon holds symlinks into the repo, and the watcher in init.lua
-- does not see edits to symlink targets. Watch the real directory so editing
-- the repo files reloads too.
if module_dir and module_dir ~= os.getenv("HOME") .. "/.hammerspoon" then
  M._src_watcher = hs.pathwatcher.new(module_dir, function(files)
    for _, f in ipairs(files) do
      if f:sub(-4) == ".lua" then hs.reload() return end
    end
  end):start()
end

-- Reload when the repo-root .env changes (backend/model/key settings).
if REPO_ROOT then
  M._env_watcher = hs.pathwatcher.new(REPO_ROOT, function(files)
    for _, f in ipairs(files) do
      if f:sub(-5) == "/.env" then hs.reload() return end
    end
  end):start()
end

-- Hammerspoon does not kill an hs.task's child when the Lua state is torn down,
-- and the watchers above make teardown routine: every reload used to orphan the
-- resident whisper-server. It stayed a child of Hammerspoon holding ~1.6 GB of
-- loaded model, invisible outside `ps`, and three had piled up by 2026-09-16.
-- The cleanup worker never showed this because it retires itself when idle.
-- hs.shutdownCallback runs on reload and on quit, which are the only two ways
-- out. Chained rather than assigned: it is a single global, so overwriting it
-- would silently drop anyone else's handler.
local function stop_child(entry)
  if entry and entry.task and entry.task:isRunning() then entry.task:terminate() end
end

local prior_shutdown = hs.shutdownCallback
function hs.shutdownCallback()
  -- Named one at a time rather than looped: each of the four is nil at some
  -- point in the boot/recycle dance, and a table constructor holding a nil cuts
  -- an ipairs walk short -- which would skip the pending server, the very case
  -- a reload-during-boot leaks.
  stop_child(whisper.active)
  stop_child(whisper.pending)
  stop_child(worker)
  stop_child(pending_worker)
  -- Anything still on its way out. Looping is safe here where the four above
  -- are not: this is a set, so it never holds a nil to cut the walk short.
  for entry in pairs(retiring) do stop_child(entry) end
  if prior_shutdown then prior_shutdown() end
end

_G.dictate = M
return M
