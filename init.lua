-- Plugin entrypoint. Returns the module; it defines nothing until you call
-- setup{}. Install from your own init.lua (see README.md):
--
--   package.path = os.getenv("HOME") .. "/Code/rex-worktree-ops/lua/?.lua;"
--     .. os.getenv("HOME") .. "/Code/rex-worktree-ops/lua/?/init.lua;" .. package.path
--   require("rex_worktree_ops").setup{ port_base = 20000 }
--
-- `require` alone only finds files beside the config file (docs:
-- customize/config "Splitting Configuration"), so package.path must name this
-- repo's lua/ dir. This file does that for itself when it can locate itself.
-- OBSERVED: a dofile'd chunk's name is the bare absolute path with NO leading
-- "@" (a loadfile chunk would have one), so the pattern accepts both. When the
-- name is not an absolute path the fallbacks apply (env var, then the current
-- directory). How the server names a real ~/.config/rex/init.lua chunk is
-- UNTESTED, hence the package.path install is the primary one.
local source = debug.getinfo(1, "S").source -- Lua 5.1 stdlib; docs: reference/lua
local dir = source:match("^@?(/.*)/init%.lua$") or os.getenv("REX_WORKTREE_OPS_DIR") or "."
local lua_dir = dir .. "/lua/"
if not package.path:find(lua_dir, 1, true) then
  package.path = lua_dir .. "?.lua;" .. lua_dir .. "?/init.lua;" .. package.path
end
return require("rex_worktree_ops")
