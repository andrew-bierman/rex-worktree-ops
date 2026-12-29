-- Thin wrappers over the git CLI via rex.exec (no shell, no quoting).
-- Every call is bounded by cfg.git_timeout (seconds, PER CALL). That bound does
-- NOT keep a whole action inside the 30s limit for config-file actions
-- (docs: customize/actions): worktree_new chains several calls, so the total
-- is unbounded by config. See README "Limitations".
local registry = require("rex_worktree_ops.registry")

local M = {}

local function git(cfg, dir, argv, timeout)
  local cmd = { "git", "-C", dir }
  for _, a in ipairs(argv) do cmd[#cmd + 1] = a end
  -- docs: reference/lua rex.exec (argv list, opts.timeout, result.ok/code/stdout)
  local r, err = rex.exec(cmd, { timeout = timeout or cfg.git_timeout })
  if not r then return { ok = false, code = -1, stdout = "", stderr = err or "git did not run" } end
  r.stdout = (r.stdout or ""):gsub("%s+$", "")
  r.stderr = (r.stderr or ""):gsub("%s+$", "")
  return r
end

-- Quotes a path for a command a message tells the user to run: one with a
-- space or a quote would otherwise not paste into a shell.
function M.sq(value)
  return "'" .. value:gsub("'", "'\\''") .. "'"
end

-- Checkout and removal scale with the size of the tree, and killing either
-- halfway leaves a state only a person can sort out.
local function tree_timeout(cfg) return math.max(cfg.git_timeout, 20) end

function M.definite_refusal(result)
  -- Git uses 128 for fatal errors and 255 (-1) when `worktree remove` cannot
  -- delete every file. Treat transport errors, timeouts and signal-derived
  -- statuses as uncertain.
  return not result.ok and not result.timed_out and not result.cancelled
    and type(result.code) == "number" and result.code > 0 and (result.code <= 128 or result.code == 255)
end

-- Main repository root for any directory inside a repo or one of its worktrees.
function M.main_repo(cfg, dir)
  local r = git(cfg, dir, { "rev-parse", "--path-format=absolute", "--git-common-dir" })
  if not r.ok then return nil, r.stderr end
  return (r.stdout:gsub("/%.git/?$", ""))
end

-- True when `repo` (from main_repo) is a git directory that keeps its checkout
-- somewhere else: a submodule (<super>/.git/modules/<name>) or a clone made
-- with --separate-git-dir. A sibling "<repo>-worktrees" would then sit inside
-- or beside the git directory, not beside the checkout.
-- --is-inside-git-dir cannot tell: it is false at the git directory root
-- itself (only true below it), so a submodule's common dir reads as "outside".
-- Compare the resolved git dir with the conventional <repo>/.git instead.
function M.detached_git_dir(cfg, repo)
  local r = git(cfg, repo, { "rev-parse", "--path-format=absolute", "--git-dir", "--git-common-dir" })
  if not r.ok then return false end
  local git_dir, common = r.stdout:match("^(.-)\n(.*)$")
  if not git_dir or common == "" then return false end
  return git_dir ~= common or git_dir ~= repo .. "/.git"
end

-- Another ref that `name` already means: a tag, or a remote-tracking branch
-- such as origin/topic. A new local branch of that name makes every later
-- `git rev-parse <name>` ambiguous, including the default base origin/main.
function M.shadowed_ref(cfg, repo, name)
  for _, prefix in ipairs({ "refs/remotes/", "refs/tags/" }) do
    if git(cfg, repo, { "show-ref", "--verify", "--quiet", prefix .. name }).ok then return prefix .. name end
  end
  return nil
end

-- Resolve the linked worktree's own admin directory, never the main .git dir.
function M.registration_marker(cfg, repo, path)
  local r = git(cfg, path, { "rev-parse", "--path-format=absolute",
    "--git-dir", "--git-common-dir", "--show-toplevel" })
  if not r.ok then return nil, r.stderr end
  -- rev-parse has no -z and a path may hold a newline, so match the two
  -- known values from the end instead of splitting the output into lines.
  local admin, common
  for _, candidate in ipairs({ repo .. "/.git", repo }) do
    local tail = "\n" .. candidate .. "\n" .. path
    if #r.stdout > #tail and r.stdout:sub(-#tail) == tail then
      admin, common = r.stdout:sub(1, -#tail - 1), candidate
      break
    end
  end
  if not admin then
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
  -- origin/HEAD outlives the branch it names when the remote renames it.
  if r.ok and r.stdout ~= ""
    and git(cfg, repo, { "rev-parse", "--verify", "--quiet", "refs/remotes/" .. r.stdout }).ok then
    return r.stdout
  end
  -- Spelled in full: a tag of the same name makes the short one ambiguous,
  -- and `git worktree add` then refuses it as a start point.
  for _, b in ipairs({ "main", "master" }) do
    local ref = "refs/heads/" .. b
    if git(cfg, repo, { "rev-parse", "--verify", "--quiet", ref }).ok then return ref end
  end
  return nil
end

-- Local branches plus origin branches that have no local twin.
function M.branches(cfg, repo)
  -- Full names: refname:short turns a branch that shares a tag's name into heads/<name>.
  local r = git(cfg, repo, { "for-each-ref", "--format=%(refname)", "refs/heads", "refs/remotes/origin" })
  local seen, list = {}, {}
  if not r.ok then return list end
  for ref in r.stdout:gmatch("[^\n]+") do
    local name = ref:gsub("^refs/heads/", ""):gsub("^refs/remotes/origin/", "")
    if name ~= "HEAD" and not seen[name] then
      seen[name] = true
      list[#list + 1] = name
    end
  end
  table.sort(list)
  return list
end

-- How to check out `branch`: "existing" (local), "remote" (only on origin) or
-- "new". show-ref matches whole ref names; rev-parse would also accept
-- main~1, which `worktree add` turns into a detached checkout.
function M.branch_mode(cfg, repo, branch)
  if git(cfg, repo, { "show-ref", "--verify", "--quiet", "refs/heads/" .. branch }).ok then return "existing" end
  if branch ~= "HEAD"
    and git(cfg, repo, { "show-ref", "--verify", "--quiet", "refs/remotes/origin/" .. branch }).ok then
    return "remote"
  end
  return "new"
end

-- Creates the worktree. mode: see branch_mode.
function M.add_worktree(cfg, repo, path, branch, mode, base)
  local argv
  if mode == "new" then
    argv = { "worktree", "add", "-b", branch, path, base }
  elseif mode == "remote" then
    -- Spelled out because git's own guess fails when another remote has the
    -- branch, and picks a tag of the same name over it.
    argv = { "worktree", "add", "--track", "-b", branch, path, "refs/remotes/origin/" .. branch }
  else
    argv = { "worktree", "add", path, branch }
  end
  return git(cfg, repo, argv, tree_timeout(cfg))
end

-- Branch names checked out in any worktree of the repo.
local function checked_out(cfg, repo)
  local set = {}
  -- -z: without it a worktree path holding a newline can read as a branch line.
  local r = git(cfg, repo, { "worktree", "list", "--porcelain", "-z" })
  if not r.ok then return set end
  for field in r.stdout:gmatch("([^%z]*)%z") do
    local b = field:match("^branch refs/heads/(.+)$")
    if b then set[b] = true end
  end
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
      .. " or `git -C " .. M.sq(repo) .. " worktree list` to find it, then retry." }
  end
  -- A network fetch needs the same headroom as a checkout: the default 8s per
  -- call kills an ordinary PR fetch of a large repository.
  local timeout = tree_timeout(cfg)
  local r = git(cfg, repo, { "fetch", "origin", ("+pull/%d/head:%s"):format(n, branch) }, timeout)
  if not r.ok then
    -- A killed fetch prints nothing, which would leave the error blank.
    if r.timed_out and r.stderr == "" then r.stderr = "timed out after " .. timeout .. "s" end
    return branch, r
  end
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

-- Tracked files whose edits git was told not to report (skip-worktree or
-- assume-unchanged). `git status` and `git worktree remove` both overlook
-- them. Returns a list of paths that differ from the index, or nil, err.
function M.hidden_edits(cfg, path)
  local r = git(cfg, path, { "ls-files", "-v", "-z" })
  if not r.ok then return nil, r.stderr end
  local flagged = {}
  for tag, name in r.stdout:gmatch("(%a) ([^%z]+)%z") do
    if tag == "S" or tag:match("%l") then
      -- Sparse checkouts flag files that are not on disk: nothing to lose there.
      -- Not io.open: it follows a symlink and needs read permission, so a
      -- retargeted link to nothing or an unreadable file would look absent.
      if not registry.path_absent(path .. "/" .. name) then flagged[#flagged + 1] = name end
    end
  end
  local edited = {}
  for first = 1, #flagged, 200 do
    local names = { unpack(flagged, first, math.min(first + 199, #flagged)) }
    local staged = git(cfg, path, { "--literal-pathspecs", "ls-files", "-s", "-z", "--", unpack(names) })
    if not staged.ok then return nil, staged.stderr end
    local index, files = {}, {}
    for mode, id, name in staged.stdout:gmatch("(%d+) (%x+) %d\t([^%z]+)%z") do
      if mode == "120000" then
        -- The index holds the link text; hash-object would follow the link
        -- and hash its target (or fail on a directory).
        local stored = git(cfg, path, { "cat-file", "blob", id })
        local now = rex.exec({ "readlink", "--", path .. "/" .. name }, { timeout = cfg.git_timeout })
        if not stored.ok or not now or (not now.ok and now.code ~= 1) then
          return nil, "cannot compare the symlink " .. name
        end
        -- readlink exits 1 when a regular file replaced the link.
        if not now.ok or (now.stdout or ""):gsub("\n$", "") ~= stored.stdout then edited[#edited + 1] = name end
      elseif mode ~= "160000" then -- a gitlink is a nested repository, not a file
        index[name] = id
        files[#files + 1] = name
      end
    end
    if #files > 0 then
      local hashed = git(cfg, path, { "hash-object", "--", unpack(files) })
      if not hashed.ok then return nil, hashed.stderr end
      local i = 0
      for id in hashed.stdout:gmatch("%x+") do
        i = i + 1
        if index[files[i]] ~= id then edited[#edited + 1] = files[i] end
      end
      if i ~= #files then return nil, "cannot compare files hidden by skip-worktree or assume-unchanged" end
    end
  end
  return edited
end

-- Gitignored paths in the worktree (.env, local DB files, node_modules...).
-- `git status --porcelain` omits them and `git worktree remove` deletes them
-- without --force, so teardown must list them. Returns list (maybe empty) or nil, err.
function M.ignored(cfg, path)
  -- -z: otherwise git quotes a name with non-ASCII bytes or a newline as "\303\251.log".
  local r = git(cfg, path, { "ls-files", "-z", "--others", "--ignored", "--exclude-standard", "--directory",
    "--no-empty-directory" })
  if not r.ok then return nil, r.stderr end
  -- A directory holding only ignored files is listed along with its files.
  local list, dirs = {}, {}
  for line in r.stdout:gmatch("[^%z]+") do
    local inside = false
    for _, dir in ipairs(dirs) do
      if line:sub(1, #dir) == dir then inside = true break end
    end
    if not inside then
      list[#list + 1] = line
      if line:sub(-1) == "/" then dirs[#dirs + 1] = line end
    end
  end
  return list
end

-- Unpushed commits. Returns bool, reason. With no upstream (rev-list exits 128)
-- the work counts as unpushed unless the worktree's HEAD commit is contained in
-- `base`, tested in the MAIN repo (never against the worktree's own HEAD).
-- A missing base (nil or "HEAD") means unpushed. pr_head_sha (PR worktrees):
-- HEAD equal to it counts as no unique work.
-- Commits on any remote-tracking branch are pushed, whatever the upstream is:
-- a branch cut from origin/main tracks that, not where it was pushed.
function M.unpushed(cfg, path, repo, base, pr_head_sha)
  local on_remote = git(cfg, path, { "rev-list", "--count", "HEAD", "--not", "--remotes" })
  if on_remote.ok and on_remote.stdout == "0" then return false end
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
  local contained = git(cfg, repo, { "merge-base", "--is-ancestor", head.stdout, base })
  if contained.ok then return false end
  -- Exit 1 is "not an ancestor"; anything else means the question failed.
  if contained.code ~= 1 then
    return true, "no upstream and the base ref " .. base .. " cannot be resolved (pass base_ref or push the branch)"
  end
  -- A squash or rebase merge never makes HEAD an ancestor of base, and pruning
  -- the merged remote branch removes the last remote ref. Merging HEAD into
  -- base and getting base's own tree back means base already holds the work.
  -- Only for a branch (teardown keeps it; detached commits would be lost) whose
  -- tree differs from the fork point: commits that change no file, such as an
  -- empty one, have nothing a merge could have absorbed and stay unpushed.
  -- (merge-tree --write-tree needs git 2.38; older git keeps the refusal.)
  local fork = git(cfg, repo, { "merge-base", base, head.stdout })
  if fork.ok and fork.stdout ~= "" and git(cfg, path, { "symbolic-ref", "--quiet", "HEAD" }).ok
    and not git(cfg, repo, { "diff", "--quiet", fork.stdout, head.stdout }).ok then
    local base_tree = git(cfg, repo, { "rev-parse", "--verify", "--quiet", base .. "^{tree}" })
    local merged = git(cfg, repo, { "merge-tree", "--write-tree", base, head.stdout })
    if base_tree.ok and merged.ok and base_tree.stdout ~= "" and merged.stdout == base_tree.stdout then
      return false
    end
  end
  return true, "no upstream and HEAD is not contained in " .. base
end

function M.remove_worktree(cfg, repo, path)
  return git(cfg, repo, { "worktree", "remove", path }, tree_timeout(cfg)) -- never --force
end

return M
