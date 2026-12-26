# Testing

Run the [isolated release check](AGENTS.md#isolated-release-check) with the pinned, checksum-verified Rex 1.0.1 (API 31) executable. The Linux CI `check` job runs the fixture against the PR head. The fixture starts a disposable Rex server with a private Unix socket and isolated home. It pins the candidate in the documented installation layout, restarts the owned server, and verifies reopen, replay, pane environment, registry protection, and teardown while preserving an adjacent worktree and session.

The broader Linux smoke suite uses a running Rex server and binds fixed ports. Run one suite at a time per Rex host. It also covers pane environment, port discovery and a local PR-ref fixture.

```sh
mise run check          # rex config check on test/smoke_init.lua
mise run install-test   # install.sh against a throwaway config dir (bash and git only)
mise run test           # check, install-test, then the broader Linux smoke tests
```

# Releasing

Nobody edits a version number. When a merge to `main` contains a fix or a feature and CI passes on that commit, [version.yml](.github/workflows/version.yml) tags the next version and starts [release.yml](.github/workflows/release.yml), which publishes the GitHub release. `install.sh` picks up the new tag, so merge only what is ready to ship.

- A feature or a breaking change raises the minor number, and any other change that ships raises the patch. Merges with only docs, tests or CI commits release nothing. The commit subjects decide: see the [table](https://github.com/andrew-bierman/.github#versionyml).
- `M.version` in [lua/rex_worktree_ops/init.lua](lua/rex_worktree_ops/init.lua) reads `0.0.0` on branches, and the real number in the tag. A copy that reports `0.0.0` was installed from a branch.
- To choose the next number yourself, raise `start` in [version.json](.github/version.json) in a PR.
- Below 1.0, an Amber range such as `^0.2.0` picks up fixes in 0.2.x but not 0.3.0. After a minor release, raise the range in the README.
