local fixture = assert(os.getenv("HOME"))
local plugin = assert(os.getenv("XDG_CONFIG_HOME")) .. "/rex/plugins/rex-worktree-ops"
local answer = os.getenv("WORKTREE_FIXTURE_ANSWER")
local dir = plugin .. "/lua/"
package.path = dir .. "?.lua;" .. dir .. "?/init.lua;" .. package.path
local wt = require("rex_worktree_ops")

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

if answer == "single-block" then
  local exec = rex.exec
  local acquired = false
  rex.exec = function(argv, ...)
    if argv[1] ~= "mkdir" or argv[2] ~= fixture .. "/registry/registry.json.lock" then
      return exec(argv, ...)
    end
    assert(not acquired, "creation attempted to reacquire the registry lock")
    local result, err = exec(argv, ...)
    acquired = result and result.ok
    return result, err
  end
elseif answer == "inventory-error" then
  local call = rex.call
  rex.call = function(method, ...)
    if method == "session.list" then return nil, "fixture inventory unavailable" end
    return call(method, ...)
  end
elseif answer == "malformed-window" or answer == "ambiguous-window" or answer == "pause-window" then
  local open = rex.session.new_window
  rex.session.new_window = function(args)
    if answer == "ambiguous-window" then return nil, "fixture creation timed out" end
    if answer == "pause-window" then
      local marker = assert(io.open(fixture .. "/reopen-in-flight", "w"))
      assert(marker:close())
      assert(rex.exec({ "sleep", "1.5" }).ok)
    end
    local window, err = open(args)
    if window and answer == "malformed-window" then window.block_ids = {} end
    return window, err
  end
end

wt.setup{
  repos = { fixture .. "/repo" },
  base_ref = "main",
  data_dir = fixture .. "/registry",
  max_worktrees = answer == "single-block" and 1 or nil,
  worktree_root = fixture .. "/managed",
  env = { FIXTURE_ENV = "{slug}-{port_base}" },
  commands = {
    agent = { "/bin/sh", fixture .. "/record-pane", "agent" },
    dev = { "/bin/sh", fixture .. "/record-pane", "dev" },
    tests = { "/bin/sh", fixture .. "/record-pane", "tests" },
  },
}
