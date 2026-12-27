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
  -- pcall: registry.load guards the decoder the same way, and a corrupt file
  -- must reach the caller as an error value it can turn into recovery advice.
  local decoded, data, decode_err = pcall(rex.json.decode, text)
  if not decoded then data, decode_err = nil, data end
  if type(data) ~= "table" then return nil, "invalid JSON in " .. path .. ": " .. tostring(decode_err) end
  return data
end

local function exec(argv)
  local r, err = rex.exec(argv, { timeout = 3 })
  return r and r.ok, err or (r and r.stderr) or "command failed"
end

-- A lock directory alone outlives its owner: Rex aborts a cancelled action (a
-- `rex do` that got SIGINT or SIGTERM) at its next yield, so no pcall runs and
-- the directory would block every later action. Where flock(1) exists, the
-- owner therefore also holds a kernel lock on a sibling file from a child that
-- Rex stops together with the action, and marks the directory with an `owner`
-- file. A marked directory whose kernel lock is free has no live owner and is
-- taken over. An unmarked directory (a script, or a host without flock) is
-- always honoured. The holder sleeps for an hour, not forever: Rex does not
-- stop it when the client is killed outright (SIGKILL), and it must not hold
-- the lock for good then. No action runs anywhere near that long.
local HOLDER = [[
command -v flock >/dev/null 2>&1 || exit 4
exec 9>>"$1.owner" || exit 4
flock -n 9 || exit 1
if ! mkdir "$1" 2>/dev/null; then
  [ -d "$1" ] && [ -f "$1/owner" ] || exit 1
fi
if ! printf %s "$2" > "$1/owner"; then
  # An unmarked directory is honoured for good: do not leave one behind.
  rm -f "$1/owner"
  rmdir "$1" 2>/dev/null
  exit 3
fi
exec sleep 3600
]]

local function read_file(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local text = f:read("*a")
  f:close()
  return text
end

-- Returns the holder handle once this action owns the lock, false when the
-- host cannot hold it this way, or raises when the lock is busy.
local function hold_lock(path, busy)
  local can_start, start = pcall(function() return rex.exec.start end)
  local token = can_start and start and M.new_id()
  local holder = token and start({ "sh", "-c", HOLDER, "sh", path, token })
  if not holder then return false end
  for _ = 1, 200 do
    local exited = holder:wait(0.05) -- nil while it still runs
    if exited then
      if exited.code == 1 then error(busy, 0) end
      if exited.code == 4 then return false end
      break
    end
    if read_file(path .. "/owner") == token then return holder end
  end
  pcall(function() holder:kill() end)
  error("cannot acquire registry lock " .. path, 0)
end

function M.with_lock(cfg, run)
  local ready, err = exec({ "mkdir", "-p", cfg.data_dir })
  if not ready then error("cannot prepare registry directory: " .. err, 0) end
  local path = cfg.registry_path .. ".lock"
  local busy = "registry is busy; retry after the active action finishes (lock: " .. path .. ")"
  local holder = hold_lock(path, busy)
  local function acquire()
    if exec({ "mkdir", path }) then return true end
    if exec({ "test", "-d", path }) then return false end
    -- The previous owner may have released it just after our mkdir.
    local got_lock, lock_err = exec({ "mkdir", path })
    if got_lock then return true end
    if exec({ "test", "-d", path }) then return false end
    error("cannot acquire registry lock " .. path .. ": " .. lock_err, 0)
  end
  if not holder and not acquire() then error(busy, 0) end
  local ok, result = pcall(run)
  local release_ok, released, release_err
  if holder then
    -- No yield before the directory is gone, so a cancel cannot split this.
    os.remove(path .. "/owner")
    release_ok, released, release_err = true, os.remove(path)
    pcall(function()
      holder:kill()
      holder:wait(2)
    end)
  else
    release_ok, released, release_err = pcall(exec, { "rmdir", path })
  end
  if not release_ok or not released then
    local detail = release_ok and release_err or released
    error("cannot release registry lock " .. path .. ": " .. tostring(detail)
      .. (ok and "" or " (action error: " .. tostring(result) .. ")"), 0)
  end
  if not ok then error(result, 0) end
  return result
end

function M.path_absent(path)
  -- A same-path rename is a no-op for an existing directory entry and sees
  -- dangling symlinks. Errors other than ENOENT do not establish absence.
  local ok, err, code = os.rename(path, path)
  return not ok and M.missing_file(err, code)
end

function M.new_id()
  local f, err = io.open("/dev/urandom", "rb")
  if not f then return nil, err end
  local bytes = f:read(16)
  local closed, close_err = f:close()
  if not closed then return nil, close_err end
  if not bytes or #bytes ~= 16 then return nil, "cannot generate a registration or operation ID" end
  return (bytes:gsub(".", function(byte) return ("%02x"):format(byte:byte()) end))
end

function M.load(cfg)
  local path = cfg.registry_path
  local prefix = "registry unreadable (" .. path .. "): "
  local f, open_err, code = io.open(path, "rb")
  if not f then
    if M.missing_file(open_err, code) and M.path_absent(path) then return { version = 1, entries = {} } end
    return nil, prefix .. tostring(open_err)
  end
  local text, read_err = f:read("*a")
  local closed, close_err = f:close()
  if not text or not closed then return nil, prefix .. tostring(read_err or close_err) end
  -- docs: reference/lua rex.json.decode
  local ok, data = pcall(rex.json.decode, text)
  if not ok or type(data) ~= "table" or data.version ~= 1 or type(data.entries) ~= "table" then
    return nil, prefix .. "expected a version 1 registry"
  end
  for slug, entry in pairs(data.entries) do
    if type(slug) ~= "string" or type(entry) ~= "table" or entry.slug ~= slug then
      return nil, prefix .. "invalid registration entry"
    end
  end
  return data
end

function M.write_file(path, text)
  local f, err = io.open(path, "wb")
  if not f then return nil, err end
  local written, write_err = f:write(text)
  local closed, close_err = f:close()
  if not written or not closed then return nil, write_err or close_err end
  return true
end

local function write_json(path, data)
  local tmp = path .. ".tmp"
  -- docs: reference/lua rex.json.encode
  local text, err = rex.json.encode(data, { indent = true })
  if not text then return nil, err end
  -- Rex replaces bytes that are not UTF-8 (a Latin-1 directory name, say), so
  -- the saved entry would never again match the one the action holds.
  if not M.same_entry(rex.json.decode(text), data) then
    return nil, "cannot save " .. path .. ": a value is not valid UTF-8 and would not read back unchanged"
  end
  local f, ferr = io.open(tmp, "wb")
  if not f then return nil, ferr end
  local written, werr = f:write(text .. "\n")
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
-- selected before a prompt or a yielding operation.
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

-- Compare the selected snapshot, including legacy fields, after a prompt.
-- Once claimed, a new registration and a retried operation have distinct IDs.
function M.claim(cfg, selected, legacy_id, token)
  local data, err = M.load(cfg)
  if not data then return nil, err end
  local current = data.entries[selected.slug]
  if not M.same_entry(current, selected) then return nil, "selected registration changed" end
  if current.operation_token then return nil, "another operation holds this registration" end
  current.registration_id = current.registration_id or legacy_id
  current.operation_token = token
  local saved, save_err = M.save(cfg, data)
  if not saved then return nil, save_err end
  return current
end

function M.owned(cfg, entry)
  local data, err = M.load(cfg)
  if not data then return nil, err end
  local current = data.entries[entry.slug]
  if not entry.registration_id or not entry.operation_token or not current
    or current.registration_id ~= entry.registration_id or current.operation_token ~= entry.operation_token then
    return nil, "registration or operation changed"
  end
  if not M.same_entry(current, entry) then return nil, "claimed registration changed" end
  return data, current
end

-- No yields between checking the claim and saving a new snapshot.
function M.update(cfg, entry, change)
  local data, current = M.owned(cfg, entry)
  if not data then return nil, current end
  data.entries[entry.slug] = change(current)
  local saved, err = M.save(cfg, data)
  if not saved then return nil, err end
  return current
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
-- Entries keep the range they were given, so after port_base or
-- port_block_size changes a free index can still overlap a recorded block.
-- Returns index, port_base or nil, reason.
function M.allocate(cfg, data, busy)
  local taken, ranges = {}, {}
  for _, e in pairs(data.entries) do
    if e.index ~= nil then taken[e.index] = true end
    if type(e.port_base) == "number" then
      local count = type(e.port_count) == "number" and e.port_count or cfg.port_block_size
      ranges[#ranges + 1] = { e.port_base, e.port_base + count - 1 }
    end
  end
  for i = 0, cfg.max_worktrees - 1 do
    if not taken[i] then
      local base = cfg.port_base + i * cfg.port_block_size
      local last = base + cfg.port_block_size - 1
      local clash = false
      for p = base, last do
        if busy[p] then clash = true break end
      end
      for _, range in ipairs(ranges) do
        if base <= range[2] and range[1] <= last then clash = true break end
      end
      if not clash and base + cfg.port_block_size - 1 <= 65535 then return i, base end
    end
  end
  return nil, "no free port block (max_worktrees=" .. cfg.max_worktrees .. ")"
end

-- Drops "creating" entries older than max_age seconds whose worktree never
-- appeared (no <path>/.git): an action killed mid-way leaves them behind.
-- Entries whose worktree exists are kept (teardown handles them). Returns the
-- reaped slugs; the caller saves.
-- A killed action also leaves its operation claim, which nothing else clears.
-- The caller holds the registry lock, so a claim this old in phase git_add
-- (before any hook, window or checkout was recorded) belongs to no live
-- action. `unlisted(entry)` must then confirm Git records no worktree there.
function M.reap_stale(data, now, max_age, unlisted)
  local reaped = {}
  for slug, e in pairs(data.entries) do
    if e.status == "creating" and not e.database_setup
      and now - (e.created_at or 0) > max_age and type(e.path) == "string" and M.path_absent(e.path)
      and (not e.operation_token or (e.phase == "git_add" and unlisted ~= nil and unlisted(e) == true)) then
      reaped[#reaped + 1] = slug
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
