-- Test harness config: loads the plugin with throwaway data under ~/.cache.
-- Used by test/smoke.sh via `rex do test/smoke_init.lua --action NAME k=v`
-- and by `rex config check test/smoke_init.lua` (run from the repo root).
local cache = os.getenv("REX_WORKTREE_OPS_SMOKE_DIR")
  or (os.getenv("HOME") .. "/.cache/rex-worktree-ops-test")
local here = debug.getinfo(1, "S").source:match("^@?(/.*)/test/smoke_init%.lua$")
  or os.getenv("REX_WORKTREE_OPS_DIR") or "."
local wt = dofile(here .. "/init.lua")
wt.setup{
  data_dir = cache .. "/data",
  worktree_root = cache .. "/worktrees",
  port_base = 43200,
  env = { DATABASE_URL = "postgres://localhost/{db_name}" },
  commands = {
    dev = { "sh", "-c", 'exec python3 -m http.server "$PORT" --bind 127.0.0.1' },
  },
  opener = { "true" }, -- never opens a browser
}
