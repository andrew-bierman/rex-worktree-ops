local fixture = assert(os.getenv("WORKTREE_FIXTURE"))
local plugin = assert(os.getenv("WORKTREE_PLUGIN_ROOT"))
local answer = os.getenv("WORKTREE_FIXTURE_ANSWER")
local wt = dofile(plugin .. "/init.lua")

rex.ui.pick = function(spec)
  assert(spec.title == "Remove fixture?")
  assert(spec.items[1].id == "no" and spec.items[2].id == "yes")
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

wt.setup{
  repos = { fixture .. "/repo" },
  base_ref = "main",
  data_dir = fixture .. "/registry",
  worktree_root = fixture .. "/managed",
  commands = {
    agent = { "sleep", "180" },
    dev = { "sleep", "180" },
    tests = { "sleep", "180" },
  },
}
