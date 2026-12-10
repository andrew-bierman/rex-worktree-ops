-- Allocation registry: one JSON file mapping slug -> allocation entry.
-- Spike: Lua has no file locking, so writes go to a temp file and are renamed
-- into place (atomic on one filesystem). load -> change -> save must not yield
-- (no rex.exec in between) so two actions cannot interleave; see DESIGN.md.
local M = {}

local function read_file(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end

-- Creates the data dir. Call before load/save, never between them (it yields).
function M.ensure_dir(cfg)
  -- docs: reference/lua rex.exec
  local r, err = rex.exec({ "mkdir", "-p", cfg.data_dir })
  if not r or not r.ok then return nil, err or (r and r.stderr) end
  return true
end

function M.load(cfg)
  local text = read_file(cfg.registry_path)
  if not text or text == "" then return { version = 1, entries = {} } end
  -- docs: reference/lua rex.json.decode
  local data, err = rex.json.decode(text)
  if type(data) ~= "table" then
    return nil, "registry unreadable (" .. cfg.registry_path .. "): " .. tostring(err)
  end
  data.entries = data.entries or {}
  return data
end

function M.save(cfg, data)
  local tmp = cfg.registry_path .. ".tmp"
  -- docs: reference/lua rex.json.encode
  local text, err = rex.json.encode(data, { indent = true })
  if not text then return nil, err end
  local f, ferr = io.open(tmp, "wb")
  if not f then return nil, ferr end
  f:write(text, "\n")
  f:close()
  local ok, rerr = os.rename(tmp, cfg.registry_path)
  if not ok then return nil, rerr end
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
