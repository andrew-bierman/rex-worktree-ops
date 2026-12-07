# Working on Rex Worktree Ops

Use the disposable fixture for release and PR evidence. `mise run test` calls the broader smoke suite against a live Rex endpoint and uses fixed ports. Use that suite only on an explicitly authorized test server with isolated ports. Keep connected-app work on an approved disposable server.

## Isolated release check

Use Bash, Git, jq, Python 3.9+, and a verified Rex binary. Rex 1.0.1 (API 31), 0.1.0-preview.25 (API 24), and 1.0.2-preview.1 (API 37) passed the baseline fixture. Rex 0.1.0-preview.22 (API 19) rejects `--no-fs`. Switching to a compatible binary in `PATH` is enough. Keep the launcher safeguards in place.

Inspect `test/isolated-rex.py` at every tested revision. While it sets `dir="/tmp"`, make a private copy that substitutes the SSD root. Run this from the checkout with the absolute directory containing the verified binary in `REX_BIN_DIR`. Choose a short SSD path if `$HOME/.cache` is too long for the Unix socket.

```bash
(
  set -euo pipefail
  : "${REX_BIN_DIR:?Set REX_BIN_DIR to the verified Rex binary directory}"
  test -f "$REX_BIN_DIR/rex"
  test -x "$REX_BIN_DIR/rex"
  scratch=$(mktemp -d "$HOME/.cache/rxw.XXXXXX")
  trap 'rm -rf -- "$scratch"' EXIT
  test "${#scratch}" -le 80
  RXW_FIXTURE_TMP="$scratch" python3 - <<'PY'
import os
from pathlib import Path

source = Path("test/isolated-rex.py").read_text()
assert source.count('dir="/tmp"') == 1
scratch = Path(os.environ["RXW_FIXTURE_TMP"])
(scratch / "isolated-rex.py").write_text(
    source.replace('dir="/tmp"', 'dir=os.environ["RXW_FIXTURE_TMP"]')
)
PY
  PATH="$REX_BIN_DIR:$PATH" RXW_FIXTURE_TMP="$scratch" TMPDIR="$scratch" \
    python3 -I "$scratch/isolated-rex.py" bash "$PWD/test/isolated.sh" --fixture
)
```

Once the committed launcher honors `TMPDIR`, use the same short SSD scratch root and verified binary with `bash test/isolated.sh`. The launcher checks the Unix endpoint, server PID, empty session list and disabled Tailscale before exercising the plugin. The fixture stubs port inventory and binds no TCP ports. Expect the stopped-socket verification at exit.

Record the tested commit, exact command, Rex version/API and exit status in the PR. The fixture covers four-action registration, configured creation, simulated cancellation, two dirty refusals, clean teardown and preservation of adjacent resources. Record connected-app interactions and live port/forward behavior separately when exercised. See the [design review checklist](docs/history/review-bug-classes-2026-11-24.md#review-checklist-for-this-repo) and [release runbook](docs/RELEASING.md).
