# Limitations and what is untested

- Only the panes created by `worktree_new` or `worktree_open` get the variables. A shell rc file can override them. All three roles share the same `PORT` (= `PORT_BASE`).
- Ports are reserved, not enforced. A process can still bind elsewhere; `worktree_ports` flags it. The allocator uses `ss` on Linux and cannot see UDP or ports not yet bound. Blocks inside the kernel's ephemeral range can be taken by any outgoing connection, hence the default of 20000 and the warning.
- `REDIS_DB` is the block index mod 16. From the 17th concurrent worktree on it is shared with an earlier one. `worktree_new` returns a warning, and isolation then rests on `REDIS_PREFIX`, which many clients ignore.
- `git_timeout` applies to each Git call. For an interrupted creation, follow [RELEASING.md#recover-database-hook-actions](RELEASING.md#recover-database-hook-actions). A cancelled reopen can leave a pending record; see [REFERENCE.md#pending-reopen-recovery](REFERENCE.md#pending-reopen-recovery). Where `flock` is installed, the next action takes over the registry lock of an action that was interrupted (Ctrl-C, SIGTERM). A client killed with SIGKILL keeps the lock for up to an hour, and without `flock` an abandoned lock stays until it is removed by hand. The interrupted registration itself keeps its claim either way.
- Use one local Rex server and one plugin version at a time for a registry. Registry writers share a lock directory and publish by atomic rename. Window ownership checks are scoped to the selected Rex server.
- `pr-N` branches are read-only fetches of the PR head, not tracking the contributor's fork. Re-running `worktree_new` for a PR force-updates a kept `pr-N` (the old tip stays in the reflog). It refuses if `pr-N` is checked out in another worktree. A clean, review-only PR checkout can be torn down. Any new local commit blocks teardown.
- The ports view is a palette list. Rex has no panel or status API and no server-wide ports method, so the plugin queries each pane.
- Empty Lua tables encode as `{}` in JSON, so empty lists in action results appear as `{}`.
- A worktree with an initialised submodule cannot be torn down: Git refuses `git worktree remove` without `--force`, which the plugin never passes. Teardown stops in phase `git_remove` with the allocation kept. After checking that nothing in the checkout is needed, run `git worktree remove --force <path>` yourself, then `worktree_teardown` again to release the registration.
- A submodule, or a clone made with `--separate-git-dir`, keeps its git directory apart from its checkout. `worktree_new` refuses there unless `worktree_root` is an absolute path, because the default sibling directory would land inside or beside the git directory.
- `worktree_new` refuses a new branch whose name is already a tag or a remote-tracking ref (`origin/topic`, `v1.0`). To check out a branch that exists only on a remote other than `origin`, create the local branch first.
- Teardown treats work as merged when HEAD is contained in the base or, for a branch with file changes, when merging HEAD into the base changes nothing (a squash or rebase merge). The second test needs Git 2.38 or later.
- Linux only. `ss` and `xdg-open` are assumed. macOS and Windows are untested.

## Not verified by any test

- App rendering and real user interaction for `rex.ui.pick` and `rex.ui.input`. The isolated test substitutes a teardown confirmation picker.
- Opening a real browser. Tests use `/usr/bin/true` or a recording script as the opener.
- The repository picker used with multiple configured repositories.
- The preview `orphaned` filter (the `away` state is tested).
- More than 16 concurrent worktrees (the Redis sharing warning).
- macOS and Windows.
