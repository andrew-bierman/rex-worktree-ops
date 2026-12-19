# Roadmap

`rex-worktree-ops` gives every git worktree its own port block, database name, and Redis namespace inside a dedicated Rex window, with safe teardown guards.

Latest release: **`v0.2.1`** (plus documentation restructuring and end-to-end Amber README verification on `main`).

## Shipped

- **Core worktree lifecycle (`v0.1.0`–`v0.2.1`):** `worktree_new`, `worktree_open`, `worktree_ports`, `worktree_preview`, and `worktree_teardown`.
- **Runtime isolation:** deterministic port blocks (`port_base` + `port_block_size`, probing live TCP listeners via `ss` with `lsof` fallback), `DB_NAME`, `REDIS_DB` + `REDIS_PREFIX`, templated custom `env`, and a three-pane layout (`agent`, `dev`, `tests`).
- **Safe teardown and recovery:** refuses dirty/untracked files, unpushed commits (against upstream or the base ref recorded at creation), and gitignored files unless `discard_ignored=true`; atomic-locked version-1 registry; pending reopen recovery after Rex restarts or manual window closure.
- **Opt-in database hooks:** per-repository `database_hooks` (`setup` and `teardown`) with ownership receipts and documented recovery procedures.
- **Amber compatibility & distribution:** `setup(opts, ctx)` + `version` export, idempotent `rex config check`, public `install.sh`, and Linux CI (`check` + `factory-proof`) running LuaJIT unit tests, the isolated Rex `1.0.1` lifecycle fixture, and the end-to-end Amber README/installer check (`test/amber-readme-e2e.py`).
- **Documentation split (post-`v0.2.1`):** streamlined [README.md](README.md) with reference tables, limitations, design notes, release runbook, and testing instructions in [docs/](docs/) and [CONTRIBUTING.md](CONTRIBUTING.md).

## Next

- **Connected-app interactive verification:** exercise real `rex.ui.pick` and `rex.ui.input` flows (teardown confirmation, multi-repo picker, branch/PR prompts) and live browser open (`open=true`) in a connected Rex session, and add a real session screenshot or short GIF to [README.md](README.md).
- **Verified macOS support:** promote existing macOS portability helpers (`lsof` port probing, `/usr/bin/open` default opener, explicit `rex_bin` for minimal launchd `PATH`) to verified macOS CI coverage alongside Linux.
- **Registry reconciliation:** add a safe reconcile path to detect and clean up stale registry entries whose worktree directory and Rex window/session are already gone.
- **Edge-case test coverage:** add automated coverage for remote-only branch checkout (Git DWIM), teardown after manual window close or from inside the closing window, preview `orphaned` handling and multi-port error messages, and the `>16` concurrent worktrees Redis-sharing warning.

## Later

- **Live ports watcher:** follow Rex's `ports_changed` block event in a live view instead of one-shot `worktree_ports` queries.
- **Stronger Redis and database ergonomics:** reference `database_hooks` examples for common local backends (Postgres, SQLite, MySQL) and better Redis isolation options beyond `REDIS_DB` mod 16.
- **Multi-port preview selection & broader platforms:** let `worktree_preview` pick a port when a dev pane listens on more than one port, and evaluate Windows support once Rex and tool prerequisites are available.

## Design principles

- Stay a thin Rex plugin over standard `git worktree` rather than introducing a second worktree manager or daemon.
- Keep teardown conservative: never silently discard uncommitted, unpushed, or gitignored work.
- Keep top-level `init.lua` loading side-effect free so `rex config check` remains fast and safe.

Historical release-gate notes from the initial rollout live in [docs/ROADMAP.md](docs/ROADMAP.md).
