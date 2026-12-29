# Reference database hooks

Three helpers for the opt-in [`database_hooks`](../../docs/REFERENCE.md#per-repository-database-hooks) option. Each one creates a database named `DB_NAME` when `worktree_new` makes a worktree, and drops it again in `worktree_teardown` if that registration created it.

| Helper | Needs | Ownership mark | `created` receipt |
| --- | --- | --- | --- |
| [`worktree-db-postgres`](worktree-db-postgres) | `psql` 11+; server 13+, or `--no-force` | comment on the database | `postgres:<db>:<owner>` |
| [`worktree-db-mysql`](worktree-db-mysql) | `mysql` client | one-row table `_rex_worktree_ops` in the database | `mysql:<db>:<owner>` |
| [`worktree-db-sqlite`](worktree-db-sqlite) | GNU coreutils | `<db>.sqlite3.owner` next to the file | `sqlite:<owner>:<file>` |

They are examples to copy and change. The plugin does not load or install them. Run a helper with `--help` for its options.

## Install

Copy the helper out of the plugin directory, to a path that will not move:

```sh
install -D -m 755 examples/database-hooks/worktree-db-postgres ~/.local/bin/worktree-db-postgres
```

The plugin saves the teardown command with each worktree and refuses to tear down with a different one (`database teardown command changed`). A path inside the plugin directory can change or disappear on an upgrade. Editing the copy in place is fine, because only the command and its arguments are compared.

For the same reason, finish or tear down existing worktrees before you change the arguments in `teardown`.

## Configure

Add the hooks to `setup{}` (or `opts` with Amber). The key is the absolute path of the main repository. Give the helper as an absolute path too: no shell expands `~` or `$HOME` here, and the Rex server's `PATH` can differ from your shell's.

`env` passes the name on to your app in the three panes. It applies to every repository the plugin manages, not only the one with hooks.

Give both hooks the same connection options. The teardown command is saved with each worktree and compared, so teardown cannot quietly look at another server. Variables such as `PGHOST` are not: hooks inherit them from the Rex server, whose environment can differ from your shell's. Never put a password in the command, because the registry stores it.

### Postgres

```lua
database_hooks = {
  ["/home/me/src/example"] = {
    setup = { "/home/me/.local/bin/worktree-db-postgres", "setup", "--host", "127.0.0.1", "--user", "me" },
    teardown = { "/home/me/.local/bin/worktree-db-postgres", "teardown", "--host", "127.0.0.1", "--user", "me" },
  },
},
env = { DATABASE_URL = "postgres://me@127.0.0.1:5432/{db_name}" },
```

- The role needs `CREATEDB`. Put a password in `~/.pgpass`.
- `--template example_dev` in `setup` clones an existing database. Postgres refuses to clone one that has open connections, so keep a separate template instead of using the database you develop against.
- Teardown runs before the window closes, so the dev server is usually still connected. The helper uses `DROP DATABASE ... WITH (FORCE)`, which disconnects it. Servers older than 13 need `--no-force`; stop the dev server yourself before teardown there.

### MySQL

```lua
database_hooks = {
  ["/home/me/src/example"] = {
    setup = { "/home/me/.local/bin/worktree-db-mysql", "setup", "--host", "127.0.0.1", "--user", "me" },
    teardown = { "/home/me/.local/bin/worktree-db-mysql", "teardown", "--host", "127.0.0.1", "--user", "me" },
  },
},
env = { DATABASE_URL = "mysql://me@127.0.0.1:3306/{db_name}" },
```

- The account needs all privileges on `wt_%` databases: ``GRANT ALL ON `wt\_%`.* TO ...``. Put a password in `~/.my.cnf`, or in a file passed with `--defaults-file`.
- Use `127.0.0.1` for a server in a container. The client takes `localhost` to mean the Unix socket.
- MySQL has no database templates. Run your migrations or import from a pane.
- A schema tool may report the `_rex_worktree_ops` table as unknown. Tell it to ignore the table.
- An open transaction blocks the drop. The helper gives up after 3 seconds and keeps the database; end the transaction and retry teardown.

### SQLite

```lua
database_hooks = {
  ["/home/me/src/example"] = {
    setup = { "/home/me/.local/bin/worktree-db-sqlite", "setup", "--dir", "/home/me/.local/share/example-db" },
    teardown = { "/home/me/.local/bin/worktree-db-sqlite", "teardown", "--dir", "/home/me/.local/share/example-db" },
  },
},
env = { DATABASE_URL = "file:/home/me/.local/share/example-db/{db_name}.sqlite3" },
```

- The files stay outside the worktree. Inside it, an ignored database file makes teardown refuse, and an unignored one makes the worktree dirty.
- Without `--dir` they go to `$XDG_DATA_HOME/rex-worktree-ops/sqlite` (`~/.local/share` if unset).
- `--template /path/to/seed.sqlite3` in `setup` copies a database file. The helper refuses one with a non-empty `-wal` or `-journal` file, because a plain copy would miss those changes. Close the template, or run `PRAGMA wal_checkpoint(TRUNCATE)` on it.

## What the helpers guarantee

- Setup claims a database only if it created it in that call. If the name is taken, it prints `{"status":"unowned"}`, changes nothing, and teardown will keep that database.
- Setup marks the new database with `WORKTREE_DB_OWNER`, a random ID for the registration. If marking fails, it drops what it just created.
- Teardown drops the database only if the saved receipt, the owner and the mark all agree. Otherwise it exits 1 and keeps it.
- Teardown of a database that is already gone succeeds, so it can be repeated.
- `DB_NAME` must look like `wt_[a-z0-9_]+`, and the owner must be plain letters, digits, `_` or `-`, before any client is called.

Tools that recreate the database (`rails db:reset`, `dropdb && createdb`, `prisma migrate reset`) can remove a Postgres or MySQL mark. Teardown then refuses. Check that the database is the right one, drop it by hand, and retry teardown.

## When a hook fails

The plugin hides hook output, because it could contain credentials. To see why a hook failed, add `"--log", "/home/me/.cache/worktree-db.log"` to both commands, or set `WORKTREE_DB_LOG` in the Rex server's environment.

- **Setup failed or timed out.** The plugin cannot tell whether a database exists, so it keeps the registration as `uncertain`, even when the server was simply down. Start the database server before `worktree_new`. To recover, follow [Recover database hook actions](../../docs/RELEASING.md#recover-database-hook-actions).
- **Teardown exited with an error.** The database and its registration are kept. Fix the cause and run `worktree_teardown` again.
- **Teardown timed out.** The claim on the registration stays. Follow the same recovery steps.

Hooks are killed after `git_timeout` seconds, 8 by default. The Postgres and MySQL helpers give up on connecting after 3 seconds per address, which leaves room for the plugin to see an ordinary failure. Cloning a large template can take longer than 8 seconds, so time it once and raise `git_timeout` to match:

```lua
git_timeout = 60, -- also applies to each Git call
```

## Test

```sh
bash test/database-hook-examples.sh          # every backend it can reach
bash test/database-hook-examples.sh sqlite   # one backend
```

The test creates and drops databases named `wt_rxwtest_*` on the servers it reaches. [database-hooks.yml](../../.github/workflows/database-hooks.yml) runs it against Postgres 16, MySQL 8 and SQLite.
