-- Real-git end-to-end tests: the plugin's actions against real repositories,
-- with only the Rex session API faked (test/real_git_harness.lua). Needs no
-- Rex server. Run through test/git-real.sh, which owns the scratch directory:
--   luajit test/git_real.lua PLUGIN_ROOT SCRATCH
local ROOT, SCRATCH = arg[1], arg[2]
assert(ROOT and SCRATCH, "usage: luajit test/git_real.lua PLUGIN_ROOT SCRATCH")
local H = dofile(ROOT .. "/test/real_git_harness.lua")(ROOT, SCRATCH)
local q, sh, gitc, check, act = H.q, H.sh, H.gitc, H.check, H.act

local function count(t)
  local n = 0
  for _ in pairs(t) do n = n + 1 end
  return n
end
local function has(text, needle) return tostring(text):find(needle, 1, true) ~= nil end
local function branch_exists(repo, name)
  return (H.try("git -C " .. q(repo) .. " show-ref --verify --quiet " .. q("refs/heads/" .. name)))
end
local function listed(repo, path)
  return has(gitc(repo, "worktree list --porcelain"), "worktree " .. path .. "\n")
end
-- A repository cloned from a bare origin, so origin/HEAD and origin/main exist.
local function cloned(dir)
  local seed = H.repo(dir .. "/seed")
  sh("git clone -q --bare " .. q(seed) .. " " .. q(dir .. "/origin.git"))
  sh("git clone -q " .. q(dir .. "/origin.git") .. " " .. q(dir .. "/repo"))
  H.identity(dir .. "/repo")
  return sh("cd " .. q(dir .. "/repo") .. " && pwd -P"), dir .. "/origin.git"
end

H.scenario("default root lifecycle", function(d)
  local repo = H.repo(d .. "/my repo")
  local cfg = H.cfg(d, { worktree_root = false })
  local ok, made = act("new", cfg, { repo = repo, branch = "feat/one", focus = false })
  check("new creates a worktree beside a repository whose path has a space",
    ok and made.path == repo .. "-worktrees/feat-one" and H.exists(made.path .. "/file.txt"), ok and made.path or made)
  if not ok then return end
  check("the new branch starts at the base", gitc(made.path, "rev-parse HEAD") == gitc(repo, "rev-parse main"))
  check("the registry records the allocation", H.entries(cfg)["feat-one"].port_base == 20000)
  local okt, gone = act("teardown", cfg, { slug = "feat-one", yes = true })
  check("teardown removes the directory, Git's record and the registration",
    okt and not H.exists(made.path) and not listed(repo, made.path) and count(H.entries(cfg)) == 0, gone)
  check("teardown keeps the branch", branch_exists(repo, "feat/one"))
end)

H.scenario("dirty states refuse teardown", function(d)
  local repo, cfg = H.repo(d .. "/repo"), H.cfg(d)
  local ok, made = act("new", cfg, { repo = repo, branch = "dirty", focus = false })
  assert(ok, made)
  gitc(made.path, "config status.showUntrackedFiles no")
  sh("echo notes > " .. q(made.path .. "/notes.txt"))
  local okt, err = act("teardown", cfg, { slug = "dirty", yes = true })
  check("an untracked file refuses teardown even under status.showUntrackedFiles=no",
    not okt and has(err, "changed or untracked") and H.exists(made.path .. "/notes.txt"), err)
  sh("rm " .. q(made.path .. "/notes.txt") .. " && echo edit >> " .. q(made.path .. "/file.txt"))
  gitc(made.path, "add file.txt")
  okt, err = act("teardown", cfg, { slug = "dirty", yes = true })
  check("a staged change refuses teardown", not okt and has(err, "changed or untracked"), err)
  gitc(made.path, "commit -qm local")
  okt, err = act("teardown", cfg, { slug = "dirty", yes = true })
  check("a local commit that is not in the base refuses teardown", not okt and has(err, "unpushed work"), err)
  gitc(made.path, "checkout -q --detach")
  gitc(made.path, "commit -q --allow-empty -m floating")
  okt, err = act("teardown", cfg, { slug = "dirty", yes = true })
  check("a detached HEAD with its own commit refuses teardown",
    not okt and H.exists(made.path) and H.entries(cfg).dirty ~= nil, err)
end)

H.scenario("ignored files and hidden edits", function(d)
  local repo = H.repo(d .. "/repo")
  sh("printf '*.log\\n' > " .. q(repo .. "/.gitignore") .. " && mkdir " .. q(repo .. "/dir")
    .. " && echo x > " .. q(repo .. "/dir/x") .. " && ln -s file.txt " .. q(repo .. "/link")
    .. " && ln -s dir " .. q(repo .. "/dirlink"))
  gitc(repo, "add -A")
  gitc(repo, "commit -qm setup")
  local cfg = H.cfg(d)
  local ok, made = act("new", cfg, { repo = repo, branch = "t", focus = false })
  assert(ok, made)
  sh("mkdir " .. q(made.path .. "/logs") .. " && echo 1 > " .. q(made.path .. "/logs/only.log"))
  local okt, err = act("teardown", cfg, { slug = "t", yes = true })
  check("a directory holding one ignored file counts as one ignored path",
    not okt and has(err, "has 1 gitignored path(s)"), err)
  sh("rm -r " .. q(made.path .. "/logs"))
  gitc(made.path, "update-index --skip-worktree -- link dirlink file.txt")
  sh("echo hidden >> " .. q(made.path .. "/file.txt"))
  okt, err = act("teardown", cfg, { slug = "t", yes = true })
  check("an edit hidden by skip-worktree refuses teardown and is named",
    not okt and has(err, "hides from git status: file.txt"), err)
  gitc(made.path, "update-index --no-skip-worktree -- file.txt")
  gitc(made.path, "checkout -q -- file.txt")
  sh("ln -sfn dir/x " .. q(made.path .. "/link"))
  okt, err = act("teardown", cfg, { slug = "t", yes = true })
  check("a retargeted skip-worktree symlink refuses teardown", not okt and has(err, "git status: link"), err)
  sh("ln -sfn file.txt " .. q(made.path .. "/link"))
  okt, err = act("teardown", cfg, { slug = "t", yes = true })
  check("untouched skip-worktree symlinks to a file and a directory do not block teardown", okt, err)
end)

H.scenario("ignored paths are listed as written", function(d)
  local repo = H.repo(d .. "/repo")
  sh("printf '*.log\\n' > " .. q(repo .. "/.gitignore"))
  gitc(repo, "add -A")
  gitc(repo, "commit -qm setup")
  local cfg = H.cfg(d)
  local ok, made = act("new", cfg, { repo = repo, branch = "t", focus = false })
  assert(ok, made)
  sh("echo 1 > " .. q(made.path .. "/\195\169.log") .. " && mkdir " .. q(made.path .. "/d\195\175r")
    .. " && echo 1 > " .. q(made.path .. "/d\195\175r/a.log") .. " && printf 1 > " .. q(made.path .. "/trail .log")
    .. " && printf 1 > " .. q(made.path .. "/nl\nname.log"))
  local okt, err = act("teardown", cfg, { slug = "t", yes = true })
  check("non-ASCII, trailing-space and newline names are not shown as git's quoted octal escapes",
    not okt and has(err, "has 4 gitignored path(s)") and has(err, "\195\169.log")
      and has(err, "d\195\175r/") and has(err, "trail .log") and not has(err, "\\303")
      and not has(err, '"'), err)
end)

H.scenario("base resolution at teardown", function(d)
  local repo = H.repo(d .. "/repo", "trunk")
  gitc(repo, "branch old")
  local ok, made = act("new", H.cfg(d), { repo = repo, branch = "old", focus = false })
  assert(ok, made)
  local okt, err = act("teardown", H.cfg(d), { slug = "old", yes = true })
  check("with no base recorded or configured, teardown refuses and asks for base_ref",
    not okt and has(err, "set base_ref"), err)
  okt, err = act("teardown", H.cfg(d, { base_ref = "trunk" }), { slug = "old", yes = true })
  check("setting base_ref afterwards lets the untouched worktree be torn down", okt, err)

  gitc(repo, "branch develop")
  local cfg = H.cfg(d)
  ok, made = act("new", cfg, { repo = repo, branch = "x", base = "develop", focus = false })
  assert(ok, made)
  gitc(repo, "branch -D develop")
  okt, err = act("teardown", cfg, { slug = "x", yes = true })
  check("a deleted base is reported as unresolvable, not as unmerged work",
    not okt and has(err, "base ref develop cannot be resolved"), err)

  -- HEAD is no base: it moves with the checkout, and base_ref ignores it too.
  ok, made = act("new", H.cfg(d), { repo = repo, branch = "from-head", base = "HEAD", focus = false })
  assert(ok, made)
  okt, err = act("teardown", H.cfg(d), { slug = "from-head", yes = true })
  check("a base of HEAD recorded at creation still asks for base_ref", not okt and has(err, "set base_ref"), err)
  okt, err = act("teardown", H.cfg(d, { base_ref = "trunk" }), { slug = "from-head", yes = true })
  check("base_ref then settles a worktree created with base=HEAD", okt, err)
end)

H.scenario("squash merge", function(d)
  local repo, origin = cloned(d)
  local cfg = H.cfg(d)
  local ok, made = act("new", cfg, { repo = repo, branch = "sq", focus = false })
  assert(ok, made)
  check("a new branch is based on origin/HEAD", H.entries(cfg).sq.base == "origin/main", H.entries(cfg).sq.base)
  sh("echo work > " .. q(made.path .. "/w.txt"))
  gitc(made.path, "add w.txt")
  gitc(made.path, "commit -qm work")
  gitc(made.path, "push -q -u origin sq")
  gitc(repo, "merge -q --squash sq")
  gitc(repo, "commit -qm 'squash sq'")
  gitc(repo, "push -q origin main")
  gitc(origin, "branch -D sq")
  gitc(repo, "fetch -q --prune")
  local okt, err = act("teardown", cfg, { slug = "sq", yes = true })
  check("a squash-merged branch whose remote was pruned can be torn down", okt, err)

  ok, made = act("new", cfg, { repo = repo, branch = "sq2", focus = false })
  assert(ok, made)
  sh("echo more > " .. q(made.path .. "/w2.txt"))
  gitc(made.path, "add w2.txt")
  gitc(made.path, "commit -qm more")
  okt, err = act("teardown", cfg, { slug = "sq2", yes = true })
  check("a commit whose content is not in the base still refuses teardown", not okt and has(err, "unpushed work"), err)
  gitc(made.path, "reset -q --hard origin/main")
  gitc(made.path, "commit -q --allow-empty -m 'empty, unpushed'")
  okt, err = act("teardown", cfg, { slug = "sq2", yes = true })
  check("an empty unpushed commit is not mistaken for merged work", not okt and has(err, "unpushed work"), err)
end)

H.scenario("names that shadow other refs", function(d)
  local repo, origin = cloned(d)
  gitc(origin, "branch topic")
  gitc(repo, "fetch -q")
  gitc(repo, "tag v1.0")
  local cfg = H.cfg(d)
  for _, name in ipairs({ "origin/topic", "origin/main", "v1.0" }) do
    local ok, err = act("new", cfg, { repo = repo, branch = name, focus = false })
    check("branch=" .. name .. " is refused and nothing is created",
      not ok and has(err, "would shadow") and not branch_exists(repo, name) and count(H.entries(cfg)) == 0, err)
  end
  local ok, made = act("new", cfg, { repo = repo, branch = "topic", focus = false })
  check("a branch that exists only on origin is checked out tracking it",
    ok and gitc(made.path, "rev-parse --abbrev-ref '@{u}'") == "origin/topic", made)
  for _, name in ipairs({ "-b", "main~1", "bad..name" }) do
    local refused, err = act("new", cfg, { repo = repo, branch = name, focus = false })
    check("branch=" .. name .. " is refused and its reservation released",
      not refused and count(H.entries(cfg)) == 1, err)
  end
end)

H.scenario("refused creation releases everything", function(d)
  local repo = H.repo(d .. "/repo")
  local cfg = H.cfg(d, { max_worktrees = 1 })
  sh("mkdir -p " .. q(d .. "/managed/occ") .. " && echo keep > " .. q(d .. "/managed/occ/keep"))
  local ok, err = act("new", cfg, { repo = repo, branch = "occ", focus = false })
  check("an occupied path is refused with Git's reason and the kept branch named",
    not ok and has(err, "already exists") and has(err, "new branch occ was kept"), err)
  check("the occupied directory is untouched and the registration released",
    sh("cat " .. q(d .. "/managed/occ/keep")) == "keep" and count(H.entries(cfg)) == 0)
  ok, err = act("new", cfg, { repo = repo, branch = "main", focus = false })
  check("a branch checked out in the main worktree is refused and released",
    not ok and count(H.entries(cfg)) == 0, err)
  ok, err = act("new", cfg, { repo = repo, branch = "nb", base = "no-such-base", focus = false })
  check("a missing base is refused and released",
    not ok and count(H.entries(cfg)) == 0 and not branch_exists(repo, "nb"), err)
  local made
  ok, made = act("new", cfg, { repo = repo, branch = "first", focus = false })
  check("the only port block is still free after the refusals", ok and made.port_base == 20000, made)
  ok, err = act("new", cfg, { repo = repo, branch = "second", focus = false })
  check("an exhausted pool refuses before creating a branch or directory",
    not ok and has(err, "no free port block") and not branch_exists(repo, "second")
    and not H.exists(d .. "/managed/second"), err)
end)

H.scenario("managed repository with an occupied path", function(d)
  local repo = H.repo(d .. "/repo")
  local cfg = H.cfg(d, { database_hooks = { [repo .. "/"] = { setup = { "/bin/false" } } } })
  check("a database_hooks key with a trailing slash still matches the repository",
    H.config.database_hooks_for(cfg, repo) ~= nil)
  sh("mkdir -p " .. q(d .. "/managed/occ") .. " && echo keep > " .. q(d .. "/managed/occ/keep"))
  local ok, err = act("new", cfg, { repo = repo, branch = "occ", focus = false })
  check("a refusal before any hook ran releases the registration", not ok and has(err, "already exists")
    and count(H.entries(cfg)) == 0, err)
end)

H.scenario("hidden edits that cannot be opened", function(d)
  local repo = H.repo(d .. "/repo")
  sh("ln -s file.txt " .. q(repo .. "/link") .. " && echo keep > " .. q(repo .. "/secret"))
  gitc(repo, "add -A")
  gitc(repo, "commit -qm setup")
  local cfg = H.cfg(d)
  local ok, made = act("new", cfg, { repo = repo, branch = "t", focus = false })
  assert(ok, made)
  gitc(made.path, "update-index --skip-worktree -- link secret")
  sh("ln -sfn not-there " .. q(made.path .. "/link"))
  local okt, err = act("teardown", cfg, { slug = "t", yes = true })
  check("a hidden symlink retargeted to a missing file refuses teardown",
    not okt and has(err, "git status: link") and H.exists(made.path .. "/link"), okt and "removed" or err)
  if okt then return end
  sh("ln -sfn file.txt " .. q(made.path .. "/link") .. " && echo edit > " .. q(made.path .. "/secret")
    .. " && chmod 000 " .. q(made.path .. "/secret"))
  okt, err = act("teardown", cfg, { slug = "t", yes = true })
  sh("test ! -e " .. q(made.path .. "/secret") .. " || chmod 644 " .. q(made.path .. "/secret"))
  -- root reads any mode, and then the edit is named instead.
  check("a hidden edit in an unreadable file refuses teardown",
    not okt and H.exists(made.path .. "/secret"), okt and "removed" or err)
end)

H.scenario("New branch prompt with a taken name", function(d, world)
  local repo, origin = cloned(d)
  gitc(repo, "branch mine")
  gitc(origin, "branch theirs")
  gitc(repo, "fetch -q")
  local cfg = H.cfg(d)
  world.pick = function() return "new" end
  for name, where in pairs({ mine = "already exists", theirs = "exists on origin" }) do
    rex.ui.input = function() return name end
    local ok, err = act("new", cfg, { repo = repo, focus = false })
    check("New branch '" .. name .. "' is refused without suggesting its deletion",
      not ok and has(err, where) and not has(err, "branch -d") and count(H.entries(cfg)) == 0, err)
  end
  check("the refused names leave no worktree and no extra branch",
    branch_exists(repo, "mine") and not branch_exists(repo, "theirs") and not H.exists(d .. "/managed/mine"))
end)

H.scenario("refused checkout of an origin branch", function(d)
  local repo, origin = cloned(d)
  gitc(origin, "branch topic")
  gitc(repo, "fetch -q")
  local cfg = H.cfg(d)
  sh("mkdir -p " .. q(d .. "/managed/topic") .. " && echo keep > " .. q(d .. "/managed/topic/keep"))
  local ok, err = act("new", cfg, { repo = repo, branch = "topic", focus = false })
  local kept = branch_exists(repo, "topic")
  check("a tracking branch left by a refused creation is named",
    not ok and (not kept or has(err, "new branch topic was kept")), err)
end)

H.scenario("window failure rollback", function(d, world)
  local repo, cfg = H.repo(d .. "/repo"), H.cfg(d)
  world.new_window = function() return nil, "fixture window refusal", true end
  local ok, err = act("new", cfg, { repo = repo, branch = "wf", focus = false })
  check("a refused window removes the worktree, releases the registration and names the kept branch",
    not ok and has(err, "fixture window refusal") and has(err, "new branch wf was kept")
    and not H.exists(d .. "/managed/wf") and not listed(repo, d .. "/managed/wf") and count(H.entries(cfg)) == 0, err)
end)

H.scenario("killed creation is reaped", function(d, world)
  local repo, cfg = H.repo(d .. "/repo"), H.cfg(d, { stale_creating_seconds = 0 })
  world.exec_hook = function(argv)
    if argv[4] == "worktree" and argv[5] == "add" then error("fixture: action killed", 0) end
  end
  local ok = act("new", cfg, { repo = repo, branch = "dead", focus = false })
  world.exec_hook = nil
  local left = H.entries(cfg).dead
  check("an interrupted creation leaves a claimed git_add registration",
    not ok and left and left.operation_token ~= nil and left.phase == "git_add")
  local data = H.json.decode(H.slurp(cfg.registry_path))
  data.entries.dead.created_at = data.entries.dead.created_at - 10
  H.spit(cfg.registry_path, H.json.encode(data))
  local made
  ok, made = act("new", cfg, { repo = repo, branch = "next", focus = false })
  check("the next creation reaps it and reuses its port block",
    ok and made.port_base == 20000 and H.entries(cfg).dead == nil and count(H.entries(cfg)) == 1, made)
end)

H.scenario("teardown reports what it left", function(d, world)
  local repo, cfg = H.repo(d .. "/repo"), H.cfg(d)
  local ok, made = act("new", cfg, { repo = repo, branch = "nogit", focus = false })
  assert(ok, made)
  sh("rm " .. q(made.path .. "/.git") .. " && echo mine > " .. q(made.path .. "/work.txt"))
  local okt, r = act("teardown", cfg, { slug = "nogit", yes = true })
  check("a checkout that lost its .git file is released with leftover_path and a prune hint",
    okt and r.leftover_path == made.path and has(r.note, "worktree prune") and H.exists(made.path .. "/work.txt"),
    okt and H.json.encode(r) or r)

  ok, made = act("new", cfg, { repo = repo, branch = "locked", focus = false })
  assert(ok, made)
  gitc(repo, "worktree lock " .. q(made.path))
  okt, r = act("teardown", cfg, { slug = "locked", yes = true })
  check("a locked worktree refuses teardown and keeps its registration",
    not okt and H.exists(made.path) and H.entries(cfg).locked ~= nil, r)
  sh("rm -rf " .. q(made.path))
  okt, r = act("teardown", cfg, { slug = "locked", yes = true })
  check("a locked worktree deleted by hand is released with an unlock hint",
    okt and has(r.note, "worktree unlock") and listed(repo, made.path), okt and H.json.encode(r) or r)

  ok, made = act("new", cfg, { repo = repo, branch = "fwd", focus = false })
  assert(ok, made)
  world.forwards = { { block_id = "fwd1", connect = "127.0.0.1:" .. made.port_base } }
  world.forward_close_ok = false
  okt, r = act("teardown", cfg, { slug = "fwd", yes = true })
  check("a forward that could not be closed is not reported as closed",
    okt and r.forward_close_error ~= nil and (r.forwards_closed == nil or #r.forwards_closed == 0),
    okt and H.json.encode(r) or r)
end)

H.scenario("submodules", function(d, world)
  local lib, super = H.repo(d .. "/lib"), H.repo(d .. "/super")
  sh("git -C " .. q(super) .. " -c protocol.file.allow=always submodule -q add " .. q(lib) .. " vendor/lib")
  gitc(super, "commit -qm sub")
  world.pane_pwd = super .. "/vendor/lib"
  local cfg = H.cfg(d .. "/s", { worktree_root = false })
  local ok, err = act("new", cfg, { branch = "in-sub", focus = false })
  check("a submodule with the default worktree_root is refused, not created inside .git",
    not ok and has(err, "absolute worktree_root") and count(H.entries(cfg)) == 0
    and not H.exists(super .. "/.git/modules/vendor/lib-worktrees"), err)
  local made
  ok, made = act("new", H.cfg(d .. "/s"), { branch = "in-sub", focus = false })
  check("a submodule works with an absolute worktree_root",
    ok and made.path == d .. "/s/managed/in-sub" and H.exists(made.path .. "/file.txt"), made)

  world.pane_pwd = nil
  local scfg = H.cfg(d .. "/t")
  ok, made = act("new", scfg, { repo = super, branch = "with-sub", focus = false })
  assert(ok, made)
  sh("git -C " .. q(made.path) .. " -c protocol.file.allow=always submodule -q update --init")
  local okt, terr = act("teardown", scfg, { slug = "with-sub", yes = true })
  check("a worktree with an initialised submodule refuses teardown and points at the docs",
    not okt and has(terr, "docs/LIMITATIONS.md") and H.entries(scfg)["with-sub"] ~= nil, terr)
  gitc(super, "worktree remove --force " .. q(made.path))
  okt, terr = act("teardown", scfg, { slug = "with-sub", yes = true })
  check("the documented manual removal lets teardown release it", okt and count(H.entries(scfg)) == 0, terr)
end)

H.scenario("separate-git-dir", function(d)
  local src = H.repo(d .. "/src")
  sh("git clone -q --separate-git-dir=" .. q(d .. "/sep.git") .. " " .. q(src) .. " " .. q(d .. "/sepclone"))
  local ok, err = act("new", H.cfg(d .. "/s", { worktree_root = false }),
    { repo = d .. "/sepclone", branch = "sep-one", focus = false })
  check("a --separate-git-dir clone with the default worktree_root is refused",
    not ok and has(err, "absolute worktree_root"), err)
  local made
  ok, made = act("new", H.cfg(d .. "/t"), { repo = d .. "/sepclone", branch = "sep-one", focus = false })
  check("a --separate-git-dir clone works with an absolute worktree_root",
    ok and made.path == d .. "/t/managed/sep-one" and H.exists(made.path .. "/file.txt"), made)
end)

H.scenario("pull requests", function(d)
  local repo, origin = cloned(d)
  local contributor = d .. "/contributor"
  sh("git clone -q " .. q(origin) .. " " .. q(contributor))
  H.identity(contributor)
  sh("echo pr > " .. q(contributor .. "/pr.txt"))
  gitc(contributor, "add pr.txt")
  gitc(contributor, "commit -qm 'pr work'")
  gitc(contributor, "push -q origin HEAD:refs/pull/7/head")
  local head = gitc(contributor, "rev-parse HEAD")
  local cfg = H.cfg(d)
  local ok, made = act("new", cfg, { repo = repo, pr = 7, focus = false })
  check("pr=7 checks out the pull request head as pr-7 and records its commit",
    ok and made.branch == "pr-7" and gitc(made.path, "rev-parse HEAD") == head
    and H.entries(cfg)["pr-7"].pr_head_sha == head, made)
  if not ok then return end
  local again, err = act("new", cfg, { repo = repo, pr = 7, focus = false })
  check("a second pr=7 is refused while pr-7 is checked out, reserving nothing",
    not again and has(err, "checked out in another worktree") and count(H.entries(cfg)) == 1, err)
  local missing
  missing, err = act("new", cfg, { repo = repo, pr = 4242, focus = false })
  check("an unknown pull request fails without creating a branch",
    not missing and not branch_exists(repo, "pr-4242") and count(H.entries(cfg)) == 1, err)
  gitc(made.path, "commit -q --allow-empty -m review-fix")
  local okt, terr = act("teardown", cfg, { slug = "pr-7", yes = true })
  check("a local commit on a PR checkout refuses teardown", not okt and has(terr, "unpushed work"), terr)
  gitc(made.path, "reset -q --hard " .. head)
  okt, terr = act("teardown", cfg, { slug = "pr-7", yes = true })
  check("an untouched PR checkout can be torn down", okt, terr)

  sh("echo v2 > " .. q(contributor .. "/pr.txt"))
  gitc(contributor, "commit -qa --amend -m 'pr work v2'")
  gitc(contributor, "push -q -f origin HEAD:refs/pull/7/head")
  ok, made = act("new", cfg, { repo = repo, pr = 7, focus = false })
  check("a force-pushed pull request moves the kept pr-7 branch",
    ok and gitc(made.path, "rev-parse HEAD") == gitc(contributor, "rev-parse HEAD") and made.path ~= nil, made)
end)

H.scenario("empty ignored directories", function(d)
  local repo = H.repo(d .. "/repo")
  sh("printf 'build/\\n' > " .. q(repo .. "/.gitignore"))
  gitc(repo, "add .gitignore")
  gitc(repo, "commit -qm ignore")
  local cfg = H.cfg(d)
  local ok, made = act("new", cfg, { repo = repo, branch = "e", focus = false })
  assert(ok, made)
  sh("mkdir -p " .. q(made.path .. "/build/cache/deep"))
  local okt, err = act("teardown", cfg, { slug = "e", yes = true })
  check("an ignored directory tree that holds no file does not block teardown", okt, err)
  ok, made = act("new", cfg, { repo = repo, branch = "e2", focus = false })
  assert(ok, made)
  sh("mkdir -p " .. q(made.path .. "/build/cache") .. " && echo 1 > " .. q(made.path .. "/build/cache/obj"))
  okt, err = act("teardown", cfg, { slug = "e2", yes = true })
  check("one file deep inside an ignored directory still refuses teardown",
    not okt and has(err, "has 1 gitignored path(s)") and H.exists(made.path .. "/build/cache/obj"), err)
end)

H.scenario("a tag named like the default branch", function(d)
  local repo = H.repo(d .. "/repo")
  gitc(repo, "tag main HEAD~1")
  local cfg = H.cfg(d)
  local ok, made = act("new", cfg, { repo = repo, branch = "t", focus = false })
  check("a new branch starts at the main branch, not at the tag called main",
    ok and gitc(made.path, "rev-parse HEAD") == gitc(repo, "rev-parse refs/heads/main"), made)
  if not ok then return end
  gitc(made.path, "commit -q --allow-empty -m local")
  local okt, err = act("teardown", cfg, { slug = "t", yes = true })
  check("its local commit is still measured against the branch", not okt and has(err, "unpushed work"), err)
  gitc(made.path, "reset -q --hard refs/heads/main")
  okt, err = act("teardown", cfg, { slug = "t", yes = true })
  check("and the untouched worktree can be torn down", okt, err)
end)

H.scenario("paths with a newline", function(d)
  local repo = cloned(d)
  gitc(repo, "push -q origin HEAD:refs/pull/7/head")
  local odd = d .. "/odd\nbranch refs/heads/pr-7"
  gitc(repo, "worktree add -q --detach " .. q(odd) .. " main")
  local cfg = H.cfg(d)
  local ok, made = act("new", cfg, { repo = repo, pr = 7, focus = false })
  check("a worktree path that reads like a branch line does not block pr=7", ok and made.branch == "pr-7", made)

  local nl = H.repo(d .. "/line\nbreak")
  local setup = d .. "/setup.sh"
  H.spit(setup, "#!/bin/sh\necho '{\"status\":\"unowned\"}'\n")
  sh("chmod +x " .. q(setup))
  local mcfg = H.cfg(d .. "/m", { database_hooks = { [nl] = { setup = { setup } } } })
  ok, made = act("new", mcfg, { repo = nl, branch = "managed", focus = false })
  check("a managed repository whose path holds a newline is created and left ready",
    ok and H.entries(mcfg).managed.status == "ready" and H.entries(mcfg).managed.operation_token == nil,
    ok and H.json.encode(H.entries(mcfg)) or made)
  local okt, err = act("teardown", mcfg, { slug = "managed", yes = true })
  check("and torn down again", okt and count(H.entries(mcfg)) == 0, err)
end)

H.scenario("configuration paths", function(d)
  local function resolve(opts)
    local ok, cfg = pcall(H.config.resolve, opts)
    return ok, ok and cfg or tostring(cfg)
  end
  local home = os.getenv("HOME")
  H.setenv("HOME", d .. "/home")
  for _, value in ipairs({ "", "relative/data" }) do
    H.setenv("XDG_DATA_HOME", value)
    local ok, cfg = resolve({})
    check("XDG_DATA_HOME='" .. value .. "' falls back to HOME",
      ok and cfg.registry_path == d .. "/home/.local/share/rex-worktree-ops/registry.json", ok and cfg.registry_path or cfg)
  end
  H.setenv("XDG_DATA_HOME", d .. "/xdg/")
  local ok, cfg = resolve({})
  check("an absolute XDG_DATA_HOME is used", ok and cfg.registry_path == d .. "/xdg/rex-worktree-ops/registry.json",
    ok and cfg.registry_path or cfg)
  H.setenv("XDG_DATA_HOME", nil)
  H.setenv("HOME", nil)
  ok, cfg = resolve({})
  check("a missing HOME is an error, not a registry relative to the working directory",
    not ok and has(cfg, "HOME is not set"), ok and cfg.registry_path or cfg)
  ok, cfg = resolve({ data_dir = "/abs/data", worktree_root = "/abs/wt" })
  check("absolute paths need no HOME", ok and cfg.registry_path == "/abs/data/registry.json", cfg)
  H.setenv("HOME", home)

  local rejected = {
    ["a port pool past 65535"] = { port_base = 65530 },
    ["a keyed repos table"] = { repos = { main = "/x" } },
    ["a ~user worktree_root"] = { worktree_root = "~someone/x" },
    ["a repository named twice in database_hooks"] =
      { database_hooks = { ["/r"] = { setup = { "/s" } }, ["/r/"] = { setup = { "/s" } } } },
  }
  for name, opts in pairs(rejected) do
    ok, cfg = resolve(opts)
    check("setup rejects " .. name, not ok and has(cfg, "rex-worktree-ops:"), cfg)
  end
  ok, cfg = resolve({ repos = { "/srv/one/", "/srv/two//", "~/three/", "/" } })
  check("repos lose trailing slashes, which would leave the repository picker without a title",
    ok and cfg.repos[1] == "/srv/one" and cfg.repos[2] == "/srv/two" and cfg.repos[3] == home .. "/three"
      and cfg.repos[4] == "/", ok and table.concat(cfg.repos, " ") or cfg)
  ok, cfg = pcall(H.config.resolve, "not a table")
  check("setup rejects a non-table argument", not ok and has(cfg, "expects a table"), cfg)
end)

print(("\n%d passed, %d failed"):format(H.pass, H.fail))
os.exit(H.fail == 0 and 0 or 1)
