-- The four worktree actions. Each factory takes the resolved config and returns
-- a rex.action spec. Docs: customize/actions (spec, args, ctx), customize/ui
-- (rex.ui.input / rex.ui.pick; prompts only work inside an action's run).
--
-- UNTESTED against a live UI: every rex.ui prompt and the 30s action limit.
-- The smoke tests pass args so no prompt ever opens; see README "Untested".
local names = require("rex_worktree_ops.names")
local registry = require("rex_worktree_ops.registry")
local git = require("rex_worktree_ops.git")
local panes = require("rex_worktree_ops.panes")

local TERMINAL = "com.superlogical.terminal" -- block creator name (rex block types)

local M = {}

local function fail(msg) error(msg, 0) end -- docs: customize/actions (error(err, 0))

local function need_session(ctx)
  return ctx.session_id or fail("no session: run from a Rex pane or pass -s SESSION") -- docs: reference/lua (ctx fields)
end

local function load_registry(cfg)
  local data, err = registry.load(cfg)
  return data or fail(err)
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
  local slug = rex.ui.pick{ title = title, placeholder = "Filter worktrees", items = items }
  return slug and data.entries[slug]
end

-- Main repo for the action: args.repo, the pane's cwd, or cfg.repos.
local function resolve_repo(cfg, ctx, args)
  if args.repo then
    return git.main_repo(cfg, args.repo) or fail("not a git repository: " .. args.repo)
  end
  if ctx.block_id then
    -- docs: reference/lua rex.block.call ; terminal method `pwd` (rex api list)
    local r = rex.block.call(TERMINAL, "pwd", { block_id = ctx.block_id, session_id = ctx.session_id })
    local dir = r and names.pwd_to_path(r.pwd)
    local repo = dir and git.main_repo(cfg, dir)
    if repo then return repo end
  end
  if #cfg.repos == 1 then return cfg.repos[1] end
  if #cfg.repos > 1 then
    local items = {}
    for _, p in ipairs(cfg.repos) do items[#items + 1] = { id = p, title = p:match("[^/]+$"), subtitle = p, icon = "folder" } end
    local p = rex.ui.pick{ title = "Repository", items = items } -- docs: customize/ui (UNTESTED live)
    return p and (git.main_repo(cfg, p) or fail("not a git repository: " .. p))
  end
  fail("pane is not in a git repo; pass repo=PATH or set repos = {...} in setup{}")
end

-- Asks which branch or PR to use. Returns branch, mode ("new"|"existing") or nil.
local function ask_source(cfg, repo)
  -- docs: customize/ui rex.ui.pick / rex.ui.input (UNTESTED live)
  local kind = rex.ui.pick{ title = "New worktree", items = {
    { id = "new", title = "New branch", icon = "plus" },
    { id = "existing", title = "Existing branch", icon = "branch" },
    { id = "pr", title = "Pull request", icon = "link" },
  } }
  if not kind then return end
  if kind == "new" then
    local b = rex.ui.input{ title = "New branch name", placeholder = "feature/…", confirm = "Create" }
    if b and b ~= "" then return b, "new" end
  elseif kind == "existing" then
    local items = {}
    for _, b in ipairs(git.branches(cfg, repo)) do items[#items + 1] = { id = b, icon = "branch" } end
    local b = rex.ui.pick{ title = "Branch", placeholder = "Filter branches", items = items }
    if b then return b, "existing" end
  else
    local n = rex.ui.input{ title = "Pull request number", confirm = "Fetch" }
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
      local base = args.base or git.base_ref(cfg, repo)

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
      if mode == "pr" then
        local n = tonumber(branch:match("^pr:(%d+)$"))
        local fetched, r = git.fetch_pr(cfg, repo, n)
        if not r.ok then fail("git fetch of PR " .. n .. " failed: " .. r.stderr) end
        branch, mode = fetched, "existing"
      end

      -- 2. Reserve slug + ports + DB name. No yields between load and save, so
      --    concurrent actions cannot take the same block (see DESIGN.md).
      assert(registry.ensure_dir(cfg))
      local busy = registry.listening_ports()
      local data = load_registry(cfg)
      local slug = registry.unique_slug(data, names.slug(branch))
      local index, port_base = registry.allocate(cfg, data, busy)
      if not index then fail(port_base) end
      local entry = {
        slug = slug, repo = repo, path = worktree_path(cfg, repo, slug), branch = branch,
        base = base, index = index, port_base = port_base, port_count = cfg.port_block_size,
        db_name = names.db_name(slug), redis_db = index % 16, session_id = sid,
        blocks = {}, created_at = os.time(), status = "creating",
      }
      data.entries[slug] = entry
      assert(registry.save(cfg, data))

      local function release()
        local d = load_registry(cfg)
        d.entries[slug] = nil
        registry.save(cfg, d)
      end

      -- 3. The worktree itself.
      local r = git.add_worktree(cfg, repo, entry.path, branch, mode, base)
      if not r.ok then
        release()
        fail("git worktree add failed: " .. r.stderr)
      end

      -- 4. The window. docs: reference/lua rex.session.new_window
      local w, err = rex.session.new_window{
        session_id = sid, window_label = cfg.label_prefix .. "." .. slug,
        layout = panes.layout(cfg, entry), focus = args.focus,
      }
      if not w then
        release()
        git.remove_worktree(cfg, repo, entry.path)
        fail("could not open the window: " .. tostring(err))
      end
      for i, role in ipairs(panes.ROLES) do entry.blocks[role] = w.block_ids[i] end
      entry.window_id, entry.status = w.window_id, "ready"
      local d = load_registry(cfg)
      d.entries[slug] = entry
      assert(registry.save(cfg, d))

      return {
        slug = slug, path = entry.path, branch = branch, port_base = port_base,
        port_range_end = port_base + entry.port_count - 1, db_name = entry.db_name,
        window_id = w.window_id, blocks = entry.blocks,
      }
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
      local rows, items = {}, {}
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
            live = live, outside_block = outside,
          }
          rows[#rows + 1] = row
          items[#items + 1] = {
            id = e.slug, title = e.slug, icon = "server",
            subtitle = #parts > 0 and table.concat(parts, "  ") or "nothing listening",
            detail = e.port_base .. "-" .. row.port_range_end
              .. (#outside > 0 and " (outside block: " .. table.concat(outside, ",") .. ")" or ""),
          }
        end
      end
      if args.interactive ~= false and #items > 0 then
        -- Read-only display: the palette is the only UI surface (no panel API).
        rex.ui.pick{ title = "Worktree ports", items = items } -- docs: customize/ui (UNTESTED live)
      end
      return { worktrees = rows }
    end,
  }
end

-- worktree_preview ---------------------------------------------------------

local function forwards(sid)
  -- docs: reference/cli `rex forward ls --json` (shape observed on the live server)
  local r = rex.exec({ "rex", "forward", "ls", "--json", "--session", sid })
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
      local url
      local seen = {}
      for _, f in ipairs(forwards(sid)) do
        seen[f.block_id] = true
        if not url and in_block(entry, forward_port(f)) and f.state ~= "orphaned" then
          url = "http://" .. f.listen
        end
      end

      if not url then
        -- `forward open` stays in the foreground, so detach it with setsid -f.
        -- --no-open: the documented --url-only is stale on this server (spike).
        -- docs: reference/cli `rex forward open`
        local r, err = rex.exec({ "setsid", "-f", "rex", "forward", "open", "--no-open", "--session", sid, dev })
        if not r then fail("could not start rex forward: " .. tostring(err)) end
        for _ = 1, 20 do -- up to ~6s; rex.sleep is unavailable in config actions
          rex.exec({ "sleep", "0.3" })
          for _, f in ipairs(forwards(sid)) do
            if not seen[f.block_id] and in_block(entry, forward_port(f)) then url = "http://" .. f.listen end
          end
          if url then break end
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
        rex.exec({ "setsid", "-f", unpack(cmd) }) -- UNTESTED: never opened a browser in tests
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
    description = "Close the panes, free the port block and DB name, and remove the worktree. Refuses if it has uncommitted or unpushed work.",
    category = "Worktrees",
    keywords = "remove delete close free cleanup",
    args = { slug = "string?", yes = "boolean?" },
    run = function(ctx, args)
      local entry = choose_entry(cfg, args, "Tear down which worktree?")
      if not entry then return end
      local exists = io.open(entry.path .. "/.git", "r")
      if exists then exists:close() end

      -- Safety checks first; a worktree already deleted by hand skips them.
      if exists then
        local base = git.base_ref(cfg, entry.repo)
        local dirty, why = git.dirty(cfg, entry.path)
        if dirty == nil then fail("cannot read worktree status: " .. tostring(why)) end
        if dirty then fail("refusing: " .. entry.slug .. " has " .. why .. ". Commit or discard them first.") end
        local unpushed, uwhy = git.unpushed(cfg, entry.path, base)
        if unpushed then fail("refusing: " .. entry.slug .. " has unpushed work (" .. uwhy .. "). Push or merge it first.") end
      end

      if not args.yes then
        -- docs: customize/ui rex.ui.pick (UNTESTED live)
        local ok = rex.ui.pick{ title = "Remove " .. entry.slug .. "?", items = {
          { id = "no", title = "Cancel", icon = "clock" },
          { id = "yes", title = "Close panes, free " .. entry.port_base .. "-"
              .. (entry.port_base + entry.port_count - 1) .. " and " .. entry.db_name
              .. ", remove " .. entry.path, icon = "gear" },
        } }
        if ok ~= "yes" then return { cancelled = true } end
      end

      local result = { slug = entry.slug, closed = false, forwards_closed = {} }

      -- Panes. docs: reference/lua rex.session.close_window (observed to close every block)
      if entry.window_id then
        local _, err = rex.session.close_window{ session_id = entry.session_id, window_id = entry.window_id }
        result.closed = err == nil
        result.close_error = err -- already-closed windows/sessions land here; not fatal
      end

      -- Forwards whose target port is in the block (closing the pane does not close them).
      local ids = {}
      for _, f in ipairs(forwards(entry.session_id)) do
        if in_block(entry, forward_port(f)) then ids[#ids + 1] = f.block_id end
      end
      if #ids > 0 then
        local cmd = { "rex", "forward", "close", "--session", entry.session_id }
        for _, id in ipairs(ids) do cmd[#cmd + 1] = id end
        rex.exec(cmd) -- docs: reference/cli `rex forward close`
        result.forwards_closed = ids
      end

      -- Worktree. Fails (and keeps the allocation) if git still objects.
      if exists then
        local r = git.remove_worktree(cfg, entry.repo, entry.path)
        if not r.ok then fail("git worktree remove failed, allocation kept: " .. r.stderr) end
      end

      -- Free the allocation: no yields between load and save.
      local data = load_registry(cfg)
      data.entries[entry.slug] = nil
      assert(registry.save(cfg, data))
      result.freed = { port_base = entry.port_base, db_name = entry.db_name }
      result.note = "branch " .. entry.branch .. " was kept; delete it with git branch -d if you are done"
      return result
    end,
  }
end

return M
