# rex-worktree-ops

A [Rex](https://www.superlogical.com/rex/docs) plugin that gives every git worktree its own ports, database name and Redis namespace, and opens a window for it.

A git worktree isolates files, not runtime state. Two worktrees still fight over port 3000, the same dev database and the same Redis. This plugin reserves a port block, a database name and a Redis prefix per worktree, starts the worktree's panes with them as environment variables, and tears the worktree down only when that is safe.

## Install

Linux only for now. Needs Bash, Git, `ss` (iproute2), and Rex `1.0.1+`.

### With Amber (recommended)

1. Add `rex-worktree-ops` to `${XDG_CONFIG_HOME:-$HOME/.config}/rex/init.lua` using [Amber](https://github.com/rawnly/amber) (`main = "rex_worktree_ops"` is required because the Lua module name uses underscores):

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

2. Reload Rex first so Amber sees the new plugin declaration, then install and verify:

```sh
rex config reload
amber install
rex config check
```

<details>
<summary>Alternative: install.sh or manual install</summary>

```sh
curl -fsSL https://raw.githubusercontent.com/andrew-bierman/rex-worktree-ops/main/install.sh | bash
```

`install.sh` checks out the latest release tag into `${XDG_CONFIG_HOME:-$HOME/.config}/rex/plugins/rex-worktree-ops` and prints the `init.lua` snippet without modifying your config.

Or clone into `${XDG_CONFIG_HOME:-$HOME/.config}/rex/plugins/rex-worktree-ops`, add its `lua/` directory to `package.path` in `init.lua`, and call `require("rex_worktree_ops").setup(...)`. For checksum-verified pinning and recovery, see [docs/RELEASING.md](docs/RELEASING.md).

</details>

## Try it

From a pane inside a git repo, open the palette and run `worktree_new`. You get a new worktree and a three-pane window (`agent`, `dev`, `tests`) with its own `PORT`, `DB_NAME`, and `REDIS_PREFIX` already set.

- `worktree_ports` shows allocated port blocks alongside live listening ports per pane.
- `worktree_preview` forwards and opens the dev pane's listening port.
- `worktree_open` reopens a registered worktree window after a Rex restart or manual close.
- `worktree_teardown` removes the worktree, closes forwards and panes, and frees the allocation when the worktree is clean.

## Known limits

- Linux only (`ss` and `xdg-open`).
- Teardown refuses a worktree with uncommitted changes, unpushed commits, or gitignored files unless `discard_ignored=true`.
- Ports are reserved in the registry, not enforced by the OS (`worktree_ports` flags listeners outside the block).
- Only the initial panes created by `worktree_new` or `worktree_open` receive the injected variables; `REDIS_DB` wraps mod 16 after 16 concurrent worktrees (with a warning).

## Docs

- Actions, configuration, database hooks, and reopen recovery: [docs/REFERENCE.md](docs/REFERENCE.md)
- Roadmap: [ROADMAP.md](ROADMAP.md)
- Limitations and untested areas: [docs/LIMITATIONS.md](docs/LIMITATIONS.md)
- Release pinning and recovery runbook: [docs/RELEASING.md](docs/RELEASING.md)
- Design notes: [docs/DESIGN.md](docs/DESIGN.md)
- Testing: [CONTRIBUTING.md](CONTRIBUTING.md)

## License

GPL-3.0-or-later. See [LICENSE](LICENSE).
