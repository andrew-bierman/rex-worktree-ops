-- Allocation registry: one JSON file mapping slug -> allocation entry.
-- Spike: Lua has no file locking, so writes go to a temp file and are renamed
-- into place (atomic on one filesystem). load -> change -> save must not yield
-- (no rex.exec in between) so two actions cannot interleave; see DESIGN.md.
local M = {}

local function missing(err, code)
  -- Rex supplies a generic io.open status and no numeric os.rename errno.
  return code == 2 or (type(err) == "string"
    and err:match(": no such file or directory$") ~= nil)
end

function M.path_absent(path)
  -- A same-path rename is a no-op for an existing directory entry and sees
  -- dangling symlinks. Errors other than ENOENT do not establish absence.
  local ok, err, code = os.rename(path, path)
  return not ok and missing(err, code)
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

-- Creates the data dir. Call before load/save, never between them (it yields).
function M.ensure_dir(cfg)
  -- docs: reference/lua rex.exec
  local r, err = rex.exec({ "mkdir", "-p", cfg.data_dir })
  if not r or not r.ok then return nil, err or (r and r.stderr) end
  return true
end

function M.load(cfg)
  local path = cfg.registry_path
  local prefix = "registry unreadable (" .. path .. "): "
  local f, open_err, code = io.open(path, "rb")
  if not f then
    if missing(open_err, code) and M.path_absent(path) then return { version = 1, entries = {} } end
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

function M.save(cfg, data)
  local tmp = cfg.registry_path .. ".tmp"
  -- docs: reference/lua rex.json.encode
  local text, err = rex.json.encode(data, { indent = true })
  if not text then return nil, err end
  local ok, write_err = M.write_file(tmp, text .. "\n")
  if not ok then return nil, write_err end
  local renamed, rename_err = os.rename(tmp, cfg.registry_path)
  if not renamed then return nil, rename_err end
  return true
end

function M.same(a, b)
  if type(a) ~= "table" or type(b) ~= "table" then return a == b end
  for k, v in pairs(a) do
    if not M.same(v, b[k]) then return false end
  end
  for k in pairs(b) do
    if a[k] == nil then return false end
  end
  return true
end

-- Compare the selected snapshot, including legacy fields, after a prompt.
-- Once claimed, a new registration and a retried operation have distinct IDs.
function M.claim(cfg, selected, legacy_id, token)
  local data, err = M.load(cfg)
  if not data then return nil, err end
  local current = data.entries[selected.slug]
  if not M.same(current, selected) then return nil, "selected registration changed" end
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
  if not M.same(current, entry) then return nil, "claimed registration changed" end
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
    if e.status == "creating" and not e.operation_token and not e.database_setup
      and now - (e.created_at or 0) > max_age and type(e.path) == "string" and M.path_absent(e.path) then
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
