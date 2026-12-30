# Templates in `env` and `commands`

Values in `env` and arguments in `commands` can use placeholders. They are filled in for each worktree when `worktree_new` or `worktree_open` builds the panes.

| Placeholder | Value | Example |
| --- | --- | --- |
| `{port}`, `{port_base}` | First port of the block, same as `PORT` | `20020` |
| `{port+N}`, `{port_base+N}` | Port `N` places into the block | `{port+1}` is `20021` |
| `{port_range_end}` | Last port of the block | `20029` |
| `{slug}` | Worktree slug | `feat-one` |
| `{db_name}` | Allocated database name | `wt_feat_one` |
| `{redis_db}` | Redis database number | `2` |
| `{redis_prefix}` | Redis key prefix | `feat-one:` |
| `{path}` | Worktree directory | `/home/me/src/app-worktrees/feat-one` |
| `{branch}` | Branch name | `feat/one` |
| `{repo}` | Main repository directory | `/home/me/src/app` |

## Several services in one worktree

Every pane gets the same `PORT`. Give each further service its own offset:

```lua
opts = {
  env = {
    API_PORT = "{port+1}",
    VITE_PORT = "{port+2}",
    DATABASE_URL = "postgres://localhost:5432/{db_name}",
    REDIS_URL = "redis://localhost:6379/{redis_db}",
    COMPOSE_PROJECT_NAME = "{slug}",
  },
  commands = {
    dev = { "npm", "run", "dev", "--", "--port", "{port}" },
    tests = { "npm", "run", "storybook", "--", "--port", "{port+3}" },
  },
}
```

All three panes get the `env` values, including the agent's shell.

## Offsets

`N` is a decimal number from 0 to one less than the size of the block, so 0 to 9 with the default `port_block_size` of 10. A larger offset would land in another worktree's block, so the action stops and names the setting:

```text
rex-worktree-ops: env.API_PORT: {port+10} is outside the port block 20020-20029 of this worktree (offsets 0 to 9). Use a smaller offset, or a larger port_block_size; existing worktrees keep their block
```

`worktree_new` stops before it reserves ports or creates the worktree. `worktree_open` stops before it opens a window.

A worktree keeps the block it was created with. After you raise `port_block_size`, an offset that fits new worktrees can still be too large for an older one. That one cannot be reopened until you lower the offset or recreate the worktree.

## Placeholders or a shell

Each `commands` entry is an argument list and does not go through a shell, so `$PORT` in it is not expanded. Use `{port}` instead. If you run a shell yourself, `$PORT` still works:

```lua
dev = { "sh", "-c", 'exec npm run dev -- --port "$PORT"' }
```

Inside a `sh -c` string, use the variables `"$WORKTREE_BRANCH"` and `"$WORKTREE_PATH"`, not `{branch}` and `{path}`. The placeholder text becomes part of the script, and a branch name can contain characters the shell would run. The same goes for `{repo}`, which has no variable: pass it as an argument of its own and read it as `"$1"`.

```lua
dev = { "sh", "-c", 'exec "$1/bin/dev" --port "$PORT"', "sh", "{repo}" }
```

## What stays as written

- Anything with a `$` in front: `${HOME}`, and also `${port}` or `${slug}`.
- Unknown names, JSON and empty braces: `{unknown}`, `{"k":1}`, `{}`.
- Offsets on other names, and anything but `+` and digits: `{slug+1}`, `{port-1}`.
- Names the registration has no value for.

There is no escape for a known placeholder. A script passed in `commands` that needs a literal `{path}` or `{port}`, such as a Python f-string, belongs in a file.

Placeholders are not expanded in `database_hooks`. Hooks get [their own variables](REFERENCE.md#per-repository-database-hooks).
