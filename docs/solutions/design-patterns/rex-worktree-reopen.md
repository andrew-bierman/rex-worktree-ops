---
title: Recovering Rex windows from registered Git worktrees
module: Rex Worktree Ops
date: 2026-12-14
problem_type: design_pattern
component: tooling
severity: medium
category: design-patterns
tags: [rex, git-worktree, registry, restart, integration-test]
---

# Recovering Rex windows from registered Git worktrees

## Context

The Git worktree and its allocation survive a Rex restart. Their stored session,
window, and pane IDs are meaningful only on the Rex server that issued them.
The registry needs to preserve the existing checkout while a replacement window
is created and its identity is published.

## Guidance

Use `session.list` first. If the recorded session is present and differs from
the caller's, call `session.attach_all` with `event_scope = "session"` before
requesting its view. Rex 1.0.1 (API 31) requires this attachment for the
cross-session view. Match both the session and window ID, with a fresh
inventory if the session disappears between calls. [Rex server API](https://www.superlogical.com/rex/docs/reference/api#session)

Hold the registry writer lock from the ownership check through publication.
Write an intent record before requesting the window. A failed response can
leave a live window even when the action never published its IDs. When Rex
returned the exact replacement ID and publication fails, close that window and
verify its absence. Keep the pending record if the result remains uncertain.
The same lock and entry revalidation protect create and teardown.

## Why this matters

An atomic rename protects readers from a partially written file. A lock
coordinates registry writers across scripts and configured actions. The
pending file covers the gap where the external operation can finish before
the registry update. Together these preserve the original allocation and stop
a retry from opening an extra window.

## When to apply

Use this pattern when extending the plugin with an action whose Rex side effect
and local registry write have independent failure modes, or when adding proof
that an allocation survives a Rex restart.

## Example

The isolated fixture runs both starts with the same private HOME, XDG
directories and registry. It verifies the endpoint and fresh PID, exercises
the pinned installed config, and observes the new pane processes writing
their working directories and allocation values. The fixture also injects an
ambiguous reply and uses a concurrent configured action to verify that a
second invocation cannot create a duplicate.

See the [isolated release check](../../../AGENTS.md#isolated-release-check) and
[pending reopen recovery](../../../README.md#pending-reopen-recovery).
