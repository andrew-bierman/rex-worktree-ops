-- Pure-Lua unit tests for rex-worktree-ops (runs under LuaJIT / Lua 5.1 without Rex).
local here = (arg and arg[0] or ""):match("^(.*)/test/[^/]*$") or "."
package.path = here .. "/lua/?.lua;" .. here .. "/lua/?/init.lua;" .. package.path

local config = require("rex_worktree_ops.config")
local database = require("rex_worktree_ops.database")
local registry = require("rex_worktree_ops.registry")
local names = require("rex_worktree_ops.names")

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

test("parse_lsof_ports parses IPv4, IPv6, and wildcard LISTEN lines", function()
  local sample = table.concat({
    "COMMAND     PID          USER   FD   TYPE             DEVICE SIZE/OFF NODE NAME",
    "ControlCe   652 andrewbierman    9u  IPv4 0x5601755f1558fe28      0t0  TCP *:7000 (LISTEN)",
    "python3    1234 andrewbierman    3u  IPv4 0x1234                  0t0  TCP 127.0.0.1:20000 (LISTEN)",
    "node       5678 andrewbierman   12u  IPv6 0x5678                  0t0  TCP [::1]:20010 (LISTEN)",
    "curl       9999 andrewbierman    4u  IPv4 0x9999                  0t0  TCP 127.0.0.1:54321->127.0.0.1:443 (ESTABLISHED)",
  }, "\n")
  local ports = registry.parse_lsof_ports(sample)
  assert(ports[7000], "missing 7000")
  assert(ports[20000], "missing 20000")
  assert(ports[20010], "missing 20010")
  assert(not ports[54321], "non-LISTEN port should be ignored")
  assert(not ports[443], "peer port should be ignored")
end)

test("parse_ss_ports parses Linux ss -H -ltn output", function()
  local sample = table.concat({
    "LISTEN 0 128 127.0.0.1:20000 0.0.0.0:*",
    "LISTEN 0 128 [::1]:20010 [::]:*",
  }, "\n")
  local ports = registry.parse_ss_ports(sample)
  assert(ports[20000], "missing 20000")
  assert(ports[20010], "missing 20010")
end)

test("allocate skips blocks containing busy listening ports", function()
  local cfg = config.resolve({ port_base = 20000, port_block_size = 10, max_worktrees = 10 })
  local idx, base = registry.allocate(cfg, { version = 1, entries = {} }, { [20000] = true })
  assert(idx == 1 and base == 20010, "expected index 1 / base 20010, got " .. tostring(idx) .. " / " .. tostring(base))
end)

test("config.resolve accepts rex_bin and custom opener", function()
  local cfg = config.resolve({ rex_bin = "/custom/rex", opener = { "/bin/true" } })
  assert(cfg.rex_bin == "/custom/rex")
  assert(cfg.opener[1] == "/bin/true")
end)

test("names.slug and db_name sanitize branch names", function()
  assert(names.slug("feat/My Branch!") == "feat-my-branch")
  assert(names.db_name("feat-my-branch") == "wt_feat_my_branch")
  assert(names.slug("feat/foo-bar") == "feat-foo-bar")
  assert(names.slug("///") == "wt")
end)

test("names.env_list and wrap preserve paths with spaces", function()
  local cfg = config.resolve({ env = { URL = "http://localhost:{port_base}/{slug}" } })
  local entry = {
    slug = "feat-foo-bar",
    path = "/tmp/my worktrees/feat-foo-bar",
    branch = "feat/foo-bar",
    port_base = 20000,
    port_count = 10,
    db_name = "wt_feat_foo_bar",
    redis_db = 0,
  }
  local argv = names.wrap(names.env_list(cfg, entry), { "/bin/sh" })
  assert(argv[1] == "env")
  local found_path, found_url = false, false
  for _, item in ipairs(argv) do
    if item == "WORKTREE_PATH=/tmp/my worktrees/feat-foo-bar" then found_path = true end
    if item == "URL=http://localhost:20000/feat-foo-bar" then found_url = true end
  end
  assert(found_path, "missing WORKTREE_PATH with spaces")
  assert(found_url, "missing templated URL")
end)

test("config.defaults.opener uses /usr/bin/open on macOS or xdg-open on Linux", function()
  local opener = config.defaults.opener
  assert(type(opener) == "table" and (opener[1] == "/usr/bin/open" or opener[1] == "xdg-open"))
end)

local hook_entry = {
  repo = "/projects/main repo",
  slug = "feature",
  path = "/worktrees/feature branch",
  branch = "feature/branch",
  port_base = 20000,
  port_count = 10,
  db_name = "wt_feature",
  redis_db = 0,
}

test("config.resolve copies optional repository hook commands without executing them", function()
  rex = { exec = function() error("config resolution ran a command") end }
  local setup = { "/tools/db helper", "", "literal text" }
  local provision = { setup = setup }
  local clean = { teardown = { "/tools/other helper" } }
  local cfg = config.resolve({ database_hooks = { [hook_entry.repo] = provision, ["/other"] = clean } })
  setup[1] = "changed"
  provision.teardown = { "changed" }
  clean.teardown[1] = "changed"

  local hooks = config.database_hooks_for(cfg, hook_entry.repo)
  assert(hooks.setup[1] == "/tools/db helper" and hooks.setup[2] == "" and hooks.setup[3] == "literal text")
  assert(hooks.teardown == nil)
  assert(config.database_hooks_for(cfg, "/other").teardown[1] == "/tools/other helper")
  assert(config.database_hooks_for(cfg, hook_entry.repo .. "/nested") == nil)
  assert(next(config.resolve({}).database_hooks) == nil)
end)

test("config.resolve rejects malformed database hook configuration", function()
  local invalid = {
    false,
    { ["relative"] = { setup = { "helper" } } },
    { [1] = { setup = { "helper" } } },
    { ["/nul\0repo"] = {} },
    { [hook_entry.repo] = "helper" },
    { [hook_entry.repo] = { deploy = { "helper" } } },
    { [hook_entry.repo] = { setup = "helper" } },
    { [hook_entry.repo] = { setup = {} } },
    { [hook_entry.repo] = { setup = { "" } } },
    { [hook_entry.repo] = { setup = { "helper", [3] = "hole" } } },
    { [hook_entry.repo] = { setup = { "helper", extra = "text" } } },
    { [hook_entry.repo] = { setup = { "helper", 42 } } },
    { [hook_entry.repo] = { setup = { "helper", "nul\0byte" } } },
    { [hook_entry.repo] = { teardown = false } },
  }
  for _, option in ipairs(invalid) do
    local ok, err = pcall(config.resolve, { database_hooks = option })
    assert(not ok and tostring(err):find("database_hooks", 1, true))
  end
end)

test("repositories without setup keep custom pane DB_NAME and run no setup hook", function()
  local calls = 0
  rex = { exec = function() calls = calls + 1 end }
  local cfgs = {
    config.resolve({ env = { DB_NAME = "legacy_{slug}" } }),
    config.resolve({
      env = { DB_NAME = "legacy_{slug}" },
      database_hooks = {
        [hook_entry.repo] = { teardown = { "helper" } },
        ["/other"] = { setup = { "helper" } },
      },
    }),
  }
  for _, cfg in ipairs(cfgs) do
    local result = assert(database.setup(cfg, hook_entry, "owner-1"))
    assert(result.status == "unowned" and result.receipt == nil)
    assert(table.concat(names.env_list(cfg, hook_entry), "\n"):find("DB_NAME=legacy_feature\n", 1, true))
  end
  assert(calls == 0)
end)

test("database setup and teardown preserve argv and use the allocation's environment", function()
  local setup = { "/tools/db helper", "", [[$HOME $(literal) "quoted"; *]], "--flag=value" }
  local teardown = { "/tools/db helper", "drop", "" }
  local receipt = [[resource: "exact" $value]]
  local response = '{"status":"created","receipt":"opaque"}'
  local calls = {}
  local cfg = config.resolve({
    git_timeout = 3.5,
    env = { DB_NAME = "override", WORKTREE_DB_OWNER = "user-supplied" },
    database_hooks = { [hook_entry.repo] = { setup = setup, teardown = teardown } },
  })
  rex = {
    exec = function(argv, opts)
      calls[#calls + 1] = { argv = argv, opts = opts }
      return { ok = true, stdout = response }
    end,
    json = { decode = function(stdout)
      assert(stdout == response)
      return { status = "created", receipt = receipt }
    end },
  }
  local owner = "owner for registration 1"
  local result = assert(database.setup(cfg, hook_entry, owner))
  assert(result.status == "created" and result.receipt == receipt)
  assert(database.teardown(cfg, hook_entry, owner, result.receipt))
  assert(#calls == 2)
  for i, expected in ipairs({ setup, teardown }) do
    local call = calls[i]
    assert(#call.argv == #expected)
    for j, arg_value in ipairs(expected) do assert(call.argv[j] == arg_value) end
    assert(call.opts.cwd == hook_entry.repo and call.opts.timeout == 3.5)
    assert(call.opts.env.DB_NAME == hook_entry.db_name)
    assert(call.opts.env.WORKTREE_PATH == hook_entry.path)
    assert(call.opts.env.WORKTREE_REPO == hook_entry.repo)
    assert(call.opts.env.WORKTREE_DB_OWNER == owner)
  end
  assert(calls[1].opts.env.WORKTREE_DB_RECEIPT == false)
  assert(calls[2].opts.env.WORKTREE_DB_RECEIPT == receipt)

  local pane_env = {}
  for _, assignment in ipairs(names.env_list(cfg, hook_entry)) do
    local key, value = assignment:match("^([^=]+)=(.*)$")
    pane_env[key] = value
  end
  assert(pane_env.DB_NAME == calls[1].opts.env.DB_NAME)
  assert(pane_env.WORKTREE_PATH == calls[1].opts.env.WORKTREE_PATH)
end)

test("database setup accepts unowned and rejects malformed receipts and results", function()
  local cfg = config.resolve({ database_hooks = { [hook_entry.repo] = { setup = { "helper" } } } })
  local response
  rex = {
    exec = function() return { ok = true, stdout = "private stdout" } end,
    json = { decode = function(stdout)
      assert(stdout == "private stdout")
      return response
    end },
  }

  response = { status = "unowned" }
  local result = assert(database.setup(cfg, hook_entry, "owner"))
  assert(result.status == "unowned" and result.receipt == nil)
  local malformed = {
    false,
    "private response",
    { { status = "created", receipt = "private receipt" } },
    { status = "changed", receipt = "private receipt" },
    { status = "created" },
    { status = "created", receipt = "" },
    { status = "created", receipt = 123 },
    { status = "created", receipt = "private\0receipt" },
    { status = "unowned", receipt = "private receipt" },
  }
  for _, bad in ipairs(malformed) do
    response = bad
    local value, err = database.setup(cfg, hook_entry, "owner")
    assert(value == nil and err == "database setup hook returned an invalid result")
  end
  rex.json.decode = function() error("private decoder error") end
  local value, err = database.setup(cfg, hook_entry, "owner")
  assert(value == nil and err == "database setup hook returned an invalid result")
end)

test("database hook errors never expose output, arguments or receipts", function()
  local cfg = config.resolve({ database_hooks = { [hook_entry.repo] = {
    setup = { "helper", "private argument" },
    teardown = { "helper", "private argument" },
  } } })
  local failures = {
    { function() return nil, "private launch error" end, "could not run" },
    { function() error("private argument") end, "could not run" },
    { function() return { ok = false, timed_out = true, stdout = "private stdout" } end, "timed out" },
    { function() return { ok = false, stderr = "private stderr" } end, "failed" },
  }
  for _, failure in ipairs(failures) do
    rex = { exec = failure[1] }
    local value, err = database.setup(cfg, hook_entry, "owner")
    assert(value == nil and err == "database setup hook " .. failure[2])
    value, err = database.teardown(cfg, hook_entry, "owner", "private receipt")
    assert(value == nil and err == "database teardown hook " .. failure[2])
  end

  local calls = 0
  rex = { exec = function() calls = calls + 1 end }
  local value, err = database.teardown(cfg, hook_entry, "owner", "")
  assert(value == nil and err == "database teardown requires a valid receipt")
  value, err = database.teardown(config.resolve({}), hook_entry, "owner", "private receipt")
  assert(value == nil and err == "database teardown hook is not configured")
  value, err = database.setup(cfg, hook_entry)
  assert(value == nil and err == "database hooks require a valid registration owner")
  cfg.git_timeout = math.huge
  value, err = database.setup(cfg, hook_entry, "owner")
  assert(value == nil and err == "database hooks require a finite positive git_timeout")
  assert(calls == 0)
end)

print(string.format("\n%d passed, %d failed", pass, fail))
os.exit(fail == 0 and 0 or 1)
