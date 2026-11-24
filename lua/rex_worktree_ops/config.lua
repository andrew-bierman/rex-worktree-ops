-- Defaults and option merging for rex-worktree-ops.
-- Pure Lua: no rex.* calls, so it is safe to load at config-file load time.
local M = {}

local function home() return os.getenv("HOME") or "." end

local function data_home()
  return os.getenv("XDG_DATA_HOME") or (home() .. "/.local/share")
end

M.defaults = {
  -- Registry of allocations: one JSON file, see docs/DESIGN.md "Registry format".
  data_dir = nil, -- default: $XDG_DATA_HOME/rex-worktree-ops
  -- Port blocks: worktree N owns [port_base + N*block_size, +block_size-1].
  port_base = 43000,
  port_block_size = 10,
  max_worktrees = 100,
  -- Where worktrees live. nil means a sibling dir "<repo>-worktrees/<slug>".
  worktree_root = nil,
  -- Ref new branches start from. nil means origin/HEAD, else main/master/HEAD.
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
  opener = { "xdg-open" },
  -- Seconds allowed for each git call (actions have a 30s budget in total).
  git_timeout = 20,
}

-- Returns a new table: defaults overlaid with opts (one level deep for tables).
function M.resolve(opts)
  local cfg = {}
  for k, v in pairs(M.defaults) do cfg[k] = v end
  for k, v in pairs(opts or {}) do
    if M.defaults[k] == nil and k ~= "data_dir" and k ~= "worktree_root" and k ~= "base_ref" then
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
