# Design

## Goal

Worktrees isolate files. Runtime state (ports, databases, Redis) stays shared,
so parallel agents or branches collide. rex-worktree-ops allocates those
resources per worktree and starts the worktree's panes with them already in the
environment. Existing Rex tools only choose or create worktrees.

## Decisions

- **Env via `env` wrapper, not a terminal option.** Observed: the terminal flavor has no
  `env` option (an `options.env` is silently ignored in one probe note; the schema lists none).
  `command = {"env","K=V",...,argv...}` works and `cwd` is honoured. Commands that need the
  variables must read them from a shell (`sh -c 'exec x --port "$PORT"'`).
- **Registry writers share an atomic lock directory** beside `registry.json` in
  `~/.local/share/rex-worktree-ops/`. They check the temporary file write and
  close before publishing by rename. Create holds the lock from reservation
  through publication or rollback. Teardown
  acquires the lock after confirmation and rechecks the selected entry.
- **Reopen checks exact IDs on the selected Rex server.** A valid session list
  or window view establishes absence. Before creating the replacement, reopen
  writes a pending file so an interrupted response can be inspected. It
  publishes the new IDs to the same entry and preserves the recorded allocation.
- **Allocation:** block index `i` owns `[port_base + i*size, +size-1]`; lowest free index
  that is neither registered nor currently listening (`ss -H -ltn`, best effort).
  `DB_NAME = wt_<slug>`, `REDIS_DB = i mod 16` (shared from i >= 16; warned), `REDIS_PREFIX = <slug>:`.
- **Labels use dots** (`wt.<slug>.<role>`): a colon makes `rex forward open BLOCK` parse
  the label as host:port. The registry also stores window and block ids (new_window
  returns them in layout order), so teardown never depends on labels.
- **Preview:** `rex forward open` runs in the foreground, so the action starts it with
  `rex.exec.start{detach=true}` (the documented way; no `setsid`) and finds the new forward through `rex forward ls --json` (matching the
  connect port to the worktree's block). The documented `--url-only` is stale; the real flag is
  `--no-open`. `rex.sleep` does not exist in config actions, so polling uses the handle's `h:wait(0.3)`.
  No forward ids are stored: forwards are matched by port block, which also lets teardown close them.
- **Teardown order:** safety checks (dirty, unpushed, gitignored files), confirm, the same
  checks again, `git worktree remove` (no `--force`), owned database cleanup, release the allocation, close forwards,
  release the registry lock, `session.close_window` last. If git refuses, panes and allocation
  are untouched. Closing the window after the lock is released matters: a teardown run from
  inside that window dies with its pane, and used to leave the lock behind. If Git drops the
  worktree but cannot delete every file, teardown finishes and returns `leftover_path`. Branches are kept. Database teardown
  requires an opted-in repository, unchanged command and a matching ownership receipt.
  Reopen checks the Git marker and preserves the receipt without repeating setup.
  [Hook contract](REFERENCE.md#per-repository-database-hooks)
- **Window lookup:** `rex window move` keeps window and block IDs but changes the session, so
  open, ports, preview and teardown look the recorded window up across all sessions
  (after `session.attach_all`, without which Rex refuses calls to other sessions).
- **Spawned `rex` commands** get `REX_SERVER` from `server.status`. Without it they reach the
  default local server, not necessarily the one running the action.
- **Unpushed check:** a HEAD contained in any remote-tracking branch is pushed. Otherwise `rev-list --count @{u}..HEAD`; exit 128 (no upstream) counts as
  unpushed unless the worktree's HEAD commit is an ancestor of `entry.base` (stored at
  creation), tested in the main repo. The base never falls back to the literal `HEAD`;
  without a base, `worktree_new` fails (new branch) or teardown treats it as unpushed.
- **Ignored files:** `git status` omits them and `worktree remove` deletes them, so teardown
  lists `ls-files -o -i --exclude-standard` and requires `discard_ignored=true`. Edits hidden by `skip-worktree` or `assume-unchanged` are
  missed by both too, so teardown compares those files with the index and refuses.
- **PRs** use `git fetch origin pull/N/head:pr-N` (GitHub ref convention), avoiding a `gh` dependency.
- **Top level stays side-effect free.** `rex config check` executes the file; setup only
  calls `rex.action`.

## Data formats

`registry.json`:

```json
{ "version": 1, "entries": {
  "feat-one": {
    "slug": "feat-one", "repo": "/src/app", "path": "/src/app-worktrees/feat-one",
    "branch": "feat/one", "base": "origin/main", "index": 0,
    "port_base": 20000, "port_count": 10, "db_name": "wt_feat_one", "redis_db": 0,
    "session_id": "session:...", "window_id": "window:...",
    "blocks": { "agent": "block:...", "dev": "block:...", "tests": "block:..." },
    "created_at": 1790000000, "status": "ready" } } }
```

`status` is `creating` between reservation and window creation. Such an entry
can survive an interruption and is available for teardown after inspection.
`registry.json.reopen.<slug>.json` records a reopen in progress. See the
[recovery procedure](REFERENCE.md#pending-reopen-recovery) and
[implementation notes](solutions/design-patterns/rex-worktree-reopen.md).

## What was found in the Rex API

Server `0.1.0-preview.22`, API revision 19. These are observations from probing that one pre-release version; nothing here is confirmed against other versions.

- Terminal options: `shell, command[], cwd, path_prepend[], initial_input, exit{...}`; no env.
- No top-level ports method or server event. There is a per-terminal `ports` method and a
  `ports_changed` block event that the docs omit. Hence the per-pane ports view.
- `pwd` (terminal method) gives a pane's directory, possibly as a `file://` URL.
- `session.close_window` closes every block in the window; `forward ls --json` rows have
  `block_id, state, listen, connect`.
- The 30s limit was not enforced under `rex do`; the docs state it for config-file actions.
- Smoke-test corrections to earlier notes: a detached `rex forward open` printed the URL
  to the exec's stdout once, but that is timing dependent, so `forward ls` is the source of truth.

## Prior art and libraries

Adopted (built in or standard): `rex.json` (registry, not a hand parser), `rex.exec` (git, ss,
rex CLI), `rex.ui.pick/input` (prompts), `rex.layout` (window), `git worktree` (not a
reimplementation), `ss` from iproute2 (port probing), `xdg-open`.

Considered and not used:

- **Conductor** exposes a block of 10 ports per workspace; this plugin uses the same block convention. **Portless** gives worktrees named `.localhost` URLs (ports only).
- **worktrunk** (worktree CLI with hooks), **wt (tokenbooks)**, **Binky**, **devports**, **Portool**, **treehouse**: standalone CLIs that create worktrees and/or allocate ports and databases. None was installed or run; they are known from their public descriptions only. Not used as the base because each owns worktree creation and its own state, and none drives `rex.layout`. Running one under `rex.exec` would add a second source of truth next to Rex. Worktrunk hooks are worth revisiting for hook-based DB setup.
- Community Rex plugins were not read. Conventions come from the Rex docs only.

## Not implemented

These are not features. None of them exist.

- Ports view following `ports_changed` in a `rex do` watcher (the event is observed but not wired).
- Registry reconcile: drop entries whose directory and session are gone.
- Verify the prompt flows and a real `init.lua` install on a connected app.

## History

[docs/history/](history/) holds a note on the bug classes found in review.
