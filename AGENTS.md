# Working on Rex Worktree Ops

Use the disposable fixture for release and PR evidence. `mise run test` calls the broader smoke suite against a live Rex endpoint and uses fixed ports. Use that suite only on an explicitly authorized test server with isolated ports. Keep connected-app work on an approved disposable server.

## Isolated release check

Use Bash, Git, jq, Python 3.9+, curl, GNU coreutils, tar, and findmnt on glibc-based Linux x86-64. The commands below use the same checksum-verified Rex 1.0.1 (API 31) archive and private SSD-backed scratch as CI. Run them from the checkout. [Vendor release metadata](https://blob.superlogical.com/api/releases/rex/stable)

```bash
(
  set -euo pipefail
  if [[ $(uname -s) != Linux || $(uname -m) != x86_64 ]]; then
    echo "The pinned Rex archive requires Linux x64" >&2
    exit 1
  fi

  cache=$(realpath -m -- "$HOME/.cache")
  if [[ "$cache" == /tmp || "$cache" == /tmp/* ]]; then
    echo "Fixture scratch must be outside /tmp ($cache)" >&2
    exit 1
  fi
  mkdir -p -- "$cache"
  filesystem=$(findmnt --noheadings --target "$cache" --output FSTYPE)
  case "$filesystem" in
    tmpfs|ramfs|devtmpfs|hugetlbfs)
      echo "Fixture scratch requires SSD-backed storage ($cache is $filesystem)" >&2
      exit 1
      ;;
  esac
  scratch=$(mktemp -d "$cache/rxw.XXXXXX")
  trap 'rm -rf -- "$scratch"' EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
  if (( $(printf %s "$scratch" | wc -c) > 80 )); then
    echo "Fixture scratch path exceeds 80 bytes ($scratch)" >&2
    exit 1
  fi

  url=https://blob.superlogical.com/download/rex/stable/fd6318a2a8b1aeb29f554dc25d55aaaa8febbdb0/rex-linux-amd64.tar.gz
  digest=5edbd023e837b88cc376b547ac0c8408091930ba61cb941e5b429da1e22a19ac
  archive="$scratch/rex-linux-amd64.tar.gz"
  curl --fail --silent --show-error --location --retry 3 --max-time 120 --output "$archive" "$url"
  printf '%s  %s\n' "$digest" "$archive" | sha256sum --check --strict
  tar -xzf "$archive" -C "$scratch" rex
  if [[ ! -f "$scratch/rex" || ! -x "$scratch/rex" ]]; then
    echo "Verified archive did not provide an executable rex" >&2
    exit 1
  fi
  export PATH="$scratch:$PATH"
  if [[ $(command -v rex) != "$scratch/rex" ]]; then
    echo "PATH did not select the provisioned rex" >&2
    exit 1
  fi
  TMPDIR="$scratch" scripts/e2e
)
```

Expect `Isolated Rex 1.0.1 (API 31)` for both starts, `Verified fresh fixture PID` after restart, and `Verified empty fixture session list and stopped socket` at the end. The launcher verifies the endpoint, each owned server PID, an empty session list, and disabled Tailscale. The fixture preserves its private home, XDG directories and registry across the restart. It stubs port inventory and binds no TCP ports. `test/minimal-path-e2e.sh` and the `ports_and_preview` scenario do bind loopback ports, and `test/amber-readme-e2e.py` downloads Amber and the published installer.

Record the tested commit, exact commands, Rex version/API and exit statuses in the PR. `scripts/e2e` runs every isolated suite, including `test/e2e_rex.py`; pass that script a name (`python3 -I test/e2e_rex.py preview`) to run matching scenarios. The fixture covers five-action registration, the pinned install, reopen after restart and manual closure, same-server replay, pane-aware ports, and protected teardown with an adjacent worktree. Use shell and Lua syntax checks, `luacheck init.lua lua test`, `luajit test/unit.lua`, `bash test/git-real.sh` (real repositories under `~/.cache/rex-worktree-ops-e2e`, no Rex server), the Python syntax check, and `bash test/install.sh` alongside the fixture. Record connected-app interactions and live port/forward behavior separately when exercised. See the [design review checklist](docs/history/review-bug-classes-2026-11-24.md#review-checklist-for-this-repo), [reopen implementation notes](docs/solutions/design-patterns/rex-worktree-reopen.md), and [release runbook](docs/RELEASING.md).
