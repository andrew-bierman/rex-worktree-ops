# rex-worktree-ops

A [Rex](https://www.superlogical.com/rex/docs) plugin that gives every git worktree its own ports, database name and Redis namespace, and opens a window for it.

## Why

A git worktree isolates files, not runtime state. Two worktrees still fight over port 3000, the same dev database and the same Redis. This plugin reserves a port block, a database name and a Redis prefix per worktree. It starts the worktree's panes with those values as environment variables, and it tears the worktree down only when that is safe.

## Install

Use Linux, Bash, Git, `ss` from iproute2, and authorized read access to the private `andrew-bierman/rex-worktree-ops` repository. Use Rex 1.0.1 (API 31) from a checksum-verified vendor archive. Configure your Git credential helper and follow the [authenticated pinning instructions](docs/RELEASING.md#install-or-upgrade). See the runbook for [validation and recovery](docs/RELEASING.md#recover) and the [verified drill](docs/release-evidence/pinned-install-recovery.md).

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

For a config that only loads Worktree Ops, expect `actions: 4`. Follow the [runbook](docs/RELEASING.md#install-or-upgrade) for authorized activation after validation. The [recovery steps](docs/RELEASING.md#recover) restore the verified revision and repeat the check.

From an authenticated clone, `bash install.sh --help` describes the optional installer. The installer prints a setup snippet and leaves `init.lua` for you to edit. Its automated test uses a local fixture repo. The remote curl installer is unverified against the private repository.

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
| `worktree_ports` | `slug? interactive?` | Shows each allocation joined with the live listening ports per pane. Flags ports outside the block. Returns the data as the action result. |
| `worktree_preview` | `slug? open?` | Runs `rex forward open --no-open` on the dev pane, then opens the URL. Reuses an existing forward. Needs exactly one listening port in the dev pane. |
| `worktree_teardown` | `slug? yes? discard_ignored?` | Removes the worktree if it is safe (see below). `yes=true` skips only the confirmation. `discard_ignored=true` accepts deleting gitignored files. |

The repo comes from `repo=`, else the pane's working directory, else `repos` in the config. The pane's directory is known only if its shell reports it (OSC 7). Without that, the action falls through to `repos`.

Teardown refuses when the worktree is dirty (untracked files count), has unpushed commits, or holds gitignored files such as `.env.local` or SQLite files that `git worktree remove` would silently delete. A branch with no upstream counts as unpushed unless its commit is contained in the base recorded at creation. After confirming, it re-runs the checks and runs plain `git worktree remove`. It then runs any eligible database teardown hook, frees the allocation, closes forwards, and closes the window last. If Git refuses, the database, panes and allocation are preserved. The branch is kept.

Headless runs need all arguments supplied explicitly. Without a connected app, Rex `0.1.0-preview.22` reports `cannot show prompt (unsupported)` for the teardown prompt and leaves the worktree in place. Pass `yes=true` only when you intend to remove the worktree, and use `interactive=false` with `worktree_ports` to return the list without opening the palette.

An isolated Linux trial on that Rex version verified config loading, the quick-start layout, port discovery, and teardown. Confirmation in a connected app still needs testing.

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

A hook failure fails the action. See the [database hook recovery procedure](docs/RELEASING.md#recover-database-hook-actions) to retry an owned cleanup or recover an interrupted operation.

## How it works

The plugin keeps a JSON registry of worktrees and port blocks. Block `i` owns `port_base + i*size` to `+size-1`. `worktree_new` takes the lowest block that is neither registered nor listening (`ss -ltn`), runs `git worktree add`, then opens the window with `rex.layout`. Pane commands are wrapped as `env K=V ... <command>`, because Rex terminal options have no `env` field. Design decisions and the Rex API findings are in [docs/DESIGN.md](docs/DESIGN.md).

## Limitations

What is not enforced, and what has not been tested.

- Only the three initial panes get the variables. A pane opened later, or after a Rex restart, has none. A shell rc file can override them. All three roles share the same `PORT` (= `PORT_BASE`). Rex has no session-level env or hook that would fix this.
- Ports are reserved, not enforced. A process can still bind elsewhere; `worktree_ports` flags it. The allocator uses `ss` on Linux and cannot see UDP or ports not yet bound. Blocks inside the kernel's ephemeral range can be taken by any outgoing connection, hence the default of 20000 and the warning.
- `REDIS_DB` is the block index mod 16. From the 17th concurrent worktree on it is shared with an earlier one. `worktree_new` returns a warning, and isolation then rests on `REDIS_PREFIX`, which many clients ignore.
- `git_timeout` applies to individual calls. The documented 30-second limit for config actions is untested. An interruption can leave a `creating` entry that requires the [recovery procedure](docs/RELEASING.md#recover-database-hook-actions).
- The registry has no file locking (Lua has none). Writes are atomic renames and never yield between read and write. Two Rex servers sharing one data dir could still race.
- Restarting Rex or closing a window by hand leaves a registry entry. `worktree_teardown` handles it. There is no action to re-open the window.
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
disposable Rex server with a private Unix socket, temporary home, and no
restored state. It verifies configured worktree creation, mocked picker
cancellation, dirty refusal before and after confirmation, and clean
teardown while preserving adjacent worktrees and sessions.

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
- [rex-broadcast](https://github.com/andrew-bierman/rex-broadcast): send text to several panes at once, with guards.
- [rex-fleet](https://github.com/andrew-bierman/rex-fleet): run one command on all Rex hosts.
- [rex-markdown](https://github.com/andrew-bierman/rex-markdown): read Markdown beside the terminal, live.

## License

GPL-3.0-or-later. See [LICENSE](LICENSE). Forks are welcome; derivative works must remain open source under the same license.
