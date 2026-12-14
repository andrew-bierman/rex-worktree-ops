-- Version-1 allocation registry. Writers share a filesystem guard across
-- configured actions and scripts, and publish complete JSON files by rename.
local M = {}

function M.missing_file(err, code)
  return code == 2 or (type(err) == "string" and err:lower():match(": no such file or directory$") ~= nil)
end

local function read_json(path)
  local f, err, code = io.open(path, "rb")
  if not f then
    if M.missing_file(err, code) then return nil end
    return nil, "cannot read " .. path .. ": " .. tostring(err)
  end
  local text, read_err = f:read("*a")
  local closed, close_err = f:close()
  if not text or not closed then return nil, "cannot read " .. path .. ": " .. tostring(read_err or close_err) end
  local data, decode_err = rex.json.decode(text)
  if type(data) ~= "table" then return nil, "invalid JSON in " .. path .. ": " .. tostring(decode_err) end
  return data
end

local function exec(argv)
  local r, err = rex.exec(argv, { timeout = 3 })
  return r and r.ok, err or (r and r.stderr) or "command failed"
end

function M.with_lock(cfg, run, retries)
  local ready, err = exec({ "mkdir", "-p", cfg.data_dir })
  if not ready then error("cannot prepare registry directory: " .. err, 0) end
  local path = cfg.registry_path .. ".lock"
  local function acquire()
    local got_lock, lock_err = exec({ "mkdir", path })
    if got_lock then return true end
    if exec({ "test", "-d", path }) then return false end
    -- The previous owner may have released it just after our mkdir.
    got_lock, lock_err = exec({ "mkdir", path })
    if got_lock then return true end
    if exec({ "test", "-d", path }) then return false end
    error("cannot acquire registry lock " .. path .. ": " .. lock_err, 0)
  end
  for attempt = 0, retries or 0 do
    if acquire() then
      local ok, result = pcall(run)
      local release_ok, released, release_err = pcall(exec, { "rmdir", path })
      if not release_ok or not released then
        local detail = release_ok and release_err or released
        error("cannot release registry lock " .. path .. ": " .. tostring(detail)
          .. (ok and "" or " (action error: " .. tostring(result) .. ")"), 0)
      end
      if not ok then error(result, 0) end
      return result
    end
    if attempt == (retries or 0) then
      error("registry is busy; retry after the active action finishes (lock: " .. path .. ")", 0)
    end
    exec({ "sleep", "0.1" })
  end
end

function M.load(cfg)
  local data, err = read_json(cfg.registry_path)
  if err then return nil, err end
  if not data then return { version = 1, entries = {} } end
  if data.version ~= 1 or (data.entries ~= nil and type(data.entries) ~= "table") then
    return nil, "unsupported or malformed registry: " .. cfg.registry_path
  end
  data.entries = data.entries or {}
  return data
end

local function write_json(path, data)
  local tmp = path .. ".tmp"
  -- docs: reference/lua rex.json.encode
  local text, err = rex.json.encode(data, { indent = true })
  if not text then return nil, err end
  local f, ferr = io.open(tmp, "wb")
  if not f then return nil, ferr end
  local written, werr = f:write(text, "\n")
  local closed, cerr = f:close()
  if not written or not closed then
    os.remove(tmp)
    return nil, werr or cerr or "could not write " .. tmp
  end
  local ok, rerr = os.rename(tmp, path)
  if not ok then
    os.remove(tmp)
    return nil, rerr
  end
  return true
end

function M.save(cfg, data)
  return write_json(cfg.registry_path, data)
end

local function pending_path(cfg, slug)
  assert(type(slug) == "string" and slug:match("^[%w%-]+$"), "invalid registered slug")
  return cfg.registry_path .. ".reopen." .. slug .. ".json"
end

function M.pending(cfg, slug)
  return read_json(pending_path(cfg, slug))
end

function M.save_pending(cfg, pending)
  return write_json(pending_path(cfg, pending.slug), pending)
end

function M.clear_pending(cfg, slug)
  return os.remove(pending_path(cfg, slug))
end

-- Registry entries are JSON objects. Compare an entry to the one the action
-- selected before a prompt or a released guard.
function M.same_entry(a, b)
  if type(a) ~= "table" or type(b) ~= "table" then return a == b end
  for key, value in pairs(a) do
    if not M.same_entry(value, b[key]) then return false end
  end
  for key in pairs(b) do
    if a[key] == nil then return false end
  end
  return true
end

function M.parse_ss_ports(stdout)
  local set = {}
  for line in (stdout or ""):gmatch("[^\n]+") do
    local local_addr = line:match("^%S+%s+%S+%s+%S+%s+(%S+)")
    local port = local_addr and local_addr:match(":(%d+)$")
    if port then set[tonumber(port)] = true end
  end
  return set
end

function M.parse_lsof_ports(stdout)
  local set = {}
  for line in (stdout or ""):gmatch("[^\n]+") do
    local port = line:match(":(%d+)%s+%(LISTEN%)")
    if port then set[tonumber(port)] = true end
  end
  return set
end

-- Listening TCP ports on this machine, as a set. Uses `ss` on Linux and falls
-- back to `lsof` (including `/usr/sbin/lsof` for minimal launchd PATH on macOS).
function M.listening_ports()
  -- docs: reference/lua rex.exec
  local r = rex.exec({ "ss", "-H", "-ltn" })
  if r and r.ok then return M.parse_ss_ports(r.stdout) end
  for _, bin in ipairs({ "lsof", "/usr/sbin/lsof" }) do
    local lr = rex.exec({ bin, "-nP", "-iTCP", "-sTCP:LISTEN" })
    if lr and lr.ok then return M.parse_lsof_ports(lr.stdout) end
  end
  return {}
end

-- Lowest free block index whose ports are neither registered nor listening.
-- Returns index, port_base or nil, reason.
function M.allocate(cfg, data, busy)
  local taken = {}
  for _, e in pairs(data.entries) do taken[e.index] = true end
  for i = 0, cfg.max_worktrees - 1 do
    if not taken[i] then
      local base = cfg.port_base + i * cfg.port_block_size
      local clash = false
      for p = base, base + cfg.port_block_size - 1 do
        if busy[p] then clash = true break end
      end
      if not clash and base + cfg.port_block_size - 1 <= 65535 then return i, base end
    end
  end
  return nil, "no free port block (max_worktrees=" .. cfg.max_worktrees .. ")"
end

-- Drops "creating" entries older than max_age seconds whose worktree never
-- appeared (no <path>/.git): an action killed mid-way leaves them behind.
-- Entries whose worktree exists are kept (teardown handles them). Pure file
-- reads, no yield. Returns the reaped slugs; the caller saves.
function M.reap_stale(data, now, max_age)
  local reaped = {}
  for slug, e in pairs(data.entries) do
    if e.status == "creating" and now - (e.created_at or 0) > max_age then
      local f = io.open((e.path or "") .. "/.git", "r")
      if f then f:close() else reaped[#reaped + 1] = slug end
    end
  end
  for _, slug in ipairs(reaped) do data.entries[slug] = nil end
  return reaped
end

-- A slug unused by the registry: feat-x, feat-x-2, feat-x-3...
function M.unique_slug(data, slug)
  if not data.entries[slug] then return slug end
  local n = 2
  while data.entries[slug .. "-" .. n] do n = n + 1 end
  return slug .. "-" .. n
end

-- Entries as a list sorted by slug.
function M.list(data)
  local list = {}
  for _, e in pairs(data.entries) do list[#list + 1] = e end
  table.sort(list, function(a, b) return a.slug < b.slug end)
  return list
end

return M
