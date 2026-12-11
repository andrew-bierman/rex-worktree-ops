# Pinned install and recovery drill

**Run date (UTC)** 2026-12-11

**Repository** `https://github.com/andrew-bierman/rex-worktree-ops.git` (private)

| Revision | Full SHA | Selection |
| --- | --- | --- |
| Candidate | `ad73c30563798f769f4a2e57f467f367e114c5fa` | Approved plan's inspected revision, reachable from fetched upstream `main` |
| Known-good | `160251690b9b91c673179e203a42f8d82c894c39` | Candidate's first parent, independently verified in a second authenticated checkout |
| Fetched upstream `main` | `31cd156fc5241396af96ddac4792e576bafe8d7c` | Authenticated upstream tip for the drill |

## Isolation and Rex identity

The drill used a short, mode-0700 scratch root under `$HOME/.cache` on SSD-backed Btrfs. Git used the runner's configured HTTPS authentication with `GIT_TERMINAL_PROMPT=0`. The Rex checks used a clean environment and the paths below. Logs and the release fixture's temporary directories also stayed under the scratch root.

```bash
# Set scratch to your private SSD directory.
rex_binary="$scratch/rex"
rxw_endpoint="unix://$scratch/run/rex.sock"
rxw_init="$scratch/config/rex/init.lua"
env -i HOME="$scratch/home" PATH=/usr/bin:/bin LC_ALL=C \
  XDG_CONFIG_HOME="$scratch/config" XDG_DATA_HOME="$scratch/data" \
  XDG_CACHE_HOME="$scratch/cache" XDG_STATE_HOME="$scratch/state" \
  XDG_RUNTIME_DIR="$scratch/run" TMPDIR="$scratch/tmp" \
  TMP="$scratch/tmp" TEMP="$scratch/tmp" \
  "$rex_binary" --autostart=false -S "$rxw_endpoint" config check "$rxw_init"
```

The archived binary came from the [release check's pinned vendor URL](../../AGENTS.md#isolated-release-check). Archive verification with `sha256sum --check --strict` exited 0 for SHA-256 `5edbd023e837b88cc376b547ac0c8408091930ba61cb941e5b429da1e22a19ac`.

| Item | Observed result |
| --- | --- |
| Absolute executable path | `/home/andrewbierman/.cache/rxw.N8iOwG/rex` |
| `"$rex_binary" --autostart=false -S "$rxw_endpoint" version` | Exit 0. Rex 1.0.1, API revision 31, build commit `fd6318a2a8b1aeb29f554dc25d55aaaa8febbdb0` |
| `sha256sum "$rex_binary"` | `302dffb09e4e0eb955bbc43119cf75357cc2955008f6137c1d690d15ebd8a32f` |
| `sha256sum "$rxw_init"` | `840e8d0f21c5993dddc50ee1b5c2861612a88eeaf22d07c833d8e72d5f289625` |

## Pin and restore

Both pins were selected before the candidate checkout. In the independent baseline clone, `git ls-remote --exit-code "$upstream" refs/heads/main`, `git clone "$upstream" "$scratch/baseline"`, the origin check, and `git -C "$scratch/baseline" fetch origin main` exited 0. The ancestry checks for both full pins against `FETCH_HEAD` exited 0. `git -C "$scratch/baseline" checkout --detach "$known_good_commit"` exited 0 and `git -C "$scratch/baseline" rev-parse HEAD` matched the full recovery pin. The baseline fixture from that checkout passed with Rex 1.0.1 (API 31), an empty final session list, and a stopped socket. After moving the clone under `$scratch/basecfg/rex/plugins/rex-worktree-ops`, the exact README config also loaded with exit 0 and `actions: 4` using `XDG_CONFIG_HOME="$scratch/basecfg"` and its matching `init.lua`.

With `XDG_CONFIG_HOME="$scratch/config"`, set `approved_commit` and `known_good_commit` to the full SHAs above. Execute the [runbook clone and pin blocks](../RELEASING.md#install-or-upgrade), the [recovery checkout block](../RELEASING.md#recover), and the [README Lua snippet](../../README.md#install). In the fresh install checkout, restore the verified revision before pinning the candidate to establish the previous checkout. The table records the commands and outcomes in drill order. The runbook supplies the repository-root, origin, and clean-checkout guards.

| Command or check | Exit | Observation |
| --- | --- | --- |
| `git clone "$upstream" "$plugin"` and `check_plugin_checkout` | 0 | Authenticated clone at the configured path with canonical origin and clean status |
| `git -C "$plugin" fetch origin main` and `git -C "$plugin" merge-base --is-ancestor "$known_good_commit" FETCH_HEAD` | 0 | Recovery pin available from fetched upstream |
| `git -C "$plugin" checkout --detach "$known_good_commit"` and `git -C "$plugin" rev-parse HEAD` | 0 | Previous checkout matched `160251690b9b91c673179e203a42f8d82c894c39` |
| `git -C "$plugin" fetch origin main` and `git -C "$plugin" merge-base --is-ancestor "$approved_commit" FETCH_HEAD` | 0 | Candidate reachable from fetched upstream |
| `git -C "$plugin" checkout --detach "$approved_commit"` and `git -C "$plugin" rev-parse HEAD` | 0 | Installed checkout matched `ad73c30563798f769f4a2e57f467f367e114c5fa` |
| `"$rex_binary" --autostart=false -S "$rxw_endpoint" config check "$rxw_init"` | 0 | Candidate reported `actions: 4` |
| `git -C "$plugin" checkout --detach "$known_good_commit"` and `git -C "$plugin" rev-parse HEAD` | 0 | Restored checkout matched `160251690b9b91c673179e203a42f8d82c894c39` |
| `sha256sum --check "$scratch/config.sha256"` | 0 | Restored checkout used the same config file and checksum |
| `"$rex_binary" --autostart=false -S "$rxw_endpoint" config check "$rxw_init"` | 0 | Recovery reported `actions: 4` with the same executable, config, endpoint, flags, and environment |

The endpoint had no socket after each config check. The drill ended before activation.

## Checkout guard replay

The updated runbook blocks passed Bash syntax checks and were replayed in an authenticated disposable clone. For both pinning and recovery, a short SHA exited 1 and an unavailable full SHA exited 128. With `status.showUntrackedFiles=no`, plain porcelain output was empty for a checkout containing `review-untracked.txt`. Explicit untracked-file reporting found the file, and both checkout blocks refused it with exit 1. Each refusal occurred before switching revisions.

After removing the test file, the install and recovery blocks reported the expected full SHAs listed above. Rex config validation exited 0 with `actions: 4` on both revisions. The config checksum matched after recovery, and the disposable endpoint had no socket after either check.

## Action registration

Rex reported the action count. The following separate `$scratch/registration.lua` forwarded each registration to the original Rex API and checked the exact names while loading the candidate config.

```lua
local wanted = {
  worktree_new = true,
  worktree_ports = true,
  worktree_preview = true,
  worktree_teardown = true,
}
local action = rex.action
rex.action = function(spec)
  assert(wanted[spec.name], "Unexpected or duplicate action: " .. tostring(spec.name))
  wanted[spec.name] = nil
  return action(spec)
end
dofile(os.getenv("XDG_CONFIG_HOME") .. "/rex/init.lua")
assert(next(wanted) == nil, "Missing action: " .. tostring(next(wanted)))
```

With the same isolated Rex environment, `"$rex_binary" --autostart=false -S "$rxw_endpoint" config check "$scratch/registration.lua"` exited 0 and reported `actions: 4`. This exercised registration without running the action bodies.

## Release and docs checks

From each pinned checkout, use the verified Rex on `PATH` with `TMPDIR` set to the SSD scratch root and run `bash test/isolated.sh`. The baseline run exited 0. The candidate's first attempt exited 141 before lifecycle results and confirmed fixture shutdown. Repeating the same command at the same SHA exited 0. The successful runs reported creation, picker cancellation, both dirty refusals, and clean teardown. Both verified an empty final fixture session list and stopped socket.

The Linux CI `check` commands were replayed on the docs branch under the disposable home with temporary and Python bytecode cache paths in scratch. The initial installer attempt exited 127 because the sanitized PATH omitted this host's `shasum` directory. With `/usr/bin/core_perl` added to that PATH, the replay produced the following results.

| Command | Exit | Observation |
| --- | --- | --- |
| `bash -n test/smoke.sh`, `bash -n test/isolated.sh`, `bash -n test/minimal-path-e2e.sh`, `bash -n test/install.sh`, `bash -n install.sh` | 0 | Shell syntax passed |
| `for f in init.lua lua/rex_worktree_ops/*.lua test/*.lua; do luajit -bl "$f" /dev/null; done` | 0 | LuaJIT syntax passed |
| `luajit test/unit.lua` | 0 | 7 passed, 0 failed |
| `python3 -m py_compile test/isolated-rex.py` | 0 | Python syntax passed |
| `bash test/install.sh` | 0 | `INSTALL_SH_OK` |
| `bash test/isolated.sh` | 0 | Rex 1.0.1 (API 31), lifecycle checks passed, empty sessions and stopped socket verified |
| `git diff --check` | 0 | Whitespace check passed |

The workflow's publication handoff records the PR URL and checks on its head. The run operator owns the merge gate.
