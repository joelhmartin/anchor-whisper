-- whisper-server's stderr file. hs.task never drains a child's stderr pipe, so the
-- server's stderr goes to an append-only file instead (see start_server in dictate.lua);
-- this module quotes shell words, trims that file once per start, and reads its tail.
local M = {}

function M.sh_quote(text)
  return "'" .. tostring(text):gsub("'", "'\\''") .. "'"
end

-- Last n bytes of the file, for the exit log line.
function M.tail(path, n)
  local fh = io.open(path, "rb")
  if not fh then return "" end
  local size = fh:seek("end")
  fh:seek("set", math.max(0, size - n))
  local text = fh:read("a") or ""
  fh:close()
  return text
end

-- The file is append-only across servers; keep only the last `keep` bytes so it cannot grow forever.
function M.trim(path, keep)
  local attrs = hs.fs.attributes(path)
  if attrs and attrs.size > keep then
    local q = M.sh_quote(path)
    hs.execute(string.format("/usr/bin/tail -c %d %s > %s.tmp && /bin/mv %s.tmp %s", keep, q, q, q, q))
  end
end

return M
