---
title: "Rex worktree ops: bug classes the reviews found and how to catch them early"
date: 2026-11-24
category: workflow-issues
module: rex_worktree_ops
problem_type: workflow_issue
component: development_workflow
severity: medium
applies_when:
  - "Adding or changing an action that reserves state (ports, slugs, registry entries) before slow or yielding steps"
  - "Adding a git-derived safety check (unpushed work, dirty tree) that gates a destructive action"
  - "Writing a smoke test fixture for a new git path such as PR checkout"
  - "Changing README claims about safety behaviour"
tags: [rex, worktree, registry, teardown, smoke-tests, review-checklist]
---

# Rex worktree ops: bug classes the reviews found and how to catch them early

## Context

Several review passes plus one Compound Engineering pass over this plugin found
defects that share a few shapes. The fixes and their smoke cases are in commits
aefbe13, e71d412, 68feaa4 and 4c7bf88. This note keeps the reasoning the tests
cannot: why each class slipped through and what to check next time.

## Guidance

1. **Reserve-then-act needs a release on every exit path.** `worktree_new`
   saves a `status = "creating"` registry entry (holding a port block and slug)
   before yielding calls (`git worktree add`, `rex.session.new_window`). Run the
   post-save steps in `pcall` and release on error. A killed process cannot run
   `pcall`, so also reap stale `creating` entries (`registry.reap_stale`,
   `stale_creating_seconds`, default 600) before the next allocation. Any new
   reservation of the same shape needs both halves. Whether the 30s custom
   action limit actually kills an action mid-way is UNTESTED live; the pcall and
   reap paths are verified by code reading, not by an injected failure.

2. **A smoke fixture that is "already safe" proves nothing.** The first PR
   teardown test passed because the fake `pull/7/head` ref pointed at a commit
   already on main, which hid that real PR heads are never contained in main and
   that teardown was blocked for every untouched PR checkout. When testing a
   safety predicate (unpushed, dirty), build one fixture on each side of the
   predicate: head not on base, head equal to recorded sha, head with extra
   local commits.

3. **Git state outlives the action.** Teardown keeps branches, so re-running
   `worktree_new` for a PR meets a kept `pr-N`. Fetch with a leading `+`
   (`+pull/N/head:pr-N`) so force-pushed PRs refresh, and fail early with a clear
   message when `pr-N` is checked out in another worktree (git refuses to update
   it either way). Test the second run, not just the first.

4. **Derive safety from recorded facts, not from ambient git defaults.** Store
   what was fetched (`pr_head_sha`) and compare HEAD to it; never fall back to
   `HEAD` as the base (aefbe13). A missing base means "unpushed", which is the
   safe direction.

5. **Doc claims must not outrun tests.** Each safety sentence in the README
   (confirm steps, read-back checks, redaction, teardown refusals) should map to
   a smoke case. When a claim cannot be tested here (live `rex.ui` prompt, the
   30s limit), say UNTESTED in the doc rather than asserting it.

## Review checklist for this repo

These are the classes seen across reviews; walk them for any diff:

- Secrets in the registry, logs, or argv (redact; never pass tokens on a command line).
- Log or registry corruption under concurrent actions (read-modify-write needs one writer or atomic replace).
- Destructive actions without a confirm step.
- Shell snippets: `eval`, aliases, unquoted paths in generated commands.
- Stale state after SIGKILL (leaked `creating` entries, port blocks, lock files).
- Flaky tests: fixed ports, shared session labels (use `SMOKE_LABEL`, throwaway sessions only).
- Untested paths: list them as UNTESTED in the PR and README.

## Why This Matters

The registry owns scarce resources (ports, slugs) and gates deletion. A leak
silently shrinks capacity; a wrong safety predicate either destroys work or
blocks teardown with only manual git as an escape.

## Related

- `docs/DESIGN.md`
- `test/smoke.sh` (golden Rex harness against a throwaway session; run with `SMOKE_LABEL=ce-pass-<repo>`)
