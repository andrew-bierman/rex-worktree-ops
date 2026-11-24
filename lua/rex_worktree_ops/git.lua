-- Thin wrappers over the git CLI via rex.exec (no shell, no quoting).
-- Every call is bounded by cfg.git_timeout so an action stays inside the 30s
-- limit for config-file actions (docs: customize/actions, reference/lua).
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
M.run = git

-- Main repository root for any directory inside a repo or one of its worktrees.
function M.main_repo(cfg, dir)
  local r = git(cfg, dir, { "rev-parse", "--path-format=absolute", "--git-common-dir" })
  if not r.ok then return nil, r.stderr end
  return (r.stdout:gsub("/%.git/?$", ""))
end

-- Ref new branches start from: config, origin/HEAD, main, master, HEAD.
function M.base_ref(cfg, repo)
  if cfg.base_ref then return cfg.base_ref end
  local r = git(cfg, repo, { "symbolic-ref", "--short", "refs/remotes/origin/HEAD" })
  if r.ok and r.stdout ~= "" then return r.stdout end
  for _, b in ipairs({ "main", "master" }) do
    if git(cfg, repo, { "rev-parse", "--verify", "--quiet", "refs/heads/" .. b }).ok then return b end
  end
  return "HEAD"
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

-- Fetches GitHub's read-only pull/N/head ref into local branch pr-N.
function M.fetch_pr(cfg, repo, n)
  local branch = "pr-" .. n
  local r = git(cfg, repo, { "fetch", "origin", ("pull/%d/head:%s"):format(n, branch) })
  return branch, r
end

-- Dirty check: tracked changes and untracked files both count.
function M.dirty(cfg, path)
  local r = git(cfg, path, { "status", "--porcelain" })
  if not r.ok then return nil, r.stderr end
  if r.stdout == "" then return false end
  local n = select(2, r.stdout:gsub("\n", "\n")) + 1
  return true, n .. " changed or untracked path(s)"
end

-- Unpushed commits. Returns bool, reason. With no upstream (rev-list exits 128)
-- the work counts as unpushed unless HEAD is already contained in base.
function M.unpushed(cfg, path, base)
  local r = git(cfg, path, { "rev-list", "--count", "@{u}..HEAD" })
  if r.ok then
    local n = tonumber(r.stdout) or 0
    if n > 0 then return true, n .. " commit(s) ahead of upstream" end
    return false
  end
  if git(cfg, path, { "merge-base", "--is-ancestor", "HEAD", base }).ok then return false end
  return true, "no upstream and HEAD is not contained in " .. base
end

function M.remove_worktree(cfg, repo, path)
  return git(cfg, repo, { "worktree", "remove", path }) -- never --force
end

return M
