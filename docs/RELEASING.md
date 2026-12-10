# Release and recovery

Rex Worktree Ops ships as a Git checkout loaded by the Linux Rex server. GitHub Releases publish the checkout tags, and the Linux PR check runs syntax, Lua unit tests, and the installer fixture. The rollout uses the manual install and recovery steps below. The repository contains a Lua plugin and shell/Python fixtures. Apple signing and TestFlight are outside this release path. A connected Rex app is needed for the interaction smoke test in the roadmap. [Repository releases](https://github.com/andrew-bierman/rex-worktree-ops/releases) · [Roadmap](ROADMAP.md)

## Prerequisites and release proof

Use Linux, Git and `ss` from iproute2. The isolated check also needs Bash, jq and Python 3.9+. Start from Rex 1.0.1 (API 31), the stable build verified on the roadmap baseline. For a different Rex build, record its version and API with `rex version` and repeat the fixture. Obtain the binary from the vendor and verify the archive checksum against release metadata. [Rex Linux installation](https://www.superlogical.com/rex/docs/linux/installation) · [Stable build metadata](https://blob.superlogical.com/api/releases/rex/stable)

Run the [isolated release check](../AGENTS.md#isolated-release-check) on the exact candidate commit and record the command, Rex version/API, and exit status. On the PR, record required checks and reviews for its actual head. Verify branch rules separately when GitHub shows an empty check list. A passing isolated run covers server-side lifecycle behavior. The [connected-app gate](ROADMAP.md#p1-connected-app-confirmation) tracks confirmation in the real client.

## Install or upgrade

Use the exact commit approved for installation. Confirm it is reachable from upstream `main` before checkout and keep the previous known-good SHA for recovery.

```bash
plugin="$HOME/.config/rex/plugins/rex-worktree-ops"
: "${approved_commit:?Set approved_commit to the full approved commit SHA}"
if [ ! -e "$plugin" ]; then
  git clone https://github.com/andrew-bierman/rex-worktree-ops.git "$plugin" || exit 1
fi
plugin=$(cd -P -- "$plugin" && pwd -P) || exit 1
top_level=$(git -C "$plugin" rev-parse --show-toplevel) || exit 1
test "$top_level" = "$plugin" || exit 1
status=$(git -C "$plugin" status --porcelain) || exit 1
test -z "$status" || exit 1
git -C "$plugin" fetch origin main || exit 1
git -C "$plugin" merge-base --is-ancestor "$approved_commit" FETCH_HEAD || exit 1
previous_commit=$(git -C "$plugin" rev-parse HEAD) || exit 1
printf 'Previous plugin checkout %s\n' "$previous_commit"
git -C "$plugin" checkout --detach "$approved_commit" || exit 1
git -C "$plugin" rev-parse HEAD
```

On first install, back up the Rex config if it exists and add the plugin setup from [README Install](../README.md#install). On upgrade, reuse the existing setup. In a config that registers several plugins, confirm the Worktree Ops setup contributes its four actions using the fixture and verify the four named actions in the app.

```bash
rex config check "$HOME/.config/rex/init.lua"
```

After the check passes, run `rex --autostart=false -S "$approved_socket" config reload` on the server host using the approved local Unix endpoint. Use the same Rex build for the config check and the target server. On a separate throwaway session, verify `worktree_new`, `worktree_ports`, `worktree_preview` and `worktree_teardown` are available before relying on them. Record the installed SHA, config-check result, and any connected-app evidence.

## Recover

If the candidate fails config validation, restore the previous checkout before reloading. If it fails after activation, restore the last verified plugin SHA, check the config, then reload the approved target server again.

```bash
plugin="$HOME/.config/rex/plugins/rex-worktree-ops"
: "${known_good_commit:?Set known_good_commit to the previously verified plugin SHA}"
plugin=$(cd -P -- "$plugin" && pwd -P) || exit 1
top_level=$(git -C "$plugin" rev-parse --show-toplevel) || exit 1
test "$top_level" = "$plugin" || exit 1
status=$(git -C "$plugin" status --porcelain) || exit 1
test -z "$status" || exit 1
git -C "$plugin" checkout --detach "$known_good_commit" || exit 1
rex config check "$HOME/.config/rex/init.lua"
```

If first-time setup caused the problem, remove its addition from `init.lua` or restore the pre-install backup if it still reflects the rest of the desired configuration. Recheck and reload. Preserve worktrees and the allocation registry for diagnosis. Record the restored revision and config-check result.
