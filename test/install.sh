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

# (f) a pre-release tag newer than the latest final release is not installed
# unless pinned.
export REPO_URL="$SRC" REX_CONFIG_DIR="$W/cfg"
printf -- '-- user line\n' > "$REX_CONFIG_DIR/init.lua"
final="$(git -C "$SRC" rev-parse HEAD)"; g tag v0.4.0
echo five > "$SRC/f"; g commit -qam five; g tag v0.5.0-rc1
bash "$ROOT/install.sh" >/dev/null 2>&1
[ "$(git -C "$P" rev-parse HEAD)" = "$final" ] || fail "unpinned install picked a pre-release"
REF=v0.5.0-rc1 bash "$ROOT/install.sh" >/dev/null 2>&1
[ "$(git -C "$P" describe --tags)" = v0.5.0-rc1 ] || fail "pinned pre-release ignored"

# (g) only pre-release tags upstream: the newest one is still installed.
SRC3="$W/src3"
git init -q -b main "$SRC3"
g3() { git -C "$SRC3" -c user.name=fixture -c user.email=fixture@example.invalid "$@"; }
echo a > "$SRC3/f"; g3 add f; g3 commit -qm a; g3 tag v0.1.0-rc1
echo b > "$SRC3/f"; g3 commit -qam b; g3 tag v0.1.0-rc2
REPO_URL="$SRC3" REX_CONFIG_DIR="$W/cfg3" bash "$ROOT/install.sh" >/dev/null 2>&1
[ "$(git -C "$W/cfg3/plugins/rex-worktree-ops" describe --tags)" = v0.1.0-rc2 ] || fail "pre-release-only fallback"

# (h) without REX_CONFIG_DIR the installer follows XDG_CONFIG_HOME and runs
# `rex config check` (a stub here; no Rex server is contacted).
mkdir -p "$W/bin" "$W/home"
printf '#!/bin/sh\necho "$*" >> "%s/rex.calls"\necho "stub report"\nexit "${STUB_REX_STATUS:-0}"\n' "$W" > "$W/bin/rex"
chmod +x "$W/bin/rex"
xdg() { env -u REX_CONFIG_DIR HOME="$W/home" XDG_CONFIG_HOME="$W/xdg" PATH="$W/bin:$PATH" "$@"; }
out5="$(xdg bash "$ROOT/install.sh" 2>/dev/null)"
[ -d "$W/xdg/rex/plugins/rex-worktree-ops/.git" ] || fail "XDG_CONFIG_HOME ignored"
[ ! -e "$W/home/.config" ] || fail "installed under HOME despite XDG_CONFIG_HOME"
echo "$out5" | grep -qF "add this to $W/xdg/rex/init.lua" || fail "snippet names the wrong init.lua"
echo "$out5" | grep -q '^    ok\.$' || fail "passing config check not reported"
grep -qx 'config check' "$W/rex.calls" || fail "rex config check was not run"

# (i) a failing config check fails the install and withholds the reload prompt.
status=0
out6="$(STUB_REX_STATUS=1 xdg bash "$ROOT/install.sh" 2>"$W/err6")" || status=$?
[ "$status" -ne 0 ] || fail "failing config check exited 0"
grep -q 'rex config check failed' "$W/err6" || fail "no config check failure message"
grep -qx 'stub report' "$W/err6" || fail "config check report hidden on failure"
case "$out6" in *"Next: rex config reload"*) fail "reload prompt after failed check" ;; esac

# (j) with XDG_CONFIG_HOME unset the default stays ~/.config/rex.
env -u REX_CONFIG_DIR -u XDG_CONFIG_HOME HOME="$W/home" PATH="$W/bin:$PATH" bash "$ROOT/install.sh" >/dev/null 2>&1
[ -d "$W/home/.config/rex/plugins/rex-worktree-ops/.git" ] || fail "HOME default lost"

# (k) an explicit REX_CONFIG_DIR needs no HOME.
env -u HOME -u XDG_CONFIG_HOME REX_CONFIG_DIR="$W/cfg4" bash "$ROOT/install.sh" >/dev/null 2>&1 || fail "HOME required"

# (l) a two-component release tag still counts as a final release.
echo six > "$SRC/f"; g commit -qam six; g tag v1.0
bash "$ROOT/install.sh" >/dev/null 2>&1
[ "$(git -C "$P" rev-parse HEAD)" = "$(git -C "$SRC" rev-parse v1.0)" ] || fail "two-component release tag skipped"

# (m) an early mention in a long init.lua is found: grep -q would close the
# pipe there and make the check fail under pipefail.
{ echo 'require("rex_worktree_ops").setup{}'; printf 'local filler%d = "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"\n' {1..5000}; } > "$REX_CONFIG_DIR/init.lua"
out7="$(bash "$ROOT/install.sh" 2>/dev/null)"
case "$out7" in *"already loads rex_worktree_ops"*) ;; *) fail "long init.lua: existing setup missed" ;; esac
echo "INSTALL_SH_OK"
