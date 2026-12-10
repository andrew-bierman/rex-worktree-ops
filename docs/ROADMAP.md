# Rex Worktree Ops go-live roadmap

**Status on December 10, 2026 UTC. Hold the first rollout.** Releases exist, and GitHub requires a passing `check` on `main`. The current check covers syntax, Lua unit tests, and the installer fixture. It still needs to run the disposable Rex lifecycle test. The first rollout also needs an install and recovery drill and confirmation in a connected app on the same candidate revision.

## Shipped and verified

| Shipped | Evidence |
| --- | --- |
| Configured repositories, explicit base refs, and the three initial panes with worktree environment variables. | [Configured-repository coverage](https://github.com/andrew-bierman/rex-worktree-ops/pull/3) |
| Safe teardown and a disposable server fixture that verifies cancellation, dirty refusal, clean removal, and preservation of adjacent resources. | [Fixture PR](https://github.com/andrew-bierman/rex-worktree-ops/pull/4) |
| A checkout-based installer and two published releases. The latest tag is `v0.2.0`. | [Installer PR](https://github.com/andrew-bierman/rex-worktree-ops/pull/7), [releases](https://github.com/andrew-bierman/rex-worktree-ops/releases) |
| The isolated runner honors `TMPDIR` and defaults to a short path in the cache. macOS portability work and a minimal-PATH test have merged. The Linux fixture is the baseline for this rollout. | [Portability changes](https://github.com/andrew-bierman/rex-worktree-ops/pull/11), [fixture follow-up](https://github.com/andrew-bierman/rex-worktree-ops/pull/12) |
| GitHub Actions `check` passed on `ad73c30563798f769f4a2e57f467f367e114c5fa`. The active default-branch ruleset requires that check and a pull request. | [CI result](https://github.com/andrew-bierman/rex-worktree-ops/actions/runs/48474911281/job/148908002852), [branch rules](https://github.com/andrew-bierman/rex-worktree-ops/rules/29164427) |

There were no open GitHub PRs, issues, or milestones when this slice was planned. The rig's configured-repository bead `rxw-yo0` overlaps shipped coverage. The connected-app acceptance stays with `rxw-4av`. [Pull requests](https://github.com/andrew-bierman/rex-worktree-ops/pulls) · [Issues](https://github.com/andrew-bierman/rex-worktree-ops/issues) · [Milestones](https://github.com/andrew-bierman/rex-worktree-ops/milestones)

## Launch blockers

### P1 Connected-app confirmation

Use `rxw-4av` to check the real picker against a disposable worktree. Capture the installed plugin SHA, server/API and client versions, and the four registered actions. Cancel once and verify that the worktree, registry entry, and panes persist. Then confirm clean teardown and verify that only the intended worktree, allocation, and window disappear. The isolated fixture substitutes the picker, so its green result leaves this gate open.

### P2 Isolated lifecycle in required CI

Use `rxw-f8eji` to extend the existing Linux `check` job to run `bash test/isolated.sh` with checksum-verified Rex 1.0.1 (API 31), or a newer explicitly verified pin, and a short private `TMPDIR`. Keep the existing checks and the job name required by the default-branch ruleset. Record the Rex version/API, the checkout SHA, and the stopped-socket result on the PR job. Before merge, show that a fixture failure reaches the required check result and then restore the passing PR head.

### P3 Disposable install and recovery drill

Use `rxw-02lkk` to update the install guidance to distinguish the tested fixture baseline from historical app compatibility. Confirm the checkout SHA selected by the documented pinning flow for the private repository. Install into a disposable config, load the documented `init.lua` snippet with the same Rex build as the candidate, and verify all four actions. Restore a recorded recovery SHA and validate the config again. Keep both SHA and config results in the PR and update the [release and recovery runbook](RELEASING.md). This drill covers installation and recovery. P1 covers the real picker.

### P4 First rollout decision

After P2 and P3 merge, use `rxw-mcwlf` to assemble one evidence record for a candidate reachable from `main`. Include its required CI result, isolated run, install and recovery proof, and connected-app evidence from P1 (`rxw-4av`) for that SHA. Record the approved candidate and recovery revisions and the remaining rollout steps. The evidence PR records the decision. Activate the candidate only after every result is present and Andrew approves the first rollout.

## Later work

Reopening worktree windows, database setup hooks, registry recovery, and broader platform, forwarding, and Redis coverage remain follow-ups. [Design follow-ups](DESIGN.md#not-implemented) · [Known limitations](../README.md#limitations)
