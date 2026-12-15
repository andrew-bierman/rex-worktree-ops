#!/usr/bin/env bash
# Smoke tests against the LIVE Rex server, in a throwaway session
# destroyed on exit. Everything lives under
# ~/.cache/rex-worktree-ops-test (never /tmp). No prompt (rex.ui) is exercised:
# every action is given its arguments. No browser is opened.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CACHE_ROOT="$HOME/.cache/rex-worktree-ops-test"
mkdir -p "$CACHE_ROOT" || exit 1
CACHE="$(mktemp -d "$CACHE_ROOT/run.XXXXXXXX")" || exit 1
export TMPDIR="$CACHE/tmp"
export REX_WORKTREE_OPS_DIR="$ROOT"
export REX_WORKTREE_OPS_SMOKE_DIR="$CACHE"
INIT="$ROOT/test/smoke_init.lua"
LABEL="${SMOKE_LABEL:-rex-worktree-ops-smoke-${CACHE##*.}}"
OUTSIDE="$CACHE/outside"
SID=""
PASS=0; FAIL=0

ok()   { PASS=$((PASS+1)); echo "ok   - $1"; }
bad()  { FAIL=$((FAIL+1)); echo "FAIL - $1"; [ -n "${2:-}" ] && echo "       $2"; }
check() { # check DESC CMD...
  local d="$1"; shift
  if "$@" >/dev/null 2>&1; then ok "$d"; else bad "$d"; fi
}
jget() { python3 -I -c 'import json,sys; d=json.load(sys.stdin); 
for k in sys.argv[1].split("."): d=d[int(k)] if isinstance(d,list) else d[k]
print(d)' "$1"; }

cleanup() {
  if [[ -n "$SID" ]]; then
    rex forward close --all --session "$SID" >/dev/null 2>&1
    rex session kill "$SID" >/dev/null 2>&1
  fi
  rm -rf -- "$CACHE"
}
trap cleanup EXIT

mkdir -p "$TMPDIR" "$OUTSIDE" || exit 1
if OUTSIDE_REPO="$(git -C "$OUTSIDE" rev-parse --show-toplevel 2>/dev/null)"; then
  bad "configured: initial pane must start outside Git" "$OUTSIDE_REPO"
  exit 1
fi

# Throwaway repo with an origin (bare) so upstream logic is real.
G="git -c user.email=t@example.invalid -c user.name=test"
git init -q --bare -b main "$CACHE/origin.git"
git clone -q "$CACHE/origin.git" "$CACHE/repo" 2>/dev/null
( cd "$CACHE/repo" && git checkout -q -b main && echo hi > a.txt && git add a.txt \
  && $G commit -q -m init && git push -q -u origin main && git remote set-head origin main ) >/dev/null 2>&1
# A fake GitHub PR ref on origin.
( cd "$CACHE/repo" && git push -q origin HEAD:refs/pull/7/head ) >/dev/null 2>&1

check "rex config check passes" bash -c "cd '$ROOT' && rex config check '$INIT' | grep -qx 'actions: 5' && ! rex config check '$INIT' | grep -q '^error'"

# dofile install must work with no REX_WORKTREE_OPS_DIR and a cwd that is not the repo.
mkdir -p "$CACHE/dofile"
printf 'dofile("%s/init.lua").setup{ data_dir = "%s/data" }\n' "$ROOT" "$CACHE" > "$CACHE/dofile/init.lua"
check "dofile install finds itself (no REX_WORKTREE_OPS_DIR)" bash -c "cd '$CACHE/dofile' && env -u REX_WORKTREE_OPS_DIR rex config check '$CACHE/dofile/init.lua' | grep -qx 'actions: 5'"

if ! rex new "$LABEL" --cwd "$OUTSIDE" --shell none --json -- sleep 3000 \
    >"$CACHE/session.json" 2>"$CACHE/session.stderr"; then
  bad "cannot create smoke session" "$(cat "$CACHE/session.stderr" "$CACHE/session.json")"
  exit 1
fi
if ! SESSION_ID="$(jget session_id <"$CACHE/session.json")" || [[ "$SESSION_ID" != session:?* ]]; then
  bad "smoke session response has no session ID" "$(cat "$CACHE/session.json")"
  exit 1
fi
SID="$SESSION_ID"
if ! INITIAL_BLOCK="$(jget initial_windows.0.block_ids.0 <"$CACHE/session.json")" || [[ "$INITIAL_BLOCK" != block:?* ]]; then
  bad "smoke session response has no initial pane" "$(cat "$CACHE/session.json")"
  exit 1
fi
run() { local act="$1"; shift; rex do "$INIT" -s "$SID" --action "$act" "$@" 2>&1; }

# 1. new worktree: branch feat/one
OUT="$(run worktree_new repo="$CACHE/repo" branch=feat/one focus=false)"
echo "$OUT"
[ "$(echo "$OUT" | jget slug)" = "feat-one" ] && ok "new: slug feat-one" || bad "new: slug" "$OUT"
if [[ -r /proc/sys/net/ipv4/ip_local_port_range ]]; then
  echo "$OUT" | grep -q "ephemeral range" && ok "new: warns that 43200 overlaps the ephemeral range" || bad "new: ephemeral warning"
else
  ok "new: ephemeral check skipped (no /proc/sys/net/ipv4/ip_local_port_range on this OS)"
fi
[ "$(echo "$OUT" | jget port_base)" = "43200" ] && ok "new: first port block 43200" || bad "new: port block"
[ "$(echo "$OUT" | jget db_name)" = "wt_feat_one" ] && ok "new: db name" || bad "new: db name"
check "new: worktree dir exists" test -e "$CACHE/worktrees/feat-one/.git"
check "new: registry written" test -s "$CACHE/data/registry.json"
BLOCKS="$(rex block ls -s "$SID" 2>&1)"
for r in agent dev tests; do
  echo "$BLOCKS" | grep -q "wt.feat-one.$r" && ok "new: pane label wt.feat-one.$r" || bad "new: pane label $r" "$BLOCKS"
done

# 2. env injected into panes (tests pane is an interactive shell)
sleep 1.5
rex block send -s "$SID" -b wt.feat-one.tests 'printf "%s\n" "$PORT_BASE" "$DB_NAME" "$DATABASE_URL" "$REDIS_DB" "$WORKTREE_PATH"
' >/dev/null 2>&1
sleep 1
CAP="$(rex capture -s "$SID" -b wt.feat-one.tests --unwrap --trim 2>&1)"
echo "$CAP" | grep -q '^43200$' && ok "env: PORT_BASE in pane" || bad "env: PORT_BASE" "$CAP"
echo "$CAP" | grep -q '^wt_feat_one$' && ok "env: DB_NAME in pane" || bad "env: DB_NAME"
echo "$CAP" | grep -q 'postgres://localhost/wt_feat_one' && ok "env: templated DATABASE_URL" || bad "env: DATABASE_URL"
echo "$CAP" | grep -q "$CACHE/worktrees/feat-one" && ok "env: cwd/WORKTREE_PATH honoured" || bad "env: WORKTREE_PATH"

# 3. second worktree gets the next block
OUT2="$(run worktree_new repo="$CACHE/repo" branch=feat/two focus=false)"
[ "$(echo "$OUT2" | jget port_base)" = "43210" ] && ok "new: second block 43210" || bad "new: second block" "$OUT2"

# 4. ports view: live ports from the dev pane must be inside the block
sleep 1
P="$(run worktree_ports slug=feat-one interactive=false)"
echo "$P"
[ "$(echo "$P" | jget worktrees.0.live.dev.ports.0)" = "43200" ] && ok "ports: dev pane listening on 43200" || bad "ports: live dev port"

# 4b. ports outside the block are flagged
rex block send -s "$SID" -b wt.feat-one.tests 'python3 -m http.server 45555 --bind 127.0.0.1 >/dev/null 2>&1 &
' >/dev/null 2>&1
sleep 1.5
P="$(run worktree_ports slug=feat-one interactive=false)"
[ "$(echo "$P" | jget worktrees.0.outside_block.0 2>/dev/null)" = "45555" ] && ok "ports: flags 45555 as outside the block" || bad "ports: outside_block" "$P"
rex block send -s "$SID" -b wt.feat-one.tests 'kill %1
' >/dev/null 2>&1

# 4c. allocator skips a block with a listener (ss): occupy 43220, the next free block
python3 -m http.server 43220 --bind 127.0.0.1 >/dev/null 2>&1 &
LPID=$!
sleep 1
S="$(run worktree_new repo="$CACHE/repo" branch=feat/skip focus=false)"
[ "$(echo "$S" | jget port_base 2>/dev/null)" = "43230" ] && ok "new: allocator skipped listening block 43220" || bad "new: ss skip" "$S"
kill "$LPID" 2>/dev/null
run worktree_teardown slug=feat-skip yes=true >/dev/null

# 4d. repo derived from the pane's working directory (no repo= arg)
# The test shell has no shell integration, so the pane's pwd is empty until it
# reports one with OSC 7 (the file:// form real shells emit; also tests the decoding).
rex block send -s "$SID" -b wt.feat-two.tests 'printf "\033]7;file://localhost%s\007" "$PWD"
' >/dev/null 2>&1
sleep 1
W="$(rex do "$INIT" -s "$SID" -b wt.feat-two.tests --action worktree_new branch=feat/fromcwd focus=false 2>&1)"
[ "$(echo "$W" | jget slug 2>/dev/null)" = "feat-fromcwd" ] && ok "new: repo derived from pane cwd" || bad "new: pwd-derived repo" "$W"
run worktree_teardown slug=feat-fromcwd yes=true >/dev/null

# 5. preview
V="$(run worktree_preview slug=feat-one open=false)"
echo "$V"
URL="$(echo "$V" | jget url 2>/dev/null)"
[ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$URL")" = "200" ] && ok "preview: forwarded URL answers 200" || bad "preview: curl $URL"
V2="$(run worktree_preview slug=feat-one open=false)"
[ "$(echo "$V2" | jget url 2>/dev/null)" = "$URL" ] && ok "preview: second call reuses the forward" || bad "preview: reuse" "$V2"

# 6. teardown refusals
echo dirty > "$CACHE/worktrees/feat-one/dirty.txt"
T="$(run worktree_teardown slug=feat-one yes=true)"; RC=$?
echo "$T" | grep -qi "refusing" && ok "teardown: refuses dirty worktree" || bad "teardown: dirty" "$T"
check "teardown: refused worktree still there" test -e "$CACHE/worktrees/feat-one/dirty.txt"
rm -f "$CACHE/worktrees/feat-one/dirty.txt"

( cd "$CACHE/worktrees/feat-two" && echo x > b.txt && git add b.txt && $G commit -q -m work ) >/dev/null 2>&1
T="$(run worktree_teardown slug=feat-two yes=true)"
echo "$T" | grep -qi "unpushed" && ok "teardown: refuses unpushed commits (no upstream)" || bad "teardown: unpushed" "$T"

# 6b. gitignored files are listed and block removal unless discard_ignored=true
EXCL="$(git -C "$CACHE/worktrees/feat-one" rev-parse --path-format=absolute --git-path info/exclude)"
echo ".env" >> "$EXCL"
echo SECRET > "$CACHE/worktrees/feat-one/.env"
T="$(run worktree_teardown slug=feat-one yes=true)"
echo "$T" | grep -qi "gitignored" && ok "teardown: refuses with gitignored .env" || bad "teardown: ignored" "$T"
check "teardown: .env survived the refusal" test -e "$CACHE/worktrees/feat-one/.env"
rm -f "$CACHE/worktrees/feat-one/.env"

# 6c. unpushed work is caught when the base cannot be found (default branch "trunk")
git init -q -b trunk "$CACHE/trunk" && ( cd "$CACHE/trunk" && echo hi > a && git add a && $G commit -q -m init ) >/dev/null 2>&1
TN="$(run worktree_new repo="$CACHE/trunk" branch=feat/t focus=false)"
echo "$TN" | grep -qi "no base ref" && ok "new: no base ref fails instead of using HEAD" || bad "new: no base" "$TN"
TN="$(run worktree_new repo="$CACHE/trunk" branch=feat/t base=trunk focus=false)"
( cd "$CACHE/worktrees/feat-t" && echo x > b && git add b && $G commit -q -m work ) >/dev/null 2>&1
T="$(run worktree_teardown slug=feat-t yes=true)"
echo "$T" | grep -qi "unpushed" && ok "teardown: unpushed commit caught against entry.base" || bad "teardown: trunk unpushed" "$T"
( cd "$CACHE/worktrees/feat-t" && git reset -q --hard HEAD~1 ) >/dev/null 2>&1
run worktree_teardown slug=feat-t yes=true >/dev/null

# 6d. worktree directory deleted by hand
run worktree_new repo="$CACHE/repo" branch=feat/gone focus=false >/dev/null
rm -rf "$CACHE/worktrees/feat-gone"
T="$(run worktree_teardown slug=feat-gone yes=true)"
[ "$(echo "$T" | jget slug 2>/dev/null)" = "feat-gone" ] && ok "teardown: directory deleted by hand" || bad "teardown: hand-deleted dir" "$T"
git -C "$CACHE/repo" worktree prune

# 7. teardown succeeds: feat-one (clean, nothing unique) with a live forward
T="$(run worktree_teardown slug=feat-one yes=true)"
echo "$T"
[ "$(echo "$T" | jget freed.port_base 2>/dev/null)" = "43200" ] && ok "teardown: freed 43200" || bad "teardown: freed" "$T"
check "teardown: worktree dir removed" test ! -e "$CACHE/worktrees/feat-one"
rex block ls -s "$SID" 2>&1 | grep -q "wt.feat-one" && bad "teardown: panes still present" || ok "teardown: panes closed"
rex forward ls --json -s "$SID" 2>&1 | grep -q 43200 && bad "teardown: forward still open" || ok "teardown: forward closed"
grep -q feat-one "$CACHE/data/registry.json" && bad "teardown: registry entry remains" || ok "teardown: registry entry removed"

# 8. pushed work may be torn down; freed block is reused
( cd "$CACHE/worktrees/feat-two" && git push -q -u origin feat/two ) >/dev/null 2>&1
T="$(run worktree_teardown slug=feat-two yes=true)"
[ "$(echo "$T" | jget freed.port_base 2>/dev/null)" = "43210" ] && ok "teardown: pushed branch accepted" || bad "teardown: pushed" "$T"

# 9. PR checkout (fake pull/7/head ref) reuses the lowest free block
N="$(run worktree_new repo="$CACHE/repo" pr=7 focus=false)"
echo "$N"
[ "$(echo "$N" | jget branch)" = "pr-7" ] && [ "$(echo "$N" | jget port_base)" = "43200" ] && ok "new: PR 7 -> pr-7, block 43200 reused" || bad "new: PR" "$N"
run worktree_teardown slug=pr-7 yes=true >/dev/null

# 10. PR head NOT on main: teardown accepts an untouched PR checkout, and a
# kept pr-8 follows a force-pushed PR on the next worktree_new.
( cd "$CACHE/repo" && git checkout -q -b prsrc && echo p1 > p.txt && git add p.txt && $G commit -q -m p1 \
  && git push -q origin HEAD:refs/pull/8/head && git checkout -q main ) >/dev/null 2>&1
N="$(run worktree_new repo="$CACHE/repo" pr=8 focus=false)"
[ "$(echo "$N" | jget branch)" = "pr-8" ] && ok "new: PR 8 (head not on main)" || bad "new: PR 8" "$N"
T="$(run worktree_teardown slug=pr-8 yes=true)"
[ "$(echo "$T" | jget freed.port_base 2>/dev/null)" = "43200" ] && ok "teardown: untouched PR checkout accepted" || bad "teardown: PR 8" "$T"
( cd "$CACHE/repo" && git checkout -q prsrc && $G commit -q --amend -m p1-rebased \
  && git push -q -f origin HEAD:refs/pull/8/head && git checkout -q main ) >/dev/null 2>&1
N="$(run worktree_new repo="$CACHE/repo" pr=8 focus=false)"
[ "$(echo "$N" | jget branch)" = "pr-8" ] && ok "new: force-pushed PR refreshes kept pr-8" || bad "new: PR 8 refresh" "$N"
# pr-8 is checked out now: a second new for it must fail clearly, not leak a block.
N2="$(run worktree_new repo="$CACHE/repo" pr=8 focus=false)"
echo "$N2" | grep -q "checked out in another worktree" && ok "new: PR already checked out -> clear error" || bad "new: PR checked-out error" "$N2"
run worktree_teardown slug=pr-8 yes=true >/dev/null

# Match a complete worktree record, including its branch and commit.
worktree_record() {
  awk -v path="$1" 'BEGIN { RS = "" } index($0, "worktree " path "\n") == 1 { print }'
}

configured_case() {
  local dir="$CACHE/configured" repo="$CACHE/configured/repo" independent="$CACHE/configured/independent"
  local init="$ROOT/test/smoke_configured_init.lua" registry="$CACHE/configured/data/registry.json"
  local base_ref=smoke/configured-base branch=feat/configured
  local -a fixture_git=(git -C "$repo" -c user.email=t@example.invalid -c user.name=test)
  local setup main_commit= base_commit= checkout_commit= before independent_ref independent_commit
  if ! setup="$({
    mkdir -p "$dir" &&
    git init -q -b main "$repo" &&
    "${fixture_git[@]}" commit -q --allow-empty -m main &&
    "${fixture_git[@]}" switch -q -c "$base_ref" main &&
    "${fixture_git[@]}" commit -q --allow-empty -m configured-base &&
    "${fixture_git[@]}" switch -q -c smoke/checkout main &&
    "${fixture_git[@]}" commit -q --allow-empty -m checkout &&
    "${fixture_git[@]}" worktree add -q -b smoke/independent "$independent" main &&
    printf 'independent worktree sentinel\n' >"$independent/sentinel" &&
    cp "$independent/sentinel" "$dir/sentinel.before"
  } 2>&1)"; then
    bad "configured: fixture setup" "$setup"
    return 1
  fi
  if ! main_commit="$(git -C "$repo" rev-parse refs/heads/main)" ||
     ! base_commit="$(git -C "$repo" rev-parse "refs/heads/$base_ref")" ||
     ! checkout_commit="$(git -C "$repo" rev-parse HEAD)" ||
     [[ "$main_commit" == "$base_commit" || "$main_commit" == "$checkout_commit" || "$base_commit" == "$checkout_commit" ]]; then
    bad "configured: fixture must have three distinct commits" "main=$main_commit base=$base_commit HEAD=$checkout_commit"
    return 1
  fi
  if ! before="$(git -C "$repo" worktree list --porcelain | worktree_record "$independent")" ||
     [[ -z "$before" ]] ||
     ! independent_ref="$(git -C "$independent" symbolic-ref HEAD)" ||
     ! independent_commit="$(git -C "$independent" rev-parse HEAD)"; then
    bad "configured: independent worktree setup" "$before"
    return 1
  fi

  local created slug path port tests_block
  if ! created="$(rex do "$init" -s "$SID" -b "$INITIAL_BLOCK" --timeout 10s --json \
      --action worktree_new branch="$branch" focus=false)"; then
    bad "configured: headless creation failed" "$created"
    return 1
  fi
  if ! slug="$(jget slug <<<"$created")" ||
     ! path="$(jget path <<<"$created")" ||
     ! port="$(jget port_base <<<"$created")" ||
     ! tests_block="$(jget blocks.tests <<<"$created")" ||
     [[ "$slug" != feat-configured || "$path" != "$dir/worktrees/$slug" || "$tests_block" != block:?* ]] ||
     [[ ! "$port" =~ ^[1-9][0-9]{0,4}$ ]] || (( port > 65535 )) ||
     [[ "$(jget branch <<<"$created")" != "$branch" ]]; then
    bad "configured: invalid creation result" "$created"
    return 1
  fi

  local repo_common= path_common= listing= actual_branch= branch_commit= head_commit=
  if repo_common="$(git -C "$repo" rev-parse --path-format=absolute --git-common-dir)" &&
     path_common="$(git -C "$path" rev-parse --path-format=absolute --git-common-dir)" &&
     listing="$(git -C "$repo" worktree list --porcelain)" &&
     [[ "$path_common" == "$repo_common" && -n "$(worktree_record "$path" <<<"$listing")" ]]; then
    ok "configured: new worktree belongs to the configured repository"
  else
    bad "configured: repository identity or registration mismatch" "repo=$repo_common worktree=$path_common
$listing"
  fi
  if actual_branch="$(git -C "$path" symbolic-ref --short HEAD)" &&
     branch_commit="$(git -C "$repo" rev-parse "refs/heads/$branch")" &&
     head_commit="$(git -C "$path" rev-parse HEAD)" &&
     [[ "$actual_branch" == "$branch" && "$branch_commit" == "$base_commit" && "$head_commit" == "$base_commit" ]]; then
    ok "configured: new branch and worktree start at configured base"
  else
    bad "configured: base or branch mismatch" "expected $branch at $base_commit, got $actual_branch branch=$branch_commit HEAD=$head_commit"
  fi
  if [[ "$(jget "entries.$slug.port_base" <"$registry")" == "$port" ]]; then
    ok "configured: registry holds the returned port allocation"
  else
    bad "configured: registry did not record port $port for $slug" "$(cat "$registry")"
  fi

  local capture attempt capture_matches=false
  for attempt in {1..10}; do
    if capture="$(rex capture -s "$SID" -b "$tests_block" --timeout 1s --trim --unwrap 2>&1)" &&
       grep -Fxq -- "WORKTREE_PATH=$path" <<<"$capture" &&
       grep -Fxq -- "WORKTREE_BRANCH=$branch" <<<"$capture" &&
       grep -Fxq -- "PORT_BASE=$port" <<<"$capture"; then
      capture_matches=true
      break
    fi
    sleep 0.2
  done
  if "$capture_matches"; then
    ok "configured: tests pane reports worktree path, branch, and port"
  else
    bad "configured: tests pane environment mismatch" "expected lines
WORKTREE_PATH=$path
WORKTREE_BRANCH=$branch
PORT_BASE=$port
$capture"
  fi

  local torn_down
  if ! torn_down="$(rex do "$init" -s "$SID" -b "$INITIAL_BLOCK" --timeout 10s --json \
      --action worktree_teardown slug="$slug" yes=true)" ||
     [[ "$(jget slug <<<"$torn_down")" != "$slug" || "$(jget freed.port_base <<<"$torn_down")" != "$port" ]]; then
    bad "configured: teardown did not report port $port freed for $slug" "$torn_down"
    return 1
  fi
  ok "configured: teardown reports the freed port allocation"

  if ! listing="$(git -C "$repo" worktree list --porcelain)"; then
    bad "configured: cannot read worktree registrations after teardown"
    return 1
  fi
  if [[ ! -e "$path" && ! -L "$path" && -z "$(worktree_record "$path" <<<"$listing")" ]]; then
    ok "configured: teardown removed the directory and Git registration"
  else
    bad "configured: torn-down path still exists on disk or in Git" "$path
$listing"
  fi
  if python3 -I -c 'import json, sys
entries = json.load(sys.stdin)["entries"]
sys.exit(not isinstance(entries, dict) or sys.argv[1] in entries)' "$slug" <"$registry"; then
    ok "configured: teardown removed the registry entry"
  else
    bad "configured: expected a valid registry without $slug" "$(cat "$registry")"
  fi
  if branch_commit="$(git -C "$repo" rev-parse "refs/heads/$branch")" && [[ "$branch_commit" == "$base_commit" ]]; then
    ok "configured: kept branch still points to configured base"
  else
    bad "configured: kept branch changed" "expected $base_commit, got $branch_commit"
  fi

  local after after_ref= after_commit=
  after="$(worktree_record "$independent" <<<"$listing")"
  if after_ref="$(git -C "$independent" symbolic-ref HEAD)" &&
     after_commit="$(git -C "$independent" rev-parse HEAD)" &&
     [[ "$after" == "$before" && "$after_ref" == "$independent_ref" && "$after_commit" == "$independent_commit" ]] &&
     cmp -s "$independent/sentinel" "$dir/sentinel.before"; then
    ok "configured: independent worktree registration, ref, commit, and sentinel survived"
  else
    bad "configured: independent worktree changed" "before: $independent_ref at $independent_commit
$before
after: $after_ref at $after_commit
$after
$(diff -u "$dir/sentinel.before" "$independent/sentinel" 2>&1)"
  fi
}

configured_case

echo
echo "passed: $PASS  failed: $FAIL"
[ "$FAIL" -eq 0 ]
