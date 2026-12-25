# Testing

Run the [isolated release check](AGENTS.md#isolated-release-check) with the pinned, checksum-verified Rex 1.0.1 (API 31) executable. The Linux CI `check` job runs the fixture against the PR head. The fixture starts a disposable Rex server with a private Unix socket and isolated home. It pins the candidate in the documented installation layout, restarts the owned server, and verifies reopen, replay, pane environment, registry protection, and teardown while preserving an adjacent worktree and session.

The broader Linux smoke suite uses a running Rex server and binds fixed ports. Run one suite at a time per Rex host. It also covers pane environment, port discovery and a local PR-ref fixture.

```sh
mise run check          # rex config check on test/smoke_init.lua
mise run install-test   # install.sh against a throwaway config dir (bash and git only)
mise run test           # check, install-test, then the broader Linux smoke tests
```

# Releasing

Bump `M.version` in [lua/rex_worktree_ops/init.lua](lua/rex_worktree_ops/init.lua) in a PR. After it merges and CI passes on `main`, the `release` job tags that commit `vX.Y.Z` and publishes a GitHub release with generated notes. `install.sh` and Amber version ranges pick up the new tag, so merge a bump only when `main` is ready to ship.
