-- Each worktree action factory takes the resolved config and returns
-- a rex.action spec. Docs: customize/actions (spec, args, ctx), customize/ui
-- (rex.ui.input / rex.ui.pick; prompts only work inside an action's run).
--
-- UNTESTED against a live UI: every rex.ui prompt and the 30s action limit.
-- The smoke tests pass args so no prompt ever opens; see README "Untested".
local names = require("rex_worktree_ops.names")
local config = require("rex_worktree_ops.config")
local registry = require("rex_worktree_ops.registry")
local git = require("rex_worktree_ops.git")
local panes = require("rex_worktree_ops.panes")

local TERMINAL = "com.superlogical.terminal" -- block creator name (rex block types)

local M = {}

local function fail(msg) error(msg, 0) end -- docs: customize/actions (error(err, 0))

-- rex.ui.pick / rex.ui.input return nil plus a reason (docs: customize/ui):
-- cancelled, timeout, no_client, unsupported, busy, failed. Only "cancelled"
-- (or no reason) is a user cancel; everything else is an error, so a headless
-- `rex do` is not mistaken for a cancel. Headless path: pass arguments
-- (and interactive=false for worktree_ports). `rex do` with no connected app
-- waits for one, so a prompt can sit up to the prompt timeout (300s default).
local function ui_error(why, detail)
  return "cannot show prompt (" .. why .. (detail and (": " .. detail) or "")
    .. "). Pass arguments instead, e.g. rex do FILE --action NAME k=v"
end

local function ui_pick(spec)
  local v, why, detail = rex.ui.pick(spec) -- docs: customize/ui (UNTESTED live)
  if v == nil and why and why ~= "cancelled" then fail(ui_error(why, detail)) end
  return v
end

local function ui_input(spec)
  local v, why, detail = rex.ui.input(spec) -- docs: customize/ui (UNTESTED live)
  if v == nil and why and why ~= "cancelled" then fail(ui_error(why, detail)) end
  return v
end

local function need_session(ctx)
  return ctx.session_id or fail("no session: run from a Rex pane or pass -s SESSION") -- docs: reference/lua (ctx fields)
end

local function load_registry(cfg)
  local data, err = registry.load(cfg)
  return data or fail(err)
end

local function is_string(value)
  return type(value) == "string" and value ~= ""
end

local function block_roles(window)
  if type(window) ~= "table" or not is_string(window.window_id) then
    return nil, "missing window ID"
  end
  if type(window.block_ids) ~= "table" or #window.block_ids ~= #panes.ROLES then
    return nil, "expected three block IDs"
  end
  local blocks, seen = {}, {}
  for i, role in ipairs(panes.ROLES) do
    local id = window.block_ids[i]
    if not is_string(id) or seen[id] then return nil, "missing or duplicate block ID" end
    blocks[role], seen[id] = id, true
  end
  for i in pairs(window.block_ids) do
    if type(i) ~= "number" or not panes.ROLES[i] then return nil, "invalid block ID array" end
  end
  return blocks
end

-- Entry named by args.slug, or chosen from a list. nil if cancelled.
local function choose_entry(cfg, args, title)
  local data = load_registry(cfg)
  if args.slug then
    return data.entries[args.slug] or fail("no registered worktree '" .. args.slug .. "'")
  end
  local list = registry.list(data)
  if #list == 0 then fail("no registered worktrees") end
  local items = {}
  for _, e in ipairs(list) do
    items[#items + 1] = {
      id = e.slug, title = e.slug, subtitle = e.path, icon = "branch",
      detail = e.port_base .. "-" .. (e.port_base + e.port_count - 1),
    }
  end
  -- docs: customize/ui rex.ui.pick (UNTESTED live)
  local slug = ui_pick{ title = title, placeholder = "Filter worktrees", items = items }
  return slug and data.entries[slug]
end

-- Main repo for the action: args.repo, the pane's cwd, or cfg.repos.
local function resolve_repo(cfg, ctx, args)
  if args.repo then
    return git.main_repo(cfg, args.repo) or fail("not a git repository: " .. args.repo)
  end
  if ctx.block_id then
    -- docs: reference/lua rex.block.call ; terminal methods `pwd` and `process`
    local ok, r = pcall(rex.block.call, TERMINAL, "pwd", { block_id = ctx.block_id, session_id = ctx.session_id })
    local dir = ok and r and names.pwd_to_path(r.pwd)
    local repo = dir and git.main_repo(cfg, dir)
    if repo then return repo end
    local pok, pinfo = pcall(rex.block.call, TERMINAL, "process", { block_id = ctx.block_id, session_id = ctx.session_id })
    local fg_cwd = pok and type(pinfo) == "table" and type(pinfo.foreground) == "table"
      and type(pinfo.foreground.cwd) == "string" and pinfo.foreground.cwd ~= "" and pinfo.foreground.cwd or nil
    local prepo = fg_cwd and git.main_repo(cfg, fg_cwd)
    if prepo then return prepo end
  end
  if #cfg.repos == 1 then return cfg.repos[1] end
  if #cfg.repos > 1 then
    local items = {}
    for _, p in ipairs(cfg.repos) do items[#items + 1] = { id = p, title = p:match("[^/]+$"), subtitle = p, icon = "folder" } end
    local p = ui_pick{ title = "Repository", items = items } -- docs: customize/ui (UNTESTED live)
    return p and (git.main_repo(cfg, p) or fail("not a git repository: " .. p))
  end
  fail("pane is not in a git repo; pass repo=PATH or set repos = {...} in setup{}")
end

-- Asks which branch or PR to use. Returns branch, mode ("new"|"existing") or nil.
local function ask_source(cfg, repo)
  -- docs: customize/ui rex.ui.pick / rex.ui.input (UNTESTED live)
  local kind = ui_pick{ title = "New worktree", items = {
    { id = "new", title = "New branch", icon = "plus" },
    { id = "existing", title = "Existing branch", icon = "branch" },
    { id = "pr", title = "Pull request", icon = "link" },
  } }
  if not kind then return end
  if kind == "new" then
    local b = ui_input{ title = "New branch name", placeholder = "feature/…", confirm = "Create" }
    if b and b ~= "" then return b, "new" end
  elseif kind == "existing" then
    local items = {}
    for _, b in ipairs(git.branches(cfg, repo)) do items[#items + 1] = { id = b, icon = "branch" } end
    local b = ui_pick{ title = "Branch", placeholder = "Filter branches", items = items }
    if b then return b, "existing" end
  else
    local n = ui_input{ title = "Pull request number", confirm = "Fetch" }
    if tonumber(n) then return "pr:" .. math.floor(tonumber(n)), "pr" end
  end
end

local function worktree_path(cfg, repo, slug)
  local root = cfg.worktree_root or (repo .. "-worktrees")
  return root .. "/" .. slug
end

-- worktree_new -------------------------------------------------------------

function M.new(cfg)
  return {
    name = "worktree_new",
    title = "Worktree: New (ports, DB, layout)",
    description = "Create a git worktree for a branch or PR, allocate a port block and DB name, and open a layout whose panes get them as env vars.",
    category = "Worktrees",
    keywords = "git branch pr isolate ports database",
    args = { repo = "string?", branch = "string?", pr = "integer?", base = "string?", focus = "boolean?" },
    run = function(ctx, args)
      local sid = need_session(ctx)
      local repo = resolve_repo(cfg, ctx, args)
      if not repo then return end
      local base = args.base or git.base_ref(cfg, repo) -- nil if none; never "HEAD"

      -- 1. What to check out.
      local branch, mode
      if args.pr then
        branch, mode = "pr:" .. args.pr, "pr"
      elseif args.branch then
        branch = args.branch
        mode = git.branch_exists(cfg, repo, branch) and "existing" or "new"
      else
        branch, mode = ask_source(cfg, repo)
        if not branch then return end
      end
      local pr_head_sha
      if mode == "pr" then
        local n = tonumber(branch:match("^pr:(%d+)$"))
        local fetched, r, sha = git.fetch_pr(cfg, repo, n)
        pr_head_sha = sha
        if not r.ok then fail("git fetch of PR " .. n .. " failed: " .. r.stderr) end
        branch, mode = fetched, "existing"
      end

      if mode == "new" and not base then
        fail("no base ref: the repo has no origin/HEAD, main or master. Set base_ref in setup{} or pass base=REF.")
      end

      local busy = registry.listening_ports()
      local entry = registry.with_lock(cfg, function()
        local data = load_registry(cfg)
        registry.reap_stale(data, os.time(), cfg.stale_creating_seconds or 600)
        local slug = registry.unique_slug(data, names.slug(branch))
        local index, port_base = registry.allocate(cfg, data, busy)
        if not index then fail(port_base) end
        data.last_reservation = (data.last_reservation or 0) + 1
        local reserved = {
          slug = slug, repo = repo, path = worktree_path(cfg, repo, slug), branch = branch,
          base = base, index = index, port_base = port_base, port_count = cfg.port_block_size,
          db_name = names.db_name(slug), redis_db = index % 16, session_id = sid,
          blocks = {}, created_at = os.time(), status = "creating", pr_head_sha = pr_head_sha,
          reservation_id = data.last_reservation,
        }
        data.entries[slug] = reserved
        assert(registry.save(cfg, data))
        return reserved
      end)
      local slug, index, port_base = entry.slug, entry.index, entry.port_base
      local warnings = {}
      local ew = config.ephemeral_warning(cfg)
      if ew then warnings[#warnings + 1] = ew end
      if index >= 16 then
        warnings[#warnings + 1] = ("block index %d: REDIS_DB (index mod 16) = %d is shared with worktree %d;"
          .. " isolation there relies on REDIS_PREFIX alone"):format(index, index % 16, index - 16)
      end
      local ok, result = pcall(registry.with_lock, cfg, function()
        local data = load_registry(cfg)
        if not registry.same_entry(data.entries[slug], entry) then
          fail("creation reservation for " .. slug .. " changed; inspect worktree_ports")
        end
        local function release()
          data.entries[slug] = nil
          assert(registry.save(cfg, data))
        end
        local r = git.add_worktree(cfg, repo, entry.path, branch, mode, base)
        if not r.ok then
          release()
          fail("git worktree add failed: " .. r.stderr)
        end

        local w, err = rex.session.new_window{
          session_id = sid, window_label = cfg.label_prefix .. "." .. slug,
          layout = panes.layout(cfg, entry), focus = args.focus,
        }
        if not w then
          if git.remove_worktree(cfg, repo, entry.path).ok then release() end
          fail("could not open the window: " .. tostring(err))
        end
        -- Store an exact window ID on the creating entry so teardown can
        -- recover it if the response contains invalid block IDs.
        if is_string(w.window_id) then entry.window_id = w.window_id end
        local blocks, why = block_roles(w)
        if not blocks then
          data.entries[slug] = entry
          assert(registry.save(cfg, data))
          fail("invalid Rex window response: " .. why)
        end
        entry.blocks, entry.status, entry.reservation_id = blocks, "ready", nil
        data.entries[slug] = entry
        local saved, save_err = registry.save(cfg, data)
        if not saved then
          rex.session.close_window{ session_id = sid, window_id = w.window_id }
          fail("cannot publish the new worktree: " .. tostring(save_err))
        end
        return entry
      end, 6)
      if not ok then
        fail(tostring(result) .. "; inspect " .. slug .. " with worktree_ports before retrying creation")
      end

      return {
        slug = slug, path = entry.path, branch = branch, port_base = port_base,
        port_range_end = port_base + entry.port_count - 1, db_name = entry.db_name,
        window_id = result.window_id, blocks = result.blocks, warnings = warnings,
      }
    end,
  }
end

-- worktree_open ------------------------------------------------------------

local function require_ready(entry, slug)
  if entry.status ~= "ready" then fail("worktree '" .. slug .. "' is not ready; inspect its registration") end
  local function integer(value, low, high)
    return type(value) == "number" and value >= low and value <= high and value % 1 == 0
  end
  if entry.slug ~= slug or not is_string(entry.branch) or not is_string(entry.path)
    or not is_string(entry.repo) or entry.path:sub(1, 1) ~= "/" or entry.repo:sub(1, 1) ~= "/"
    or not integer(entry.port_base, 1, 65535) or not integer(entry.port_count, 1, 65536 - entry.port_base)
    or not integer(entry.index, 0, 65535) or not integer(entry.redis_db, 0, 15)
    or not is_string(entry.db_name) or not is_string(entry.session_id) or not is_string(entry.window_id)
    or type(entry.blocks) ~= "table" then
    fail("incomplete registration for '" .. slug .. "'; inspect its checkout, allocation and Rex IDs")
  end
end

local function index_ids(list, key)
  if type(list) ~= "table" then return nil end
  local found, length = {}, #list
  for i, item in pairs(list) do
    if type(i) ~= "number" or i % 1 ~= 0 or i < 1 or i > length
      or type(item) ~= "table" or not is_string(item[key]) or found[item[key]] then
      return nil
    end
    found[item[key]] = true
  end
  for i = 1, length do
    if list[i] == nil then return nil end
  end
  return found
end

local function attempt(fn, ...)
  local ok, value, err = pcall(fn, ...)
  if not ok then return nil, value end
  return value, err
end

local function sessions()
  local result, err = attempt(rex.call, "session.list")
  local ids = type(result) == "table" and index_ids(result.sessions, "session_id")
  return ids or nil, err or "malformed session.list response"
end

local function view_windows(sid)
  local view, err = attempt(rex.session.view, { session_id = sid })
  if not view then return nil, err or "session view failed", true end
  local windows = type(view) == "table" and view.session_id == sid and index_ids(view.windows, "window_id")
  return windows or nil, "malformed session.view response"
end

local function recorded_window_live(entry, invoking_sid)
  local ids, problem = sessions()
  if not ids then return nil, problem end
  if not ids[entry.session_id] then return false end
  if entry.session_id ~= invoking_sid then
    local attached, err = attempt(rex.call, "session.attach_all", { event_scope = "session" })
    if type(attached) ~= "table" then return nil, err or "session.attach_all failed" end
  end
  local windows, err, view_failed = view_windows(entry.session_id)
  if windows then return windows[entry.window_id] == true end
  if view_failed then
    local fresh = sessions()
    if fresh and not fresh[entry.session_id] then return false end
  end
  return nil, err
end

local function pending_recovery(slug, problem)
  fail("retryable: reopen of '" .. slug .. "' needs inspection (" .. tostring(problem)
    .. "); see Pending reopen recovery in README.md")
end

local function clear_pending(cfg, slug)
  local cleared, err = registry.clear_pending(cfg, slug)
  if not cleared then pending_recovery(slug, err) end
end

local function open_result(status, entry)
  return {
    status = status, slug = entry.slug, session_id = entry.session_id,
    window_id = entry.window_id, blocks = entry.blocks,
  }
end

function M.open(cfg)
  return {
    name = "worktree_open",
    title = "Worktree: Open registered checkout",
    description = "Open a registered checkout in the current Rex session with its existing runtime allocation.",
    category = "Worktrees",
    keywords = "git worktree reopen resume",
    args = { slug = "string" },
    run = function(ctx, args)
      local sid = need_session(ctx)
      local slug = args.slug
      if not is_string(slug) or not slug:match("^[%w%-]+$") then fail("pass an exact registered slug=SLUG") end
      return registry.with_lock(cfg, function()
        local entry = load_registry(cfg).entries[slug]
        if type(entry) ~= "table" then fail("no registered worktree '" .. slug .. "'") end
        require_ready(entry, slug)
        local valid, why = git.validate_registered(cfg, entry)
        if not valid then fail("cannot open '" .. slug .. "': " .. why .. "; inspect the registered checkout") end

        local live, lookup_err = recorded_window_live(entry, sid)
        if live == nil then fail("retryable: cannot confirm the recorded Rex window: " .. tostring(lookup_err)) end
        local pending, pending_err = registry.pending(cfg, slug)
        if pending_err then pending_recovery(slug, pending_err) end
        if live then
          if pending and pending.slug == slug and pending.session_id == entry.session_id
            and pending.window_id == entry.window_id then clear_pending(cfg, slug) end
          return open_result("already_open", entry)
        end
        if pending then pending_recovery(slug, "a previous window creation has an unresolved outcome") end

        local before, view_err = view_windows(sid)
        if not before then fail("retryable: cannot inspect the invocation session: " .. tostring(view_err)) end
        local label = cfg.label_prefix .. "." .. slug
        local layout = panes.layout(cfg, entry)
        pending = { slug = slug, session_id = sid, label = label }
        assert(registry.save_pending(cfg, pending))
        local window, create_err = attempt(rex.session.new_window, {
          session_id = sid, window_label = label, layout = layout, focus = false,
        })
        local returned = type(window) == "table" and window.window_id
        if not is_string(returned) or before[returned]
          or (window.session_id ~= nil and window.session_id ~= sid) then
          if not window then
            local fresh = sessions()
            if fresh and not fresh[sid] then
              clear_pending(cfg, slug)
              fail("retryable: the invocation session disappeared: " .. tostring(create_err))
            end
          end
          pending_recovery(slug, create_err or "Rex did not provide an attributable window ID")
        end

        pending.window_id = returned
        local recorded, record_err = attempt(registry.save_pending, cfg, pending)
        local blocks, block_err = block_roles(window)
        local data, load_err = attempt(registry.load, cfg)
        local problem = record_err or block_err or load_err
        if recorded and blocks and data then
          if registry.same_entry(data.entries[slug], entry) then
            entry = data.entries[slug]
            entry.session_id, entry.window_id, entry.blocks = sid, returned, blocks
            local saved, save_err = attempt(registry.save, cfg, data)
            if saved then
              clear_pending(cfg, slug)
              return open_result("opened", entry)
            end
            problem = save_err
          else
            problem = "the registry entry changed during reopen"
          end
        end

        attempt(rex.session.close_window, { session_id = sid, window_id = returned })
        local after = view_windows(sid)
        local fresh
        if not after then fresh = sessions() end
        if (after and not after[returned]) or (fresh and not fresh[sid]) then
          clear_pending(cfg, slug)
          fail("retryable: could not reopen '" .. slug .. "': " .. tostring(problem) .. " (replacement closed)")
        end
        pending_recovery(slug, tostring(problem) .. "; inspect Rex session " .. sid .. ", window " .. returned)
      end)
    end,
  }
end

-- worktree_ports -----------------------------------------------------------

-- Allocation (registry) joined with what is listening now, per pane. The live
-- half uses the terminal `ports` method: there is no session-wide ports API.
local function live_ports(entry)
  local live, bad = {}, {}
  for _, role in ipairs(panes.ROLES) do
    local id = entry.blocks[role]
    if id then
      -- docs: reference/lua rex.block.call ; terminal method `ports`
      local r, err = rex.block.call(TERMINAL, "ports", { block_id = id, session_id = entry.session_id })
      if r then
        local list = {}
        for _, p in ipairs(r.ports or {}) do list[#list + 1] = p.port end
        table.sort(list)
        live[role] = { status = r.status, ports = list }
        for _, p in ipairs(list) do
          if p < entry.port_base or p >= entry.port_base + entry.port_count then bad[#bad + 1] = p end
        end
      else
        live[role] = { status = "unavailable", error = err, ports = {} }
      end
    end
  end
  return live, bad
end

function M.ports(cfg)
  return {
    name = "worktree_ports",
    title = "Worktree: Ports",
    description = "Show each worktree's allocated port block and the ports its panes are listening on now.",
    category = "Worktrees",
    keywords = "ports listening allocation",
    args = { slug = "string?", interactive = "boolean?" },
    run = function(ctx, args)
      local data = load_registry(cfg)
      local rows, items, ui_note = {}, {}, nil
      for _, e in ipairs(registry.list(data)) do
        if not args.slug or args.slug == e.slug then
          local live, outside = live_ports(e)
          local parts = {}
          for _, role in ipairs(panes.ROLES) do
            local l = live[role]
            if l and #l.ports > 0 then parts[#parts + 1] = role .. ":" .. table.concat(l.ports, ",") end
          end
          local row = {
            slug = e.slug, branch = e.branch, port_base = e.port_base,
            port_range_end = e.port_base + e.port_count - 1, db_name = e.db_name,
            live = live, outside_block = outside, status = e.status,
          }
          rows[#rows + 1] = row
          items[#items + 1] = {
            id = e.slug, title = e.slug, icon = "server",
            subtitle = e.status == "creating" and "creating (incomplete or stale; worktree_teardown clears it)"
              or (#parts > 0 and table.concat(parts, "  ") or "nothing listening"),
            detail = e.port_base .. "-" .. row.port_range_end
              .. (#outside > 0 and " (outside block: " .. table.concat(outside, ",") .. ")" or ""),
          }
        end
      end
      if args.interactive ~= false and #items > 0 then
        -- Read-only display: the palette is the only UI surface (no panel API).
        -- Blocks until dismissed; a failure (no_client...) is reported, not raised.
        local _, why = rex.ui.pick{ title = "Worktree ports", items = items } -- docs: customize/ui (UNTESTED live)
        if why and why ~= "cancelled" then ui_note = why end
      end
      return { worktrees = rows, ui_error = ui_note }
    end,
  }
end

-- worktree_preview ---------------------------------------------------------

-- Resolve the `rex` CLI even under a minimal launchd PATH=/usr/bin:/bin.
local function resolve_rex_bin(cfg)
  if cfg and cfg.rex_bin and cfg.rex_bin ~= "" then return cfg.rex_bin end
  local home = os.getenv("HOME") or ""
  local dirs, seen = {}, {}
  local function add(d)
    if d and d ~= "" and not seen[d] then
      seen[d] = true
      dirs[#dirs + 1] = d
    end
  end
  for d in (os.getenv("PATH") or ""):gmatch("[^:]+") do add(d) end
  if home ~= "" then add(home .. "/.local/bin") end
  add("/opt/homebrew/bin")
  add("/usr/local/bin")
  add("/usr/bin")
  add("/bin")
  for _, dir in ipairs(dirs) do
    local candidate = dir .. "/rex"
    local r = rex.exec({ "test", "-f", candidate, "-a", "-x", candidate }, { timeout = 5 })
    if r and r.ok then return candidate end
  end
  return "rex"
end

local function forwards(cfg, sid)
  -- docs: reference/cli `rex forward ls --json` (shape observed on the live server)
  local r = rex.exec({ resolve_rex_bin(cfg), "forward", "ls", "--json", "--session", sid })
  if not r or not r.ok then return {} end
  local d = rex.json.decode(r.stdout)
  return d and d.forwards or {}
end

local function forward_port(f) return tonumber((f.connect or ""):match(":(%d+)$")) end

local function in_block(entry, port)
  return port and port >= entry.port_base and port < entry.port_base + entry.port_count
end

function M.preview(cfg)
  return {
    name = "worktree_preview",
    title = "Worktree: Preview dev server",
    description = "Forward the dev pane's listening port (rex forward open) and open it in the browser.",
    category = "Worktrees",
    keywords = "forward browser url dev server",
    args = { slug = "string?", open = "boolean?" },
    run = function(ctx, args)
      local entry = choose_entry(cfg, args, "Preview which worktree?")
      if not entry then return end
      local sid, dev = entry.session_id, entry.blocks.dev
      if not dev then fail("worktree has no dev pane registered") end

      -- Reuse a live forward that already targets this worktree's port block.
      local rex_bin = resolve_rex_bin(cfg)
      local url
      local seen = {}
      for _, f in ipairs(forwards(cfg, sid)) do
        seen[f.block_id] = true
        if not url and in_block(entry, forward_port(f)) and f.state ~= "orphaned" then
          url = "http://" .. f.listen
        end
      end

      if not url then
        -- `forward open` stays in the foreground, so start it detached: commands
        -- an action starts are stopped when it returns (docs: customize/actions)
        -- unless detach=true. The handle's wait(seconds) doubles as the poll delay.
        -- --no-open: the documented --url-only is stale on this server (spike).
        -- docs: reference/lua rex.exec.start ; reference/cli `rex forward open`
        local h, err = rex.exec.start(
          { rex_bin, "forward", "open", "--no-open", "--session", sid, dev }, { detach = true })
        if not h then fail("could not start rex forward: " .. tostring(err)) end
        for _ = 1, 20 do -- up to ~6s
          local done = h:wait(0.3) -- nil, "timeout" while it still runs
          for _, f in ipairs(forwards(cfg, sid)) do
            if not seen[f.block_id] and in_block(entry, forward_port(f)) then url = "http://" .. f.listen end
          end
          if url then break end
          if done then fail("rex forward open exited early: " .. tostring(done.stderr)) end
        end
        if not url then
          fail("no forward appeared. The dev pane needs exactly one listening port in "
            .. entry.port_base .. "-" .. (entry.port_base + entry.port_count - 1)
            .. " (check worktree_ports).")
        end
      end

      if args.open ~= false then
        local cmd = {}
        for _, a in ipairs(cfg.opener) do cmd[#cmd + 1] = a end
        cmd[#cmd + 1] = url
        -- UNTESTED: never opened a real browser in tests (opener = true there).
        local h, err = rex.exec.start(cmd, { detach = true })
        if not h then fail("could not run opener: " .. tostring(err)) end
      end
      return { slug = entry.slug, url = url }
    end,
  }
end

-- worktree_teardown --------------------------------------------------------

function M.teardown(cfg)
  return {
    name = "worktree_teardown",
    title = "Worktree: Teardown",
    description = "Close the panes, free the port block and DB name, and remove the worktree. Refuses if it has uncommitted, unpushed or gitignored files (discard_ignored=true deletes those).",
    category = "Worktrees",
    keywords = "remove delete close free cleanup",
    args = { slug = "string?", yes = "boolean?", discard_ignored = "boolean?" },
    run = function(ctx, args)
      local entry = choose_entry(cfg, args, "Tear down which worktree?")
      if not entry then return end

      -- Safety checks. A worktree already deleted by hand skips them. They run
      -- once before the prompt (fail fast) and again right before removal,
      -- because the prompt can stay open while an agent keeps writing.
      local function checks()
        local marker, marker_err, marker_code = io.open(entry.path .. "/.git", "r")
        if not marker then
          if registry.missing_file(marker_err, marker_code) then
            return false, {}
          end
          fail("cannot inspect worktree Git marker: " .. tostring(marker_err))
        end
        marker:close()
        local dirty, why = git.dirty(cfg, entry.path)
        if dirty == nil then fail("cannot read worktree status: " .. tostring(why)) end
        if dirty then fail("refusing: " .. entry.slug .. " has " .. why .. ". Commit or discard them first.") end
        -- entry.base was stored at creation; the worktree's own HEAD is never the base.
        local unpushed, uwhy = git.unpushed(cfg, entry.path, entry.repo, entry.base, entry.pr_head_sha)
        if unpushed then fail("refusing: " .. entry.slug .. " has unpushed work (" .. uwhy .. "). Push or merge it first.") end
        -- Ignored files (.env.local, SQLite files, node_modules) are not in
        -- `git status` but `git worktree remove` deletes them.
        local list, ierr = git.ignored(cfg, entry.path)
        if not list then fail("cannot list ignored files: " .. tostring(ierr)) end
        if #list > 0 and not args.discard_ignored then
          local shown = {}
          for i = 1, math.min(#list, 8) do shown[i] = list[i] end
          fail("refusing: " .. entry.slug .. " has " .. #list .. " gitignored path(s) that removal would delete: "
            .. table.concat(shown, ", ") .. (#list > 8 and ", ..." or "")
            .. ". Copy what you need, or pass discard_ignored=true to delete them.")
        end
        return true, list
      end

      if not args.yes then
        local _, ignored = checks()
        local ok = ui_pick{ title = "Remove " .. entry.slug .. "?", items = {
          { id = "no", title = "Cancel", icon = "clock" },
          { id = "yes", title = "Remove " .. entry.path .. ", close panes, free " .. entry.port_base .. "-"
              .. (entry.port_base + entry.port_count - 1) .. " and " .. entry.db_name
              .. (#ignored > 0 and (" (discards " .. #ignored .. " ignored path(s))") or ""), icon = "gear" },
        } }
        if ok ~= "yes" then return { cancelled = true } end
      end

      return registry.with_lock(cfg, function()
        local data = load_registry(cfg)
        if not registry.same_entry(data.entries[entry.slug], entry) then
          fail("retryable: registration changed after selecting '" .. entry.slug .. "'; select it again")
        end
        local pending, pending_err = registry.pending(cfg, entry.slug)
        if pending or pending_err then
          pending_recovery(entry.slug, pending_err or "teardown is blocked until the prior attempt is resolved")
        end
        local exists, ignored = checks()
        local result = { slug = entry.slug, closed = false, forwards_closed = {}, discarded_ignored = #ignored }

        -- 1. Worktree first. If git refuses, nothing else was touched: panes,
        --    window_id and the allocation all stay. The ignored-file check above
        --    is why plain `remove` (no --force) is enough: --force is never used.
        if exists then
          local r = git.remove_worktree(cfg, entry.repo, entry.path)
          if not r.ok then fail("git worktree remove failed, nothing closed, allocation kept: " .. r.stderr) end
        end

        -- 2. Free the allocation before closing the window: if this action runs in
        --    a pane of that window, closing it may kill the action (UNTESTED), and
        --    the registry must already be clean by then.
        data.entries[entry.slug] = nil
        assert(registry.save(cfg, data))
        result.freed = { port_base = entry.port_base, db_name = entry.db_name }
        result.note = "branch " .. entry.branch .. " was kept (git branch -d to delete it); database "
          .. entry.db_name .. " is NOT dropped, drop it before reusing this branch name"

        -- 3. Forwards whose target port is in the block (closing the pane does not close them).
        local ids = {}
        for _, f in ipairs(forwards(cfg, entry.session_id)) do
          if in_block(entry, forward_port(f)) then ids[#ids + 1] = f.block_id end
        end
        if #ids > 0 then
          local cmd = { resolve_rex_bin(cfg), "forward", "close", "--session", entry.session_id }
          for _, id in ipairs(ids) do cmd[#cmd + 1] = id end
          rex.exec(cmd) -- docs: reference/cli `rex forward close`
          result.forwards_closed = ids
        end

        -- 4. Panes last. docs: reference/lua rex.session.close_window (observed to close every block)
        if entry.window_id then
          local _, err = rex.session.close_window{ session_id = entry.session_id, window_id = entry.window_id }
          result.closed = err == nil
          result.close_error = err -- already-closed windows/sessions land here; not fatal
        end
        return result
      end)
    end,
  }
end

return M
