# rex-worktree-ops

Per-worktree **runtime** isolation for [Rex](https://www.superlogical.com/rex/docs).
A git worktree isolates files, not ports, databases or Redis. This plugin gives
every worktree its own port block, DB name and Redis namespace, opens a laid-out
window whose panes receive them as environment variables, and tears it all down
safely.

Tested against Rex `0.1.0-preview.22` (API revision 19), Linux. Status: spike-built,
smoke-tested, not yet used day to day. Read "Limitations" and "Untested".

## Install

`require` only finds files beside your config file, so extend `package.path`
first, then `require` the module. In `~/.config/rex/init.lua`:

```lua
local dir = os.getenv("HOME") .. "/Code/rex-worktree-ops/lua/"
package.path = dir .. "?.lua;" .. dir .. "?/init.lua;" .. package.path

require("rex_worktree_ops").setup{
  port_base = 43000,
  commands = {
    dev   = { "sh", "-c", 'exec npm run dev -- --port "$PORT"' },
    tests = { "sh", "-c", "exec npm test -- --watch" },
  },
}

rex.bind("ctrl+b>w", "worktree_new") -- optional; actions also show in the palette
```

Then `rex config reload`. `setup{}` only calls `rex.action`, so `rex config check`
(which executes the file) has no side effects. Alternatively
`dofile(".../rex-worktree-ops/init.lua")` returns the same module and fixes
`package.path` for you when it can locate itself.

Docs: [Configuration](https://www.superlogical.com/rex/docs/customize/config.md),
[Custom Actions](https://www.superlogical.com/rex/docs/customize/actions.md),
[Custom UI](https://www.superlogical.com/rex/docs/customize/ui.md),
[Lua API](https://www.superlogical.com/rex/docs/reference/lua.md),
[Lua Scripts](https://www.superlogical.com/rex/docs/automate/lua-scripts.md).

## Configuration

All keys are optional.

| Key | Default | Meaning |
| --- | --- | --- |
| `data_dir` | `$XDG_DATA_HOME/rex-worktree-ops` | Holds `registry.json`. |
| `port_base` | `43000` | First port of block 0. |
| `port_block_size` | `10` | Ports per worktree. |
| `max_worktrees` | `100` | Number of blocks. |
| `worktree_root` | `<repo>-worktrees` | Worktrees go in `<root>/<slug>`. |
| `base_ref` | origin/HEAD, else main, master, HEAD | Where new branches start. |
| `repos` | `{}` | Repos offered when the pane is not in a git repo. |
| `commands` | all `nil` | argv per pane role (`agent`, `dev`, `tests`); `nil` is a shell. |
| `env` | `{}` | Extra env vars; values may use `{slug} {port_base} {db_name} {redis_db}`. |
| `label_prefix` | `wt` | Pane labels are `<prefix>.<slug>.<role>`. |
| `opener` | `{ "xdg-open" }` | argv that opens the preview URL. |
| `git_timeout` | `20` | Seconds per git call. |

Every pane runs as `env K=V ... <command>` (Rex terminal options have no `env`
field). Injected variables: `PORT_BASE`, `PORT` (= base), `PORT_RANGE_END`,
`DB_NAME`, `REDIS_DB` (block index mod 16), `REDIS_PREFIX` (`<slug>:`),
`WORKTREE_SLUG`, `WORKTREE_PATH`, `WORKTREE_BRANCH`, plus your `env`.
To use them in a command, go through a shell: `{ "sh", "-c", 'exec cmd --port "$PORT"' }`.

The plugin **names** a database; it does not create it. Wire `DB_NAME` into your
own migrate/setup script.

## Actions

Names follow the documented rule (lowercase, digits, underscores). Run from the
palette, a key, or `rex do FILE --action NAME k=v`. Arguments skip the prompts.

| Action | Args | What it does |
| --- | --- | --- |
| `worktree_new` | `repo? branch? pr? base? focus?` | Picks new branch / existing branch / PR (`rex.ui.pick`, `rex.ui.input`), runs `git worktree add`, reserves a port block + DB name, opens the window (agent shell left, dev over tests right). A PR is fetched from `pull/N/head` into local branch `pr-N`. |
| `worktree_ports` | `slug? interactive?` | Allocation joined with live listening ports per pane; flags ports outside the block. Shows a palette list; returns the data as the action result. |
| `worktree_preview` | `slug? open?` | `rex forward open --no-open` on the dev pane, then opens the URL. Reuses an existing forward. Needs exactly one listening port in the dev pane. |
| `worktree_teardown` | `slug? yes?` | Refuses if dirty (incl. untracked) or unpushed (no upstream counts as unpushed unless merged into base). Confirms, closes the window, closes forwards into the block, `git worktree remove` (never `--force`), frees the allocation. The branch is kept. `yes=true` skips only the confirmation. |

The repo comes from `repo=`, else the pane's working directory, else `repos`.

## Limitations

- Ports are reserved by allocation, not enforced; a process can still bind elsewhere
  (`worktree_ports` flags it). The allocator skips blocks with a listener, using `ss` (Linux).
- The ports view is a palette list. Rex has no panel or status API, and no
  server-wide ports method; the plugin calls the terminal `ports` method per pane.
- The registry has no file locking (Lua has none). Writes are atomic renames and
  never yield between read and write, but two Rex servers sharing one data dir could race.
- Restarting Rex or closing a window by hand leaves a registry entry; `worktree_teardown`
  handles that (it skips git checks if the directory is gone). There is no re-open action yet.
- `pr-N` branches are read-only fetches of the PR head, not tracking the contributor's fork.
- Empty Lua tables encode as `{}` in JSON, so empty lists in action results appear as `{}`.

## Untested

Verified live (see Testing): everything in `test/smoke.sh`. **Not** verified:

- Every `rex.ui.pick` / `rex.ui.input` prompt, including the teardown confirmation
  (needs a connected app; the smoke tests always pass arguments).
- The 30s action limit (not enforced by `rex do`; a slow `git fetch` is bounded by `git_timeout`).
- Running from a real `~/.config/rex/init.lua` (tests use `rex do` and `rex config check`).
- Opening a browser (`open=true`); the tests use `open=false`.
- `rex.on("terminal.ports_changed")`: unused; the ports view polls on demand.
- Linux only; macOS/Windows untested (`ss`, `setsid`, `xdg-open`).

## Testing

```sh
mise run check   # rex config check on test/smoke_init.lua
mise run smoke   # live server, throwaway session "spike-rex-worktree-ops", destroyed on exit
```

Scratch data lives under `~/.cache/rex-worktree-ops-test`, never `/tmp`.
No license file yet: the author has not chosen one.
