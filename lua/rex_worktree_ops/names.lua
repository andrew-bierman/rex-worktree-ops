-- Pure helpers: slugs, DB names, env lists. No rex.* calls.
local config = require("rex_worktree_ops.config")

local M = {}

-- "feat/Add Thing!" -> "feat-add-thing" (max 40 chars, never empty).
function M.slug(branch)
  local s = branch:lower():gsub("[^%w]+", "-"):gsub("^%-+", ""):gsub("%-+$", "")
  s = s:sub(1, 40):gsub("%-+$", "")
  if s == "" then s = "wt" end
  return s
end

-- Postgres/MySQL-safe identifier: wt_feat_add_thing (<= 43 chars). Deterministic
-- per slug. Ownership of any database with this name is tracked separately.
function M.db_name(slug)
  return "wt_" .. slug:gsub("%-", "_")
end

-- The names a template can use, from one registry entry. docs/TEMPLATES.md
local function template_vars(e)
  local block = type(e.port_base) == "number" and type(e.port_count) == "number"
  return {
    slug = e.slug, path = e.path, branch = e.branch, repo = e.repo,
    port = e.port_base, port_base = e.port_base,
    port_range_end = block and e.port_base + e.port_count - 1 or nil,
    db_name = e.db_name, redis_db = e.redis_db,
    redis_prefix = e.slug and e.slug .. ":" or nil,
  }
end

-- {port+N}. The limit is the entry's own block, not cfg.port_block_size: an
-- entry keeps the block it was given, and the next port belongs to a neighbour.
-- nil when the entry does not record its block.
local function port_at(e, name, offset, where)
  if type(e.port_base) ~= "number" or type(e.port_count) ~= "number" then return nil end
  local n = tonumber(offset)
  -- `not n`: a digit run too long to convert is outside any block as well.
  if not n or n >= e.port_count then
    error(("rex-worktree-ops: %s: {%s+%s} is outside the port block %d-%d of this worktree (offsets 0 to %d)."
      .. " Use a smaller offset, or a larger port_block_size; existing worktrees keep their block"):format(
      where or "template", name, offset, e.port_base, e.port_base + e.port_count - 1, e.port_count - 1), 0)
  end
  return ("%d"):format(e.port_base + n)
end

-- Fills in {name} and {port+N} from a registry entry. Anything else stays as
-- written: "${HOME}" and "${port}" are shell syntax, and JSON is not a
-- placeholder. `where` names the setting for the out-of-block error.
function M.expand(template, e, where)
  local vars = template_vars(e)
  return (template:gsub("(%$?){([%w_]+)(%+?)(%d*)}", function(dollar, name, plus, offset)
    if dollar ~= "" then return nil end
    if plus == "" then
      if vars[name] == nil then return nil end
      return tostring(vars[name])
    end
    if offset == "" or (name ~= "port" and name ~= "port_base") then return nil end
    return port_at(e, name, offset, where)
  end))
end

-- A new argv with every element expanded; the configured one is left alone.
function M.expand_argv(argv, e, where)
  local out = {}
  for i, arg in ipairs(argv) do out[i] = M.expand(arg, e, where) end
  return out
end

-- Sorted list of "K=V" strings injected into every pane via `env`.
function M.env_list(cfg, e)
  local env = {
    PORT_BASE = e.port_base,
    PORT = e.port_base,
    PORT_RANGE_END = e.port_base + e.port_count - 1,
    DB_NAME = e.db_name,
    REDIS_DB = e.redis_db,
    REDIS_PREFIX = e.slug .. ":",
    WORKTREE_SLUG = e.slug,
    WORKTREE_PATH = e.path,
    WORKTREE_BRANCH = e.branch,
  }
  for k, v in pairs(cfg.env or {}) do env[k] = M.expand(tostring(v), e, "env." .. k) end
  local hooks = config.database_hooks_for(cfg, e.repo)
  if e.database_setup or (hooks and hooks.setup) then env.DB_NAME = e.db_name end
  local list = {}
  for k, v in pairs(env) do list[#list + 1] = k .. "=" .. tostring(v) end
  table.sort(list)
  return list
end

-- {"env","K=V",...,argv...}: the only way to set env on a pane (spike: the
-- terminal options have no env field).
function M.wrap(env_list, argv)
  local cmd = { "env" }
  for _, kv in ipairs(env_list) do cmd[#cmd + 1] = kv end
  for _, a in ipairs(argv) do cmd[#cmd + 1] = a end
  return cmd
end

-- Host of a file:// pwd, or nil when it names no host or localhost.
function M.pwd_host(pwd)
  local host = type(pwd) == "string" and pwd:match("^file://([^/]*)/")
  if not host or host == "" or host:lower() == "localhost" then return nil end
  return host
end

-- pwd from the terminal `pwd` method is a path or a file:// URL (OSC 7).
function M.pwd_to_path(pwd)
  if not pwd or pwd == "" then return nil end
  local p = pwd:match("^file://[^/]*(/.*)$")
  if not p then return pwd end
  return (p:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
end

return M
