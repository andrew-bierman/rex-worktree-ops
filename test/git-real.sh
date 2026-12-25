#!/usr/bin/env bash
# Real-git end-to-end tests (test/git_real.lua): the plugin's actions against
# real repositories in a private scratch directory. Needs bash, git, coreutils
# and LuaJIT; no Rex server is started or contacted.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BASE="${TMPDIR:-$HOME/.cache/rex-worktree-ops-e2e}"
case "$(realpath -m -- "$BASE")" in
  /tmp|/tmp/*) echo "git-real scratch must be outside /tmp ($BASE)" >&2; exit 1 ;;
esac
mkdir -p -- "$BASE"
W="$(mktemp -d "$BASE/git-real.XXXXXX")"
trap 'rm -rf -- "$W"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
luajit "$ROOT/test/git_real.lua" "$ROOT" "$(cd "$W" && pwd -P)"
