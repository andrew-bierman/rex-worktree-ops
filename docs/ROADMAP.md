# Rex Worktree Ops go-live roadmap

**Status on December 7, 2026 UTC: hold go-live.** The isolated base fixture passed on Rex 1.0.1 (API 31). Connected-app confirmation and installation, an SSD-backed fixture that runs directly from the checkout, and an enforced merge check remain open. The December 6 target has elapsed. Use the evidence below to set the next launch date.

## Baseline and shipped work

The post-triage base was `3a1f43d3c8d018e655df4aa5872366ace1b6c8c9` at 05:45:39 UTC. Between 05:45:05 and 05:45:42 UTC the private repository reported zero open PRs, zero open issues, zero milestones, and zero tags or releases. The PR baseline was empty, so triage required no mutations. The rig's existing confirmation and configured-repository work should be reconciled before filing follow-ups. [Upstream base](https://github.com/andrew-bierman/rex-worktree-ops/tree/3a1f43d3c8d018e655df4aa5872366ace1b6c8c9) · [PRs](https://github.com/andrew-bierman/rex-worktree-ops/pulls) · [Issues](https://github.com/andrew-bierman/rex-worktree-ops/issues) · [Milestones](https://github.com/andrew-bierman/rex-worktree-ops/milestones) · [Releases](https://github.com/andrew-bierman/rex-worktree-ops/releases)

| Shipped | Evidence |
| --- | --- |
| Create a worktree from a new branch, an existing branch or a PR, allocate a port block and database/Redis names, and launch the initial panes with worktree variables. | [Actions and configuration](../README.md#actions), [merged configured-repository and pane coverage](https://github.com/andrew-bierman/rex-worktree-ops/pull/3) |
| Inspect allocation and listening ports, and open or reuse a preview forward for the dev pane. | [Action contracts](../README.md#actions), [forwarding design](DESIGN.md#decisions) |
| Refuse unsafe teardown, preserve branch and unrelated resources, and release the allocation after Git removes the worktree. | [Merged disposable teardown proof](https://github.com/andrew-bierman/rex-worktree-ops/pull/4), [review lessons](history/review-bug-classes-2026-11-24.md) |

The private fixture registered four actions, created all three configured panes, exercised a simulated cancellation and dirty refusals before and during confirmation, then verified clean teardown, preservation of adjacent resources, and endpoint shutdown. It passed at 05:46:57 UTC on Rex 1.0.1 (API 31) and also passed on 0.1.0-preview.25 (API 24) and 1.0.2-preview.1 (API 37). The stock launcher forced `/tmp`, so the run used an SSD-backed scratch copy with one argument replaced. Rex 0.1.0-preview.22 (API 19) rejected `--no-fs` before startup. [Fixture](../test/isolated.sh) · [Runner instructions](../AGENTS.md#isolated-release-check)

## Launch blockers

### P1 Connected-app confirmation

**Open.** The fixture substitutes the picker, so maintainers still need evidence that the supported app displays the confirmation and that the plugin loads from an actual Rex configuration file. Extend the existing confirmation work to run on a disposable server with a compatible connected client.

**Closing proof.** Capture the installed plugin SHA, Rex server/API and client versions, and the config check with four actions. Cancel once and verify that the worktree, registry and pane persist. Confirm a clean teardown on the fixture and verify that only the intended worktree, allocation and window are removed.

### P2 Reproducible isolated runner

**Open.** The launcher hardcodes RAM-backed `/tmp`, and the Rex version named under README Install cannot start it. Before onboarding maintainers or CI, let the launcher honor an SSD root and document the verified binary and a clear compatibility check. Preserve the fixture's socket, process, state and shutdown checks.

**Closing proof.** On a fresh Linux checkout, run `bash test/isolated.sh` with a private SSD-backed `TMPDIR` and pinned Rex 1.0.1 (API 31). Verify that every fixture assertion and the stopped-socket check passes without editing the launcher or using the host server. In a negative run, an unsupported binary should produce an actionable startup error.

### P3 Required merge check

**Open.** GitHub reported zero Actions workflows, zero check runs and commit statuses on the base, no applicable rulesets, and an unprotected `main`. Repository maintainers should wire P2 into a Linux PR job and require its check on `main`. Product release decisions need proof tied to the actual PR head.

**Closing proof.** Run the job against a PR head, verify the check and its recorded Rex version/API, and verify that the branch rule marks it required. Demonstrate on a disposable branch or test ruleset that a missing or failing result blocks a merge. [Actions](https://github.com/andrew-bierman/rex-worktree-ops/actions) · [Rules](https://github.com/andrew-bierman/rex-worktree-ops/rules)

## Later work

- Track follow-ups for reopening a worktree window, database setup hooks, and registry recovery. Scope these once launch evidence is complete. [Design follow-ups](DESIGN.md#not-implemented)
- Broaden coverage for preview edge cases, Redis sharing, and platforms beyond Linux as needed. [Known limitations](../README.md#limitations)

## Go-live decision

Andrew can approve the first rollout once the blockers have recorded closing proof, the roadmap PR is merged, and the intended plugin revision has a passing isolated run and green required checks. Record the verified revision and recovery revision with the rollout. [Release and recovery](RELEASING.md)
