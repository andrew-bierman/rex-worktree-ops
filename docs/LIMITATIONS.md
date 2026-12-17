# Limitations and what is untested

- Only the panes created by `worktree_new` or `worktree_open` get the variables. A shell rc file can override them. All three roles share the same `PORT` (= `PORT_BASE`).
- Ports are reserved, not enforced. A process can still bind elsewhere; `worktree_ports` flags it. The allocator uses `ss` on Linux and cannot see UDP or ports not yet bound. Blocks inside the kernel's ephemeral range can be taken by any outgoing connection, hence the default of 20000 and the warning.
- `REDIS_DB` is the block index mod 16. From the 17th concurrent worktree on it is shared with an earlier one. `worktree_new` returns a warning, and isolation then rests on `REDIS_PREFIX`, which many clients ignore.
- `git_timeout` applies to each Git call. For an interrupted creation, follow [RELEASING.md#recover-database-hook-actions](RELEASING.md#recover-database-hook-actions). A cancelled reopen can leave a pending record and abandoned lock; see [REFERENCE.md#pending-reopen-recovery](REFERENCE.md#pending-reopen-recovery).
- Use one local Rex server and one plugin version at a time for a registry. Registry writers share a lock directory and publish by atomic rename. Window ownership checks are scoped to the selected Rex server.
- `pr-N` branches are read-only fetches of the PR head, not tracking the contributor's fork. Re-running `worktree_new` for a PR force-updates a kept `pr-N` (the old tip stays in the reflog). It refuses if `pr-N` is checked out in another worktree. A clean, review-only PR checkout can be torn down. Any new local commit blocks teardown.
- The ports view is a palette list. Rex has no panel or status API and no server-wide ports method, so the plugin queries each pane.
- Empty Lua tables encode as `{}` in JSON, so empty lists in action results appear as `{}`.
- Linux only. `ss` and `xdg-open` are assumed. macOS and Windows are untested.

## Not verified by any test

- App rendering and real user interaction for `rex.ui.pick` and `rex.ui.input`. The isolated test substitutes a teardown confirmation picker.
- Opening a browser (`open=true`). Tests use `open=false`.
- The repository picker used with multiple configured repositories.
- Checking out an existing remote-only branch (git DWIM). Tests create new branches and a fake PR ref.
- Teardown when the window was already closed by hand, teardown run from a pane inside the window being closed, the preview `orphaned` filter, and the multiple-ports failure message.
- More than 16 concurrent worktrees (the Redis sharing warning).
- macOS and Windows.
