#!/usr/bin/env bash
# Install or update rex-worktree-ops into Rex's plugin directory.
# Idempotent: re-running updates the checkout. It never edits init.lua; it prints
# the snippet to add (or notes that init.lua already loads the plugin).
#   bash install.sh              # latest release tag
#   REF=v0.1.0 bash install.sh   # a specific tag/branch/commit
# Env: REX_CONFIG_DIR (default ~/.config/rex), REPO_URL (default the GitHub repo).
# There is no build step, so NO_BUILD=1 is accepted and has no effect.
set -euo pipefail

# Everything lives in main, called on the last line, so a truncated
# `curl | bash` download cannot run a partial script.
main() {
case "${1:-}" in
  -h|--help)
    cat <<'USAGE'
Install or update rex-worktree-ops into Rex's plugin directory.
Never edits init.lua; prints the snippet to add.
  bash install.sh              # latest release tag
  REF=v0.1.0 bash install.sh   # a specific tag/branch/commit
Env: REX_CONFIG_DIR (default ~/.config/rex), REPO_URL (default the GitHub repo).
There is no build step, so NO_BUILD=1 is accepted and has no effect.
USAGE
    return 0 ;;
esac

local REPO_URL="${REPO_URL:-https://github.com/andrew-bierman/rex-worktree-ops}"
local CONFIG_DIR="${REX_CONFIG_DIR:-$HOME/.config/rex}"
local PLUGIN_DIR="$CONFIG_DIR/plugins/rex-worktree-ops"
local INIT="$CONFIG_DIR/init.lua"
local REF="${REF:-}" TARGET

command -v git >/dev/null || { echo "git is required" >&2; return 1; }
command -v ss >/dev/null || echo "warning: ss (iproute2) not found; port allocation needs it at runtime" >&2

mkdir -p "$CONFIG_DIR/plugins"
if [ -d "$PLUGIN_DIR/.git" ]; then
  git -C "$PLUGIN_DIR" fetch -q --tags origin
else
  git clone -q "$REPO_URL" "$PLUGIN_DIR"
fi

# `|| true`: head closing the pipe early must not kill the script under pipefail.
[ -n "$REF" ] || REF="$(git -C "$PLUGIN_DIR" -c versionsort.suffix=- tag --list 'v*' --sort=-v:refname | head -n1 || true)"
[ -n "$REF" ] || REF="$(git -C "$PLUGIN_DIR" symbolic-ref --short -q refs/remotes/origin/HEAD | sed 's#^origin/##' || true)"
[ -n "$REF" ] || { echo "could not determine a ref to install; set REF=" >&2; return 1; }
# A branch ref must follow origin, not a stale local branch.
if git -C "$PLUGIN_DIR" show-ref -q --verify "refs/remotes/origin/$REF"; then
  TARGET="origin/$REF"
else
  TARGET="$REF"
fi
git -C "$PLUGIN_DIR" -c advice.detachedHead=false checkout -q "$TARGET"
echo "==> installed rex-worktree-ops $REF ($(git -C "$PLUGIN_DIR" rev-parse --short HEAD)) in $PLUGIN_DIR"

# Lua comment lines (leading --) do not count as loading the plugin.
if [ -f "$INIT" ] && grep -Ev '^[[:space:]]*--' "$INIT" | grep -q 'rex_worktree_ops'; then
  echo "==> $INIT already loads rex_worktree_ops; left unchanged"
else
  echo "==> add this to $INIT (the installer never edits it):"
  cat <<LUA

local dir = "$PLUGIN_DIR/lua/"
package.path = dir .. "?.lua;" .. dir .. "?/init.lua;" .. package.path

require("rex_worktree_ops").setup{
  port_base = 20000,
  commands = {
    dev   = { "sh", "-c", 'exec npm run dev -- --port "\$PORT"' },
    tests = { "sh", "-c", "exec npm test -- --watch" },
  },
}

LUA
fi

if command -v rex >/dev/null && [ "$CONFIG_DIR" = "$HOME/.config/rex" ]; then
  echo "==> rex config check"; rex config check >/dev/null && echo "    ok."
fi
echo "Next: rex config reload"
}

main "$@"
