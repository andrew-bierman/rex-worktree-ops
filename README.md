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
  port_base = 20000,
  commands = {
    dev   = { "sh", "-c", 'exec npm run dev -- --port "$PORT"' },
    tests = { "sh", "-c", "exec npm test -- --watch" },
  },
}

rex.bind("ctrl+b>w", "worktree_new") -- optional; actions also show in the palette
```

Then `rex config reload`. `setup{}` only calls `rex.action`, so `rex config check`
(which executes the file) has no side effects. Alternatively
`dofile("/abs/path/rex-worktree-ops/init.lua")` returns the same module and fixes
`package.path` itself (checked by a smoke test that runs without
`REX_WORKTREE_OPS_DIR`; a real `~/.config/rex/init.lua` is still UNTESTED, so the
`package.path` install above is the primary one).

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
| `port_base` | `20000` | First port of block 0. Keep the pool outside `/proc/sys/net/ipv4/ip_local_port_range` (default 32768-60999); `worktree_new` warns on overlap. |
| `port_block_size` | `10` | Ports per worktree. |
| `max_worktrees` | `100` | Number of blocks. |
| `worktree_root` | `<repo>-worktrees` | Worktrees go in `<root>/<slug>`. |
| `base_ref` | origin/HEAD, else main, master | Where new branches start. With none of these, `worktree_new` fails and asks for `base_ref` (or `base=`); it never falls back to `HEAD`. |
| `repos` | `{}` | Repos offered when the pane is not in a git repo. |
| `commands` | all `nil` | argv per pane role (`agent`, `dev`, `tests`); `nil` is a shell. |
| `env` | `{}` | Extra env vars; values may use `{slug} {port_base} {db_name} {redis_db}`. |
| `label_prefix` | `wt` | Pane labels are `<prefix>.<slug>.<role>`. |
| `opener` | `{ "xdg-open" }` | argv that opens the preview URL. |
| `git_timeout` | `8` | Seconds per git call. A per-call bound, not a total (see Limitations). |

The three initial panes run as `env K=V ... <command>` (Rex terminal options have no `env`
field). **Only those panes get the variables.** A pane you open later (split, new tab)
or after a Rex restart has none, a shell rc file can override them, and all three
roles share the same `PORT` (= `PORT_BASE`). No session- or window-level env or
hook was found in the docs or `rex api list`. Injected variables: `PORT_BASE`, `PORT` (= base), `PORT_RANGE_END`,
`DB_NAME`, `REDIS_DB` (block index mod 16), `REDIS_PREFIX` (`<slug>:`),
`WORKTREE_SLUG`, `WORKTREE_PATH`, `WORKTREE_BRANCH`, plus your `env`.
To use them in a command, go through a shell: `{ "sh", "-c", 'exec cmd --port "$PORT"' }`.

The plugin **names** a database; it does not create or drop it. Wire `DB_NAME` into your
own migrate/setup script. `DB_NAME` is `wt_<slug>` and teardown leaves the database, so a
new worktree for the same branch name reuses the old, possibly stale database: drop it
yourself. `REDIS_DB` is the block index mod 16: from the 17th concurrent worktree on it is
shared with an earlier one (`worktree_new` returns a warning) and isolation rests on
`REDIS_PREFIX`, which many clients ignore.

## Actions

Names follow the documented rule (lowercase, digits, underscores). Run from the
palette, a key, or `rex do FILE --action NAME k=v`. Arguments skip the prompts.

| Action | Args | What it does |
| --- | --- | --- |
| `worktree_new` | `repo? branch? pr? base? focus?` | Picks new branch / existing branch / PR (`rex.ui.pick`, `rex.ui.input`), runs `git worktree add`, reserves a port block + DB name, opens the window (agent shell left, dev over tests right). A PR is fetched from `pull/N/head` into local branch `pr-N`. |
| `worktree_ports` | `slug? interactive?` | Allocation joined with live listening ports per pane; flags ports outside the block. Shows a palette list; returns the data as the action result. |
| `worktree_preview` | `slug? open?` | `rex forward open --no-open` on the dev pane, then opens the URL. Reuses an existing forward. Needs exactly one listening port in the dev pane. |
| `worktree_teardown` | `slug? yes? discard_ignored?` | Refuses if dirty (incl. untracked), unpushed (no upstream counts as unpushed unless the commit is contained in the base recorded at creation, tested in the main repo; no base means unpushed), or if it holds **gitignored files** (`.env.local`, SQLite files, ...), which `git worktree remove` would silently delete; `discard_ignored=true` accepts that. Confirms, re-runs the checks, then `git worktree remove` (never `--force`), frees the allocation, closes forwards, and closes the window last. If git refuses, panes and allocation are untouched. The branch and the database are kept. `yes=true` skips only the confirmation. |

The repo comes from `repo=`, else the pane's working directory, else `repos`. The pane's directory is known only if its shell reports it (OSC 7); a pane without that reports none (observed: empty result) and the action falls through to `repos`.

Headless: a prompt needs a connected Rex app. Without one the prompt fails with
`no_client` and the action raises that error instead of looking cancelled, but `rex do`
without arguments may wait for an app up to the prompt timeout (300s default). Pass the
arguments (and `interactive=false` to `worktree_ports`, which otherwise blocks on a
read-only palette list) for headless runs.

## Limitations

- Ports are reserved by allocation, not enforced; a process can still bind elsewhere
  (`worktree_ports` flags it). The allocator skips blocks with a TCP listener, using `ss` (Linux);
  UDP and not-yet-bound ports are invisible to it. Blocks inside the kernel's ephemeral range
  (`/proc/sys/net/ipv4/ip_local_port_range`, 32768-60999 here) can be taken by any outgoing
  connection, hence the default `port_base` of 20000 and the warning from `worktree_new`.
- Time: `git_timeout` is per call. `worktree_new` chains git calls, `rex.exec` calls and
  `new_window`, so nothing bounds the total. The 30s limit for config actions is UNTESTED here
  (`rex do` does not enforce it); if it kicks in mid-way, a registry entry stays `status="creating"`
  with a possibly half-made worktree. `worktree_teardown` clears such entries; errors raised in
  the action itself release the reservation, and `worktree_new` reaps `creating` entries older
  than `stale_creating_seconds` (default 600) whose worktree directory never appeared.
  `worktree_ports` shows the `status` of each entry.
- Teardown run from a pane inside the window being closed is UNTESTED; the allocation is freed
  before the window closes so the registry stays clean if the action dies with its pane.
- The ports view is a palette list. Rex has no panel or status API, and no
  server-wide ports method; the plugin calls the terminal `ports` method per pane.
- The registry has no file locking (Lua has none). Writes are atomic renames and
  never yield between read and write, but two Rex servers sharing one data dir could race.
- Restarting Rex or closing a window by hand leaves a registry entry; `worktree_teardown`
  handles that (it skips git checks if the directory is gone). There is no re-open action yet.
- `pr-N` branches are read-only fetches of the PR head, not tracking the contributor's fork.
  Re-running `worktree_new` for a PR force-updates a kept `pr-N` (old tip stays in its reflog);
  it refuses with a clear error if `pr-N` is checked out in another worktree. The fetched head
  is stored as `pr_head_sha`; teardown treats HEAD == `pr_head_sha` as no unpushed work, so a
  clean review-only PR checkout can be removed, while any new local commit still blocks teardown.
- Empty Lua tables encode as `{}` in JSON, so empty lists in action results appear as `{}`.

## Untested

Verified live (see Testing): everything in `test/smoke.sh`, including the pwd-derived repo,
`ss`-based block skipping, the outside-block flag, gitignored-file refusal, the no-base failure
and a hand-deleted worktree directory. **Not** verified:

- Every `rex.ui.pick` / `rex.ui.input` prompt, including the teardown confirmation
  (needs a connected app; the smoke tests always pass arguments).
- The 30s action limit (not enforced by `rex do`; per-call `git_timeout` does not bound the total).
- Running from a real `~/.config/rex/init.lua` (tests use `rex do` and `rex config check`).
- Opening a browser (`open=true`, via `rex.exec.start{detach=true}`); the tests use `open=false`
  and the forward itself is started with the same detach call.
- `repos` config and the multi-repo picker; the `base_ref` config key (only `base=` and the
  missing-base failure are run).
- Checking out an existing remote-only branch (git DWIM); tests create new branches and the fake PR ref.
- Teardown when the window was already closed by hand (the `close_error` path) and the
  preview `orphaned` filter and multiple-ports failure message.
- Windows opened with more than 16 worktrees (Redis DB sharing warning).
- `rex.on("terminal.ports_changed")`: unused; the ports view polls on demand.
- Linux only; macOS/Windows untested (`ss`, `xdg-open`).

## Testing

```sh
mise run check   # rex config check on test/smoke_init.lua
mise run smoke   # live server, throwaway session "spike-rex-worktree-ops", destroyed on exit
```

Scratch data lives under `~/.cache/rex-worktree-ops-test`, never `/tmp`.
No license file yet: the author has not chosen one.

## License

GPL-3.0-only (SPDX: `GPL-3.0-only`). See [LICENSE](LICENSE).
