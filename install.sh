#!/usr/bin/env bash
# Install or update rex-worktree-ops into Rex's plugin directory.
# Idempotent: re-running updates the checkout. It never edits init.lua; it prints
# the snippet to add (or notes that init.lua already loads the plugin).
#   bash install.sh              # latest release tag
#   REF=v0.1.0 bash install.sh   # a specific tag/branch/commit
# Env: REX_CONFIG_DIR (default ~/.config/rex), REPO_URL (default the GitHub repo).
# There is no build step, so NO_BUILD=1 is accepted and has no effect.
set -euo pipefail

case "${1:-}" in
  -h|--help) sed -n '2,7p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
esac

REPO_URL="${REPO_URL:-https://github.com/andrew-bierman/rex-worktree-ops}"
CONFIG_DIR="${REX_CONFIG_DIR:-$HOME/.config/rex}"
PLUGIN_DIR="$CONFIG_DIR/plugins/rex-worktree-ops"
INIT="$CONFIG_DIR/init.lua"

command -v git >/dev/null || { echo "git is required" >&2; exit 1; }
command -v ss >/dev/null || echo "warning: ss (iproute2) not found; port allocation needs it at runtime" >&2

mkdir -p "$CONFIG_DIR/plugins"
if [ -d "$PLUGIN_DIR/.git" ]; then
  git -C "$PLUGIN_DIR" fetch -q --tags origin
else
  git clone -q "$REPO_URL" "$PLUGIN_DIR"
fi

REF="${REF:-$(git -C "$PLUGIN_DIR" -c versionsort.suffix=- tag --list 'v*' --sort=-v:refname | head -n1)}"
[ -n "$REF" ] || REF="$(git -C "$PLUGIN_DIR" symbolic-ref --short -q refs/remotes/origin/HEAD | sed 's#^origin/##')"
git -C "$PLUGIN_DIR" -c advice.detachedHead=false checkout -q "$REF"
echo "==> installed rex-worktree-ops $REF ($(git -C "$PLUGIN_DIR" rev-parse --short HEAD)) in $PLUGIN_DIR"

if [ -f "$INIT" ] && grep -q 'rex_worktree_ops' "$INIT"; then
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
