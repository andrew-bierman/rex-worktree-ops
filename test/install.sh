#!/usr/bin/env bash
# Tests install.sh against a throwaway REX_CONFIG_DIR and a local fixture repo
# under ~/.cache/rex-worktree-ops/tmp. Needs only bash and git (no Rex server).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BASE="$HOME/.cache/rex-worktree-ops/tmp"
mkdir -p "$BASE"
W="$(mktemp -d "$BASE/install.XXXXXX")"
trap 'rm -rf -- "$W"' EXIT
fail() { echo "install.sh test: $*" >&2; exit 1; }

# Fixture upstream with two tags; the installer must pick the newest.
SRC="$W/src"
git init -q -b main "$SRC"
g() { git -C "$SRC" -c user.name=fixture -c user.email=fixture@example.invalid "$@"; }
echo one > "$SRC/f"; g add f; g commit -qm one; g tag v0.1.0
echo two > "$SRC/f"; g commit -qam two; g tag v0.2.0

export REPO_URL="$SRC" REX_CONFIG_DIR="$W/cfg" NO_BUILD=1
mkdir -p "$REX_CONFIG_DIR"
printf -- '-- user line\n' > "$REX_CONFIG_DIR/init.lua"
before="$(shasum "$REX_CONFIG_DIR/init.lua")"
P="$REX_CONFIG_DIR/plugins/rex-worktree-ops"

bash "$ROOT/install.sh" --help >"$W/help"; grep -q 'REX_CONFIG_DIR' "$W/help" || fail "--help"
out1="$(bash "$ROOT/install.sh" 2>/dev/null)"
[ "$(git -C "$P" describe --tags)" = v0.2.0 ] || fail "did not pick latest tag"
echo "$out1" | grep -qF "local dir = \"$P/lua/\"" || fail "snippet lacks absolute path"
echo "$out1" | grep -q 'Next: rex config reload' || fail "missing next step"

bash "$ROOT/install.sh" >/dev/null
[ "$(git -C "$P" describe --tags)" = v0.2.0 ] || fail "second run changed ref"
[ "$(shasum "$REX_CONFIG_DIR/init.lua")" = "$before" ] || fail "init.lua was modified"

REF=v0.1.0 bash "$ROOT/install.sh" >/dev/null
[ "$(git -C "$P" describe --tags)" = v0.1.0 ] || fail "REF pin ignored"

# init.lua that already loads the plugin: no snippet printed.
printf 'require("rex_worktree_ops").setup{}\n' > "$REX_CONFIG_DIR/init.lua"
out3="$(bash "$ROOT/install.sh" 2>/dev/null)"
case "$out3" in *"already loads"*) ;; *) false ;; esac || fail "no already-loaded notice"
echo "INSTALL_SH_OK"
