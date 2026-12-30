-- Builds the worktree window: agent shell | (dev server over tests).
-- docs: reference/lua rex.layout.* ; automate/lua-scripts "Layouts"
local names = require("rex_worktree_ops.names")

local M = {}

M.FLAVOR = "com.superlogical.terminal.shell" -- docs: customize/actions
M.ROLES = { "agent", "dev", "tests" } -- also the order of new_window's block_ids

function M.label(cfg, slug, role)
  -- Dots, not colons: a label like wt:x:dev is parsed as host:port by
  -- `rex forward open` (spike finding).
  return cfg.label_prefix .. "." .. slug .. "." .. role
end

local function shell_argv()
  return { os.getenv("SHELL") or "sh" }
end

-- Env reaches ONLY these initial panes, as a wrapper on their first command.
-- Panes the user opens later (split, new tab) get none of it. Reopening uses
-- this layout again. No session- or window-level env or hook was found in the
-- docs or `rex api list`. A shell rc file can also override the variables,
-- since the shell starts inside `env`. All roles share the same PORT; a second
-- service takes {port+N} in `env` or `commands` (docs/TEMPLATES.md).
-- An offset outside the block raises here, before the callers reserve anything.
local function pane(cfg, entry, role)
  local configured = cfg.commands[role]
  local argv = configured and names.expand_argv(configured, entry, "commands." .. role) or shell_argv()
  return rex.layout.block{ -- docs: reference/lua rex.layout.block
    flavor = M.FLAVOR,
    label = M.label(cfg, entry.slug, role),
    options = {
      cwd = entry.path,
      command = names.wrap(names.env_list(cfg, entry), argv),
      -- Keep the pane (and its output) after the program exits.
      exit = { on_completion = false },
    },
  }
end

function M.layout(cfg, entry)
  return rex.layout.horizontal(0.5, -- docs: reference/lua rex.layout.horizontal
    pane(cfg, entry, "agent"),
    rex.layout.vertical(0.5, pane(cfg, entry, "dev"), pane(cfg, entry, "tests")))
end

return M
