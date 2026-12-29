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

test("env templates keep braces that are not placeholders", function()
  local cfg = config.resolve({ env = { A = "${HOME}/{slug}", B = "{\"k\":{unknown}}", C = "{port_base}" } })
  local list = "\n" .. table.concat(names.env_list(cfg, {
    slug = "s", path = "/p", branch = "b", port_base = 20000, port_count = 10, db_name = "wt_s", redis_db = 0,
  }), "\n") .. "\n"
  assert(list:find("\nA=${HOME}/s\n", 1, true), list)
  assert(list:find('\nB={"k":{unknown}}\n', 1, true), list)
  assert(list:find("\nC=20000\n", 1, true), list)
end)

test("config.defaults.opener uses /usr/bin/open on macOS or xdg-open on Linux", function()
  local opener = config.defaults.opener
  assert(type(opener) == "table" and (opener[1] == "/usr/bin/open" or opener[1] == "xdg-open"))
end)

local git = require("rex_worktree_ops.git")
local actions = require("rex_worktree_ops.actions")
test("detached_git_dir distinguishes normal, submodule and separate-git-dir repos", function()
  local cfg = config.resolve({})
  local previous = rex
  local function stub(git_dir, common, ok)
    rex = { exec = function(argv)
      assert(argv[1] == "git" and argv[2] == "-C" and argv[4] == "rev-parse"
        and argv[5] == "--path-format=absolute" and argv[6] == "--git-dir" and argv[7] == "--git-common-dir", "unexpected argv")
      if ok == false then return { ok = false, code = 128, stderr = "not a repo" } end
      return { ok = true, stdout = git_dir .. "\n" .. common .. "\n" }
    end }
  end
  -- Normal checkout: git dir is the conventional <repo>/.git.
  stub("/repo/.git", "/repo/.git")
  assert(git.detached_git_dir(cfg, "/repo") == false, "normal repo must not be detached")
  -- Submodule: git dir is <super>/.git/modules/<name>, not <repo>/.git.
  stub("/super/.git/modules/vendor/lib", "/super/.git/modules/vendor/lib")
  assert(git.detached_git_dir(cfg, "/super/.git/modules/vendor/lib") == true, "submodule must be detached")
  -- --separate-git-dir: git dir is the separate directory itself.
  stub("/sep.git", "/sep.git")
  assert(git.detached_git_dir(cfg, "/sep.git") == true, "separate-git-dir must be detached")
  -- Linked worktree: git dir differs from the common dir.
  stub("/repo/.git/worktrees/wt", "/repo/.git")
  assert(git.detached_git_dir(cfg, "/repo") == true, "linked worktree must be detached")
  -- A failed rev-parse is not evidence of a detached git dir.
  stub("", "", false)
  assert(git.detached_git_dir(cfg, "/repo") == false, "failed rev-parse must not be detached")
  rex = previous
end)

test("registered checkout requires a linked root, matching repo and branch", function()
  local entry = { path = "/fixture/feature worktree", repo = "/fixture/repo", branch = "feature" }
  local prefix, branch, common = "", "feature", "/fixture/repo/.git"
  local previous = rex
  rex = { exec = function(argv)
    if argv[1] == "test" then
      assert(argv[2] == "-L" and argv[3] == entry.path)
      return { ok = false, code = 1 }
    end
    local result = { ok = true }
    if argv[4] == "worktree" then
      result.stdout = "worktree /fixture/repo\0branch refs/heads/main\0\0"
        .. "worktree /fixture/feature worktree\0branch refs/heads/" .. branch .. "\0\0"
    elseif argv[5] == "--show-prefix" then
      result.stdout = prefix .. "\n" .. argv[3] .. "\n"
    else
      result.stdout = argv[3] == entry.repo and "/fixture/repo/.git" or common
    end
    return result
  end }
  local ok, err = pcall(function()
    assert(git.validate_registered({}, entry))
    prefix = "nested/"
    assert(not git.validate_registered({}, entry))
    prefix, branch = "", "other"
    assert(not git.validate_registered({}, entry))
    branch, common = "feature", "/fixture/other/.git"
    assert(not git.validate_registered({}, entry))
    entry.path = entry.repo
    assert(not git.validate_registered({}, entry))
  end)
  rex = previous
  assert(ok, err)
end)

local function with_open_fixture(test_case)
  local saved_rex = rex
  local saved_registry, saved_git = {}, git.validate_registered
  for key, value in pairs(registry) do saved_registry[key] = value end
  local entry = {
    path = "/fixture/feature", repo = "/fixture/repo", branch = "feature", slug = "feature",
    index = 0, port_base = 20000, port_count = 10, db_name = "wt_feature", redis_db = 0,
    status = "ready", session_id = "old", window_id = "original", blocks = { agent = "old-agent" },
  }
  local fixture = {
    data = { version = 1, entries = { feature = entry, neighbor = { window_id = "unrelated" } } },
    old_windows = {}, new_windows = { { window_id = "adjacent" } }, created = 0, closed = {},
  }
  local function copy(value)
    if type(value) ~= "table" then return value end
    local clone = {}
    for key, child in pairs(value) do clone[key] = copy(child) end
    return clone
  end
  registry.with_lock = function(_, run)
    if fixture.lock then error("registry is busy") end
    fixture.lock = true
    local ok, result = pcall(run)
    fixture.lock = false
    if not ok then error(result, 0) end
    return result
  end
  registry.load = function() return copy(fixture.data) end
  registry.save = function(_, data)
    if fixture.save_exception then error(fixture.save_exception, 0) end
    if fixture.save_error then return nil, fixture.save_error end
    fixture.data = copy(data)
    return true
  end
  registry.pending = function() return copy(fixture.pending) end
  registry.save_pending = function(_, pending)
    fixture.pending = copy(pending)
    return true
  end
  registry.clear_pending = function()
    if fixture.clear_error then return nil, fixture.clear_error end
    fixture.pending = nil
    return true
  end
  git.validate_registered = function()
    if fixture.invalid_checkout then return nil, "wrong repository" end
    return true
  end
  rex = {
    call = function(method, args)
      if method == "session.attach_all" then
        assert(args.event_scope == "session")
        fixture.attached = true
        return {}
      end
      assert(method == "session.list")
      if fixture.list_error then return nil, "inventory unavailable" end
      return { sessions = { { session_id = "old" }, { session_id = "new" } } }
    end,
    layout = { block = function(x) return x end, horizontal = function(...) return { ... } end,
      vertical = function(...) return { ... } end },
    session = {
      view = function(args)
        if args.session_id == "old" then assert(fixture.attached) end
        local windows = args.session_id == "old" and fixture.old_windows or fixture.new_windows
        return { session_id = args.session_id, windows = windows }
      end,
      new_window = function(args)
        assert(args.session_id == "new" and args.focus == false)
        assert(fixture.pending and fixture.pending.label == "wt.feature")
        fixture.created = fixture.created + 1
        if fixture.before_return then fixture.before_return() end
        if fixture.ambiguous then return nil, "request timed out" end
        if fixture.foreign then return { window_id = "adjacent" } end
        fixture.new_windows[2] = { window_id = "replacement" }
        return { window_id = "replacement", block_ids = fixture.bad_blocks and { "one", "one", "three" }
          or { "one", "two", "three" } }
      end,
      close_window = function(args)
        assert(args.session_id == "new")
        fixture.closed[#fixture.closed + 1] = args.window_id
        assert(args.window_id == "replacement")
        fixture.new_windows[2] = nil
      end,
    },
  }
  local cfg = config.resolve()
  fixture.open = function(slug)
    return actions.open(cfg).run({ session_id = "new" }, { slug = slug or "feature" })
  end
  fixture.teardown = function()
    return actions.teardown(cfg).run({ session_id = "new" }, { slug = "feature", yes = true })
  end
  local ok, err = pcall(test_case, fixture)
  for key, value in pairs(saved_registry) do registry[key] = value end
  git.validate_registered, rex = saved_git, saved_rex
  assert(ok, err)
end

local function fails_with(fn, message)
  local ok, err = pcall(fn)
  assert(not ok and tostring(err):find(message, 1, true), tostring(err))
end

test("reopen uses exact live identity across sessions, even with closed panes", function()
  with_open_fixture(function(fixture)
    fixture.old_windows = { { window_id = "original", blocks = {} } }
    local result = fixture.open()
    assert(result.status == "already_open" and result.session_id == "old" and result.window_id == "original")
    assert(fixture.attached and fixture.created == 0)
  end)
end)

test("invalid registration and uncertain inventories stop before opening", function()
  with_open_fixture(function(fixture)
    fails_with(function() fixture.open("Feature") end, "no registered worktree")
    fixture.invalid_checkout = true
    fails_with(fixture.open, "wrong repository")
    fixture.invalid_checkout = false
    fixture.data.entries.feature.window_id = nil
    fails_with(fixture.open, "incomplete registration")
    fixture.data.entries.feature.window_id = "original"
    fixture.list_error = true
    fails_with(fixture.open, "retryable")
    fixture.list_error = false
    fixture.old_windows = { { window_id = "original" }, {} }
    fails_with(fixture.open, "malformed session.view response")
    assert(fixture.created == 0 and not fixture.pending)
  end)
end)

test("a concurrent reopen or teardown stops before performing side effects", function()
  with_open_fixture(function(fixture)
    fixture.before_return = function()
      fails_with(fixture.open, "registry is busy")
      fails_with(fixture.teardown, "registry is busy")
    end
    local result = fixture.open()
    assert(result.status == "opened" and result.blocks.dev == "two" and result.session_id == "new")
    assert(fixture.data.entries.feature.port_base == 20000 and fixture.data.entries.neighbor.window_id == "unrelated")
    assert(fixture.open().status == "already_open" and fixture.created == 1 and not fixture.pending)
  end)
end)

test("an incomplete window or publication failure closes only the attributable window", function()
  with_open_fixture(function(fixture)
    fixture.bad_blocks = true
    fails_with(fixture.open, "replacement closed")
    assert(fixture.data.entries.feature.window_id == "original" and not fixture.pending)
    fixture.bad_blocks = false
    fixture.save_error = "injected registry write failure"
    fails_with(fixture.open, "injected registry write failure")
    assert(fixture.data.entries.feature.window_id == "original" and not fixture.pending)
    assert(#fixture.closed == 2 and fixture.new_windows[1].window_id == "adjacent")
    fixture.save_error = nil
    assert(fixture.open().status == "opened")
  end)
end)

test("an ambiguous creation blocks blind reopen and teardown retries", function()
  for _, fault in ipairs({ "ambiguous", "foreign" }) do
    with_open_fixture(function(fixture)
      fixture[fault] = true
      fails_with(fixture.open, "needs inspection")
      assert(fixture.pending and fixture.pending.session_id == "new" and not fixture.pending.window_id)
      fails_with(fixture.open, "unresolved outcome")
      fails_with(fixture.teardown, "teardown is blocked")
      assert(fixture.created == 1 and #fixture.closed == 0)
    end)
  end
end)

test("reopen compensates an exception and recovers a published pending record", function()
  with_open_fixture(function(fixture)
    fixture.save_exception = "publication raised an error"
    fails_with(fixture.open, "replacement closed")
    assert(#fixture.closed == 1 and fixture.data.entries.feature.window_id == "original")
    fixture.save_exception = nil
    fixture.clear_error = "pending file could not be removed"
    fails_with(fixture.open, fixture.clear_error)
    assert(fixture.pending.window_id == fixture.data.entries.feature.window_id)
    fixture.clear_error = nil
    assert(fixture.open().status == "already_open" and fixture.created == 2 and not fixture.pending)
  end)
end)

test("registry publication checks writes, closes, and rename", function()
  local open, rename, remove, saved_rex = io.open, os.rename, os.remove, rex
  local ok, err = pcall(function()
    rex = { json = { encode = function() return "{}" end, decode = function() return {} end } }
    for _, fault in ipairs({ "write", "close", "rename" }) do
      local renamed, removed_tmp, closed = false, false, false
      io.open = function(path)
        assert(path == "/fixture/registry.json.tmp")
        return {
          write = function()
            if fault == "write" then return nil, "short write" end
            return true
          end,
          close = function()
            closed = true
            if fault == "close" then return nil, "close failed" end
            return true
          end,
        }
      end
      os.rename = function()
        renamed = true
        assert(fault == "rename")
        return nil, "rename failed"
      end
      os.remove = function(path)
        assert(path == "/fixture/registry.json.tmp")
        removed_tmp = true
        return true
      end
      local saved = registry.save({ registry_path = "/fixture/registry.json" }, {})
      assert(not saved and closed and removed_tmp and renamed == (fault == "rename"))
    end
  end)
  io.open, os.rename, os.remove, rex = open, rename, remove, saved_rex
  assert(ok, err)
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



local function copy_tree(value)
  if type(value) ~= "table" then return value end
  local copy = {}
  for k, v in pairs(value) do copy[k] = copy_tree(v) end
  return copy
end

local function expect_error(pattern, run)
  local ok, err = pcall(run)
  assert(not ok and tostring(err):find(pattern, 1, true), tostring(err))
  return err
end

-- Fake effects around the real actions, Git argv wrappers and registry writes.
-- Reads produce new snapshots, just as decoding the on-disk JSON would.
local function lifecycle(run)
  local original_rex, original_open, original_rename = rex, io.open, os.rename
  local repo = "/canonical repo"
  local path = repo .. "-worktrees/topic"
  local cfg = config.resolve({
    data_dir = "/registry", repos = { "/linked repo" }, rex_bin = "/rex",
    env = { DB_NAME = "override" },
    database_hooks = { [repo] = { setup = { "/setup", "" }, teardown = { "/teardown", "" } } },
  })
  local admin = repo .. "/.git/worktrees/topic"
  local marker = admin .. "/rex-worktree-ops-registration"
  local f = {
    cfg = cfg, repo = repo, path = path, marker = marker, events = {}, files = {},
    json = {}, code = 0, receipt = "fixture receipt", db_owner = nil,
  }
  local function success(stdout) return { ok = true, code = 0, stdout = stdout or "", stderr = "" } end
  local function event(name) f.events[#f.events + 1] = name end
  local function encode(value)
    f.code = f.code + 1
    local key = tostring(f.code)
    f.json[key] = copy_tree(value)
    return key
  end
  local function decode(key)
    return copy_tree(f.json[key:match("^%s*(.-)%s*$")])
  end
  function f.data() return assert(registry.load(cfg)) end
  function f.entry() return f.data().entries.topic end
  function f.save(data) assert(registry.save(cfg, data)) end
  function f.edit(edit)
    local data = f.data()
    edit(data.entries, data.entries.topic)
    f.save(data)
  end
  function f.create()
    return actions.new(cfg).run({ session_id = "session" }, { branch = "topic", base = "main" })
  end
  function f.remove(args)
    args = args or { yes = true }
    args.slug = "topic"
    return actions.teardown(cfg).run({}, args)
  end
  function f.neighbor()
    f.edit(function(entries)
      entries.adjacent = { slug = "adjacent", index = 1, port_base = 20010, db_name = "wt_adjacent" }
    end)
  end
  function f.restore_claim()
    f.edit(function(_, entry) entry.operation_token = nil end)
  end
  function f.disappear()
    f.files[path], f.files[path .. "/.git"], f.files[marker] = nil, nil, nil
    f.listed = false
  end

  io.open = function(name, mode)
    if name == "/dev/urandom" then return original_open(name, mode) end
    if name == f.unreadable then return nil, "open " .. name .. ": permission denied", 1 end
    if mode == "wb" then
      local saved
      return {
        write = function(_, value)
          if name == cfg.registry_path .. ".tmp" then
            local next_data = decode(value)
            local phase = next_data and next_data.entries.topic and next_data.entries.topic.phase
            if f.fail_write and f.fail_write(phase) then return nil, "injected write error" end
          end
          saved = value
          return true
        end,
        close = function()
          if name == cfg.registry_path .. ".tmp" then
            local next_data = saved and decode(saved)
            local phase = next_data and next_data.entries.topic and next_data.entries.topic.phase
            if f.fail_close and f.fail_close(phase) then return nil, "injected close error" end
          end
          f.files[name] = saved
          return true
        end,
      }
    end
    if f.files[name] == nil then return nil, "open " .. name .. ": no such file or directory", 1 end
    return {
      read = function() return f.files[name] end,
      close = function() return true end,
    }
  end
  os.rename = function(old, new)
    if f.files[old] == nil then return nil, "rename " .. old .. " " .. new .. ": no such file or directory" end
    if old ~= new then f.files[new], f.files[old] = f.files[old], nil end
    return true
  end
  rex = {
    json = { encode = encode, decode = decode },
    ui = { pick = function(spec)
      assert(f.pick, "unexpected confirmation")
      return f.pick(spec)
    end },
    layout = {
      block = function(spec) return spec end,
      horizontal = function(_, left, right) return { left, right } end,
      vertical = function(_, top, bottom) return { top, bottom } end,
    },
    session = {
      new_window = function(spec)
        event("panes")
        local entry = f.entry()
        assert(entry.operation_token and entry.phase == "panes_pending")
        if entry.database_status == "created" then
          assert(entry.database_receipt == f.receipt)
          local pane_args = spec.layout[1].options.command
          assert(table.concat(pane_args, " "):find("DB_NAME=" .. entry.db_name, 1, true))
        end
        if f.pane_call then return f.pane_call() end
        return { window_id = "window", block_ids = { "agent", "dev", "tests" } }
      end,
      close_window = function(spec)
        event("close window")
        assert(spec.window_id == "window" and not f.entry())
        return true
      end,
    },
    exec = function(argv, opts)
      if argv[1] == "mkdir" or argv[1] == "rmdir" or argv[1] == "ss" then return success() end
      if argv[1] == "pwd" then
                return success(opts.cwd .. "\n")
      end
      if argv[1] == "/setup" then
        event("setup")
        local entry = f.entry()
        assert(entry.operation_token and entry.phase == "setup_pending")
        assert(f.files[marker] == entry.registration_id .. "\n")
        assert(opts.env.WORKTREE_DB_OWNER == entry.registration_id)
        assert(opts.env.WORKTREE_REPO == repo and opts.env.DB_NAME == entry.db_name)
        assert(opts.env.WORKTREE_PATH == path and argv[2] == "")
        if f.setup_call then return f.setup_call(opts) end
        f.db_owner = entry.registration_id
        return success(encode({ status = "created", receipt = f.receipt }))
      end
      if argv[1] == "/teardown" then
        event("teardown")
        local entry = f.entry()
        assert(entry.operation_token and entry.phase == "git_removed" and not f.files[path])
        assert(opts.env.WORKTREE_DB_RECEIPT == f.receipt and opts.env.WORKTREE_DB_OWNER == entry.registration_id)
        assert(opts.env.WORKTREE_REPO == repo and opts.env.DB_NAME == entry.db_name)
        assert(opts.env.WORKTREE_PATH == path and argv[2] == "")
        if f.down_call then return f.down_call(opts) end
        -- Owner mismatch must leave the replacement intact. Verified absence
        -- of the original target is success for a replay after an interruption.
        if f.db_owner and f.db_owner ~= opts.env.WORKTREE_DB_OWNER then
          return { ok = false, code = 1, stderr = "fixture receipt should stay private" }
        end
        f.db_owner = nil
        return success()
      end
      if argv[1] == "/rex" then
        if argv[3] == "ls" then
          event("list forwards")
          local entry = f.entry()
          assert(entry.operation_token and entry.phase == "database_finished")
          if f.forward_list_call then return f.forward_list_call() end
          return success(encode({ forwards = {
            { block_id = "mine", connect = "localhost:20000" },
            { block_id = "neighbor", connect = "localhost:20010" },
          } }))
        end
        event("close forwards")
        assert(argv[3] == "close" and argv[6] == "mine" and argv[7] == nil and not f.entry())
        return success()
      end
      assert(argv[1] == "git" and argv[2] == "-C")
      local dir, cmd, sub = argv[3], argv[4], argv[5]
      if cmd == "rev-parse" and sub == "--path-format=absolute" then
        local common = (f.repo_changed and dir ~= "/linked repo") and "/different" or repo
        if argv[6] == "--git-dir" then
          if argv[8] == "--show-toplevel" then
            assert(dir == path)
            return success(admin .. "\n" .. common .. "/.git\n" .. path .. "\n")
          end
          -- detached_git_dir: a normal repo keeps its git dir at <repo>/.git.
          assert(dir == repo)
          return success(common .. "/.git\n" .. common .. "/.git\n")
        end
        assert(dir == repo or dir == path or dir == "/linked repo")
        return success(common .. "/.git\n")
      end
      if cmd == "rev-parse" then return { ok = false, code = 1 } end
      if cmd == "status" then
        if f.on_status then f.on_status() end
        return success(f.dirty and "?? unexpected" or "")
      end
      if cmd == "rev-list" then return success(f.unpushed and "1" or "0") end
      if cmd == "show-ref" then return { ok = false, code = 1 } end
      if cmd == "ls-files" and sub == "-v" then return success(f.hidden or "") end
      if cmd == "ls-files" then return success(f.ignored and "keep.me\n" or "") end
      assert(cmd == "worktree", cmd)
      if sub == "add" then
        event("git add")
        assert(f.entry().phase == "git_add")
        if f.add_call then return f.add_call() end
        f.files[path], f.files[path .. "/.git"], f.listed = "directory", "gitfile", true
        return success()
      end
      if sub == "remove" then
        event("git remove")
        assert(f.entry().operation_token and argv[6] == path and #argv == 6)
        if f.remove_call then return f.remove_call() end
        f.disappear()
        return success()
      end
      assert(sub == "list" and argv[7] == "-z")
      return success("worktree " .. repo .. "\0\0" .. (f.listed and ("worktree " .. path .. "\0\0") or ""))
    end,
  }
  local ok, err = xpcall(function() run(f) end, debug.traceback)
  rex, io.open, os.rename = original_rex, original_open, original_rename
  if not ok then error(err, 0) end
end

test("owned lifecycle persists setup before panes and Git removal before database cleanup", function()
  lifecycle(function(f)
    f.neighbor()
    local result = f.create()
    local saved = f.entry()
    assert(saved.repo == f.repo and saved.path == f.path and saved.db_name == result.db_name)
    assert(result.database_disposition == "owned" and not saved.operation_token)
    assert(table.concat(f.events, ",") == "git add,setup,panes")
    f.pick = function(spec)
      assert(spec.items[2].title:find("drop owned database wt_topic", 1, true))
      return "yes"
    end
    local removed = f.remove({})
    assert(removed.database_disposition == "dropped" and removed.closed and removed.forwards_closed[1] == "mine")
    assert(removed.freed.port_base == 20000 and removed.freed.db_name == saved.db_name)
    assert(not f.db_owner and not f.entry() and f.data().entries.adjacent.port_base == 20010)
    assert(table.concat(f.events, ",") ==
      "git add,setup,panes,git remove,teardown,list forwards,close forwards,close window")
  end)
end)

test("unowned, legacy and setup-only databases are retained", function()
  for _, kind in ipairs({ "unowned", "legacy", "setup only", "default" }) do
    lifecycle(function(f)
      local hooks = f.cfg.database_hooks[f.repo]
      if kind == "legacy" or kind == "default" then hooks.setup = nil end
      if kind == "default" then f.cfg.database_hooks = {} end
      if kind == "setup only" then hooks.teardown = nil end
      if kind == "unowned" then
        f.setup_call = function()
          return { ok = true, stdout = rex.json.encode({ status = "unowned" }) }
        end
      end
      f.create()
      if kind == "legacy" then
        f.edit(function(_, entry) entry.phase, entry.registration_id = nil, nil end)
      end
      f.db_owner = f.db_owner or "pre-existing"
      local owner = f.db_owner
      f.pick = function(spec)
        assert(spec.items[2].title:find("release database allocation wt_topic", 1, true))
        return "yes"
      end
      assert(f.remove({}).database_disposition == "retained")
      assert(f.db_owner == owner and not f.entry())
    end)
  end
end)

test("teardown safeguards run before confirmation and after claiming", function()
  for _, case in ipairs({ { "dirty", "changed or untracked" }, { "unpushed", "unpushed work" },
    { "ignored", "gitignored path" } }) do
    lifecycle(function(f)
      f.create()
      f[case[1]] = true
      expect_error(case[2], function() f.remove({}) end)
      f[case[1]] = false
      f.pick = function()
        f[case[1]] = true
        return "yes"
      end
      expect_error(case[2], function() f.remove({}) end)
      assert(f.entry() and not f.entry().operation_token and f.db_owner)
      assert(#f.events == 3)
    end)
  end
  lifecycle(function(f)
    f.create()
    f.pick = function() return "no" end
    assert(f.remove({}).cancelled and #f.events == 3)
    f.ignored = true
    local result = f.remove({ yes = true, discard_ignored = true })
    assert(result.discarded_ignored == 1 and result.database_disposition == "dropped")
  end)
  lifecycle(function(f)
    f.create()
    local checks = 0
    f.on_status = function()
      checks = checks + 1
      f.dirty = checks == 2
    end
    expect_error("recheck", f.remove)
    assert(checks == 2 and #f.events == 3)
  end)
end)

test("configuration drift and replaced Git or registry identities fail before removal", function()
  for _, change in ipairs({ "argv", "marker", "repo", "registration", "missing path" }) do
    lifecycle(function(f)
      f.create()
      f.pick = function()
        if change == "argv" then f.cfg.database_hooks[f.repo].teardown[2] = "changed" end
        if change == "marker" then f.files[f.marker] = "different registration\n" end
        if change == "repo" then f.repo_changed = true end
        if change == "missing path" then f.disappear(); f.repo_changed = true end
        if change == "registration" then
          f.edit(function(_, entry) entry.registration_id = "newly registered" end)
        end
        return "yes"
      end
      expect_error(change == "registration" and "registration changed" or "recheck", function() f.remove({}) end)
      assert(f.db_owner and #f.events == 3 and not f.entry().operation_token)
    end)
  end
end)

test("overlapping create and teardown cannot mutate a claimed registration", function()
  lifecycle(function(f)
    f.pane_call = function()
      expect_error("operation holds", f.remove)
      return { window_id = "window", block_ids = { "agent", "dev", "tests" } }
    end
    f.create()
    f.remove_call = function()
      expect_error("operation holds", f.remove)
      f.disappear()
      return { ok = true }
    end
    assert(f.remove().database_disposition == "dropped")
  end)
end)

test("Git refusals and uncertain Git outcomes prevent database teardown", function()
  for _, operation in ipairs({ "add", "remove" }) do
    for _, interrupted in ipairs({ false, true }) do
      lifecycle(function(f)
        if operation == "remove" then f.create() end
        f[operation .. "_call"] = function()
          return { ok = false, code = 128, timed_out = interrupted, stderr = "git refused" }
        end
        expect_error("phase git_" .. operation, operation == "add" and f.create or f.remove)
        local saved = f.entry()
        if operation == "add" then
          assert(#f.events == 1 and not f.db_owner)
          assert((saved ~= nil) == interrupted)
        else
          assert(saved.phase == "ready" and f.db_owner and #f.events == 4)
        end
        if saved then assert((saved.operation_token ~= nil) == interrupted) end
      end)
    end
  end
end)

test("default Git-add refusal at an unrelated occupied path releases the allocation", function()
  lifecycle(function(f)
    f.cfg.database_hooks = {}
    f.files[f.path] = "unrelated directory"
    f.add_call = function()
      return { ok = false, code = 128, stderr = "path already exists" }
    end
    expect_error("path already exists", f.create)
    assert(not f.entry() and f.files[f.path] == "unrelated directory")
    assert(table.concat(f.events, ",") == "git add")
  end)
end)

test("default pane refusal rolls back Git or preserves a recoverable registration", function()
  for _, rollback in ipairs({ "success", "refused", "uncertain" }) do
    lifecycle(function(f)
      f.cfg.database_hooks = {}
      f.neighbor()
      f.pane_call = function() return nil, "fixture pane refusal" end
      if rollback ~= "success" then
        f.remove_call = function()
          return { ok = false, code = 128, timed_out = rollback == "uncertain", stderr = "git refused" }
        end
      end
      local message = rollback == "success" and "fixture pane refusal"
        or rollback == "refused" and "Run worktree_teardown" or "docs/RELEASING.md"
      expect_error(message, f.create)
      assert(table.concat(f.events, ",") == "git add,panes,git remove")
      assert(f.data().entries.adjacent)
      if rollback == "success" then
        assert(not f.entry() and not f.files[f.path])
      else
        local entry = assert(f.entry())
        assert(f.files[f.path] and (entry.operation_token ~= nil) == (rollback == "uncertain"))
      end
    end)
  end
end)

test("backend owner mismatch and timeout retain the original receipt and allocation", function()
  for _, interrupted in ipairs({ false, true }) do
    lifecycle(function(f)
      f.neighbor()
      local new = f.create()
      local owner = f.db_owner
      if interrupted then
        f.down_call = function() return { ok = false, code = 124, timed_out = true } end
      else
        f.db_owner = "replacement owner"
      end
      local err = expect_error("phase database_teardown", f.remove)
      assert(not err:find(f.receipt, 1, true))
      local saved = f.entry()
      assert(saved and saved.phase == "git_removed" and saved.database_receipt == f.receipt)
      assert(saved.port_base == new.port_base and saved.registration_id == owner)
      assert((saved.operation_token ~= nil) == interrupted)
      if interrupted then
        expect_error("operation holds", f.remove)
        f.restore_claim()
      else
        assert(f.db_owner == "replacement owner")
      end
      f.down_call, f.db_owner = nil, owner
      f.files[f.path] = "replacement"
      expect_error("saved worktree path exists", f.remove)
      f.files[f.path], f.listed = nil, true
      expect_error("Git still records a worktree", f.remove)
      f.listed = false
      assert(f.remove().database_disposition == "dropped")
      assert(f.data().entries.adjacent and not f.entry())
    end)
  end
end)

test("setup interruption and pane failure preserve their respective ownership evidence", function()
  lifecycle(function(f)
    f.setup_call = function()
      f.db_owner = f.entry().registration_id
      return { ok = false, timed_out = true }
    end
    expect_error("phase setup", f.create)
    local entry = f.entry()
    assert(entry.phase == "setup_pending" and entry.operation_token and not entry.database_receipt)
    assert(f.db_owner == entry.registration_id and #f.events == 2)
    f.restore_claim()
    expect_error("recover manually", f.remove)
    assert(f.db_owner and #f.events == 2)
  end)
  lifecycle(function(f)
    f.pane_call = function() return nil, "fixture pane failure" end
    expect_error("phase panes", f.create)
    assert(f.entry().database_receipt == f.receipt and not f.entry().operation_token)
    assert(f.remove().database_disposition == "dropped")
  end)
end)

test("a saved database drop resumes final cleanup after the hook is removed", function()
  lifecycle(function(f)
    f.neighbor()
    f.create()
    f.forward_list_call = function() error("fixture interruption after saved drop", 0) end
    expect_error("fixture interruption after saved drop", f.remove)
    assert(f.entry().phase == "database_finished" and f.entry().operation_token and not f.db_owner)
    f.restore_claim()
    f.forward_list_call, f.cfg.database_hooks = nil, {}
    local result = f.remove()
    assert(result.database_disposition == "dropped" and result.closed and result.freed.db_name == "wt_topic")
    assert(f.data().entries.adjacent and not f.entry())
    assert(table.concat(f.events, ",") ==
      "git add,setup,panes,git remove,teardown,list forwards,list forwards,close forwards,close window")
  end)
end)

test("stale cleanup preserves an owned receipt when panes failed and the worktree disappears", function()
  lifecycle(function(f)
    f.pane_call = function() return nil, "fixture pane failure" end
    expect_error("phase panes", f.create)
    f.disappear()
    local data = f.data()
    local expired = data.entries.topic.created_at + 601
    data.entries.legacy = { slug = "legacy", path = "/missing legacy", status = "creating", created_at = 0 }
    local reaped = registry.reap_stale(data, expired, 600)
    assert(#reaped == 1 and reaped[1] == "legacy")
    assert(data.entries.topic.database_receipt == f.receipt)
  end)
end)

test("a failed save preserves the last complete snapshot and blocks the next side effect", function()
  lifecycle(function(f)
    f.neighbor()
    for _, which in ipairs({ "fail_write", "fail_close" }) do
      local previous = f.files[f.cfg.registry_path]
      f[which] = function() return true end
      expect_error(which == "fail_write" and "write error" or "close error", f.create)
      assert(f.files[f.cfg.registry_path] == previous and #f.events == 0)
      f[which] = nil
    end
  end)
  for _, phase in ipairs({ "setup_pending", "panes_pending", "git_removed", "database_finished" }) do
    lifecycle(function(f)
      local removing = phase == "git_removed" or phase == "database_finished"
      if removing then f.create() end
      f.fail_write = function(next_phase) return next_phase == phase end
      expect_error("write error", removing and f.remove or f.create)
      assert(f.entry().operation_token and f.entry().phase ~= phase)
      if phase == "setup_pending" then assert(#f.events == 1) end
      if phase == "panes_pending" then assert(#f.events == 2 and f.db_owner) end
      if phase == "git_removed" then assert(#f.events == 4 and f.db_owner) end
      if phase == "database_finished" then
        assert(#f.events == 5 and not f.db_owner)
        f.fail_write = nil
        f.restore_claim()
        assert(f.remove().database_disposition == "dropped")
      end
    end)
  end
end)

test("registry rejects existing unreadable, empty or malformed data", function()
  lifecycle(function(f)
    local path = f.cfg.registry_path
    assert(f.data().version == 1)
    for _, value in ipairs({ "", "not JSON", rex.json.encode({ version = 1, entries = false }) }) do
      f.files[path] = value
      local loaded, err = registry.load(f.cfg)
      assert(not loaded and err:find("registry unreadable", 1, true))
    end
    f.unreadable = path
    assert(registry.load(f.cfg) == nil)
  end)
end)

test("stale operation tokens cannot mutate a replacement or a newer claim", function()
  lifecycle(function(f)
    f.neighbor()
    f.create()
    local old = assert(registry.claim(f.cfg, f.entry(), nil, "operation 1"))
    for _, replace_registration in ipairs({ false, true }) do
      f.edit(function(_, entry)
        entry.operation_token = "operation 2"
        if replace_registration then entry.registration_id = "replacement" end
      end)
      local updated, err = registry.update(f.cfg, old, function() error("stale update ran") end)
      assert(not updated and err == "registration or operation changed")
      assert(f.entry().operation_token == "operation 2" and f.data().entries.adjacent)
    end
  end)
end)

test("session.view with nil windows (empty session in Rex 1.0.1) reopens cleanly", function()
  with_open_fixture(function(fixture)
    fixture.old_windows = nil
    fixture.new_windows = nil
    local saved_new_window = rex.session.new_window
    rex.session.new_window = function(args)
      fixture.new_windows = {}
      return saved_new_window(args)
    end
    local result = fixture.open()
    assert(result.status == "opened" and result.session_id == "new" and result.window_id == "replacement")
  end)
end)

test("empty registry behavior across open, ports, preview, and teardown", function()
  lifecycle(function(f)
    fails_with(function()
      actions.open(f.cfg).run({ session_id = "s1" }, { slug = "missing" })
    end, "no registered worktree 'missing'")

    local headless_ports = actions.ports(f.cfg).run({ session_id = "s1" }, { interactive = false })
    assert(#headless_ports.worktrees == 0 and headless_ports.ui_error == nil)

    fails_with(function()
      actions.ports(f.cfg).run({ session_id = "s1" }, {})
    end, "no registered worktrees")

    fails_with(function()
      actions.ports(f.cfg).run({ session_id = "s1" }, { slug = "missing" })
    end, "no registered worktree 'missing'")

    fails_with(function()
      actions.preview(f.cfg).run({ session_id = "s1" }, {})
    end, "no registered worktrees")

    fails_with(function()
      actions.teardown(f.cfg).run({ session_id = "s1" }, {})
    end, "no registered worktrees")
  end)
end)

test("worktree_preview reuses resolved rex_bin and tolerates invalid forward ls JSON", function()
  lifecycle(function(f)
    f.create()
    local saved_exec = rex.exec
    local forward_calls = 0
    rex.block = { call = function(_, method, args)
      assert(method == "ports" and args.block_id == "dev")
      return { status = "ok", ports = { { port = 20000 }, { port = 20000 } } }
    end }
    rex.exec = setmetatable({
      start = function(argv, opts)
        assert(opts and opts.detach == true)
        if argv[2] == "forward" and argv[3] == "open" then
          assert(argv[1] == "/custom/rex")
          return { wait = function() return nil, "timeout" end }
        end
        return nil, "unexpected start"
      end,
    }, {
      __call = function(_, argv)
        if argv[1] == "test" then return { ok = false, code = 1 } end
        if argv[2] == "forward" and argv[3] == "ls" then
          forward_calls = forward_calls + 1
          assert(argv[1] == "/custom/rex", "expected cfg.rex_bin, got " .. tostring(argv[1]))
          if forward_calls == 1 then return { ok = true, stdout = "not-json" } end
          return {
            ok = true,
            stdout = rex.json.encode({
              forwards = { { block_id = "dev-new", connect = "127.0.0.1:20000", listen = "127.0.0.1:41234", state = "open" } },
            }),
          }
        end
        return saved_exec(argv)
      end,
    })
    local cfg = config.resolve({ data_dir = f.cfg.data_dir, rex_bin = "/custom/rex" })
    local res = actions.preview(cfg).run({ session_id = "s1" }, { slug = f.entry().slug, open = false })
    rex.exec = saved_exec
    assert(res.url == "http://127.0.0.1:41234")
  end)
end)

test("config.resolve accepts stale_creating_seconds and rejects malformed pane commands", function()
  assert(config.resolve({}).stale_creating_seconds == 600)
  assert(config.resolve({ stale_creating_seconds = 60 }).stale_creating_seconds == 60)
  expect_error("stale_creating_seconds", function() config.resolve({ stale_creating_seconds = "60" }) end)
  local argv = { "sh", "-c", "exec npm run dev" }
  local cfg = config.resolve({ commands = { dev = argv } })
  assert(cfg.commands.dev ~= argv and cfg.commands.dev[3] == "exec npm run dev" and cfg.commands.agent == nil)
  expect_error("commands dev", function() config.resolve({ commands = { dev = "npm run dev" } }) end)
  expect_error("commands tests", function() config.resolve({ commands = { tests = { "" } } }) end)
  expect_error("only agent, dev and tests", function() config.resolve({ commands = { server = { "x" } } }) end)
  expect_error("commands must be a table", function() config.resolve({ commands = "npm run dev" }) end)
  assert(config.resolve({ commands = { dev = false } }).commands.dev == nil)
  expect_error("stale_creating_seconds", function() config.resolve({ stale_creating_seconds = 0 / 0 }) end)
end)

test("dirty check lists untracked files regardless of status.showUntrackedFiles", function()
  local original = rex
  local seen
  rex = { exec = function(argv)
    seen = argv
    return { ok = true, code = 0, stdout = "?? notes.txt\n", stderr = "" }
  end }
  local ok, dirty, why = pcall(git.dirty, {}, "/wt")
  rex = original
  assert(ok, tostring(dirty))
  assert(table.concat(seen, " ") == "git -C /wt status --porcelain --untracked-files=normal")
  assert(dirty == true and why:find("1 changed or untracked", 1, true))
end)

test("allocate skips recorded blocks after the port configuration changes", function()
  local data = { version = 1, entries = {
    b = { slug = "b", index = 1, port_base = 20010, port_count = 10 },
    legacy = { slug = "legacy", port_base = 20040 },
  } }
  -- Wider blocks: index 0 (20000-20019) now overlaps b; index 2 overlaps legacy.
  local wide = config.resolve({ port_base = 20000, port_block_size = 20, max_worktrees = 10 })
  local idx, base = registry.allocate(wide, data, {})
  assert(idx == 3 and base == 20060, tostring(idx) .. " / " .. tostring(base))
  -- Shifted base: index 0 (20005-20014) overlaps b; index 2 is the first clear block.
  local shifted = config.resolve({ port_base = 20005, port_block_size = 10, max_worktrees = 10 })
  idx, base = registry.allocate(shifted, data, {})
  assert(idx == 2 and base == 20025, tostring(idx) .. " / " .. tostring(base))
  -- Unchanged configuration still fills the lowest free index.
  local same = config.resolve({ port_base = 20000, port_block_size = 10, max_worktrees = 10 })
  idx, base = registry.allocate(same, data, {})
  assert(idx == 0 and base == 20000)
end)

test("a relative worktree_root is saved as an absolute path under the repo", function()
  lifecycle(function(f)
    f.cfg.database_hooks = {}
    f.cfg.worktree_root = "wts"
    local expected = f.repo .. "/wts/topic"
    local saved_exec, added, removed = rex.exec, nil, nil
    rex.exec = function(argv, opts)
      if argv[1] == "git" and argv[4] == "worktree" and argv[5] == "add" then
        added = argv[8]
        f.files[expected], f.files[expected .. "/.git"] = "directory", "gitfile"
        return { ok = true, code = 0, stdout = "", stderr = "" }
      end
      if argv[1] == "git" and argv[4] == "worktree" and argv[5] == "remove" then
        removed = argv[6]
        f.files[expected], f.files[expected .. "/.git"] = nil, nil
        return { ok = true, code = 0, stdout = "", stderr = "" }
      end
      -- The fixture's read-only git stubs are keyed to its default path.
      if argv[1] == "git" and argv[3] == expected then
        argv = { unpack(argv) }
        argv[3] = f.path
      end
      return saved_exec(argv, opts)
    end
    local result = f.create()
    assert(added == expected and f.entry().path == expected and result.path == expected, tostring(added))
    assert(f.remove().freed.port_base == 20000 and removed == expected and not f.entry())
  end)
end)

test("teardown refuses a registration whose saved path is relative", function()
  lifecycle(function(f)
    f.cfg.database_hooks = {}
    f.create()
    f.edit(function(_, entry) entry.path = "wts/topic" end)
    f.events = {}
    local err = expect_error("saved path that is not absolute", f.remove)
    assert(err:find(f.repo .. "/wts/topic", 1, true), err)
    assert(f.entry().path == "wts/topic" and #f.events == 0)
  end)
end)

test("invalid pull request numbers and option-like refs stop before any reservation", function()
  lifecycle(function(f)
    f.cfg.database_hooks = {}
    local function create(args)
      return function() return actions.new(f.cfg).run({ session_id = "session" }, args) end
    end
    for _, pr in ipairs({ -1, 0, 1.5, 1e30, "0x1F", "#12", "" }) do
      expect_error("positive pull request number", create({ pr = pr, base = "main" }))
    end
    expect_error("refusing base '--lock'", create({ branch = "topic", base = "--lock" }))
    expect_error("refusing branch '--detach'", create({ branch = "--detach", base = "main" }))
    assert(not next(f.data().entries) and #f.events == 0)
  end)
end)

test("registry.save refuses a snapshot that would not read back unchanged", function()
  local open, rename = io.open, os.rename
  local opened = false
  local ok, err = pcall(function()
    -- Rex 1.0.1 writes U+FFFD for each byte that is not UTF-8.
    rex = { json = {
      encode = function(value) return value end,
      decode = function(value)
        return { version = 1, entries = { topic = { slug = "topic", repo = (value.entries.topic.repo:gsub("\233", "\239\191\189")) } } }
      end,
    } }
    io.open = function() opened = true return nil, "unexpected write" end
    local cfg = { registry_path = "/fixture/registry.json" }
    local saved, why = registry.save(cfg, { version = 1, entries = { topic = { slug = "topic", repo = "/src/caf\233" } } })
    assert(not saved and why:find("not valid UTF-8", 1, true) and not opened)
  end)
  io.open, os.rename = open, rename
  assert(ok, err)
end)

test("a hook helper that cannot be found is a definite, retryable failure", function()
  local cfg = config.resolve({ database_hooks = { [hook_entry.repo] = {
    setup = { "/missing/helper" }, teardown = { "/missing/helper" },
  } } })
  local found = { ok = false, code = 127, stdout = "", stderr = "" }
  rex = { exec = function(argv, opts)
    if argv[1] == "sh" then
      assert(argv[2] == "-c" and argv[5] == "/missing/helper" and opts.cwd == hook_entry.repo)
      return found
    end
    return nil, "fork/exec /missing/helper: no such file or directory"
  end }
  assert(database.unavailable(cfg, hook_entry.repo) == "database setup hook executable was not found")
  assert(database.unavailable(cfg, hook_entry.repo, "teardown") == "database teardown hook executable was not found")
  local value, err, exited = database.teardown(cfg, hook_entry, "owner", "receipt")
  assert(value == nil and err == "database teardown hook could not run" and exited == true)
  -- A helper that exists but could not be started stays uncertain.
  found = { ok = true, code = 0, stdout = "", stderr = "" }
  assert(database.unavailable(cfg, hook_entry.repo) == nil)
  value, err, exited = database.teardown(cfg, hook_entry, "owner", "receipt")
  assert(value == nil and err == "database teardown hook could not run" and not exited)
  assert(database.unavailable(config.resolve({}), hook_entry.repo) == nil)
end)

test("a database_hooks key spelled differently from the repository stops worktree_new", function()
  lifecycle(function(f)
    f.cfg.database_hooks = { ["/linked repo"] = f.cfg.database_hooks[f.repo] }
    expect_error("another spelling of this repository; use " .. f.repo, f.create)
    assert(next(f.data().entries) == nil and #f.events == 0)
  end)
end)

test("teardown closes the worktree's forwards in every session, not only the recorded one", function()
  lifecycle(function(f)
    f.create()
    local saved_exec, closed = rex.exec, {}
    rex.call = function(method)
      if method == "session.list" then
        return { sessions = { { session_id = "session" }, { session_id = "elsewhere" } } }
      end
      return {}
    end
    rex.session.view = function(spec) return { session_id = spec.session_id, windows = {} } end
    rex.exec = function(argv, opts)
      if argv[1] == "/rex" and argv[3] == "ls" then
        -- Opened while the window lived in "elsewhere"; the entry now records "session".
        local rows = argv[6] == "elsewhere" and { { block_id = "left-behind", connect = "127.0.0.1:20000" } } or {}
        return { ok = true, stdout = rex.json.encode({ forwards = rows }) }
      end
      if argv[1] == "/rex" and argv[3] == "close" then
        closed[#closed + 1] = argv[5] .. ":" .. table.concat(argv, ",", 6)
        return { ok = true }
      end
      return saved_exec(argv, opts)
    end
    local removed = f.remove()
    assert(#closed == 1 and closed[1] == "elsewhere:left-behind", "closed: " .. table.concat(closed, " "))
    assert(removed.forwards_closed[1] == "left-behind" and not f.entry())
  end)
end)

test("worktree_preview opens a new forward instead of reusing one whose client is away", function()
  lifecycle(function(f)
    f.create()
    local saved_exec, started = rex.exec, 0
    rex.block = { call = function() return { status = "ok", ports = { { port = 20000 } } } end }
    -- What `rex forward ls --json` reports after the detached `rex forward open` died.
    local rows = { { block_id = "dead", connect = "127.0.0.1:20000", listen = "127.0.0.1:41000", state = "away" } }
    rex.exec = setmetatable({
      start = function(argv)
        assert(argv[2] == "forward" and argv[3] == "open")
        started = started + 1
        rows[2] = { block_id = "fresh", connect = "127.0.0.1:20000", listen = "127.0.0.1:41001", state = "active" }
        return { wait = function() return nil, "timeout" end }
      end,
    }, {
      __call = function(_, argv)
        if argv[1] == "test" then return { ok = false, code = 1 } end
        if argv[2] == "forward" and argv[3] == "ls" then
          return { ok = true, stdout = rex.json.encode({ forwards = rows }) }
        end
        return saved_exec(argv)
      end,
    })
    local res = actions.preview(f.cfg).run({}, { slug = "topic", open = false })
    rex.exec = saved_exec
    assert(started == 1 and res.url == "http://127.0.0.1:41001", "started " .. started .. ", url " .. tostring(res.url))
  end)
end)

test("fetch_pr gives the network fetch checkout headroom and names a timeout", function()
  local timeouts, fetch_result = {}, nil
  rex = { exec = function(argv, opts)
    local sub = argv[4]
    if sub == "worktree" then return { ok = true, code = 0, stdout = "worktree /r\nbranch refs/heads/main\n" } end
    if sub == "fetch" then
      timeouts[#timeouts + 1] = opts.timeout
      return fetch_result
    end
    return { ok = true, code = 0, stdout = "abc123" }
  end }
  local cfg = { git_timeout = 8 }
  fetch_result = { ok = false, code = -1, timed_out = true, stdout = "", stderr = "" }
  local branch, r = git.fetch_pr(cfg, "/r", 7)
  assert(branch == "pr-7" and not r.ok)
  assert(timeouts[1] == 20, "fetch used " .. tostring(timeouts[1]) .. "s, expected 20s")
  assert(r.stderr:find("timed out after 20s", 1, true), "blank timeout error: " .. r.stderr)
  cfg.git_timeout = 45
  git.fetch_pr(cfg, "/r", 7)
  assert(timeouts[2] == 45, "a larger git_timeout must still win")
  fetch_result = { ok = true, code = 0, stdout = "", stderr = "" }
  local _, ok, sha = git.fetch_pr(cfg, "/r", 7)
  assert(ok.ok and sha == "abc123")
end)

test("a corrupt pending-reopen file is reported, not raised, even when the decoder raises", function()
  local real_open = io.open
  io.open = function(path, mode)
    if path:find("%.reopen%.") then
      local text = "{ not json"
      return {
        read = function() return text end,
        close = function() return true end,
      }
    end
    return real_open(path, mode)
  end
  rex = { json = { decode = function() error("private decoder error") end } }
  local cfg = config.resolve({ data_dir = "/nonexistent/rwo-data" })
  local ok, pending, err = pcall(registry.pending, cfg, "feat-x")
  io.open = real_open
  assert(ok, "registry.pending raised: " .. tostring(pending))
  assert(pending == nil and type(err) == "string" and err:find("invalid JSON", 1, true), tostring(err))
end)

test("a lock holder that cannot write its owner marker removes the lock directory it made", function()
  local env_tmp = os.getenv("TMPDIR")
  local dir = (env_tmp and env_tmp ~= "") and env_tmp or (os.getenv("HOME") .. "/.cache")
  local base = dir .. "/rwo-lock-test-" .. tostring(os.time()) .. "-" .. tostring(math.random(1e6))
  local function quote(value) return "'" .. value:gsub("'", "'\\''") .. "'" end
  local function exec_code(cmd)
    local a, _, c = os.execute(cmd)
    if type(a) == "number" then
      return a == 0 and 0 or (a % 256 == 0 and a / 256 or a)
    end
    if a == true then return 0 end
    return type(c) == "number" and c or 1
  end
  assert(exec_code("mkdir -p " .. quote(base)) == 0)
  local saved_rex = rex
  rex = {
    exec = setmetatable({
      -- Runs the real holder with file writes refused (EFBIG), like a full disk.
      start = function(argv)
        local words = {}
        for i = 2, #argv do words[#words + 1] = quote(argv[i]) end
        local code = exec_code("(trap '' XFSZ; ulimit -f 0; sh " .. table.concat(words, " ") .. ") 2>/dev/null")
        return { wait = function() return { code = code } end, kill = function() end }
      end,
    }, { __call = function(_, argv)
      local words = {}
      for _, word in ipairs(argv) do words[#words + 1] = quote(word) end
      local ok = exec_code(table.concat(words, " ") .. " >/dev/null 2>&1") == 0
      return { ok = ok, stderr = "" }
    end }),
    json = { decode = function() return {} end },
  }
  local cfg = config.resolve({ data_dir = base })
  local ok, err = pcall(registry.with_lock, cfg, function() error("must not run") end)
  rex = saved_rex
  local left = io.open(cfg.registry_path .. ".lock/owner", "rb") or io.open(cfg.registry_path .. ".lock", "rb")
  if left then left:close() end
  exec_code("rm -rf -- " .. quote(base))
  assert(not ok and tostring(err):find("cannot acquire registry lock", 1, true), tostring(err))
  assert(not left, "a failed holder left the lock directory behind, blocking every later action")
end)

print(string.format("\n%d passed, %d failed", pass, fail))
os.exit(fail == 0 and 0 or 1)
