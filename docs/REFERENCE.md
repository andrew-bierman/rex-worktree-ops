# Reference

## Actions

Run an action from the palette, a key binding, or `rex do FILE --action NAME k=v`. Arguments skip the prompts. `?` marks an optional argument.

| Action | Args | What it does |
| --- | --- | --- |
| `worktree_new` | `repo? branch? pr? base? focus?` | Picks a new branch, an existing branch or a PR. Runs `git worktree add`, reserves a port block and DB name, opens the window (agent shell left, dev over tests on the right). A PR is fetched from `pull/N/head` into local branch `pr-N`. |
| `worktree_open` | `slug` | Reopens a registered, ready linked checkout in the invocation session. Reuses its runtime allocation and returns the existing window when it is already open. |
| `worktree_ports` | `slug? interactive?` | Shows each allocation joined with the live listening ports per pane. Flags ports outside the block. Returns the data as the action result. |
| `worktree_preview` | `slug? open?` | Runs `rex forward open --no-open` on the dev pane, then opens the URL. Reuses an active forward to a port the dev pane still listens on. Needs exactly one listening port in the dev pane, inside the block. |
| `worktree_teardown` | `slug? yes? discard_ignored?` | Removes the worktree if it is safe (see below). `yes=true` skips only the confirmation. `discard_ignored=true` accepts deleting gitignored files. |

The repo comes from `repo=`, else the pane's working directory, else `repos` in the config. The pane's directory is known only if its shell reports it (OSC 7). Without that, the action falls through to `repos`. A relative `repo=` is resolved from the pane's directory. A pane whose shell reports another host needs an explicit `repo=`.

Teardown refuses when the worktree is dirty (untracked files count), has unpushed commits, or holds gitignored files such as `.env.local` or SQLite files that `git worktree remove` would silently delete. Commits on any remote-tracking branch count as pushed. A branch with no upstream otherwise counts as unpushed unless its commit is contained in the base recorded at creation. Teardown also refuses edits hidden by `skip-worktree` or `assume-unchanged`. After confirming, it re-runs the checks and runs plain `git worktree remove`. It then runs any eligible database teardown hook, frees the allocation, closes forwards, and closes the window last. If Git refuses, the database, panes and allocation are preserved. The branch is kept.

## Reopen a worktree

After a Rex restart or manual window closure, choose an existing session on the same Rex server and pass the exact registered slug:

```sh
rex --autostart=false -S "$rxw_endpoint" do "$rxw_init" -s "$session" --action worktree_open slug=feat-one
```

An `opened` result includes the new session, window, and role-to-block IDs. An `already_open` result identifies the recorded window, including when it lives in another session on that server or a pane was closed.

### Pending reopen recovery

The files below are beside `registry.json` in the configured `data_dir`.

1. Confirm that the action has stopped and that no create, open, or teardown action is active against the registry. If cancellation left `registry.json.lock` behind and the next action still reports `registry is busy`, remove the lock directory (and the `owner` file inside it, if any) after confirming it is abandoned. `registry.json.lock.owner` beside it is a permanent lock file and stays.
2. Read `registry.json.reopen.<slug>.json`. It records the destination session ID, expected label, and any exact replacement window ID returned by Rex. Use `rex --autostart=false -S "$rxw_endpoint" session ls --json` and `rex --autostart=false -S "$rxw_endpoint" window ls -s "$destination_id" --json` to inspect the intended server. Verify its exact session and window IDs and its ownership before closing it.
3. If the ready registry entry already points to the live replacement with the recorded exact IDs, repeat `worktree_open` to clear the pending record. Otherwise, retain the pending file until you can confirm that the attempt produced no live replacement or verify that the exact replacement has closed. Back up the pending file before clearing it, then retry with the original slug. Teardown of that slug remains blocked while the pending record exists.

## Configuration

All keys are optional.

| Key | Default | Meaning |
| --- | --- | --- |
| `data_dir` | `$XDG_DATA_HOME/rex-worktree-ops` | Holds `registry.json`. Absolute or `~/`. |
| `port_base` | `20000` | First port of block 0. Keep the pool outside `/proc/sys/net/ipv4/ip_local_port_range` (default 32768-60999). `worktree_new` warns on overlap. `port_base + max_worktrees * port_block_size - 1` must not exceed 65535. |
| `port_block_size` | `10` | Ports per worktree. |
| `max_worktrees` | `100` | Number of blocks. |
| `worktree_root` | `<repo>-worktrees` | Worktrees go in `<root>/<slug>`. A relative root is resolved against the main repository, `~/` is your home directory, and symlinks are resolved. |
| `base_ref` | origin/HEAD, else main, else master | Where new branches start. With none of these, `worktree_new` fails and asks for `base_ref` (or `base=`). It never falls back to `HEAD`. |
| `repos` | `{}` | Repos offered when the pane is not in a git repo. Absolute or `~/` paths. |
| `database_hooks` | `{}` | Optional database setup and teardown argv, keyed by the absolute main repository path as Git reports it (symlinks resolved; a trailing slash, `//` and `/./` are normalised). |
| `commands` | all `nil` | argv per pane role (`agent`, `dev`, `tests`). `nil` is a shell. `setup` rejects other roles and anything that is not a string argv array. |
| `env` | `{}` | Extra env vars. Values may use `{slug} {port_base} {db_name} {redis_db}`. |
| `label_prefix` | `wt` | Pane labels are `<prefix>.<slug>.<role>`. No colons. |
| `opener` | `{ "xdg-open" }` (`{ "/usr/bin/open" }` on macOS) | argv that opens the preview URL. |
| `rex_bin` | `rex` from `PATH` or a common install directory | Absolute path to the Rex CLI, for servers started with a minimal `PATH`. |
| `git_timeout` | `8` | Timeout in seconds for each Git call or database hook. `git worktree add` and `remove` get at least 20. |
| `stale_creating_seconds` | `600` | Age at which `worktree_new` can reap manual-database `creating` entries whose worktree directory never appeared: unclaimed ones, and ones a killed action left claimed in phase `git_add` when Git records no worktree at the path. |

Variables injected into the three initial panes: `PORT_BASE`, `PORT` (same as the base), `PORT_RANGE_END`, `DB_NAME` (`wt_<slug>`), `REDIS_DB` (block index mod 16), `REDIS_PREFIX` (`<slug>:`), `WORKTREE_SLUG`, `WORKTREE_PATH`, `WORKTREE_BRANCH`, plus your `env`.

To use them in a command, go through a shell: `{ "sh", "-c", 'exec cmd --port "$PORT"' }`.

### Per-repository database hooks

By default, create and drop databases yourself using the pane's `DB_NAME`. Teardown preserves existing databases and frees the name for reuse. To opt in, add this option to `setup{}` with the absolute path of the main repository and a helper available after the worktree is removed.

```lua
database_hooks = {
  ["/home/me/src/example"] = {
    setup = { "/home/me/bin/worktree-db", "create", "--profile", "local dev" },
    teardown = { "/home/me/bin/worktree-db", "drop", "--profile", "local dev" },
  },
},
```

Hooks run in the main repository with the configured argv and the `git_timeout` limit. Each array element is one argument. Setup runs after Git creates the worktree and before panes start. Both hooks receive `DB_NAME`, `WORKTREE_PATH`, `WORKTREE_REPO`, and `WORKTREE_DB_OWNER` (a unique registration ID). When setup is configured, the allocated `DB_NAME` also takes precedence over an `env.DB_NAME` override in the initial panes.

On success, setup prints a single JSON object. Return `{"status":"created","receipt":"opaque-value"}` only when the helper created and marked the exact database for this registration. Return `{"status":"unowned"}` for a database whose ownership was never established.

Teardown requires a saved ownership receipt and an unchanged teardown argv from registration. After Git removal, the hook receives the saved receipt in `WORKTREE_DB_RECEIPT`. See [RELEASING.md#recover-database-hook-actions](RELEASING.md#recover-database-hook-actions) to retry an owned cleanup or recover an interrupted operation.

## How it works

The plugin keeps a JSON registry of worktrees and port blocks. Block `i` owns `port_base + i*size` to `+size-1`. `worktree_new` takes the lowest block that is neither registered nor listening (`ss -ltn`), runs `git worktree add`, then opens the window with `rex.layout`. Pane commands are wrapped as `env K=V ... <command>`, because Rex terminal options have no `env` field. Design decisions and the Rex API findings are in [DESIGN.md](DESIGN.md).
