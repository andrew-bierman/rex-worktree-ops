-- Defaults and option merging for rex-worktree-ops.
-- Pure Lua: no rex.* calls, so it is safe to load at config-file load time.
local M = {}

local function home() return os.getenv("HOME") or "." end

local function data_home()
  return os.getenv("XDG_DATA_HOME") or (home() .. "/.local/share")
end

local function default_opener()
  local plist = io.open("/System/Library/CoreServices/SystemVersion.plist", "rb")
  if plist then
    plist:close()
    local open_bin = io.open("/usr/bin/open", "rb")
    if open_bin then
      open_bin:close()
      return { "/usr/bin/open" }
    end
  end
  return { "xdg-open" }
end

M.defaults = {
  -- Registry of allocations: one JSON file, see docs/DESIGN.md "Registry format".
  data_dir = nil, -- default: $XDG_DATA_HOME/rex-worktree-ops
  -- Port blocks: worktree N owns [port_base + N*block_size, +block_size-1].
  -- Default 20000 sits below Linux's default ephemeral range (32768-60999),
  -- where outgoing connections can grab a "reserved" port at any moment.
  port_base = 20000,
  port_block_size = 10,
  max_worktrees = 100,
  -- Where worktrees live. nil means a sibling dir "<repo>-worktrees/<slug>".
  worktree_root = nil,
  -- Ref new branches start from. nil means origin/HEAD, else main/master; with
  -- none of those, worktree_new fails and asks for base_ref (never HEAD).
  base_ref = nil,
  -- Repositories offered when the current pane is not inside a git repo.
  repos = {},
  -- argv per pane role; nil means an interactive shell. Wrapped in `env K=V`.
  -- Use { "sh", "-c", "exec npm run dev -- --port \"$PORT\"" } to read the env.
  commands = { agent = nil, dev = nil, tests = nil },
  -- Extra env vars. Values may use {slug} {port_base} {db_name} {redis_db}.
  env = {},
  -- Prefix of window and pane labels: <prefix>.<slug>.<role> (no colons!).
  label_prefix = "wt",
  -- argv that opens a URL for worktree_preview (open=true).
  opener = default_opener(),
  -- Optional explicit path to the rex CLI (for minimal-PATH servers like launchd).
  rex_bin = nil,
  -- Seconds allowed for EACH git call. This is not a total: custom actions
  -- have a 30s limit (UNTESTED here) and several git calls can add up past it.
  git_timeout = 8,
}

-- The kernel's ephemeral port range as lo, hi, or nil where unreadable (not Linux).
function M.ephemeral_range()
  local f = io.open("/proc/sys/net/ipv4/ip_local_port_range", "r")
  if not f then return nil end
  local text = f:read("*a") or ""
  f:close()
  local lo, hi = text:match("(%d+)%s+(%d+)")
  if not lo then return nil end
  return tonumber(lo), tonumber(hi)
end

-- Warning text when the whole port pool [port_base, +max_worktrees*size) overlaps
-- the ephemeral range, else nil.
function M.ephemeral_warning(cfg)
  local lo, hi = M.ephemeral_range()
  if not lo then return nil end
  local first, last = cfg.port_base, cfg.port_base + cfg.max_worktrees * cfg.port_block_size - 1
  if first > hi or last < lo then return nil end
  return ("port pool %d-%d overlaps the ephemeral range %d-%d: outgoing connections can take an allocated port"
    .. " (EADDRINUSE). Lower port_base or set it above %d."):format(first, last, lo, hi, hi)
end

-- Returns a new table: defaults overlaid with opts (one level deep for tables).
function M.resolve(opts)
  local cfg = {}
  for k, v in pairs(M.defaults) do cfg[k] = v end
  for k, v in pairs(opts or {}) do
    if M.defaults[k] == nil and k ~= "data_dir" and k ~= "worktree_root" and k ~= "base_ref" and k ~= "rex_bin" then
      error("rex-worktree-ops: unknown option '" .. tostring(k) .. "'", 3)
    end
    if type(v) == "table" and type(M.defaults[k]) == "table" and k ~= "repos" and k ~= "opener" then
      local merged = {}
      for kk, vv in pairs(M.defaults[k]) do merged[kk] = vv end
      for kk, vv in pairs(v) do merged[kk] = vv end
      cfg[k] = merged
    else
      cfg[k] = v
    end
  end
  cfg.data_dir = cfg.data_dir or (data_home() .. "/rex-worktree-ops")
  cfg.registry_path = cfg.data_dir .. "/registry.json"
  return cfg
end

return M
