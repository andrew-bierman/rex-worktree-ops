#!/usr/bin/env bash
# Install or update rex-worktree-ops into Rex's plugin directory.
# Idempotent: re-running updates the checkout. It never edits init.lua; it prints
# the snippet to add (or notes that init.lua already loads the plugin).
#   bash install.sh              # latest release tag
#   REF=v0.1.0 bash install.sh   # a specific tag/branch/commit
# Env: REX_CONFIG_DIR (default ${XDG_CONFIG_HOME:-~/.config}/rex), REPO_URL (default the GitHub repo).
# There is no build step, so NO_BUILD=1 is accepted and has no effect.
set -euo pipefail

# Everything lives in main, called on the last line, so a truncated
# `curl | bash` download cannot run a partial script.
usage() {
  cat <<'USAGE'
Install or update rex-worktree-ops into Rex's plugin directory.
Never edits init.lua; prints the snippet to add.
  bash install.sh              # latest release tag
  REF=v0.1.0 bash install.sh   # a specific tag/branch/commit
Env: REX_CONFIG_DIR (default ${XDG_CONFIG_HOME:-~/.config}/rex), REPO_URL (default the GitHub repo).
There is no build step, so NO_BUILD=1 is accepted and has no effect.
USAGE
}

main() {
local arg
for arg in "$@"; do
  case "$arg" in
    -h|--help) usage; return 0 ;;
  esac
done
if [ "$#" -gt 0 ]; then
  echo "install.sh takes no arguments (got: $*); pin a version with REF=<tag|branch|commit>" >&2
  usage >&2
  return 2
fi

local WANT_URL="${REPO_URL:-}"
local REPO_URL="${REPO_URL:-https://github.com/andrew-bierman/rex-worktree-ops}"
# XDG: a relative XDG_CONFIG_HOME is invalid and counts as unset.
local XDG="${XDG_CONFIG_HOME:-}"
case "$XDG" in /*) ;; *) XDG="" ;; esac
local DEFAULT_CONFIG_DIR=""
if [ -n "$XDG" ]; then
  DEFAULT_CONFIG_DIR="$XDG/rex"
elif [ -n "${HOME:-}" ]; then
  DEFAULT_CONFIG_DIR="$HOME/.config/rex"
fi
local CONFIG_DIR="${REX_CONFIG_DIR:-$DEFAULT_CONFIG_DIR}"
[ -n "$CONFIG_DIR" ] || { echo "cannot find the Rex config directory: set REX_CONFIG_DIR, XDG_CONFIG_HOME (absolute) or HOME" >&2; return 1; }
# The printed package.path must not depend on Rex's working directory.
case "$CONFIG_DIR" in /*) ;; *) CONFIG_DIR="$PWD/$CONFIG_DIR" ;; esac
while [ "${CONFIG_DIR%/}" != "$CONFIG_DIR" ]; do CONFIG_DIR="${CONFIG_DIR%/}"; done
while [ "${DEFAULT_CONFIG_DIR%/}" != "$DEFAULT_CONFIG_DIR" ]; do DEFAULT_CONFIG_DIR="${DEFAULT_CONFIG_DIR%/}"; done
[ -n "$CONFIG_DIR" ] || { echo "refusing to install into /" >&2; return 1; }
local PLUGIN_DIR="$CONFIG_DIR/plugins/rex-worktree-ops"
local INIT="$CONFIG_DIR/init.lua"
local REF="${REF:-}" TARGET="" SHA CREATED=0 FORCE="" TAGS
# package.path splits on ; and substitutes ?, and the snippet quotes the path.
case "$PLUGIN_DIR" in
  *[\;\?\"\\]*|*$'\n'*)
    echo "cannot install under $CONFIG_DIR: Lua's package.path cannot hold a path containing ; ? \" \\ or a newline" >&2
    return 1 ;;
esac
case "$REF" in
  -*) echo "REF must be a tag, branch or commit, not an option: $REF" >&2; return 1 ;;
esac

command -v git >/dev/null || { echo "git is required" >&2; return 1; }
command -v ss >/dev/null || echo "warning: ss (iproute2) not found; port allocation needs it at runtime" >&2

mkdir -p "$CONFIG_DIR/plugins"
# An empty directory is a fresh install, as it is for `git clone`.
if [ ! -L "$PLUGIN_DIR" ] && [ -d "$PLUGIN_DIR" ] && [ -z "$(ls -A "$PLUGIN_DIR")" ]; then
  rmdir "$PLUGIN_DIR"
fi
if [ -e "$PLUGIN_DIR" ] || [ -L "$PLUGIN_DIR" ]; then
  local top origin
  top="$(git -C "$PLUGIN_DIR" rev-parse --show-toplevel 2>/dev/null || true)"
  if [ -z "$top" ] || [ "$top" != "$(cd "$PLUGIN_DIR" && pwd -P)" ]; then
    echo "$PLUGIN_DIR exists and is not a rex-worktree-ops checkout; move it away and re-run" >&2
    return 1
  fi
  origin="$(git -C "$PLUGIN_DIR" remote get-url origin 2>/dev/null || true)"
  if [ -n "$WANT_URL" ] && [ "$origin" != "$WANT_URL" ]; then
    echo "$PLUGIN_DIR was installed from ${origin:-an unknown origin}, not $WANT_URL; remove it and re-run to switch" >&2
    return 1
  fi
  # Unset REPO_URL means the GitHub repo, over any transport, with or without .git.
  if [ -z "$WANT_URL" ]; then
    case "${origin%.git}" in
      *[:/]andrew-bierman/rex-worktree-ops) ;;
      *)
        echo "$PLUGIN_DIR was installed from ${origin:-an unknown origin}, not $REPO_URL; set REPO_URL to that origin to keep updating from it, or remove it and re-run" >&2
        return 1 ;;
    esac
  fi
  # An install killed between `clone --no-checkout` and the checkout has an empty
  # index and no files, which status reports as every file deleted. Finish it.
  if [ "$(ls -A "$PLUGIN_DIR")" = .git ] && [ -z "$(git -C "$PLUGIN_DIR" ls-files | head -n1 || true)" ]; then
    FORCE=-f
  fi
  # A checkout would keep or silently drop these; neither is an update.
  if [ -z "$FORCE" ] && [ -n "$(git -C "$PLUGIN_DIR" status --porcelain --untracked-files=no)" ]; then
    echo "$PLUGIN_DIR has local changes; commit or discard them (git -C \"$PLUGIN_DIR\" status) and re-run" >&2
    return 1
  fi
  # --force: a release tag moved upstream must not wedge every later update.
  # --prune: a branch deleted upstream must stop resolving.
  git -C "$PLUGIN_DIR" fetch -q --tags --force --prune origin \
    || { echo "could not fetch updates from $origin" >&2; return 1; }
else
  # No checkout until the ref resolves: a failed first install must not leave
  # the unreleased default branch where init.lua would load it.
  git clone -q --no-checkout "$REPO_URL" "$PLUGIN_DIR" \
    || { echo "could not clone $REPO_URL" >&2; rm -rf -- "$PLUGIN_DIR"; return 1; }
  CREATED=1
fi

# `|| true`: head closing the pipe early (or grep matching nothing) must not kill
# the script under pipefail. Final releases win over pre-releases such as
# v1.0.0-rc1, which are installed only when pinned with REF or when no final
# release exists.
if [ -z "$REF" ]; then
  # Ask origin, not the local tag list: fetch never deletes a local tag, so a
  # release yanked upstream would stay the newest one here for good.
  if ! TAGS="$(git -C "$PLUGIN_DIR" -c versionsort.suffix=- ls-remote --tags --refs --sort=-v:refname origin 'v*')"; then
    echo "could not list release tags from $REPO_URL" >&2
    [ "$CREATED" = 0 ] || rm -rf -- "$PLUGIN_DIR"
    return 1
  fi
  TAGS="$(printf '%s\n' "$TAGS" | sed 's#^.*refs/tags/##')"
  REF="$(printf '%s\n' "$TAGS" | grep -E '^v[0-9]+(\.[0-9]+)*$' | head -n1 || true)"
  [ -n "$REF" ] || REF="$(printf '%s\n' "$TAGS" | grep -E '^v[0-9]+(\.[0-9]+)*-' | head -n1 || true)"
  # A release is the tag, even when a branch of the same name exists.
  [ -z "$REF" ] || TARGET="refs/tags/$REF"
  [ -n "$REF" ] || REF="$(git -C "$PLUGIN_DIR" symbolic-ref --short -q refs/remotes/origin/HEAD | sed 's#^origin/##' || true)"
fi
if [ -z "$REF" ]; then
  echo "could not determine a ref to install; set REF=" >&2
  [ "$CREATED" = 0 ] || rm -rf -- "$PLUGIN_DIR"
  return 1
fi
if [ -n "$TARGET" ]; then
  :
elif git -C "$PLUGIN_DIR" show-ref -q --verify "refs/tags/$REF"; then
  TARGET="refs/tags/$REF"
# A branch ref must follow origin, not a stale local branch.
elif git -C "$PLUGIN_DIR" show-ref -q --verify "refs/remotes/origin/$REF"; then
  TARGET="refs/remotes/origin/$REF"
else
  TARGET="$REF"
fi
# Resolve to a commit first: `git checkout <name>` falls back to restoring a
# file or directory of that name and reports success.
if ! SHA="$(git -C "$PLUGIN_DIR" rev-parse --verify --quiet "$TARGET^{commit}")"; then
  echo "REF=$REF is not a tag, branch or commit in $REPO_URL" >&2
  [ "$CREATED" = 0 ] || rm -rf -- "$PLUGIN_DIR"
  return 1
fi
if ! git -C "$PLUGIN_DIR" -c advice.detachedHead=false checkout -q ${FORCE:+"$FORCE"} --detach "$SHA"; then
  echo "could not check out $REF in $PLUGIN_DIR" >&2
  [ "$CREATED" = 0 ] || rm -rf -- "$PLUGIN_DIR"
  return 1
fi
echo "==> installed rex-worktree-ops $REF ($(git -C "$PLUGIN_DIR" rev-parse --short HEAD)) in $PLUGIN_DIR"

# Lua comment lines (leading --) do not count as loading the plugin. Not grep -q:
# it exits on the first match, and under pipefail the SIGPIPE reads as "no match".
if [ -f "$INIT" ] && grep -Ev '^[[:space:]]*--' "$INIT" | grep 'rex_worktree_ops' >/dev/null; then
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

if command -v rex >/dev/null && [ "$CONFIG_DIR" = "$DEFAULT_CONFIG_DIR" ]; then
  echo "==> rex config check"
  local report
  if report="$(rex config check 2>&1)"; then
    echo "    ok."
  else
    printf '%s\n' "$report" >&2
    echo "rex config check failed; the plugin is installed, but fix $INIT before running rex config reload" >&2
    return 1
  fi
fi
echo "Next: rex config reload"
}

main "$@"
