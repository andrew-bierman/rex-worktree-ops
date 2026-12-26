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
# GNU coreutils on Linux, shasum on macOS.
if command -v sha256sum >/dev/null; then digest() { sha256sum "$1"; }; else digest() { shasum -a 256 "$1"; }; fi
before="$(digest "$REX_CONFIG_DIR/init.lua")"
P="$REX_CONFIG_DIR/plugins/rex-worktree-ops"

bash "$ROOT/install.sh" --help >"$W/help"; grep -q 'REX_CONFIG_DIR' "$W/help" || fail "--help"
out1="$(bash "$ROOT/install.sh" 2>/dev/null)"
[ "$(git -C "$P" describe --tags)" = v0.2.0 ] || fail "did not pick latest tag"
echo "$out1" | grep -qF "local dir = \"$P/lua/\"" || fail "snippet lacks absolute path"
echo "$out1" | grep -q 'Next: rex config reload' || fail "missing next step"

bash "$ROOT/install.sh" >/dev/null
[ "$(git -C "$P" describe --tags)" = v0.2.0 ] || fail "second run changed ref"
[ "$(digest "$REX_CONFIG_DIR/init.lua")" = "$before" ] || fail "init.lua was modified"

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
# expect_fail NAME PATTERN CMD...: the command must fail and say why on stderr.
expect_fail() {
  local name="$1" pattern="$2" status=0
  shift 2
  "$@" >"$W/out" 2>"$W/err" || status=$?
  [ "$status" -ne 0 ] || fail "$name: exited 0"
  grep -e "$pattern" "$W/err" >/dev/null || fail "$name: stderr lacks '$pattern': $(cat "$W/err")"
}
head_of() { git -C "$1" rev-parse HEAD; }

# (n) arguments are rejected, not silently ignored into a latest-release install.
before_head="$(head_of "$P")"
expect_fail "positional argument" 'takes no arguments' bash "$ROOT/install.sh" v0.1.0
expect_fail "unknown flag" 'takes no arguments' bash "$ROOT/install.sh" --dry-run
[ "$(head_of "$P")" = "$before_head" ] || fail "rejected arguments still changed the checkout"
bash "$ROOT/install.sh" v0.1.0 --help >"$W/help2" 2>/dev/null || fail "--help after another argument"
grep 'REX_CONFIG_DIR' "$W/help2" >/dev/null || fail "--help after another argument printed no usage"

# (o) REF must name a commit: a file name or an option is not a ref.
expect_fail "REF naming a file" 'is not a tag, branch or commit' env REF=f bash "$ROOT/install.sh"
expect_fail "REF that is an option" 'not an option' env REF=--detach bash "$ROOT/install.sh"
expect_fail "unknown REF" 'is not a tag, branch or commit' env REF=v9.9.9 bash "$ROOT/install.sh"
[ "$(head_of "$P")" = "$before_head" ] || fail "a bad REF moved the checkout"

# (p) local edits are neither dropped nor reported as an update.
echo "local edit" > "$P/f"
expect_fail "local edit" 'has local changes' bash "$ROOT/install.sh"
[ "$(cat "$P/f")" = "local edit" ] || fail "local edit was discarded"
git -C "$P" checkout -q -- f

# (q) a release tag moved upstream does not wedge later installs.
echo seven > "$SRC/f"; g commit -qam seven; g tag -f v1.0 >/dev/null
bash "$ROOT/install.sh" >/dev/null 2>"$W/err" || fail "moved tag broke the update: $(cat "$W/err")"
[ "$(head_of "$P")" = "$(git -C "$SRC" rev-parse 'v1.0^{commit}')" ] || fail "moved tag was not followed"

# (r) an upstream branch named like the newest tag does not replace the release.
g checkout -q -b v1.0 2>/dev/null; echo branchwork > "$SRC/f"; g commit -qam branchwork; g checkout -q main
bash "$ROOT/install.sh" >/dev/null 2>&1
[ "$(head_of "$P")" = "$(git -C "$SRC" rev-parse 'refs/tags/v1.0^{commit}')" ] || fail "a branch shadowed the release tag"
REF=v1.0 bash "$ROOT/install.sh" >/dev/null 2>&1
[ "$(head_of "$P")" = "$(git -C "$SRC" rev-parse 'refs/tags/v1.0^{commit}')" ] || fail "REF preferred a branch over the tag"

# (s) a branch deleted upstream stops resolving.
g branch gone
REF=gone bash "$ROOT/install.sh" >/dev/null 2>&1 || fail "branch REF"
g branch -q -D gone
expect_fail "deleted upstream branch" 'is not a tag, branch or commit' env REF=gone bash "$ROOT/install.sh"

# (t) a failed first install leaves no checkout for init.lua to load.
expect_fail "failed first install" 'is not a tag, branch or commit' env REF=v9.9.9 REX_CONFIG_DIR="$W/cfg5" bash "$ROOT/install.sh"
[ ! -e "$W/cfg5/plugins/rex-worktree-ops" ] || fail "failed first install left a checkout behind"
REX_CONFIG_DIR="$W/cfg5" bash "$ROOT/install.sh" >/dev/null 2>&1 || fail "install after a failed first install"

# (u) a destination that is not this plugin's checkout is refused untouched;
# an empty directory is a fresh install.
mkdir -p "$W/cfg6/plugins/rex-worktree-ops"
echo mine > "$W/cfg6/plugins/rex-worktree-ops/notes"
expect_fail "foreign destination" 'is not a rex-worktree-ops checkout' env REX_CONFIG_DIR="$W/cfg6" bash "$ROOT/install.sh"
[ "$(cat "$W/cfg6/plugins/rex-worktree-ops/notes")" = mine ] || fail "foreign destination was modified"
mkdir -p "$W/cfg7/plugins/rex-worktree-ops"
REX_CONFIG_DIR="$W/cfg7" bash "$ROOT/install.sh" >/dev/null 2>&1 || fail "empty destination directory refused"
expect_fail "different REPO_URL" 'was installed from' env REPO_URL="$SRC2" bash "$ROOT/install.sh"

# (v) a relative REX_CONFIG_DIR still prints an absolute package.path, and a
# path Lua cannot hold in package.path is refused before cloning.
out8="$(cd "$W" && REX_CONFIG_DIR=relcfg bash "$ROOT/install.sh" 2>/dev/null)"
case "$out8" in *"local dir = \"$W/relcfg/plugins/rex-worktree-ops/lua/\""*) ;; *) fail "relative REX_CONFIG_DIR printed a relative snippet" ;; esac
expect_fail "config dir with a semicolon" 'package.path cannot hold' env REX_CONFIG_DIR="$W/semi;colon" bash "$ROOT/install.sh"
[ ! -e "$W/semi;colon" ] || fail "unusable config dir was created"

# (w) a tag that is not a version is not installed as a release.
SRC4="$W/src4"
git init -q -b main "$SRC4"
g4() { git -C "$SRC4" -c user.name=fixture -c user.email=fixture@example.invalid "$@"; }
echo old > "$SRC4/f"; g4 add f; g4 commit -qm old; g4 tag vendor-import
echo new > "$SRC4/f"; g4 commit -qam new
REPO_URL="$SRC4" REX_CONFIG_DIR="$W/cfg8" bash "$ROOT/install.sh" >/dev/null 2>&1
[ "$(head_of "$W/cfg8/plugins/rex-worktree-ops")" = "$(head_of "$SRC4")" ] || fail "non-version tag installed as a release"

# (x) the default config dir spelled with a trailing slash still gets checked,
# a relative XDG_CONFIG_HOME is ignored, and no HOME at all is an error.
rm -f "$W/rex.calls"
HOME="$W/home" XDG_CONFIG_HOME="$W/xdg" REX_CONFIG_DIR="$W/xdg/rex/" PATH="$W/bin:$PATH" bash "$ROOT/install.sh" >/dev/null 2>&1
grep -x 'config check' "$W/rex.calls" >/dev/null || fail "trailing slash skipped rex config check"
(cd "$W" && env -u REX_CONFIG_DIR HOME="$W/home" XDG_CONFIG_HOME=relxdg PATH="$W/bin:$PATH" bash "$ROOT/install.sh" >/dev/null 2>&1)
[ ! -e "$W/relxdg" ] || fail "relative XDG_CONFIG_HOME was used"
expect_fail "no HOME and no config dir" 'cannot find the Rex config directory' env -u HOME -u XDG_CONFIG_HOME -u REX_CONFIG_DIR bash "$ROOT/install.sh"
# (y) a release tag deleted (yanked) upstream stops being the default on re-run.
export REPO_URL="$SRC" REX_CONFIG_DIR="$W/cfg9"
echo yank > "$SRC/f"; g commit -qam yank; g tag v9.0.0
bash "$ROOT/install.sh" >/dev/null 2>&1
[ "$(head_of "$W/cfg9/plugins/rex-worktree-ops")" = "$(git -C "$SRC" rev-parse 'refs/tags/v9.0.0^{commit}')" ] || fail "newest tag not installed"
g tag -d v9.0.0 >/dev/null
bash "$ROOT/install.sh" >/dev/null 2>"$W/err" || fail "re-run after a yanked tag: $(cat "$W/err")"
[ "$(head_of "$W/cfg9/plugins/rex-worktree-ops")" = "$(git -C "$SRC" rev-parse 'refs/tags/v1.0^{commit}')" ] || fail "yanked release is still installed"

# (z) an install killed between the clone and the checkout is finished by a re-run.
mkdir -p "$W/cfg10/plugins"
git clone -q --no-checkout "$SRC" "$W/cfg10/plugins/rex-worktree-ops"
REX_CONFIG_DIR="$W/cfg10" bash "$ROOT/install.sh" >/dev/null 2>"$W/err" || fail "unfinished install not resumed: $(cat "$W/err")"
[ -f "$W/cfg10/plugins/rex-worktree-ops/f" ] || fail "resumed install has no files"
[ -z "$(git -C "$W/cfg10/plugins/rex-worktree-ops" status --porcelain)" ] || fail "resumed install is dirty"

# (aa) without REPO_URL, a checkout of some other repository is not "updated".
before_head="$(head_of "$W/cfg9/plugins/rex-worktree-ops")"
expect_fail "other origin, default REPO_URL" 'was installed from' env -u REPO_URL bash "$ROOT/install.sh"
[ "$(head_of "$W/cfg9/plugins/rex-worktree-ops")" = "$before_head" ] || fail "other origin was still updated"

# (ab) a first install killed between clone and checkout is finished by a re-run,
# not reported as local changes; deleting every file by hand keeps the index.
P11="$W/cfg11/plugins/rex-worktree-ops"
mkdir -p "$W/cfg11/plugins"
git clone -q --no-checkout "$SRC" "$P11"
REX_CONFIG_DIR="$W/cfg11" bash "$ROOT/install.sh" >/dev/null 2>"$W/err" || fail "interrupted install wedged: $(cat "$W/err")"
[ "$(head_of "$P11")" = "$(git -C "$SRC" rev-parse 'refs/tags/v1.0^{commit}')" ] && [ -f "$P11/f" ] \
  || fail "interrupted install was not completed"
rm -f -- "$P11/f"
expect_fail "deleted files" 'has local changes' env REX_CONFIG_DIR="$W/cfg11" bash "$ROOT/install.sh"
echo "INSTALL_SH_OK"
