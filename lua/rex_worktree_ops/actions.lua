-- Each worktree action factory takes the resolved config and returns
-- a rex.action spec. Docs: customize/actions (spec, args, ctx), customize/ui
-- (rex.ui.input / rex.ui.pick; prompts only work inside an action's run).
--
-- UNTESTED against a live UI: every rex.ui prompt. Under `rex do` on Rex 1.0.1 a
-- creation slower than the 30s action limit completes (test/e2e_rex.py slow_creation).
-- The smoke tests pass args so no prompt ever opens; see README "Untested".
local names = require("rex_worktree_ops.names")
local config = require("rex_worktree_ops.config")
local database = require("rex_worktree_ops.database")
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
  if type(result) ~= "table" then return nil, err or "malformed session.list response" end
  if result.sessions == nil then return {} end
  local ids = index_ids(result.sessions, "session_id")
  return ids or nil, err or "malformed session.list response"
end

local function view_windows(sid)
  local view, err = attempt(rex.session.view, { session_id = sid })
  if not view then return nil, err or "session view failed", true end
  if type(view) ~= "table" or view.session_id ~= sid then
    return nil, "malformed session.view response"
  end
  if view.windows == nil then return {} end
  local windows = index_ids(view.windows, "window_id")
  return windows or nil, "malformed session.view response"
end

-- Which session each open window is in now. `rex window move` keeps window and
-- block IDs but changes the session, so a recorded session can be out of date.
-- Attaching also matters: Rex refuses block and window calls to a session this
-- action's connection is not attached to. Returns the map, plus an error when
-- some session could not be read.
local function window_sessions()
  local ids, problem = sessions()
  if not ids then return nil, problem end
  local attached, attach_err = attempt(rex.call, "session.attach_all", { event_scope = "session" })
  if type(attached) ~= "table" then return nil, attach_err or "session.attach_all failed" end
  local found, incomplete = {}, nil
  for sid in pairs(ids) do
    local windows, err = view_windows(sid)
    for window_id in pairs(windows or {}) do found[window_id] = sid end
    if not windows then incomplete = err end
  end
  return found, incomplete
end

local function current_session(found, entry)
  return found and entry.window_id and found[entry.window_id] or entry.session_id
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

-- Directories the invoking pane reports, best first. A shell that is logged in
-- elsewhere reports that machine's path, which must not be looked up here;
-- then the list is empty and the second result names the host.
local function pane_dirs(ctx)
  local dirs = {}
  if not ctx.block_id then return dirs end
  local target = { block_id = ctx.block_id, session_id = ctx.session_id }
  -- docs: reference/lua rex.block.call ; terminal methods `pwd` and `process`
  local ok, r = pcall(rex.block.call, TERMINAL, "pwd", target)
  local pwd = ok and type(r) == "table" and r.pwd
  local host = names.pwd_host(pwd)
  if host then
    local here = rex.exec({ "uname", "-n" }, { timeout = 5 })
    local function short(name) return (name or ""):lower():match("^[^%s.]*") end
    if here and here.ok and short(here.stdout) ~= short(host) then return dirs, host end
  end
  dirs[1] = pwd and names.pwd_to_path(pwd) or nil
  local pok, process = pcall(rex.block.call, TERMINAL, "process", target)
  local foreground = pok and type(process) == "table" and process.foreground
  if type(foreground) == "table" and is_string(foreground.cwd) then dirs[#dirs + 1] = foreground.cwd end
  return dirs
end

-- Main repo for the action: args.repo, the pane's cwd, or cfg.repos.
local function resolve_repo(cfg, ctx, args)
  if args.repo then
    local path = config.expand_home(args.repo)
    if path:sub(1, 1) ~= "/" then
      -- git would resolve it from the Rex server's directory.
      local dir = pane_dirs(ctx)[1]
      if not dir then fail("repo=" .. args.repo .. " is relative and the pane's directory is unknown; pass an absolute path") end
      path = dir .. "/" .. path
    end
    return git.main_repo(cfg, path) or fail("not a git repository: " .. args.repo)
  end
  local dirs, host = pane_dirs(ctx)
  for _, dir in ipairs(dirs) do
    local repo = git.main_repo(cfg, dir)
    if repo then return repo end
  end
  if #cfg.repos == 1 then
    return git.main_repo(cfg, cfg.repos[1]) or fail("not a git repository: " .. cfg.repos[1])
  end
  if #cfg.repos > 1 then
    local items = {}
    for _, p in ipairs(cfg.repos) do items[#items + 1] = { id = p, title = p:match("[^/]+$"), subtitle = p, icon = "folder" } end
    local p = ui_pick{ title = "Repository", items = items } -- docs: customize/ui (UNTESTED live)
    return p and (git.main_repo(cfg, p) or fail("not a git repository: " .. p))
  end
  if host then fail("pane is on another machine (" .. host .. "); pass repo=PATH for a repository on this one") end
  fail("pane is not in a git repo; pass repo=PATH or set repos = {...} in setup{}")
end

-- Asks which branch or PR to use. Returns branch, mode ("new"|"existing") or nil.
-- Digits only: "-1", "1e30" or "0x1F" must not reach the fetch refspec.
local function pr_number(value)
  if type(value) == "number" and value >= 1 and value < 2 ^ 31 and value % 1 == 0 then
    return ("%d"):format(value)
  end
  if type(value) == "string" then
    local digits = value:match("^%s*0*(%d+)%s*$")
    if digits and #digits <= 9 and digits ~= "0" then return digits end
  end
  fail("pr must be a positive pull request number")
end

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
    if not b or b == "" then return end
    -- `add -b` would refuse a local name, and for an origin-only name would
    -- start an unrelated branch from the base that cannot be pushed to it.
    local mode = git.branch_mode(cfg, repo, b)
    if mode ~= "new" then
      fail("branch '" .. b .. (mode == "remote" and "' exists on origin" or "' already exists")
        .. "; pick 'Existing branch' or another name")
    end
    return b, "new"
  elseif kind == "existing" then
    local items = {}
    for _, b in ipairs(git.branches(cfg, repo)) do items[#items + 1] = { id = b, icon = "branch" } end
    if #items == 0 then fail("no branches found in " .. repo) end
    local b = ui_pick{ title = "Branch", placeholder = "Filter branches", items = items }
    if b then return b, "existing" end
  else
    local n = ui_input{ title = "Pull request number", confirm = "Fetch" }
    if n == nil or n == "" then return end
    return "pr:" .. pr_number(n), "pr"
  end
end

-- `git worktree add -b` creates the branch before the checkout, and neither a
-- failed checkout nor `git worktree remove` deletes it again.
local function kept_branch(cfg, repo, branch, mode)
  if (mode ~= "new" and mode ~= "remote") or git.branch_mode(cfg, repo, branch) ~= "existing" then return "" end
  return ". The new branch " .. branch .. " was kept (git branch -d " .. branch .. " deletes it)"
end

-- A relative root is joined to the repo, which is where `git -C <repo>
-- worktree add` creates it. Saved paths must be absolute: later checks run
-- from the Rex server's working directory.
-- Symlinks are resolved because that is the spelling Git records, and later
-- checks compare the two.
local function worktree_root(cfg, repo)
  local root = cfg.worktree_root or (repo .. "-worktrees")
  if root:sub(1, 1) ~= "/" then root = repo .. "/" .. root end
  local created = rex.exec({ "mkdir", "-p", root }, { timeout = cfg.git_timeout })
  if not created or not created.ok then fail("cannot prepare the worktree root: " .. root) end
  local resolved = rex.exec({ "pwd", "-P" }, { cwd = root, timeout = cfg.git_timeout })
  if not resolved or not resolved.ok or resolved.stdout:sub(1, 1) ~= "/" then
    fail("cannot resolve the worktree root: " .. root)
  end
  return (resolved.stdout:gsub("\n$", ""):gsub("/$", ""))
end

local function lifecycle_error(entry, phase, disposition, detail)
  return ("%s (database %s, disposition %s), phase %s: %s")
    :format(entry.slug, entry.db_name, disposition, phase, tostring(detail))
end

local function update_entry(cfg, entry, phase, disposition, change)
  local updated, err = registry.update(cfg, entry, change)
  if not updated then fail(lifecycle_error(entry, phase, disposition, "registry save or claim check failed: " .. tostring(err))) end
  return updated
end

local function clear_claim(entry)
  entry.operation_token = nil
  return entry
end

local function release_entry()
  return nil
end

local function check_claim(cfg, entry, phase, disposition)
  local owned, err = registry.owned(cfg, entry)
  if not owned then fail(lifecycle_error(entry, phase, disposition, err)) end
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
      if args.pr ~= nil then
        branch, mode = "pr:" .. pr_number(args.pr), "pr"
      elseif args.branch then
        branch = args.branch
        mode = git.branch_mode(cfg, repo, branch)
      else
        branch, mode = ask_source(cfg, repo)
        if not branch then return end
        if mode == "existing" then mode = git.branch_mode(cfg, repo, branch) end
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
      -- Git parses options after positionals: `worktree add <path> --detach`
      -- or a base of --lock would change what gets created.
      if branch:sub(1, 1) == "-" then fail("refusing branch '" .. branch .. "': a leading '-' reads as a git option") end
      if base and base:sub(1, 1) == "-" then
        fail("refusing base '" .. base .. "': a leading '-' reads as a git option")
      end
      -- Rex carries arguments as UTF-8 and substitutes U+FFFD for bytes that are
      -- not: the name that arrived is then not the one that was typed.
      for name, value in pairs({ branch = branch, base = base, repo = args.repo }) do
        if value:find("\239\191\189", 1, true) then
          fail("refusing " .. name .. " '" .. value .. "': it holds the Unicode replacement character, so Rex could not"
            .. " pass the original bytes. Rename the ref or path to valid UTF-8.")
        end
      end

      if mode == "new" then
        local shadowed = git.shadowed_ref(cfg, repo, branch)
        if shadowed then
          fail("refusing branch '" .. branch .. "': it would shadow " .. shadowed
            .. " and make that name ambiguous. Pick another branch name"
            .. (shadowed:find("^refs/remotes/origin/") and ", or pass the branch without the origin/ prefix." or "."))
        end
      end
      if (not cfg.worktree_root or cfg.worktree_root:sub(1, 1) ~= "/") and git.detached_git_dir(cfg, repo) then
        fail("this repository keeps its git directory apart from its checkout (a submodule or --separate-git-dir), at "
          .. repo .. ". Set an absolute worktree_root in setup{} so worktrees are not created inside it.")
      end

      local hooks = config.database_hooks_for(cfg, repo)
      local managed = hooks and hooks.setup ~= nil
      if not hooks then
        -- Keys are compared as written. One that reaches this repository
        -- through a symlink would be skipped in silence.
        for key in pairs(cfg.database_hooks) do
          if git.main_repo(cfg, key) == repo then
            fail("database_hooks key " .. key .. " is another spelling of this repository; use " .. repo)
          end
        end
      end
      local unavailable = database.unavailable(cfg, repo)
      if unavailable then fail(unavailable .. "; nothing was created") end
      local root = worktree_root(cfg, repo)
      local registration_id, token = assert(registry.new_id()), assert(registry.new_id())
      local busy = registry.listening_ports()
      return registry.with_lock(cfg, function()
        local data = load_registry(cfg)
        registry.reap_stale(data, os.time(), cfg.stale_creating_seconds, function(stale)
          return type(stale.repo) == "string" and git.check_removed(cfg, stale.repo, stale.path) == true
        end)
        local slug = registry.unique_slug(data, names.slug(branch))
        local index, port_base = registry.allocate(cfg, data, busy)
        if not index then fail(port_base) end
        local warnings = {}
        local ew = config.ephemeral_warning(cfg)
        if ew then warnings[#warnings + 1] = ew end
        if index >= 16 then
          warnings[#warnings + 1] = ("block index %d: REDIS_DB (index mod 16) = %d is shared with worktree %d;"
            .. " isolation there relies on REDIS_PREFIX alone"):format(index, index % 16, index - 16)
        end
        local entry = {
          slug = slug, repo = repo, path = root .. "/" .. slug, branch = branch,
          base = base, index = index, port_base = port_base, port_count = cfg.port_block_size,
          db_name = names.db_name(slug), redis_db = index % 16, session_id = sid,
          blocks = {}, created_at = os.time(), status = "creating", pr_head_sha = pr_head_sha,
          registration_id = registration_id, operation_token = token, phase = "git_add",
        }
        if managed then
          entry.database_setup = true
          if hooks.teardown then
            entry.teardown_argv = { unpack(hooks.teardown) }
          end
        end
        -- Checked before reserving anything, so that a listing afterwards can
        -- only mean this action's own checkout.
        local unlisted, listed_err = git.check_removed(cfg, repo, entry.path)
        if not unlisted then
          fail("cannot create a worktree at " .. entry.path .. ": " .. tostring(listed_err)
            .. ". Remove it with git worktree remove (or git worktree prune if its directory is gone), or use another branch name.")
        end
        local occupied = not registry.path_absent(entry.path)
        local layout = panes.layout(cfg, entry)
        data.entries[slug] = entry
        assert(registry.save(cfg, data))

        local disposition = managed and "setup pending" or "retained"
        local ran, r = pcall(git.add_worktree, cfg, repo, entry.path, branch, mode, base)
        if not ran or not r or not r.ok then
          if ran and r and git.definite_refusal(r) then
            local detail = "git worktree add failed: " .. r.stderr
            local none = git.check_removed(cfg, repo, entry.path)
            if not none then
              -- A failing post-checkout hook leaves a complete worktree behind.
              local undone, result = pcall(git.remove_worktree, cfg, repo, entry.path)
              none = undone and result and result.ok and git.check_removed(cfg, repo, entry.path)
              if none then
                detail = detail .. ". Git created the worktree first, so it was removed again; branch "
                  .. branch .. " was kept"
              elseif not managed then
                update_entry(cfg, entry, "git_add", disposition, clear_claim)
                fail(lifecycle_error(entry, "git_add", disposition, detail
                  .. ". Git created the worktree anyway. Run worktree_teardown for this registration."))
              end
            end
            -- No hook has run at this phase, so a managed repository can
            -- release too: Git refused and does not list the path.
            if none and (occupied or registry.path_absent(entry.path)) then
              update_entry(cfg, entry, "git_add", disposition, release_entry)
              fail(lifecycle_error(entry, "git_add", disposition, detail .. kept_branch(cfg, repo, branch, mode)))
            end
          end
          fail(lifecycle_error(entry, "git_add", disposition,
            "Git creation may have acted. Inspect the saved path and registration before releasing the allocation."))
        end

        local setup
        if managed then
          local marker, marker_err = git.registration_marker(cfg, repo, entry.path)
          if not marker then fail(lifecycle_error(entry, "marker", disposition, marker_err)) end
          check_claim(cfg, entry, "marker", disposition)
          local written, write_err = registry.write_file(marker, registration_id .. "\n")
          if not written then fail(lifecycle_error(entry, "marker", disposition, write_err)) end
          entry = update_entry(cfg, entry, "setup", disposition, function(current)
            current.phase = "setup_pending"
            return current
          end)
          local setup_err
          setup, setup_err = database.setup(cfg, entry, registration_id)
          if not setup then
            fail(lifecycle_error(entry, "setup", "uncertain",
              setup_err .. ". Inspect the saved registration and verify ownership manually before cleanup."))
          end
          disposition = setup.status == "created" and "owned" or "retained"
        end
        entry = update_entry(cfg, entry, "setup result", disposition, function(current)
          current.phase = "panes_pending"
          if setup then
            current.database_status = setup.status
            current.database_receipt = setup.receipt
          end
          return current
        end)

        -- An interrupted call leaves its operation claim intact.
        local opened, w, err = pcall(function()
          return rex.session.new_window{
            session_id = sid, window_label = cfg.label_prefix .. "." .. slug,
            layout = layout, focus = args.focus,
          }
        end)
        if not opened then
          fail(lifecycle_error(entry, "panes", disposition,
            "window startup was interrupted. Inspect the window and saved registration before recovery."))
        end
        if not w then
          local detail = "could not open the window: " .. tostring(err)
          if not managed then
            check_claim(cfg, entry, "panes", disposition)
            local removed, result = pcall(git.remove_worktree, cfg, repo, entry.path)
            if removed and result and result.ok then
              update_entry(cfg, entry, "panes", disposition, release_entry)
              fail(lifecycle_error(entry, "panes", disposition, detail .. kept_branch(cfg, repo, branch, mode)))
            end
            if removed and result and git.definite_refusal(result) then
              update_entry(cfg, entry, "panes", disposition, clear_claim)
              fail(lifecycle_error(entry, "panes", disposition,
                detail .. ". Git refused rollback: " .. result.stderr .. ". Run worktree_teardown after resolving it."))
            end
            fail(lifecycle_error(entry, "panes", disposition, detail
              .. ". Git rollback is uncertain. See recovery in docs/RELEASING.md."))
          end
          update_entry(cfg, entry, "panes", disposition, clear_claim)
          fail(lifecycle_error(entry, "panes", disposition, detail .. ". Run worktree_teardown for this registration."))
        end

        local blocks, why = block_roles(w)
        if not blocks then
          update_entry(cfg, entry, "panes", disposition, function(current)
            if type(w) == "table" and is_string(w.window_id) then current.window_id = w.window_id end
            return clear_claim(current)
          end)
          fail(lifecycle_error(entry, "panes", disposition, "invalid Rex window response: " .. why))
        end
        entry = update_entry(cfg, entry, "panes", disposition, function(current)
          current.blocks = blocks
          current.window_id, current.status, current.phase = w.window_id, "ready", "ready"
          return clear_claim(current)
        end)

        return {
          slug = slug, path = entry.path, branch = branch, port_base = port_base,
          port_range_end = port_base + entry.port_count - 1, db_name = entry.db_name,
          window_id = w.window_id, blocks = entry.blocks, warnings = warnings,
          database_disposition = disposition,
        }
      end)
    end,
  }
end

local function database_effect(cfg, entry)
  if not entry.database_setup then return "retained" end
  if entry.phase ~= "ready" and entry.phase ~= "panes_pending"
    and entry.phase ~= "git_removed" and entry.phase ~= "database_finished" then
    return nil, "setup or Git creation is uncertain. Verify the saved registration and recover manually"
  end
  if entry.database_status == "unowned" and not entry.database_receipt then return "retained" end
  if entry.database_status ~= "created" or type(entry.database_receipt) ~= "string"
    or entry.database_receipt == "" or entry.database_receipt:find("%z")
    or not entry.registration_id then
    return nil, "ownership evidence is incomplete. Verify the saved registration and recover manually"
  end
  if not entry.teardown_argv then return "retained" end
  if entry.phase == "database_finished" then return "dropped" end
  local hooks = config.database_hooks_for(cfg, entry.repo)
  if not hooks or not hooks.teardown or not registry.same_entry(entry.teardown_argv, hooks.teardown) then
    return nil, "database teardown command changed. Restore the saved command before retrying"
  end
  return "drop"
end

local function check_marker(cfg, entry)
  if not is_string(entry.registration_id) then fail("missing database registration ID") end
  local marker, err = git.registration_marker(cfg, entry.repo, entry.path)
  if not marker then fail("cannot verify the saved worktree: " .. tostring(err)) end
  local f = io.open(marker, "rb")
  if not f then fail("worktree registration marker is missing") end
  local owner = f:read("*a")
  if not f:close() or owner ~= entry.registration_id .. "\n" then
    fail("worktree registration marker does not match the saved registration")
  end
end

-- worktree_open ------------------------------------------------------------

local function require_ready(entry, slug)
  if entry.status ~= "ready" or entry.operation_token or (entry.phase and entry.phase ~= "ready") then fail("worktree '" .. slug .. "' is not ready; inspect its registration") end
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

-- Session holding the recorded window, false if it is gone, or nil and why it
-- cannot be told.
local function recorded_window_session(entry, invoking_sid)
  local ids, problem = sessions()
  if not ids then return nil, problem end
  if ids[entry.session_id] then
    if entry.session_id ~= invoking_sid then
      local attached, err = attempt(rex.call, "session.attach_all", { event_scope = "session" })
      if type(attached) ~= "table" then return nil, err or "session.attach_all failed" end
    end
    local windows, err, view_failed = view_windows(entry.session_id)
    if windows and windows[entry.window_id] then return entry.session_id end
    if not windows then
      local fresh = view_failed and sessions()
      if not fresh or fresh[entry.session_id] then return nil, err end
    end
  end
  local found, err = window_sessions()
  if not found then return nil, err end
  if found[entry.window_id] then return found[entry.window_id] end
  if err then return nil, err end
  return false
end

local function pending_recovery(slug, problem)
  fail("retryable: reopen of '" .. slug .. "' needs inspection (" .. tostring(problem)
    .. "); see Pending reopen recovery in docs/REFERENCE.md")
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

        if entry.database_setup then
          local effect, err = database_effect(cfg, entry)
          if not effect then fail(err) end
          check_marker(cfg, entry)
        end

        local live, lookup_err = recorded_window_session(entry, sid)
        if live == nil then fail("retryable: cannot confirm the recorded Rex window: " .. tostring(lookup_err)) end
        local pending, pending_err = registry.pending(cfg, slug)
        if pending_err then pending_recovery(slug, pending_err) end
        if live then
          if pending and pending.slug == slug and pending.session_id == entry.session_id
            and pending.window_id == entry.window_id then clear_pending(cfg, slug) end
          if live ~= entry.session_id then
            local data = load_registry(cfg)
            entry = data.entries[slug]
            entry.session_id = live
            assert(registry.save(cfg, data))
          end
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
local function pane_ports(sid, block_id)
  -- docs: reference/lua rex.block.call ; terminal method `ports`
  local r, err = attempt(function()
    return rex.block.call(TERMINAL, "ports", { block_id = block_id, session_id = sid })
  end)
  if type(r) ~= "table" then return nil, tostring(err) end
  local list, seen = {}, {}
  for _, p in ipairs(r.ports or {}) do -- one row per address: 127.0.0.1 and ::1 repeat a port
    if not seen[p.port] then list[#list + 1] = p.port end
    seen[p.port] = true
  end
  table.sort(list)
  return list, r.status
end

local function live_ports(entry, sid)
  local live, bad = {}, {}
  for _, role in ipairs(panes.ROLES) do
    local id = entry.blocks[role]
    if id then
      local list, status = pane_ports(sid, id)
      if list then
        live[role] = { status = status, ports = list }
        for _, p in ipairs(list) do
          if p < entry.port_base or p >= entry.port_base + entry.port_count then bad[#bad + 1] = p end
        end
      else
        live[role] = { status = "unavailable", error = status, ports = {} }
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
    run = function(_, args)
      local data = load_registry(cfg)
      local rows, items, ui_note = {}, {}, nil
      local found = next(data.entries) and window_sessions()
      for _, e in ipairs(registry.list(data)) do
        if not args.slug or args.slug == e.slug then
          local live, outside = live_ports(e, current_session(found, e))
          local parts, unavailable = {}, false
          for _, role in ipairs(panes.ROLES) do
            local l = live[role]
            unavailable = unavailable or (l and l.status == "unavailable")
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
            subtitle = e.status == "creating" and "creating (incomplete; see recovery in docs/RELEASING.md)"
              or (#parts > 0 and table.concat(parts, "  "))
              or (unavailable and "panes not available (closed?)" or "nothing listening"),
            detail = e.port_base .. "-" .. row.port_range_end
              .. (#outside > 0 and " (outside block: " .. table.concat(outside, ",") .. ")" or ""),
          }
        end
      end
      if #rows == 0 and args.slug then fail("no registered worktree '" .. args.slug .. "'") end
      if args.interactive ~= false then
        if #items == 0 then fail("no registered worktrees") end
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

-- Environment for a spawned rex CLI. Without it the CLI talks to the default
-- local server, which need not be the one running this action.
local function rex_env()
  local status = attempt(function() return rex.call("server.status") end)
  local listeners = type(status) == "table" and status.listeners
  for _, listener in ipairs(type(listeners) == "table" and listeners or {}) do
    if listener.primary and is_string(listener.endpoint) then return { REX_SERVER = listener.endpoint } end
  end
end

local function forwards(sid, rex_bin, env)
  -- docs: reference/cli `rex forward ls --json` (shape observed on the live server)
  local r = rex.exec({ rex_bin, "forward", "ls", "--json", "--session", sid }, { env = env })
  if not r or not r.ok then return {} end
  local ok, d = pcall(rex.json.decode, r.stdout)
  return ok and type(d) == "table" and d.forwards or {}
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
    run = function(_, args)
      local entry = choose_entry(cfg, args, "Preview which worktree?")
      if not entry then return end
      local sid, dev = current_session(window_sessions(), entry), entry.blocks.dev
      if not dev then fail("worktree has no dev pane registered") end
      local block = entry.port_base .. "-" .. (entry.port_base + entry.port_count - 1)

      local ports, ports_err = pane_ports(sid, dev)
      if not ports then
        fail("cannot read the dev pane of '" .. entry.slug .. "' (" .. ports_err
          .. "). If its window is closed, run worktree_open slug=" .. entry.slug
          .. " first; if only the dev pane was closed, close the window (rex window close) and then run worktree_open.")
      end
      local usable = {}
      for _, port in ipairs(ports) do
        if in_block(entry, port) then usable[port] = true end
      end
      if not next(usable) then
        fail(#ports == 0 and ("nothing is listening in the dev pane yet; it needs one port in " .. block)
          or ("the dev pane listens on " .. table.concat(ports, ", ") .. ", outside its block " .. block
            .. "; start the server on $PORT"))
      end

      -- Reuse a live forward, but only to a port the dev pane still listens on.
      local rex_bin, env = resolve_rex_bin(cfg), rex_env()
      local url
      local seen = {}
      for _, f in ipairs(forwards(sid, rex_bin, env)) do
        seen[f.block_id or ""] = true
        -- "away" means the client carrying the forward is gone for now: its
        -- listener is closed, so the URL would refuse connections.
        if not url and usable[forward_port(f) or 0] and (f.state == nil or f.state == "active") then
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
          { rex_bin, "forward", "open", "--no-open", "--session", sid, dev }, { detach = true, env = env })
        if not h then fail("could not start rex forward: " .. tostring(err)) end
        for _ = 1, 20 do -- up to ~6s
          local done = h:wait(0.3) -- nil, "timeout" while it still runs
          for _, f in ipairs(forwards(sid, rex_bin, env)) do
            if not seen[f.block_id or ""] and usable[forward_port(f) or 0] then url = "http://" .. f.listen end
          end
          if url then break end
          if done then fail("rex forward open exited early: " .. tostring(done.stderr)) end
        end
        if not url then
          pcall(function() h:kill() end) -- detached: it would outlive this failure
          fail("no forward appeared. The dev pane needs exactly one listening port in " .. block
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

local function check_removed(cfg, entry)
  local function check_path()
    if not registry.path_absent(entry.path) then
      fail("saved worktree path exists or its absence cannot be verified")
    end
  end
  check_path()
  local ok, err = git.check_removed(cfg, entry.repo, entry.path)
  if not ok then fail(err) end
  check_path()
end

local function check_worktree(cfg, entry, args)
  if entry.phase == "git_removed" or entry.phase == "database_finished" then
    if entry.database_setup then check_removed(cfg, entry) end
    return false, {}
  end
  -- A relative path would be tested against the Rex server's working
  -- directory and read as "already gone" while the checkout still exists.
  if type(entry.path) ~= "string" or entry.path:sub(1, 1) ~= "/" then
    fail("refusing: " .. entry.slug .. " has a saved path that is not absolute ("
      .. tostring(entry.path) .. "). Earlier versions saved a relative worktree_root as given; the checkout"
      .. " is normally at " .. tostring(entry.repo) .. "/" .. tostring(entry.path)
      .. ". Set the entry's path to its absolute location in the registry, then retry.")
  end
  if not entry.database_setup and registry.path_absent(entry.path .. "/.git") then
    return false, {}
  end

  local dirty, why = git.dirty(cfg, entry.path)
  if dirty == nil then fail("cannot read worktree status: " .. tostring(why)) end
  if dirty then fail("refusing: " .. entry.slug .. " has " .. why .. ". Commit or discard them first.") end
  local hidden, herr = git.hidden_edits(cfg, entry.path)
  if not hidden then fail("cannot check files hidden from git status: " .. tostring(herr)) end
  if #hidden > 0 then
    fail("refusing: " .. entry.slug .. " has " .. #hidden .. " edited file(s) that skip-worktree or assume-unchanged"
      .. " hides from git status: " .. table.concat(hidden, ", ", 1, math.min(#hidden, 8))
      .. (#hidden > 8 and ", ..." or "") .. ". Save or restore them first.")
  end
  -- A base of HEAD (worktree_new base=HEAD) names no fixed commit and no
  -- base_ref setting could ever replace it, so it counts as no recorded base.
  local base = entry.base ~= "HEAD" and entry.base or git.base_ref(cfg, entry.repo)
  local unpushed, uwhy = git.unpushed(cfg, entry.path, entry.repo, base, entry.pr_head_sha)
  if unpushed then fail("refusing: " .. entry.slug .. " has unpushed work (" .. uwhy .. "). Push or merge it first.") end
  local ignored, ierr = git.ignored(cfg, entry.path)
  if not ignored then fail("cannot list ignored files: " .. tostring(ierr)) end
  if #ignored > 0 and not args.discard_ignored then
    local shown = {}
    for i = 1, math.min(#ignored, 8) do shown[i] = ignored[i] end
    fail("refusing: " .. entry.slug .. " has " .. #ignored .. " gitignored path(s) that removal would delete: "
      .. table.concat(shown, ", ") .. (#ignored > 8 and ", ..." or "")
      .. ". Copy what you need, or pass discard_ignored=true to delete them.")
  end

  if entry.database_setup then
    check_marker(cfg, entry)
  else
    local main = git.main_repo(cfg, entry.repo)
    if not main or git.main_repo(cfg, entry.path) ~= main then
      fail("worktree does not belong to the saved repository")
    end
  end
  return true, ignored
end

function M.teardown(cfg)
  return {
    name = "worktree_teardown",
    title = "Worktree: Teardown",
    description = "Close the panes, free the port block and DB name, and remove the worktree. Refuses if it has uncommitted, unpushed or gitignored files (discard_ignored=true deletes those).",
    category = "Worktrees",
    keywords = "remove delete close free cleanup",
    args = { slug = "string?", yes = "boolean?", discard_ignored = "boolean?" },
    run = function(_, args)
      local entry = choose_entry(cfg, args, "Tear down which worktree?")
      if not entry then return end
      if entry.operation_token then
        fail(lifecycle_error(entry, entry.phase or "operation", "unchanged",
          "an operation holds this registration. If it was interrupted, verify it has stopped before recovery."))
      end
      local effect, effect_err = database_effect(cfg, entry)
      if not effect then fail(lifecycle_error(entry, "preflight", "unchanged", effect_err)) end
      if effect == "drop" then
        local unavailable = database.unavailable(cfg, entry.repo, "teardown")
        if unavailable then fail(lifecycle_error(entry, "preflight", "unchanged", unavailable)) end
      end
      local function preflight(phase)
        local ok, exists, ignored = pcall(check_worktree, cfg, entry, args)
        if not ok then fail(lifecycle_error(entry, phase, effect, exists)) end
        return exists, ignored
      end

      local confirmed
      if not args.yes then
        local ignored
        confirmed, ignored = preflight("preflight")
        local db_text = ", release database allocation " .. entry.db_name .. " (keep database)"
        if effect == "drop" then db_text = ", drop owned database " .. entry.db_name end
        if effect == "dropped" then db_text = ", release allocation for removed database " .. entry.db_name end
        local selected = ui_pick{ title = "Remove " .. entry.slug .. "?", items = {
          { id = "no", title = "Cancel", icon = "clock" },
          { id = "yes", title = "Remove " .. entry.path .. ", close panes, free " .. entry.port_base .. "-"
              .. (entry.port_base + entry.port_count - 1) .. db_text
              .. (#ignored > 0 and (" (discards " .. #ignored .. " ignored path(s))") or ""), icon = "gear" },
        } }
        if selected ~= "yes" then return { cancelled = true } end
      end

      local found = window_sessions()
      local sid = current_session(found, entry)
      local result = registry.with_lock(cfg, function()
        local pending, pending_err = registry.pending(cfg, entry.slug)
        if pending or pending_err then
          pending_recovery(entry.slug, pending_err or "teardown is blocked until the prior attempt is resolved")
        end
        local exists = preflight(args.yes and "preflight" or "recheck")
        if confirmed ~= nil and confirmed ~= exists then
          fail("worktree state changed during confirmation. Start teardown again.")
        end
        local legacy_id = entry.registration_id or assert(registry.new_id())
        local claimed, claim_err = registry.claim(cfg, entry, legacy_id, assert(registry.new_id()))
        if not claimed then fail(lifecycle_error(entry, "claim", effect, claim_err)) end
        entry = claimed
        local function stop(phase, detail)
          update_entry(cfg, entry, phase, effect, clear_claim)
          fail(lifecycle_error(entry, phase, effect, detail))
        end

        local rechecked, still_exists, current_ignored = pcall(check_worktree, cfg, entry, args)
        if not rechecked then stop("recheck", still_exists) end
        if still_exists ~= exists or database_effect(cfg, entry) ~= effect then
          stop("recheck", "worktree state or database disposition changed. Start teardown again.")
        end
        check_claim(cfg, entry, "recheck", effect)
        local result = { slug = entry.slug, closed = false, forwards_closed = {},
          discarded_ignored = exists and #current_ignored or entry.discarded_ignored or 0 }
        if exists then
          local ran, r = pcall(git.remove_worktree, cfg, entry.repo, entry.path)
          if not ran or not r or not r.ok then
            if not ran or not r or not git.definite_refusal(r) then
              fail(lifecycle_error(entry, "git_remove", effect,
                "Git removal is uncertain. Verify the saved worktree manually before recovery."))
            end
            -- Git drops its record even when it could not delete every file
            -- (say, root-owned ones a container wrote). That is a removal.
            if not git.check_removed(cfg, entry.repo, entry.path) then
              stop("git_remove", "git worktree remove failed, nothing closed, allocation kept: " .. r.stderr
                .. (r.stderr:find("containing submodules", 1, true)
                  and ". Git never removes a worktree with an initialised submodule without --force; see docs/LIMITATIONS.md"
                  or ""))
            end
            result.leftover_path = entry.path
          end
          entry = update_entry(cfg, entry, "git_remove", effect, function(current)
            current.phase = "git_removed"
            current.discarded_ignored = result.discarded_ignored
            return current
          end)
        elseif entry.phase ~= "git_removed" and entry.phase ~= "database_finished"
          and registry.path_absent(entry.path) and not git.check_removed(cfg, entry.repo, entry.path) then
          -- The directory was deleted by hand. Drop Git's record too, or it
          -- blocks the next worktree here. A locked one is refused and kept.
          pcall(git.remove_worktree, cfg, entry.repo, entry.path)
          if not git.check_removed(cfg, entry.repo, entry.path) then
            result.git_record = "Git still records a worktree at " .. entry.path .. " (it may be locked). Run `git -C "
              .. git.sq(entry.repo) .. " worktree unlock " .. git.sq(entry.path) .. "` and then `git -C " .. git.sq(entry.repo)
              .. " worktree prune` before reusing this branch."
          end
        elseif not exists and not registry.path_absent(entry.path) then
          -- No .git file: not a checkout any more, so nothing here was removed.
          result.leftover_path = entry.path
          if not git.check_removed(cfg, entry.repo, entry.path) then
            result.git_record = "Git still records a worktree at " .. entry.path .. ": move what you need out of it,"
              .. " delete it, then run `git -C " .. git.sq(entry.repo) .. " worktree prune` before reusing this branch"
          end
        end

        if effect == "drop" then
          if entry.phase ~= "git_removed" then stop("database_teardown", "Git removal was not recorded") end
          local removed, removal_err = pcall(check_removed, cfg, entry)
          if not removed then stop("database_teardown", removal_err) end
          if database_effect(cfg, entry) ~= effect then
            stop("database_teardown", "database disposition changed. Restore the saved configuration before retrying.")
          end
          check_claim(cfg, entry, "database_teardown", effect)
          local dropped, hook_err, exited = database.teardown(cfg, entry, entry.registration_id, entry.database_receipt)
          if not dropped then
            local detail = hook_err .. ". Saved Git removal, ownership and allocation were retained."
            if exited then stop("database_teardown", detail .. " Retry teardown.") end
            fail(lifecycle_error(entry, "database_teardown", effect,
              detail .. " Verify the helper has stopped before recovering the operation claim."))
          end
          effect = "dropped"
        end
        if entry.phase ~= "database_finished" then
          entry = update_entry(cfg, entry, "database_completion", effect, function(current)
            current.phase = "database_finished"
            current.discarded_ignored = result.discarded_ignored
            return current
          end)
        end

        -- Collect forward IDs with the allocation still reserved, then release it
        -- before closing the forwards. A forward stays in the session it was
        -- opened in when the window moves.
        local rex_bin, env = resolve_rex_bin(cfg), rex_env()
        local by_session = {}
        -- Look in every session: the recorded session is only the latest one
        -- (worktree_open rewrites it), so a forward opened before a move or a
        -- reopen elsewhere would otherwise outlive the allocation.
        local owners, listed = {}, {}
        local function add_owner(owner)
          if is_string(owner) and not listed[owner] then
            listed[owner] = true
            owners[#owners + 1] = owner
          end
        end
        add_owner(sid)
        add_owner(entry.session_id)
        local others = {}
        for owner in pairs(sessions() or {}) do others[#others + 1] = owner end
        table.sort(others)
        for _, owner in ipairs(others) do add_owner(owner) end
        for _, owner in ipairs(owners) do
          by_session[owner] = {}
          for _, f in ipairs(forwards(owner, rex_bin, env)) do
            if in_block(entry, forward_port(f)) and f.block_id then
              table.insert(by_session[owner], f.block_id)
            end
          end
        end
        update_entry(cfg, entry, "allocation_release", effect, release_entry)
        result.freed = { port_base = entry.port_base, db_name = entry.db_name }
        result.database_disposition = effect
        result.note = "branch " .. entry.branch .. " was kept (git branch -d to delete it); database " .. entry.db_name
          .. (effect == "dropped" and " was dropped" or " is NOT dropped, drop it before reusing this branch name")
        if result.leftover_path then
          result.note = result.note .. ". Git could not delete everything: remove what is left in " .. entry.path
        end
        if result.git_record then
          result.note = result.note .. ". " .. result.git_record
          result.git_record = nil
        end
        local closed = {}
        for _, owner in ipairs(owners) do
          local owned = by_session[owner]
          if #owned > 0 then
            -- docs: reference/cli `rex forward close`
            local ran, r = pcall(rex.exec, { rex_bin, "forward", "close", "--session", owner, unpack(owned) }, { env = env })
            if ran and r and r.ok then
              for _, id in ipairs(owned) do closed[#closed + 1] = id end
            else
              result.forward_close_error = "could not close forward(s) " .. table.concat(owned, ", ")
                .. " on the freed port block: close them with `rex forward close`"
              result.note = result.note .. ". " .. result.forward_close_error
            end
          end
        end
        table.sort(closed)
        if #closed > 0 then result.forwards_closed = closed end
        return result
      end)

      -- Last, and with the registry lock released: when teardown runs from a
      -- pane of this window, closing it kills the action on the spot.
      -- docs: reference/lua rex.session.close_window (observed to close every block)
      if entry.window_id then
        local _, err = attempt(rex.session.close_window, { session_id = sid, window_id = entry.window_id })
        result.closed = err == nil
        result.close_error = err -- already-closed windows/sessions land here; not fatal
      end
      return result
    end,
  }
end

return M
