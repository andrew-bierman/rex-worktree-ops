-- Thin wrappers over the git CLI via rex.exec (no shell, no quoting).
-- Every call is bounded by cfg.git_timeout (seconds, PER CALL). That bound does
-- NOT keep a whole action inside the 30s limit for config-file actions
-- (docs: customize/actions): worktree_new chains several calls, so the total
-- is unbounded by config. See README "Limitations".
local M = {}

local function git(cfg, dir, argv)
  local cmd = { "git", "-C", dir }
  for _, a in ipairs(argv) do cmd[#cmd + 1] = a end
  -- docs: reference/lua rex.exec (argv list, opts.timeout, result.ok/code/stdout)
  local r, err = rex.exec(cmd, { timeout = cfg.git_timeout })
  if not r then return { ok = false, code = -1, stdout = "", stderr = err or "git did not run" } end
  r.stdout = (r.stdout or ""):gsub("%s+$", "")
  r.stderr = (r.stderr or ""):gsub("%s+$", "")
  return r
end

function M.definite_refusal(result)
  -- Git uses 128 for fatal errors. Treat transport errors, timeouts and
  -- signal-derived statuses as uncertain.
  return not result.ok and not result.timed_out and not result.cancelled
    and type(result.code) == "number" and result.code > 0 and result.code <= 128
end

-- Main repository root for any directory inside a repo or one of its worktrees.
function M.main_repo(cfg, dir)
  local r = git(cfg, dir, { "rev-parse", "--path-format=absolute", "--git-common-dir" })
  if not r.ok then return nil, r.stderr end
  return (r.stdout:gsub("/%.git/?$", ""))
end

-- Resolve the linked worktree's own admin directory, never the main .git dir.
function M.registration_marker(cfg, repo, path)
  local r = git(cfg, path, { "rev-parse", "--path-format=absolute",
    "--git-dir", "--git-common-dir", "--show-toplevel" })
  if not r.ok then return nil, r.stderr end
  local admin, common, top = r.stdout:match("^([^\n]+)\n([^\n]+)\n(.+)$")
  if not admin or not common or top ~= path or common:gsub("/%.git/?$", "") ~= repo then
    return nil, "worktree does not belong to the saved repository and path"
  end
  local worktrees = common .. "/worktrees/"
  if admin:sub(1, #worktrees) ~= worktrees or not admin:sub(#worktrees + 1):match("^[^/]+$") then
    return nil, "cannot identify a linked worktree administrative directory"
  end
  return admin .. "/rex-worktree-ops-registration"
end

function M.check_removed(cfg, repo, path)
  local main, err = M.main_repo(cfg, repo)
  if main ~= repo then return nil, err or "saved repository no longer resolves to the same path" end
  local r = git(cfg, repo, { "worktree", "list", "--porcelain", "-z" })
  if not r.ok then return nil, r.stderr end
  if r.stdout:sub(-1) ~= "\0" then return nil, "cannot verify Git worktree list" end
  for item in r.stdout:gmatch("[^%z]+") do
    if item == "worktree " .. path then return nil, "Git still records a worktree at the saved path" end
  end
  return true
end

-- Validate a registered linked checkout without touching its index or files.
function M.validate_registered(cfg, entry)
  local leaf = entry.path:gsub("/+$", "")
  local link, err = rex.exec({ "test", "-L", leaf }, { timeout = cfg.git_timeout })
  if not link or (not link.ok and link.code ~= 1) then
    local detail = err or (link and link.stderr) or "test did not run"
    return nil, "cannot inspect the registered checkout path: " .. detail
  end
  if link.ok then return nil, "the registered checkout is a symlink" end

  local top = git(cfg, entry.path, { "rev-parse", "--show-prefix", "--show-toplevel" })
  if not top.ok then return nil, "cannot access the registered checkout: " .. top.stderr end
  local root = top.stdout:match("^\n(/.+)$")
  if not root then return nil, "the registered checkout path must be a Git worktree root" end

  local common_args = { "rev-parse", "--path-format=absolute", "--git-common-dir" }
  local checkout = git(cfg, entry.path, common_args)
  local repo = git(cfg, entry.repo, common_args)
  if not checkout.ok or not repo.ok or checkout.stdout ~= repo.stdout then
    return nil, "the registered checkout does not belong to the recorded repository"
  end

  local list = git(cfg, entry.repo, { "worktree", "list", "--porcelain", "-z" })
  if not list.ok then return nil, "cannot read the Git worktree inventory: " .. list.stderr end
  local main, found = true, false
  for field in list.stdout:gmatch("([^%z]*)%z") do
    if field == "" then
      if found then break end
      main = false
    elseif field:sub(1, 9) == "worktree " then
      found = field:sub(10) == root
      if found and main then return nil, "the registered checkout is the main Git worktree" end
    elseif found and field == "branch refs/heads/" .. entry.branch then
      return true
    end
  end
  return nil, "the recorded Git worktree and branch no longer match"
end

-- Use the configured base, origin/HEAD, main or master. Never use HEAD.
function M.base_ref(cfg, repo)
  if cfg.base_ref and cfg.base_ref ~= "HEAD" then return cfg.base_ref end
  local r = git(cfg, repo, { "symbolic-ref", "--short", "refs/remotes/origin/HEAD" })
  if r.ok and r.stdout ~= "" then return r.stdout end
  for _, b in ipairs({ "main", "master" }) do
    if git(cfg, repo, { "rev-parse", "--verify", "--quiet", "refs/heads/" .. b }).ok then return b end
  end
  return nil
end

-- Local branches plus origin branches that have no local twin.
function M.branches(cfg, repo)
  local r = git(cfg, repo, { "for-each-ref", "--format=%(refname:short)", "refs/heads", "refs/remotes/origin" })
  local seen, list = {}, {}
  if not r.ok then return list end
  for name in r.stdout:gmatch("[^\n]+") do
    name = name:gsub("^origin/", "")
    if name ~= "HEAD" and name ~= "origin" and not seen[name] then
      seen[name] = true
      list[#list + 1] = name
    end
  end
  table.sort(list)
  return list
end

function M.branch_exists(cfg, repo, branch)
  for _, ref in ipairs({ "refs/heads/" .. branch, "refs/remotes/origin/" .. branch }) do
    if git(cfg, repo, { "rev-parse", "--verify", "--quiet", ref }).ok then return true end
  end
  return false
end

-- Creates the worktree. mode: "new" (branch from base) or "existing".
function M.add_worktree(cfg, repo, path, branch, mode, base)
  local argv
  if mode == "new" then
    argv = { "worktree", "add", "-b", branch, path, base }
  else
    argv = { "worktree", "add", path, branch } -- git DWIM tracks origin/<branch>
  end
  return git(cfg, repo, argv)
end

-- Branch names checked out in any worktree of the repo.
local function checked_out(cfg, repo)
  local set = {}
  local r = git(cfg, repo, { "worktree", "list", "--porcelain" })
  if not r.ok then return set end
  for b in r.stdout:gmatch("branch refs/heads/([^\n]+)") do set[b] = true end
  return set
end

-- Fetches GitHub's read-only pull/N/head ref into local branch pr-N. A kept
-- pr-N is refreshed (forced: the PR may have been rebased or force-pushed; the
-- old tip stays in the branch reflog) unless pr-N is checked out in another
-- worktree, which git refuses to update. Returns branch, result, head_sha.
function M.fetch_pr(cfg, repo, n)
  local branch = "pr-" .. n
  if checked_out(cfg, repo)[branch] then
    return branch, { ok = false, code = -1, stdout = "", stderr = branch
      .. " is checked out in another worktree. Tear that worktree down (worktree_teardown),"
      .. " or `git -C " .. repo .. " worktree list` to find it, then retry." }
  end
  local r = git(cfg, repo, { "fetch", "origin", ("+pull/%d/head:%s"):format(n, branch) })
  if not r.ok then return branch, r end
  local head = git(cfg, repo, { "rev-parse", "--verify", "refs/heads/" .. branch })
  return branch, r, head.ok and head.stdout or nil
end

-- Dirty check: tracked changes and untracked files both count. The explicit
-- flag overrides status.showUntrackedFiles=no, under which both this check and
-- `git worktree remove`'s own would miss untracked files and delete them.
function M.dirty(cfg, path)
  local r = git(cfg, path, { "status", "--porcelain", "--untracked-files=normal" })
  if not r.ok then return nil, r.stderr end
  if r.stdout == "" then return false end
  local n = select(2, r.stdout:gsub("\n", "\n")) + 1
  return true, n .. " changed or untracked path(s)"
end

-- Gitignored paths in the worktree (.env, local DB files, node_modules...).
-- `git status --porcelain` omits them and `git worktree remove` deletes them
-- without --force, so teardown must list them. Returns list (maybe empty) or nil, err.
function M.ignored(cfg, path)
  local r = git(cfg, path, { "ls-files", "--others", "--ignored", "--exclude-standard", "--directory" })
  if not r.ok then return nil, r.stderr end
  local list = {}
  for line in r.stdout:gmatch("[^\n]+") do list[#list + 1] = line end
  return list
end

-- Unpushed commits. Returns bool, reason. With no upstream (rev-list exits 128)
-- the work counts as unpushed unless the worktree's HEAD commit is contained in
-- `base`, tested in the MAIN repo (never against the worktree's own HEAD).
-- A missing base (nil or "HEAD") means unpushed. pr_head_sha (PR worktrees):
-- HEAD equal to it counts as no unique work.
function M.unpushed(cfg, path, repo, base, pr_head_sha)
  local r = git(cfg, path, { "rev-list", "--count", "@{u}..HEAD" })
  if r.ok then
    local n = tonumber(r.stdout) or 0
    if n > 0 then return true, n .. " commit(s) ahead of upstream" end
    return false
  end
  -- A PR checkout has no upstream and is not in base until the PR merges:
  -- HEAD still at the fetched PR head means no unique local work.
  if pr_head_sha and pr_head_sha ~= "" then
    local h = git(cfg, path, { "rev-parse", "--verify", "HEAD" })
    if h.ok and h.stdout == pr_head_sha then return false end
  end
  if not base or base == "" or base == "HEAD" then
    return true, "no upstream and no base ref is recorded (set base_ref)"
  end
  local head = git(cfg, path, { "rev-parse", "--verify", "HEAD" })
  if not head.ok or head.stdout == "" then return true, "cannot resolve HEAD" end
  if git(cfg, repo, { "merge-base", "--is-ancestor", head.stdout, base }).ok then return false end
  return true, "no upstream and HEAD is not contained in " .. base
end

function M.remove_worktree(cfg, repo, path)
  return git(cfg, repo, { "worktree", "remove", path }) -- never --force
end

return M
