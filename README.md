# rex-worktree-ops

A [Rex](https://www.superlogical.com/rex/docs) plugin that gives every git worktree its own ports, database name and Redis namespace, and opens a window for it.

## Why

A git worktree isolates files, not runtime state. Two worktrees still fight over port 3000, the same dev database and the same Redis. This plugin reserves a port block, a database name and a Redis prefix per worktree. It starts the worktree's panes with those values as environment variables, and it tears the worktree down only when that is safe.

## Install

### Requirements

- Linux, Bash, Git, `ss` from iproute2, and Rex `1.0.1` (API revision 31) or later (verified on Rex 1.0.1, API 31; earlier quick-start trials ran on `0.1.0-preview.22`).
- [Amber](https://github.com/rawnly/amber) CLI requires Rex API revision >= 18.

### With Amber (recommended)

Add `rex-worktree-ops` to `${XDG_CONFIG_HOME:-$HOME/.config}/rex/init.lua` (`main = "rex_worktree_ops"` is required because the Lua module name differs from the repository name):

```lua
local amber = dofile(os.getenv("HOME") .. "/.local/share/rex/amber/amber.lua")

amber.setup({
  plugins = {
    {
      "andrew-bierman/rex-worktree-ops",
      main = "rex_worktree_ops",
      version = "^0.2.0",
      opts = {
        port_base = 20000,
        commands = {
          dev   = { "sh", "-c", 'exec npm run dev -- --port "$PORT"' },
          tests = { "sh", "-c", "exec npm test -- --watch" },
        },
      },
    },
  },
})

rex.bind("ctrl+b>w", "worktree_new") -- optional; actions also show in the palette
```

If you installed Amber with Homebrew, replace the `dofile` path with the path printed by `brew info amber-rex` (for example `/opt/homebrew/opt/amber-rex/libexec/amber.lua`). If your `init.lua` already loads `amber` earlier, omit the `local amber = ...` line.

Then reload Rex and install:

```sh
rex config reload
amber install andrew-bierman/rex-worktree-ops
rex config check
```

For a config that only loads Worktree Ops, expect `actions: 5`.

### Manual install (without Amber)

For manual pinning from the public `andrew-bierman/rex-worktree-ops` repository, use Rex 1.0.1 (API 31) from a checksum-verified vendor archive and follow the [pinning instructions](docs/RELEASING.md#install-or-upgrade). See the runbook for [validation and recovery](docs/RELEASING.md#recover) and the [verified drill](docs/release-evidence/pinned-install-recovery.md).

Add this to `${XDG_CONFIG_HOME:-$HOME/.config}/rex/init.lua` after pinning the plugin.

```lua
local config_home = os.getenv("XDG_CONFIG_HOME")
if not config_home or config_home == "" then
  config_home = os.getenv("HOME") .. "/.config"
end
local dir = config_home .. "/rex/plugins/rex-worktree-ops/lua/"
package.path = dir .. "?.lua;" .. dir .. "?/init.lua;" .. package.path

require("rex_worktree_ops").setup{
  port_base = 20000,
  commands = {
    dev   = { "sh", "-c", 'exec npm run dev -- --port "$PORT"' },
    tests = { "sh", "-c", "exec npm test -- --watch" },
  },
}

rex.bind("ctrl+b>w", "worktree_new") -- optional; actions also show in the palette
```

Run the config check only after the runbook's pinning block succeeds and `Installed plugin checkout` shows the approved full SHA. Set `rex_binary` to the verified executable's absolute path and `rxw_endpoint` to the intended Unix endpoint. Use the `rxw_init` path from the pinning instructions.

```bash
"$rex_binary" --autostart=false -S "$rxw_endpoint" config check "$rxw_init"
```

For a config that only loads Worktree Ops, expect `actions: 5`. Put the verified Rex binary on your shell's `PATH` for the examples below. The Rex server also resolves `git`, `mkdir`, `rmdir`, `test`, `sleep`, and `env` through its own `PATH`. Activate the pinned checkout and verify the intended endpoint using the [release runbook](docs/RELEASING.md#install-or-upgrade).

You can also run the optional installer from a local clone (`bash install.sh --help`) or via curl:

```sh
curl -fsSL https://raw.githubusercontent.com/andrew-bierman/rex-worktree-ops/main/install.sh | bash
```

The installer prints a setup snippet and leaves `init.lua` for you to edit.

## Quick start

After the Install step, from a pane inside a git repo, open the command palette and run `worktree_new`.

To drive it from a shell instead, create a throwaway session, then pass its name with `-s` and arguments so nothing prompts. `rex new` takes the working directory with `-c`. Without `-s`, `rex do` picks a session from its environment or default, so pass `-s` to be sure. `--action` runs the action from the `init.lua` you name, so that file must load the plugin (the Install snippet does):

```sh
rex new demo -c "$PWD"
rex do ~/.config/rex/init.lua -s demo --action worktree_new repo="$PWD" branch=feat/one focus=false
rex do ~/.config/rex/init.lua -s demo --action worktree_ports slug=feat-one interactive=false
rex do ~/.config/rex/init.lua -s demo --action worktree_teardown slug=feat-one yes=true
rex kill demo
```

The `worktree_new` call creates the worktree and a window with three panes. `worktree_ports` shows the allocation and what is listening. `worktree_teardown` removes everything if the worktree is clean.

The commands above, with a scratch `init.lua` that loads a clone of this repo instead of `~/.config/rex/init.lua`, returned the fields below (the literal `~/.config` form was not run; see Limitations). Real output of `worktree_new`, from the smoke test (ids shortened, path sanitised, `port_base` set to 43200 by the test config):

```json
{
  "slug": "feat-one",
  "branch": "feat/one",
  "path": "<data>/worktrees/feat-one",
  "port_base": 43200,
  "port_range_end": 43209,
  "db_name": "wt_feat_one",
  "blocks": { "agent": "block:01a2...", "dev": "block:01a2...", "tests": "block:01a2..." },
  "window_id": "window:01a2...",
  "warnings": ["port pool 43200-44199 overlaps the ephemeral range 32768-60999: ..."]
}
```

The warning is expected there. The default `port_base` of 20000 does not trigger it.

## Actions

Run an action from the palette, a key binding, or `rex do FILE --action NAME k=v`. Arguments skip the prompts. `?` marks an optional argument.

| Action | Args | What it does |
| --- | --- | --- |
| `worktree_new` | `repo? branch? pr? base? focus?` | Picks a new branch, an existing branch or a PR. Runs `git worktree add`, reserves a port block and DB name, opens the window (agent shell left, dev over tests on the right). A PR is fetched from `pull/N/head` into local branch `pr-N`. |
| `worktree_open` | `slug` | Reopens a registered, ready linked checkout in the invocation session. Reuses its runtime allocation and returns the existing window when it is already open. |
| `worktree_ports` | `slug? interactive?` | Shows each allocation joined with the live listening ports per pane. Flags ports outside the block. Returns the data as the action result. |
| `worktree_preview` | `slug? open?` | Runs `rex forward open --no-open` on the dev pane, then opens the URL. Reuses an existing forward. Needs exactly one listening port in the dev pane. |
| `worktree_teardown` | `slug? yes? discard_ignored?` | Removes the worktree if it is safe (see below). `yes=true` skips only the confirmation. `discard_ignored=true` accepts deleting gitignored files. |

The repo comes from `repo=`, else the pane's working directory, else `repos` in the config. The pane's directory is known only if its shell reports it (OSC 7). Without that, the action falls through to `repos`.

Teardown refuses when the worktree is dirty (untracked files count), has unpushed commits, or holds gitignored files such as `.env.local` or SQLite files that `git worktree remove` would silently delete. A branch with no upstream counts as unpushed unless its commit is contained in the base recorded at creation. After confirming, it re-runs the checks and runs plain `git worktree remove`. It then runs any eligible database teardown hook, frees the allocation, closes forwards, and closes the window last. If Git refuses, the database, panes and allocation are preserved. The branch is kept.

Headless runs need all arguments supplied explicitly. Without a connected app, Rex `0.1.0-preview.22` reports `cannot show prompt (unsupported)` for the teardown prompt and leaves the worktree in place. Pass `yes=true` only when you intend to remove the worktree, and use `interactive=false` with `worktree_ports` to return the list without opening the palette.

An isolated Linux trial on that Rex version verified config loading, the quick-start layout, port discovery, and teardown. Confirmation in a connected app still needs testing.

## Reopen a worktree

After a Rex restart or manual window closure, choose an existing session on the same Rex server and pass the exact registered slug. Use the pinned install's `rxw_init` and intended Unix endpoint from the release runbook.

```sh
rex --autostart=false -S "$rxw_endpoint" do "$rxw_init" -s "$session" --action worktree_open slug=feat-one
```

An `opened` result includes the new session, window, and role-to-block IDs. The unfocused window starts fresh agent, dev, and tests commands in the registered checkout with the same ports, database name, and Redis allocation. Existing files and commits stay in place. Terminal processes and scrollback from the prior window are outside this action's scope. An `already_open` result identifies the recorded window, including when it lives in another session on that server or a pane was closed.

If registration is incomplete or Git reports a different checkout or branch, inspect the recorded path and branch before retrying. A busy registry means another action holds the write lock. A failed Rex inventory or view makes ownership uncertain. Retry after the active action finishes or the endpoint responds. An unresolved creation gives a pending reopen diagnostic.

### Pending reopen recovery

The files below are beside `registry.json` in the configured `data_dir`.

1. Confirm that the action has stopped and that no create, open, or teardown action is active against the registry. If cancellation left `registry.json.lock` behind, remove the empty lock directory with `rmdir` after confirming it is abandoned.
2. Read `registry.json.reopen.<slug>.json`. It records the destination session ID, expected label, and any exact replacement window ID returned by Rex. Use `rex --autostart=false -S "$rxw_endpoint" session ls --json` and `rex --autostart=false -S "$rxw_endpoint" window ls -s "$destination_id" --json` to inspect the intended server. A matching label is a candidate for inspection. Verify its exact session and window IDs and its ownership before closing it.
3. If the ready registry entry already points to the live replacement with the recorded exact IDs, repeat `worktree_open` to clear the pending record. Otherwise, retain the pending file until you can confirm that the attempt produced no live replacement or verify that the exact replacement has closed. Back up the pending file before clearing it, then retry with the original slug. Teardown of that slug remains blocked while the pending record exists.

## Configuration

All keys are optional.

| Key | Default | Meaning |
| --- | --- | --- |
| `data_dir` | `$XDG_DATA_HOME/rex-worktree-ops` | Holds `registry.json`. |
| `port_base` | `20000` | First port of block 0. Keep the pool outside `/proc/sys/net/ipv4/ip_local_port_range` (default 32768-60999). `worktree_new` warns on overlap. |
| `port_block_size` | `10` | Ports per worktree. |
| `max_worktrees` | `100` | Number of blocks. |
| `worktree_root` | `<repo>-worktrees` | Worktrees go in `<root>/<slug>`. |
| `base_ref` | origin/HEAD, else main, else master | Where new branches start. With none of these, `worktree_new` fails and asks for `base_ref` (or `base=`). It never falls back to `HEAD`. |
| `repos` | `{}` | Repos offered when the pane is not in a git repo. |
| `database_hooks` | `{}` | Optional database setup and teardown argv, keyed by the absolute main repository path. |
| `commands` | all `nil` | argv per pane role (`agent`, `dev`, `tests`). `nil` is a shell. |
| `env` | `{}` | Extra env vars. Values may use `{slug} {port_base} {db_name} {redis_db}`. |
| `label_prefix` | `wt` | Pane labels are `<prefix>.<slug>.<role>`. |
| `opener` | `{ "xdg-open" }` | argv that opens the preview URL. |
| `git_timeout` | `8` | Timeout in seconds for each Git call or database hook. |
| `stale_creating_seconds` | `600` | Age at which `worktree_new` can reap unclaimed, manual-database `creating` entries whose worktree directory never appeared. |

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

On success, setup prints a single JSON object. Return `{"status":"created","receipt":"opaque-value"}` only when the helper created and marked the exact database for this registration. Use a non-secret receipt that binds the backend, resource and owner. Return `{"status":"unowned"}` for a database whose ownership was never established, including a pre-existing database. Unowned and legacy databases stay under manual management. Setup alone is supported, with manual cleanup.

Teardown requires a saved ownership receipt and an unchanged teardown argv from registration. The confirmation identifies the owned database to drop. `yes=true` skips the prompt, and `discard_ignored=true` separately consents to deleting ignored files. After Git removal, the hook receives the saved receipt in `WORKTREE_DB_RECEIPT`. It must verify the exact resource and owner as part of the deletion operation, preserve any replacement, and succeed if it verifies the original resource is already absent.

Reopening checks the registration marker and reuses the recorded database name and receipt without running setup again. Resolve interrupted operations and restore any changed teardown command before reopening.

A hook failure fails the action. See the [database hook recovery procedure](docs/RELEASING.md#recover-database-hook-actions) to retry an owned cleanup or recover an interrupted operation.

## How it works

The plugin keeps a JSON registry of worktrees and port blocks. Block `i` owns `port_base + i*size` to `+size-1`. `worktree_new` takes the lowest block that is neither registered nor listening (`ss -ltn`), runs `git worktree add`, then opens the window with `rex.layout`. Pane commands are wrapped as `env K=V ... <command>`, because Rex terminal options have no `env` field. Design decisions and the Rex API findings are in [docs/DESIGN.md](docs/DESIGN.md).

## Limitations

What is not enforced, and what has not been tested.

- Only the panes created by `worktree_new` or `worktree_open` get the variables. A shell rc file can override them. All three roles share the same `PORT` (= `PORT_BASE`).
- Ports are reserved, not enforced. A process can still bind elsewhere; `worktree_ports` flags it. The allocator uses `ss` on Linux and cannot see UDP or ports not yet bound. Blocks inside the kernel's ephemeral range can be taken by any outgoing connection, hence the default of 20000 and the warning.
- `REDIS_DB` is the block index mod 16. From the 17th concurrent worktree on it is shared with an earlier one. `worktree_new` returns a warning, and isolation then rests on `REDIS_PREFIX`, which many clients ignore.
- `git_timeout` applies to each Git call. For an interrupted creation, follow the [database recovery procedure](docs/RELEASING.md#recover-database-hook-actions). A cancelled reopen can leave a pending record and abandoned lock. See [pending reopen recovery](#pending-reopen-recovery).
- Use one local Rex server and one plugin version at a time for a registry. Registry writers share a lock directory and publish by atomic rename. Window ownership checks are scoped to the selected Rex server.
- `pr-N` branches are read-only fetches of the PR head, not tracking the contributor's fork. Re-running `worktree_new` for a PR force-updates a kept `pr-N` (the old tip stays in the reflog). It refuses if `pr-N` is checked out in another worktree. A clean, review-only PR checkout can be torn down. Any new local commit blocks teardown.
- The ports view is a palette list. Rex has no panel or status API and no server-wide ports method, so the plugin queries each pane.
- Empty Lua tables encode as `{}` in JSON, so empty lists in action results appear as `{}`.
- Linux only. `ss` and `xdg-open` are assumed. macOS and Windows are untested.

Not verified by any test (the smoke tests always pass arguments and run against a live server in a throwaway session):

- App rendering and real user interaction for `rex.ui.pick` and `rex.ui.input`. The isolated test substitutes a teardown confirmation picker.
- Opening a browser (`open=true`). Tests use `open=false`.
- The repository picker used with multiple configured repositories.
- Checking out an existing remote-only branch (git DWIM). Tests create new branches and a fake PR ref.
- Teardown when the window was already closed by hand, teardown run from a pane inside the window being closed, the preview `orphaned` filter, and the multiple-ports failure message.
- More than 16 concurrent worktrees (the Redis sharing warning).
- macOS and Windows.

## Testing

Run the [isolated release check](AGENTS.md#isolated-release-check) with the
pinned, checksum-verified Rex 1.0.1 (API 31) executable. The Linux CI
`check` job runs the fixture against the PR head. The fixture starts a
disposable Rex server with a private Unix socket and isolated home. It pins
the candidate in the documented installation layout, restarts the owned
server, and verifies reopen, replay, pane environment, registry protection,
and teardown while preserving an adjacent worktree and session.

The broader Linux smoke suite uses a running Rex server and binds fixed ports. Run one suite at a time per Rex host. It also covers pane environment, port discovery and a local PR-ref fixture.

```sh
mise run check          # rex config check on test/smoke_init.lua
mise run install-test   # install.sh against a throwaway config dir (bash and git only)
mise run test           # check, install-test, then the broader Linux smoke tests
```

## Related projects

Other Rex plugins and tools by the same author:

- [rex-ledger](https://github.com/andrew-bierman/rex-ledger): activity ledger of commands run in panes.
- [rex-blocks](https://github.com/andrew-bierman/rex-blocks): command blocks view over ledger data.
- [rex-composer](https://github.com/andrew-bierman/rex-composer): multi-line composer split for commands and prompts.
- [rex-status](https://github.com/andrew-bierman/rex-status): spinner and done/error state in the tab for long-running tools.
- [rex-fleet](https://github.com/andrew-bierman/rex-fleet): run one command on all Rex hosts.
- [rex-markdown](https://github.com/andrew-bierman/rex-markdown): read Markdown beside the terminal, live.

## License

GPL-3.0-or-later. See [LICENSE](LICENSE). Forks are welcome; derivative works must remain open source under the same license.
