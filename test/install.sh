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
# (a) REF unset: a newer tag and commit upstream must move HEAD on re-run.
printf -- '-- user line\n' > "$REX_CONFIG_DIR/init.lua"
bash "$ROOT/install.sh" >/dev/null 2>&1
echo three > "$SRC/f"; g commit -qam three; g tag v0.3.0
bash "$ROOT/install.sh" >/dev/null 2>&1
[ "$(git -C "$P" rev-parse HEAD)" = "$(git -C "$SRC" rev-parse HEAD)" ] || fail "unset REF did not follow new tag"

# (b) branch REF: re-run must pick up a new commit, not stay on the stale local branch.
REF=main bash "$ROOT/install.sh" >/dev/null 2>&1
echo four > "$SRC/f"; g commit -qam four
REF=main bash "$ROOT/install.sh" >/dev/null 2>&1
[ "$(git -C "$P" rev-parse HEAD)" = "$(git -C "$SRC" rev-parse HEAD)" ] || fail "branch REF went stale"

# (c) tagless upstream falls back to the default branch and follows it.
SRC2="$W/src2"
git init -q -b main "$SRC2"
g2() { git -C "$SRC2" -c user.name=fixture -c user.email=fixture@example.invalid "$@"; }
echo a > "$SRC2/f"; g2 add f; g2 commit -qm a
export REPO_URL="$SRC2" REX_CONFIG_DIR="$W/cfg2"
P2="$REX_CONFIG_DIR/plugins/rex-worktree-ops"
bash "$ROOT/install.sh" >/dev/null 2>&1
echo b > "$SRC2/f"; g2 commit -qam b
bash "$ROOT/install.sh" >/dev/null 2>&1
[ "$(git -C "$P2" rev-parse HEAD)" = "$(git -C "$SRC2" rev-parse HEAD)" ] || fail "tagless fallback went stale"

# (d) piped into bash (curl | bash style).
bash < "$ROOT/install.sh" >/dev/null 2>&1 || fail "piped run failed"

# (e) a commented-out mention must not suppress the snippet.
printf -- '-- require("rex_worktree_ops").setup{}\n' > "$REX_CONFIG_DIR/init.lua"
out4="$(bash "$ROOT/install.sh" 2>/dev/null)"
case "$out4" in *"add this to"*) ;; *) fail "comment suppressed snippet" ;; esac
echo "INSTALL_SH_OK"
