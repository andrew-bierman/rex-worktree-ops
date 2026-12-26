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

-- Unknown names stay as written: "${HOME}" or JSON is not a placeholder.
local function expand(template, vars)
  return (template:gsub("{([%w_]+)}", function(k)
    if vars[k] ~= nil then return tostring(vars[k]) end
  end))
end

-- Sorted list of "K=V" strings injected into every pane via `env`.
function M.env_list(cfg, e)
  local vars = {
    slug = e.slug, port_base = e.port_base, db_name = e.db_name, redis_db = e.redis_db,
  }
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
  for k, v in pairs(cfg.env or {}) do env[k] = expand(tostring(v), vars) end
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
