-- Real-git harness for rex-worktree-ops: the plugin's own modules, a fake Rex
-- (sessions, windows, layout, prompts) and rex.exec going to real processes.
-- No Rex server is contacted: any argv that names a `rex` binary is answered
-- locally. Usage: local H = dofile("test/real_git_harness.lua")(PLUGIN_ROOT, SCRATCH)
return function(ROOT, SCRATCH)
  package.path = ROOT .. "/lua/?.lua;" .. ROOT .. "/lua/?/init.lua;" .. package.path
  local ffi = require("ffi")
  ffi.cdef("int setenv(const char *, const char *, int); int unsetenv(const char *);")
  local function setenv(k, v)
    if v == nil then assert(ffi.C.unsetenv(k) == 0) else assert(ffi.C.setenv(k, v, 1) == 0) end
  end
  -- Hermetic git: no system or user config, no inherited repository variables.
  setenv("GIT_CONFIG_NOSYSTEM", "1")
  setenv("GIT_CONFIG_GLOBAL", "/dev/null")
  setenv("GIT_ALLOW_PROTOCOL", "file")
  setenv("GIT_TERMINAL_PROMPT", "0")
  setenv("LC_ALL", "C")
  setenv("TMPDIR", SCRATCH .. "/tmp")
  for _, k in ipairs({ "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "REX_SERVER" }) do
    setenv(k, nil)
  end

  local H = { root = ROOT, scratch = SCRATCH, pass = 0, fail = 0, setenv = setenv }

  local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
  H.q = q
  local function slurp(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local s = f:read("*a")
    f:close()
    return s
  end
  H.slurp = slurp
  function H.spit(path, text)
    local f = assert(io.open(path, "wb"))
    assert(f:write(text))
    assert(f:close())
  end

  local io_dir = SCRATCH .. "/tmp"
  os.execute("mkdir -p " .. q(io_dir))

  -- Fixture shell: fails loudly, returns trimmed output.
  function H.sh(script)
    local out, rc = io_dir .. "/sh.out", io_dir .. "/sh.rc"
    os.execute("( set -eu; " .. script .. "\n) >" .. q(out) .. " 2>&1 </dev/null; echo $? >" .. q(rc))
    local code, text = tonumber(slurp(rc)), slurp(out) or ""
    if code ~= 0 then error("fixture command failed (" .. tostring(code) .. "): " .. script .. "\n" .. text, 2) end
    return (text:gsub("%s+$", ""))
  end
  -- Same, but returns ok, output instead of raising.
  function H.try(script)
    local out, rc = io_dir .. "/sh.out", io_dir .. "/sh.rc"
    os.execute("( " .. script .. "\n) >" .. q(out) .. " 2>&1 </dev/null; echo $? >" .. q(rc))
    return tonumber(slurp(rc)) == 0, ((slurp(out) or ""):gsub("%s+$", ""))
  end
  function H.exists(path) return (H.try("test -e " .. q(path) .. " || test -L " .. q(path))) end

  -- rex.exec against real processes: argv list, opts.cwd / env / timeout.
  local function real_exec(argv, opts)
    opts = opts or {}
    local out, err, rc = io_dir .. "/x.out", io_dir .. "/x.err", io_dir .. "/x.rc"
    local cmd = { "exec" }
    if opts.env then
      cmd[#cmd + 1] = "env"
      for k, v in pairs(opts.env) do
        if v == false then cmd[#cmd + 1] = "-u " .. q(k) end
      end
      for k, v in pairs(opts.env) do
        if v ~= false then cmd[#cmd + 1] = q(k .. "=" .. tostring(v)) end
      end
    end
    if opts.timeout then cmd[#cmd + 1] = "timeout --kill-after=2 " .. tostring(opts.timeout) end
    for _, a in ipairs(argv) do cmd[#cmd + 1] = q(a) end
    local line = "( " .. (opts.cwd and ("cd " .. q(opts.cwd) .. " || exit 126; ") or "")
      .. table.concat(cmd, " ") .. " ) >" .. q(out) .. " 2>" .. q(err) .. " </dev/null; echo $? >" .. q(rc)
    os.execute(line)
    local code = tonumber(slurp(rc)) or -1
    return {
      ok = code == 0, code = code, stdout = slurp(out) or "", stderr = slurp(err) or "",
      timed_out = (opts.timeout ~= nil and (code == 124 or code == 137)) or nil,
    }
  end

  -- Minimal JSON (objects with sorted keys; empty tables encode as {} like Rex).
  local json = {}
  local function enc(v, out)
    local t = type(v)
    if t == "nil" then out[#out + 1] = "null"
    elseif t == "boolean" or t == "number" then out[#out + 1] = tostring(v)
    elseif t == "string" then
      out[#out + 1] = '"' .. v:gsub('[%c"\\]', function(c)
        if c == '"' then return '\\"' elseif c == "\\" then return "\\\\" elseif c == "\n" then return "\\n" end
        return ("\\u%04x"):format(c:byte())
      end) .. '"'
    elseif t == "table" then
      local n, count = #v, 0
      for _ in pairs(v) do count = count + 1 end
      if count > 0 and count == n then
        out[#out + 1] = "["
        for i = 1, n do
          if i > 1 then out[#out + 1] = "," end
          enc(v[i], out)
        end
        out[#out + 1] = "]"
      else
        local keys = {}
        for k in pairs(v) do
          assert(type(k) == "string", "cannot encode a sparse or mixed table")
          keys[#keys + 1] = k
        end
        table.sort(keys)
        out[#out + 1] = "{"
        for i, k in ipairs(keys) do
          if i > 1 then out[#out + 1] = "," end
          enc(k, out)
          out[#out + 1] = ":"
          enc(v[k], out)
        end
        out[#out + 1] = "}"
      end
    else error("cannot encode " .. t) end
  end
  function json.encode(v)
    local out = {}
    enc(v, out)
    return table.concat(out)
  end
  function json.decode(s)
    local pos = 1
    local value
    local function ws() pos = s:find("%S", pos) or #s + 1 end
    local function str()
      local buf = {}
      pos = pos + 1
      while true do
        local c = s:sub(pos, pos)
        if c == "" then error("unterminated string") end
        if c == '"' then
          pos = pos + 1
          break
        end
        if c == "\\" then
          local e = s:sub(pos + 1, pos + 1)
          if e == "u" then
            buf[#buf + 1] = string.char(tonumber(s:sub(pos + 2, pos + 5), 16) % 256)
            pos = pos + 6
          else
            buf[#buf + 1] = ({ n = "\n", t = "\t", r = "\r", b = "\b", f = "\f" })[e] or e
            pos = pos + 2
          end
        else
          buf[#buf + 1] = c
          pos = pos + 1
        end
      end
      return table.concat(buf)
    end
    function value()
      ws()
      local c = s:sub(pos, pos)
      if c == "{" then
        local t = {}
        pos = pos + 1
        ws()
        if s:sub(pos, pos) == "}" then
          pos = pos + 1
          return t
        end
        while true do
          ws()
          local k = str()
          ws()
          assert(s:sub(pos, pos) == ":", "expected :")
          pos = pos + 1
          t[k] = value()
          ws()
          local d = s:sub(pos, pos)
          pos = pos + 1
          if d == "}" then return t end
          assert(d == ",", "expected , or }")
        end
      elseif c == "[" then
        local t = {}
        pos = pos + 1
        ws()
        if s:sub(pos, pos) == "]" then
          pos = pos + 1
          return t
        end
        while true do
          t[#t + 1] = value()
          ws()
          local d = s:sub(pos, pos)
          pos = pos + 1
          if d == "]" then return t end
          assert(d == ",", "expected , or ]")
        end
      elseif c == '"' then return str()
      elseif s:sub(pos, pos + 3) == "true" then
        pos = pos + 4
        return true
      elseif s:sub(pos, pos + 4) == "false" then
        pos = pos + 5
        return false
      elseif s:sub(pos, pos + 3) == "null" then
        pos = pos + 4
        return nil
      else
        local num = s:match("^-?%d+%.?%d*[eE]?[-+]?%d*", pos)
        assert(num and num ~= "", "unexpected JSON at " .. pos)
        pos = pos + #num
        return tonumber(num)
      end
    end
    local v = value()
    ws()
    assert(pos > #s, "trailing JSON")
    return v
  end
  H.json = json

  -- A fake Rex: one server, sessions holding windows, three blocks per window.
  -- W.exec_hook(argv, opts) may answer a call itself; W.new_window(args) may
  -- return result, err, true to answer a window request; W.forwards is the
  -- `rex forward ls` reply and W.forward_close_ok the `rex forward close` one.
  function H.world()
    local W = {
      sessions = { s1 = {} }, counter = 0, rex_cli = {}, pane_pwd = nil, pick = nil,
      new_window = nil, forwards = {}, forward_close_ok = true,
    }
    local function exec(argv, opts)
      local program = tostring(argv[1])
      if program:match("rex$") then -- never reach a real Rex
        local line = table.concat(argv, " ")
        W.rex_cli[#W.rex_cli + 1] = line
        if line:find(" forward close ", 1, true) and not W.forward_close_ok then
          return { ok = false, code = 1, stdout = "", stderr = "fixture close failure" }
        end
        return { ok = true, code = 0, stdout = json.encode({ forwards = W.forwards }), stderr = "" }
      end
      if program == "ss" then return { ok = true, code = 0, stdout = "", stderr = "" } end
      if W.exec_hook then
        local r, e = W.exec_hook(argv, opts)
        if r ~= nil or e ~= nil then return r, e end
      end
      return real_exec(argv, opts)
    end
    _G.rex = {
      exec = setmetatable({ start = function() return nil, "rex.exec.start is not available in the harness" end },
        { __call = function(_, argv, opts) return exec(argv, opts) end }),
      json = { encode = json.encode, decode = json.decode },
      ui = {
        pick = function(spec)
          if not W.pick then error("unexpected rex.ui.pick: " .. tostring(spec.title), 0) end
          return W.pick(spec)
        end,
        input = function(spec) error("unexpected rex.ui.input: " .. tostring(spec.title), 0) end,
      },
      layout = {
        block = function(spec) return spec end,
        horizontal = function(_, a, b) return { a, b } end,
        vertical = function(_, a, b) return { a, b } end,
      },
      call = function(method)
        if method == "session.list" then
          local list = {}
          for sid in pairs(W.sessions) do list[#list + 1] = { session_id = sid } end
          return { sessions = list }
        end
        if method == "session.attach_all" then return {} end
        if method == "server.status" then return { listeners = {} } end
        return nil, "unknown method " .. method
      end,
      session = {
        view = function(a)
          local s = W.sessions[a.session_id]
          if not s then return nil, "no such session" end
          local list = {}
          for wid in pairs(s) do list[#list + 1] = { window_id = wid } end
          return { session_id = a.session_id, windows = #list > 0 and list or nil }
        end,
        new_window = function(a)
          if W.new_window then
            local r, e, handled = W.new_window(a)
            if handled then return r, e end
          end
          W.counter = W.counter + 1
          local wid = "w" .. W.counter
          local ids = { wid .. ".agent", wid .. ".dev", wid .. ".tests" }
          W.sessions[a.session_id][wid] = ids
          return { window_id = wid, block_ids = ids, session_id = a.session_id }
        end,
        close_window = function(a)
          local s = W.sessions[a.session_id]
          if not s or not s[a.window_id] then return nil, "window not found" end
          s[a.window_id] = nil
          return true
        end,
      },
      block = {
        call = function(_, method)
          if method == "pwd" then return { pwd = W.pane_pwd } end
          if method == "process" then return {} end
          if method == "ports" then return { status = "ok", ports = {} } end
          error("unknown block method " .. method)
        end,
      },
      action = function() end,
    }
    return W
  end

  H.config = require("rex_worktree_ops.config")
  H.git = require("rex_worktree_ops.git")
  H.registry = require("rex_worktree_ops.registry")
  H.actions = require("rex_worktree_ops.actions")

  -- Config whose registry and worktrees live under `dir`. An option set to
  -- false is left out, so the plugin default applies.
  function H.cfg(dir, extra)
    local opts = {
      data_dir = dir .. "/registry", worktree_root = dir .. "/managed",
      opener = { "/usr/bin/true" }, rex_bin = "/nonexistent/rex",
    }
    for k, v in pairs(extra or {}) do
      if v == false then opts[k] = nil else opts[k] = v end
    end
    return H.config.resolve(opts)
  end

  function H.act(name, cfg, args, ctx)
    local spec = H.actions[name](cfg)
    return pcall(spec.run, ctx or { session_id = "s1", block_id = "b0" }, args or {})
  end
  function H.entries(cfg)
    local text = slurp(cfg.registry_path)
    return text and json.decode(text).entries or {}
  end

  -- A repository with two commits on its first branch and repo-local identity.
  function H.repo(path, branch)
    H.sh(("mkdir -p %s && git init -q -b %s %s"):format(q(path), branch or "main", q(path)))
    H.identity(path)
    H.sh(("echo one > %s/file.txt && git -C %s add file.txt && git -C %s commit -qm one"
      .. " && git -C %s commit -q --allow-empty -m two"):format(q(path), q(path), q(path), q(path)))
    return H.sh("cd " .. q(path) .. " && pwd -P")
  end
  function H.identity(path)
    H.sh(("git -C %s config user.name fixture && git -C %s config user.email fixture@example.invalid")
      :format(q(path), q(path)))
  end
  function H.gitc(dir, args) return H.sh("git -C " .. q(dir) .. " " .. args) end

  function H.check(name, cond, detail)
    if cond then
      H.pass = H.pass + 1
      print("ok   " .. name)
    else
      H.fail = H.fail + 1
      print("FAIL " .. name .. (detail ~= nil and ("\n       " .. tostring(detail):gsub("\n", "\n       ")) or ""))
    end
  end
  -- Runs fn(dir, world) in a fresh directory and a fresh fake Rex.
  function H.scenario(name, fn)
    local dir = SCRATCH .. "/" .. name:gsub("[^%w]+", "-")
    os.execute("mkdir -p " .. q(dir))
    local ok, err = xpcall(function() fn(H.sh("cd " .. q(dir) .. " && pwd -P"), H.world()) end, debug.traceback)
    if not ok then H.check(name .. " (scenario raised)", false, err) end
  end
  return H
end
