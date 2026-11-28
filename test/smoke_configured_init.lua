-- Dedicated config for the repo and base fallback case in test/smoke.sh.
local cache = assert(os.getenv("REX_WORKTREE_OPS_SMOKE_DIR"), "run test/smoke.sh to create the configured fixture")
local here = debug.getinfo(1, "S").source:match("^@?(/.*)/test/smoke_configured_init%.lua$")
  or os.getenv("REX_WORKTREE_OPS_DIR") or "."
local wt = dofile(here .. "/init.lua")
wt.setup{
  repos = { cache .. "/configured/repo" },
  base_ref = "smoke/configured-base",
  data_dir = cache .. "/configured/data",
  worktree_root = cache .. "/configured/worktrees",
  commands = {
    tests = {
      "sh", "-c",
      [[printf 'WORKTREE_PATH=%s\nWORKTREE_BRANCH=%s\nPORT_BASE=%s\n' \
        "$WORKTREE_PATH" "$WORKTREE_BRANCH" "$PORT_BASE"]],
    },
  },
}
