local fixture = assert(os.getenv("WORKTREE_FIXTURE"))
local plugin = assert(os.getenv("WORKTREE_PLUGIN_ROOT"))
local answer = os.getenv("WORKTREE_FIXTURE_ANSWER")
local wt = dofile(plugin .. "/init.lua")

rex.ui.pick = function(spec)
  assert(spec.title == "Remove fixture?")
  assert(spec.items[1].id == "no" and spec.items[2].id == "yes")
  assert(spec.items[2].title:find("drop owned database wt_fixture", 1, true))
  local prompt = assert(io.open(fixture .. "/prompt", "w"))
  assert(prompt:write(answer))
  assert(prompt:close())
  if answer == "cancel" then return nil, "cancelled" end
  assert(answer == "dirty-on-confirm")
  local dirty = assert(io.open(fixture .. "/managed/fixture/dirty.txt", "w"))
  assert(dirty:write("changed with the prompt open\n"))
  assert(dirty:close())
  return "yes"
end

local db = plugin .. "/test/isolated-db-fixture.sh"
-- A suite can name a helper that does not exist to stand in for a typo.
local helper = os.getenv("WORKTREE_FIXTURE_HELPER") or "bash"
local function pane_command(role)
  return { "sh", "-eu", "-c", [[
    if [ "$WORKTREE_SLUG" != default ]; then
      test -f "$1/databases/$DB_NAME"
    fi
    printf '%s\n' "$DB_NAME" > "$1/pane.$WORKTREE_SLUG.$2"
    exec sleep 180
  ]], "fixture-pane", fixture, role }
end

wt.setup{
  repos = { fixture .. "/repo" },
  base_ref = "main",
  data_dir = fixture .. "/registry",
  worktree_root = fixture .. "/managed",
  env = { DB_NAME = "manual_override" },
  database_hooks = {
    [fixture .. "/repo"] = {
      setup = { helper, db, "setup", "literal space", "", "$HOME; $(false) *" },
      teardown = { helper, db, "teardown", "literal space", "", "$HOME; $(false) *" },
    },
  },
  commands = {
    agent = pane_command("agent"),
    dev = pane_command("dev"),
    tests = pane_command("tests"),
  },
}
