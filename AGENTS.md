# Working on Rex Worktree Ops

Use the disposable fixture for release and PR evidence. `mise run test` calls the broader smoke suite against a live Rex endpoint and uses fixed ports. Use that suite only on an explicitly authorized test server with isolated ports. Keep connected-app work on an approved disposable server.

## Isolated release check

Use Bash, Git, jq, Python 3.9+, and a verified Rex binary. Rex 1.0.1 (API 31), 0.1.0-preview.25 (API 24), and 1.0.2-preview.1 (API 37) passed the baseline fixture. Rex 0.1.0-preview.22 (API 19) rejects `--no-fs`. Switching to a compatible binary in `PATH` is enough. Keep the launcher safeguards in place.

Run the committed launcher with a short, private SSD-backed scratch directory and the verified binary on `PATH`. The launcher honors `TMPDIR` and otherwise uses a short path below the runner's cache directory. From the checkout, set `REX_BIN_DIR` to the directory containing the verified executable and `TMPDIR` to the private scratch directory.

```bash
(
  set -euo pipefail
  : "${REX_BIN_DIR:?Set REX_BIN_DIR to the verified Rex binary directory}"
  test -f "$REX_BIN_DIR/rex"
  test -x "$REX_BIN_DIR/rex"
  PATH="$REX_BIN_DIR:$PATH" TMPDIR="$TMPDIR" bash test/isolated.sh
)
```

The launcher checks the Unix endpoint, server PID, empty session list, and disabled Tailscale before exercising the plugin. It stubs port inventory and binds no TCP ports. Expect the stopped-socket verification at exit. For the installer test in a read-only sandbox, give the process a private writable home on SSD. That fixture creates its scratch directory under `~/.cache/rex-worktree-ops/tmp`.

Record the tested commit, exact command, Rex version/API and exit status in the PR. The fixture covers four-action registration, configured creation, simulated cancellation, two dirty refusals, clean teardown and preservation of adjacent resources. Record connected-app interactions and live port/forward behavior separately when exercised. See the [design review checklist](docs/history/review-bug-classes-2026-11-24.md#review-checklist-for-this-repo) and [release runbook](docs/RELEASING.md).

## Go-live planning

Check the actual GitHub Actions job and the default-branch ruleset before scheduling merge-check work. A required green job covers the commands it ran for that SHA. Match its steps to the release gates in the roadmap, and check the latest release tag before documenting what the installer selects. Reconcile existing acceptance beads before filing a replacement.
