-- Pure-Lua unit tests for rex-worktree-ops (runs under LuaJIT / Lua 5.1 without Rex).
local here = (arg and arg[0] or ""):match("^(.*)/test/[^/]*$") or "."
package.path = here .. "/lua/?.lua;" .. here .. "/lua/?/init.lua;" .. package.path

local config = require("rex_worktree_ops.config")
local registry = require("rex_worktree_ops.registry")
local names = require("rex_worktree_ops.names")
local git = require("rex_worktree_ops.git")
local actions = require("rex_worktree_ops.actions")

local pass, fail = 0, 0
local function test(name, fn)
  local ok, err = pcall(fn)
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
    rex = { json = { encode = function() return "{}" end } }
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

print(string.format("\n%d passed, %d failed", pass, fail))
os.exit(fail == 0 and 0 or 1)
