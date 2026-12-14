-- Pure-Lua unit tests for rex-worktree-ops (runs under LuaJIT / Lua 5.1 without Rex).
local here = (arg and arg[0] or ""):match("^(.*)/test/[^/]*$") or "."
package.path = here .. "/lua/?.lua;" .. here .. "/lua/?/init.lua;" .. package.path

local config = require("rex_worktree_ops.config")
local registry = require("rex_worktree_ops.registry")
local names = require("rex_worktree_ops.names")
local git = require("rex_worktree_ops.git")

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

print(string.format("\n%d passed, %d failed", pass, fail))
os.exit(fail == 0 and 0 or 1)
