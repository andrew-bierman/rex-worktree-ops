-- Unit tests for the {name} and {port+N} placeholders in `env` and `commands`
-- (runs under LuaJIT / Lua 5.1 without Rex).
local here = (arg and arg[0] or ""):match("^(.*)/test/[^/]*$") or "."
package.path = here .. "/lua/?.lua;" .. here .. "/lua/?/init.lua;" .. package.path

local actions = require("rex_worktree_ops.actions")
local config = require("rex_worktree_ops.config")
local git = require("rex_worktree_ops.git")
local names = require("rex_worktree_ops.names")
local panes = require("rex_worktree_ops.panes")
local registry = require("rex_worktree_ops.registry")

local pass, fail = 0, 0
local function test(name, fn)
  local previous_rex = _G.rex
  local ok, err = pcall(fn)
  _G.rex = previous_rex
  if ok then
    pass = pass + 1
    print("ok   " .. name)
  else
    fail = fail + 1
    print("FAIL " .. name .. "\n     " .. tostring(err))
  end
end

local function equal(actual, expected)
  if actual ~= expected then
    error(("expected %q, got %q"):format(tostring(expected), tostring(actual)), 2)
  end
end

local function raises(fn, ...)
  local ok, err = pcall(fn)
  assert(not ok, "expected an error")
  for _, part in ipairs({ ... }) do
    assert(tostring(err):find(part, 1, true), "missing '" .. part .. "' in: " .. tostring(err))
  end
end

-- A registry entry; `changes` overrides fields and `without` lists absent ones.
local function entry_with(changes, without)
  local entry = {
    slug = "feat-one", path = "/src/app-worktrees/feat-one", branch = "feat/one", repo = "/src/app",
    base = "main", index = 2, port_base = 20020, port_count = 10, db_name = "wt_feat_one", redis_db = 2,
    status = "ready", session_id = "session", window_id = "gone", blocks = {},
  }
  for key, value in pairs(changes or {}) do entry[key] = value end
  for _, key in ipairs(without or {}) do entry[key] = nil end
  return entry
end

local function env_of(opts, entry)
  local env = {}
  for _, item in ipairs(names.env_list(config.resolve(opts), entry or entry_with())) do
    local key, value = item:match("^([^=]+)=(.*)$")
    env[key] = value
  end
  return env
end

-- rex.layout.* stand-ins that keep what the plugin passed.
local function stub_layout()
  return {
    block = function(spec) return spec end,
    horizontal = function(_, left, right) return { left, right } end,
    vertical = function(_, top, bottom) return { top, bottom } end,
  }
end

-- The argv of each pane, after its `env K=V ...` prefix.
local function pane_argv(cfg, entry)
  rex = { layout = stub_layout() }
  local layout = panes.layout(cfg, entry)
  local prefix = #names.env_list(cfg, entry) + 1
  local out = {}
  for role, block in pairs({ agent = layout[1], dev = layout[2][1], tests = layout[2][2] }) do
    local command = block.options.command
    equal(command[1], "env")
    out[role] = {}
    for i = prefix + 1, #command do out[role][#out[role] + 1] = command[i] end
  end
  return out
end

-- Replaces module functions for the length of `run`.
local function with_stubs(stubs, run)
  local saved = {}
  for _, stub in ipairs(stubs) do
    for key, value in pairs(stub.with) do
      saved[#saved + 1] = { module = stub.module, key = key, value = stub.module[key] }
      stub.module[key] = value
    end
  end
  local ok, err = pcall(run)
  for _, item in ipairs(saved) do item.module[item.key] = item.value end
  if not ok then error(err, 0) end
end

test("every placeholder name expands from the entry", function()
  local expected = {
    slug = "feat-one", path = "/src/app-worktrees/feat-one", branch = "feat/one", repo = "/src/app",
    port = "20020", port_base = "20020", port_range_end = "20029",
    db_name = "wt_feat_one", redis_db = "2", redis_prefix = "feat-one:",
  }
  for name, value in pairs(expected) do
    equal(names.expand("<{" .. name .. "}>", entry_with(), "env.X"), "<" .. value .. ">")
  end
end)

test("port offsets reach the first and last port of the block", function()
  local entry = entry_with()
  equal(names.expand("{port+0}", entry, "env.X"), "20020")
  equal(names.expand("{port+1}/{port_base+2}", entry, "env.X"), "20021/20022")
  equal(names.expand("{port+9}", entry, "env.X"), "20029")
  equal(names.expand("{port+9}", entry, "env.X"), names.expand("{port_range_end}", entry, "env.X"))
  -- Decimal, not octal.
  equal(names.expand("{port+08}", entry, "env.X"), "20028")
end)

test("an offset outside the block raises and names the env setting", function()
  raises(function() env_of({ env = { API_PORT = "{port+10}" } }) end,
    "env.API_PORT", "{port+10}", "20020-20029", "port_block_size")
  raises(function() env_of({ env = { API_PORT = "http://localhost:{port_base+10}/" } }) end,
    "env.API_PORT", "{port_base+10}")
  raises(function() env_of({ env = { API_PORT = "{port+" .. ("9"):rep(400) .. "}" } }) end, "env.API_PORT")
  -- A caller that names no setting still gets the block in the message.
  raises(function() names.expand("{port+10}", entry_with()) end, "template: {port+10}", "20020-20029")
end)

test("an offset outside the block raises and names the command role", function()
  for _, role in ipairs(panes.ROLES) do
    local cfg = config.resolve({ commands = { [role] = { "serve", "--port", "{port+10}" } } })
    raises(function() pane_argv(cfg, entry_with()) end,
      "commands." .. role, "{port+10}", "20020-20029", "port_block_size")
  end
end)

test("offsets are checked against the entry's block, not the configured size", function()
  local small, large = entry_with({ port_count = 3 }), entry_with({ port_count = 20 })
  equal(env_of({ port_block_size = 20, env = { X = "{port+2}" } }, small).X, "20022")
  raises(function() env_of({ port_block_size = 20, env = { X = "{port+3}" } }, small) end, "20020-20022")
  equal(env_of({ port_block_size = 3, env = { X = "{port+19}" } }, large).X, "20039")
end)

test("a name the entry has no value for stays as written", function()
  local legacy = entry_with(nil, { "port_count", "redis_db", "branch" })
  equal(names.expand("{port}", legacy, "env.X"), "20020")
  for _, text in ipairs({ "{port+1}", "{port+99}", "{port_range_end}", "{redis_db}", "{branch}" }) do
    equal(names.expand(text, legacy, "env.X"), text)
  end
  equal(names.expand("{redis_prefix}", entry_with(nil, { "slug" }), "env.X"), "{redis_prefix}")
end)

test("text that is not a placeholder stays as written", function()
  for _, text in ipairs({
    "", "{}", "{ port }", "${HOME}", "{unknown}", '{"k":{unknown}}', '{"port":1}', "{PORT}",
    "{port+}", "{port-1}", "{port+1x}", "{port+-1}", "{port+1.5}", "{slug+1}", "{unknown+1}", "{port", "port}",
  }) do
    equal(names.expand(text, entry_with(), "env.X"), text)
  end
end)

test("shell parameter expansions stay as written", function()
  for _, text in ipairs({ "${port}", "${slug}", "${path}/x", "$${port}", "${port+1}", "${port+99}" }) do
    equal(names.expand(text, entry_with(), "env.X"), text)
  end
  equal(names.expand("${HOME}/{slug}:$PORT:{port}", entry_with(), "env.X"), "${HOME}/feat-one:$PORT:20020")
end)

test("expanded values are not expanded again and keep percent signs", function()
  local entry = entry_with({ branch = "feat/{port}", path = "/src/100%1/x" })
  equal(names.expand("{branch} {path}", entry, "env.X"), "feat/{port} /src/100%1/x")
end)

test("a multi-service env gets one port per service", function()
  local env = env_of({ env = {
    API_PORT = "{port+1}",
    VITE_PORT = "{port+2}",
    DATABASE_URL = "postgres://localhost:5432/{db_name}",
    REDIS_URL = "redis://localhost:6379/{redis_db}",
    COMPOSE_PROJECT_NAME = "{slug}",
    WORKERS = 4,
    DEBUG = false,
  } })
  equal(env.PORT, "20020")
  equal(env.API_PORT, "20021")
  equal(env.VITE_PORT, "20022")
  equal(env.DATABASE_URL, "postgres://localhost:5432/wt_feat_one")
  equal(env.REDIS_URL, "redis://localhost:6379/2")
  equal(env.COMPOSE_PROJECT_NAME, "feat-one")
  equal(env.WORKERS, "4")
  equal(env.DEBUG, "false")
end)

test("env still overrides the injected variables and the list stays sorted", function()
  local cfg = config.resolve({ env = { PORT = "{port+3}", ZED = "{slug}", A = "{repo}" } })
  local list = names.env_list(cfg, entry_with())
  local sorted, seen = {}, {}
  for i, item in ipairs(list) do
    sorted[i] = item
    local key = item:match("^[^=]+")
    assert(not seen[key], "duplicate " .. key)
    seen[key] = true
  end
  table.sort(sorted)
  equal(table.concat(list, "\n"), table.concat(sorted, "\n"))
  local env = env_of({ env = { PORT = "{port+3}" } })
  equal(env.PORT, "20023")
  equal(env.PORT_BASE, "20020")
end)

test("a database setup hook still takes precedence over env.DB_NAME", function()
  local opts = { env = { DB_NAME = "mine_{slug}" } }
  equal(env_of(opts).DB_NAME, "mine_feat-one")
  equal(env_of(opts, entry_with({ database_setup = true })).DB_NAME, "wt_feat_one")
  opts.database_hooks = { ["/src/app"] = { setup = { "/bin/db-setup" } } }
  equal(env_of(opts).DB_NAME, "wt_feat_one")
end)

test("expand_argv returns a copy and expands every element", function()
  local argv = { "{path}/bin/serve", "--port", "{port+1}", "", "plain" }
  local out = names.expand_argv(argv, entry_with(), "commands.dev")
  equal(table.concat(out, "|"), "/src/app-worktrees/feat-one/bin/serve|--port|20021||plain")
  equal(#out, 5)
  assert(out ~= argv)
  equal(table.concat(argv, "|"), "{path}/bin/serve|--port|{port+1}||plain")
end)

test("pane commands expand per worktree and leave the configuration untouched", function()
  local cfg = config.resolve({ commands = {
    agent = { "agent", "--name", "{slug}" },
    dev = { "npm", "run", "dev", "--", "--port", "{port}" },
    tests = { "sh", "-c", 'exec serve --port "$PORT" --root "${HOME}"' },
  } })
  local first = pane_argv(cfg, entry_with())
  equal(table.concat(first.agent, "|"), "agent|--name|feat-one")
  equal(table.concat(first.dev, "|"), "npm|run|dev|--|--port|20020")
  equal(table.concat(first.tests, "|"), 'sh|-c|exec serve --port "$PORT" --root "${HOME}"')
  -- The second worktree must not see the first one's values.
  local second = pane_argv(cfg, entry_with({ slug = "feat-two", port_base = 20030 }))
  equal(table.concat(second.agent, "|"), "agent|--name|feat-two")
  equal(second.dev[6], "20030")
  equal(cfg.commands.agent[3], "{slug}")
  equal(cfg.commands.dev[6], "{port}")
end)

test("the default shell is not treated as a template", function()
  local getenv = os.getenv
  local cfg = config.resolve({})
  local argv
  with_stubs({ { module = os, with = {
    getenv = function(name) return name == "SHELL" and "/opt/{slug}/{port+99}/sh" or getenv(name) end,
  } } }, function()
    argv = pane_argv(cfg, entry_with())
  end)
  for _, role in ipairs(panes.ROLES) do
    equal(#argv[role], 1)
    equal(argv[role][1], "/opt/{slug}/{port+99}/sh")
  end
end)

-- The next two run the real actions: a bad offset has to surface before they
-- reserve, create or record anything.
local function unexpected(name)
  return function() error("unexpected " .. name, 0) end
end

test("worktree_new stops at a bad offset before reserving or creating anything", function()
  local cfg = config.resolve({ data_dir = "/registry", env = { API_PORT = "{port+10}" } })
  local locked = 0
  rex = {
    layout = stub_layout(),
    exec = function(argv)
      if argv[1] == "mkdir" then return { ok = true, stdout = "" } end
      assert(argv[1] == "pwd", "unexpected command " .. tostring(argv[1]))
      return { ok = true, stdout = "/src/app-worktrees\n" }
    end,
    session = { new_window = unexpected("window") },
  }
  with_stubs({
    { module = registry, with = {
      with_lock = function(_, run)
        locked = locked + 1
        return run()
      end,
      load = function() return { version = 1, entries = {} } end,
      save = unexpected("registry save"),
      listening_ports = function() return {} end,
      path_absent = function() return true end,
    } },
    { module = git, with = {
      main_repo = function() return "/src/app" end,
      branch_mode = function() return "new" end,
      shadowed_ref = function() return nil end,
      detached_git_dir = function() return false end,
      check_removed = function() return true end,
      add_worktree = unexpected("git worktree add"),
    } },
  }, function()
    raises(function()
      actions.new(cfg).run({ session_id = "session" }, { repo = "/src/app", branch = "feat/one", base = "main" })
    end, "env.API_PORT", "{port+10}", "20000-20009")
  end)
  equal(locked, 1)
end)

test("worktree_open stops at a bad offset before writing a pending record", function()
  local cfg = config.resolve({ data_dir = "/registry", commands = { dev = { "serve", "{port+10}" } } })
  rex = {
    layout = stub_layout(),
    call = function(method)
      if method == "session.list" then return { sessions = { { session_id = "session" } } } end
      return {}
    end,
    session = {
      view = function(args) return { session_id = args.session_id, windows = {} } end,
      new_window = unexpected("window"),
    },
  }
  with_stubs({
    { module = registry, with = {
      with_lock = function(_, run) return run() end,
      load = function() return { version = 1, entries = { ["feat-one"] = entry_with() } } end,
      save = unexpected("registry save"),
      pending = function() return nil end,
      save_pending = unexpected("pending record"),
    } },
    { module = git, with = { validate_registered = function() return true end } },
  }, function()
    raises(function() actions.open(cfg).run({ session_id = "session" }, { slug = "feat-one" }) end,
      "commands.dev", "{port+10}", "20020-20029")
  end)
end)

print(string.format("\n%d passed, %d failed", pass, fail))
os.exit(fail == 0 and 0 or 1)
