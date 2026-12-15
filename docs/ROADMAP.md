# Rex Worktree Ops go-live roadmap

**December 13, 2026 UTC. Hold the first rollout.** The required Linux check now runs the isolated lifecycle fixture. The pinned install and recovery drill passed on `ad73c305`. Connected-app confirmation and a rollout decision for a single candidate remain open.

## Shipped and verified

| Shipped | Evidence |
| --- | --- |
| Configured repositories, explicit base refs, and the three initial panes with worktree environment variables. | [Configured-repository coverage](https://github.com/andrew-bierman/rex-worktree-ops/pull/3) |
| Safe teardown and a disposable server fixture that verifies cancellation, dirty refusal, clean removal, and preservation of adjacent resources. | [Fixture PR](https://github.com/andrew-bierman/rex-worktree-ops/pull/4) |
| A checkout-based installer and two published releases. The latest tag is `v0.2.0`. | [Installer PR](https://github.com/andrew-bierman/rex-worktree-ops/pull/7), [releases](https://github.com/andrew-bierman/rex-worktree-ops/releases) |
| The isolated runner honors `TMPDIR` and defaults to a short path in the cache. macOS portability work and a minimal-PATH test have merged. The Linux fixture is the baseline for this rollout. | [Portability changes](https://github.com/andrew-bierman/rex-worktree-ops/pull/11), [fixture follow-up](https://github.com/andrew-bierman/rex-worktree-ops/pull/12) |
| GitHub requires a pull request and a passing `check` on `main`. The job covers syntax, Lua unit tests, installation, and the isolated lifecycle on checksum-verified Rex 1.0.1 (API 31). | [CI workflow](../.github/workflows/ci.yml), [lifecycle PR](https://github.com/andrew-bierman/rex-worktree-ops/pull/14), [branch rules](https://github.com/andrew-bierman/rex-worktree-ops/rules/29164427) |
| The disposable install drill used `ad73c305` and restored `16025169`. | [Drill evidence](release-evidence/pinned-install-recovery.md), [release and recovery](RELEASING.md) |

## Launch blockers

### P1 Connected-app confirmation

Use `rxw-4av` to check the real picker against a disposable worktree. Capture the installed plugin SHA, server/API and client versions, and the five registered actions. Cancel once and verify that the worktree, registry entry, and panes persist. Then confirm clean teardown and verify that only the intended worktree, allocation, and window disappear. The isolated fixture substitutes the picker, so its green result leaves this gate open.

### P4 First rollout decision

Use `rxw-mcwlf` to assemble one evidence record for a candidate reachable from `main`. Include its required CI result, isolated run, install and recovery proof, and connected-app evidence from P1 (`rxw-4av`) for that SHA. Record the approved candidate and recovery revisions and the remaining rollout steps. The evidence PR records the decision. Activate the candidate only after every result is present and Andrew approves the first rollout.

## Later work

[Database setup and cleanup](../README.md#per-repository-database-hooks) are opt-in. Automatic registry reconciliation and broader platform, forwarding, and Redis coverage remain follow-ups. [Reopen a worktree](../README.md#reopen-a-worktree) · [Design follow-ups](DESIGN.md#not-implemented) · [Known limitations](../README.md#limitations)
