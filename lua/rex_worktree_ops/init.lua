-- rex-worktree-ops: per-worktree runtime isolation (ports, DB name, Redis
-- namespace) on top of git worktrees. See README.md and docs/DESIGN.md.
local config = require("rex_worktree_ops.config")
local actions = require("rex_worktree_ops.actions")

local M = {}

M.version = "0.2.11"
M.action_names = { "worktree_new", "worktree_open", "worktree_ports", "worktree_preview", "worktree_teardown" }

-- Defines the actions. Top level of the config file must stay free of side
-- effects (`rex config check` executes it), so this only calls rex.action,
-- which is documented to work at load time. Never calls rex.exec/rex.session.
function M.setup(opts, _ctx)
  local cfg = config.resolve(opts)
  for _, make in ipairs({ actions.new, actions.open, actions.ports, actions.preview, actions.teardown }) do
    rex.action(make(cfg)) -- docs: reference/lua rex.action
  end
  return cfg
end

return M
