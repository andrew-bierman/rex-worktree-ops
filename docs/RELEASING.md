# Release and recovery

Rex Worktree Ops ships as a pinned Git checkout loaded by the Linux Rex server. Use the authenticated install and recovery steps below. The [drill evidence](release-evidence/pinned-install-recovery.md) records the tested pins, commands, and observed results. The [roadmap](ROADMAP.md#p1-connected-app-confirmation) tracks the connected-app check.

## Prerequisites and release proof

Use Linux, Bash, Git, `ss` from iproute2, and authorized read access to the private `andrew-bierman/rex-worktree-ops` repository. Configure your authorized Git credential helper for GitHub HTTPS before cloning. Use Rex 1.0.1 (API 31) from a checksum-verified vendor archive. For a different Rex build, record its version and API with `rex version` and repeat the config and release checks. The isolated release check also needs jq, Python 3.9+, curl, GNU coreutils, tar, and findmnt on glibc-based Linux x86-64. [Rex Linux installation](https://www.superlogical.com/rex/docs/linux/installation) · [Stable build metadata](https://blob.superlogical.com/api/releases/rex/stable)

Run the [isolated release check](../AGENTS.md#isolated-release-check) on the exact candidate. Record the command, Rex version and API, and exit status. Confirm that the required checks and reviews, including the Linux CI `check` job, apply to the actual PR head. Verify branch rules separately when GitHub shows an empty required-check list.

## Install or upgrade

Use a full commit SHA approved for installation and record a previously verified full SHA for recovery. For a rehearsal, first select a private SSD-backed scratch root, point `XDG_CONFIG_HOME` at its config directory, and isolate Rex's home, data, cache, state, runtime, and temporary paths as shown in the [drill evidence](release-evidence/pinned-install-recovery.md). Use a private Unix endpoint with autostart disabled and finish after the recovery check.

In a Bash session, define the checkout and config paths and clone if necessary. Run the remaining commands in the same session. The checkout guard checks the repo root, origin, and cleanliness before either revision change.

```bash
config_root=${XDG_CONFIG_HOME:-"$HOME/.config"}/rex
plugin="$config_root/plugins/rex-worktree-ops"
rxw_init="$config_root/init.lua"
upstream=https://github.com/andrew-bierman/rex-worktree-ops.git

if [[ ! -e "$plugin" ]]; then
  git clone "$upstream" "$plugin" || exit 1
fi

check_plugin_checkout() {
  local plugin_dir top_level origin status
  plugin_dir=$(cd -P -- "$plugin" && pwd -P) || return 1
  top_level=$(git -C "$plugin" rev-parse --show-toplevel) || return 1
  origin=$(git -C "$plugin" remote get-url origin) || return 1
  status=$(git -C "$plugin" status --porcelain --untracked-files=normal) || return 1
  if [[ "$top_level" != "$plugin_dir" || "$origin" != "$upstream" || -n "$status" ]]; then
    echo "Expected a clean Worktree Ops checkout at the configured plugin path" >&2
    return 1
  fi
}
```

To rehearse an upgrade from the verified recovery revision in a fresh clone, run the checkout block in [Recover](#recover) first. Set `approved_commit` to the approved full SHA and pin the candidate.

```bash
(
  set -euo pipefail
  : "${approved_commit:?Set approved_commit to the full approved commit SHA}"
  [[ "$approved_commit" =~ ^[0-9a-f]{40}$ ]]
  check_plugin_checkout
  git -C "$plugin" fetch origin main
  git -C "$plugin" merge-base --is-ancestor "$approved_commit" FETCH_HEAD
  previous_commit=$(git -C "$plugin" rev-parse HEAD)
  printf 'Previous plugin checkout %s\n' "$previous_commit"
  git -C "$plugin" checkout --detach "$approved_commit"
  installed_commit=$(git -C "$plugin" rev-parse HEAD)
  test "$installed_commit" = "$approved_commit"
  printf 'Installed plugin checkout %s\n' "$installed_commit"
)
```

If the checkout block fails or `Installed plugin checkout` does not show the approved full SHA, stop before editing or validating the Rex config.

On first install, back up the Rex config if it exists and add the [README setup](../README.md#install) to `$rxw_init`. On upgrade, reuse the existing setup. Set `rex_binary` to the absolute path to the verified Rex executable and `rxw_endpoint` to the intended Unix endpoint, such as `unix:///path/to/rex.sock`.

```bash
"$rex_binary" --autostart=false -S "$rxw_endpoint" config check "$rxw_init"
```

Expect exit 0 and `actions: 5` for a config that only loads the version with `worktree_open`. Use `rex actions --json` on the intended endpoint to check names after activating the config. Older recovery pins can report four actions. The [drill evidence](release-evidence/pinned-install-recovery.md#action-registration) records the earlier four-action result.

For an authorized live install, use the same Rex build as the target server and run `"$rex_binary" --autostart=false -S "$rxw_endpoint" config reload` after the check passes. Verify `worktree_new`, `worktree_open`, `worktree_ports`, `worktree_preview`, and `worktree_teardown` in a throwaway session. For reopen, pass the session and registered slug explicitly. Record the installed SHA, config-check result, and connected-app observations. [Reopen invocation](../README.md#reopen-a-worktree)

The reopen release reads existing version-1 registry entries. Use one installed plugin version at a time against a registry.

## Recover

If validation or activation fails, restore the last independently verified plugin SHA in the same checkout. Set `known_good_commit` to that full SHA.

Before switching to a revision without the writer lock, finish in-flight actions and resolve pending reopen records on the intended server. Preserve the version-1 registry and its allocations through the checkout change. [Pending reopen recovery](../README.md#pending-reopen-recovery)

```bash
(
  set -euo pipefail
  : "${known_good_commit:?Set known_good_commit to the previously verified plugin SHA}"
  [[ "$known_good_commit" =~ ^[0-9a-f]{40}$ ]]
  check_plugin_checkout
  git -C "$plugin" checkout --detach "$known_good_commit"
  restored_commit=$(git -C "$plugin" rev-parse HEAD)
  test "$restored_commit" = "$known_good_commit"
  printf 'Restored plugin checkout %s\n' "$restored_commit"
)
```

If the checkout block fails or `Restored plugin checkout` does not show the known-good full SHA, stop before validating the Rex config.

Repeat the config check with the same executable, config, endpoint, and environment.

```bash
"$rex_binary" --autostart=false -S "$rxw_endpoint" config check "$rxw_init"
```

If the setup itself failed, remove its addition from `init.lua` or restore the config backup if it still reflects the desired configuration, then check it again. If the failed candidate had already been activated on the live server, reload the approved endpoint after the restored config passes. Preserve worktrees and the allocation registry for diagnosis. Record the restored SHA and config-check result.
