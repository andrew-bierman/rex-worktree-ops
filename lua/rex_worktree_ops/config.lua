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
  -- Optional setup and teardown argv keyed by the absolute main repo path.
  database_hooks = {},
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
  -- Age at which worktree_new reaps an unclaimed "creating" entry whose
  -- worktree directory never appeared.
  stale_creating_seconds = 600,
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

local function copy_hook_argv(argv, field, owner)
  local message = "rex-worktree-ops: " .. (owner or "database_hooks") .. " " .. field
    .. " must be a dense string argv array with a nonempty executable and no NUL bytes"
  if type(argv) ~= "table" or type(argv[1]) ~= "string" or argv[1] == "" then
    error(message, 3)
  end
  local length = #argv
  local copy, count = {}, 0
  for index, value in pairs(argv) do
    if type(index) ~= "number" or index % 1 ~= 0 or index < 1 or index > length
      or type(value) ~= "string" or value:find("%z") then
      error(message, 3)
    end
    copy[index] = value
    count = count + 1
  end
  if count ~= length then error(message, 3) end
  return copy
end

local function copy_database_hooks(hooks)
  if type(hooks) ~= "table" then
    error("rex-worktree-ops: database_hooks must be a table", 3)
  end
  local copy = {}
  for repo, commands in pairs(hooks) do
    if type(repo) ~= "string" or repo:sub(1, 1) ~= "/" or repo:find("%z") then
      error("rex-worktree-ops: database_hooks keys must be absolute main repository paths", 3)
    end
    if type(commands) ~= "table" then
      error("rex-worktree-ops: database_hooks entries must be tables", 3)
    end
    local entry = {}
    for field, argv in pairs(commands) do
      if field ~= "setup" and field ~= "teardown" then
        error("rex-worktree-ops: database_hooks entries accept only setup and teardown", 3)
      end
      entry[field] = copy_hook_argv(argv, field)
    end
    copy[repo] = entry
  end
  return copy
end

-- A string command would otherwise fail deep inside worktree_new, after the
-- worktree and database already exist.
local function copy_commands(commands)
  if type(commands) ~= "table" then error("rex-worktree-ops: commands must be a table", 3) end
  local copy = {}
  for role, argv in pairs(commands) do
    if role ~= "agent" and role ~= "dev" and role ~= "tests" then
      error("rex-worktree-ops: commands accepts only agent, dev and tests", 3)
    end
    -- false keeps meaning "interactive shell", as nil does.
    if argv ~= false then copy[role] = copy_hook_argv(argv, role, "commands") end
  end
  return copy
end

-- The caller supplies the main repository path returned by git.main_repo.
function M.database_hooks_for(cfg, repo)
  return (cfg.database_hooks or {})[repo]
end

-- Returns a new table: defaults overlaid with opts and copied database hooks.
function M.resolve(opts)
  local cfg = {}
  for k, v in pairs(M.defaults) do cfg[k] = v end
  for k, v in pairs(opts or {}) do
    if M.defaults[k] == nil and k ~= "data_dir" and k ~= "worktree_root" and k ~= "base_ref" and k ~= "rex_bin" then
      error("rex-worktree-ops: unknown option '" .. tostring(k) .. "'", 3)
    end
    if type(v) == "table" and type(M.defaults[k]) == "table"
      and k ~= "repos" and k ~= "opener" and k ~= "database_hooks" then
      local merged = {}
      for kk, vv in pairs(M.defaults[k]) do merged[kk] = vv end
      for kk, vv in pairs(v) do merged[kk] = vv end
      cfg[k] = merged
    else
      cfg[k] = v
    end
  end
  cfg.database_hooks = copy_database_hooks(cfg.database_hooks)
  cfg.commands = copy_commands(cfg.commands)
  if type(cfg.stale_creating_seconds) ~= "number" or not (cfg.stale_creating_seconds >= 0) then
    error("rex-worktree-ops: stale_creating_seconds must be a non-negative number", 2)
  end
  cfg.data_dir = cfg.data_dir or (data_home() .. "/rex-worktree-ops")
  cfg.registry_path = cfg.data_dir .. "/registry.json"
  return cfg
end

return M
