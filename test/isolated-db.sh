#!/usr/bin/env bash
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
if [[ ${1:-} != --fixture ]]; then
  exec python3 -I "$ROOT/test/isolated-rex.py" bash "$ROOT/test/isolated-db.sh" --fixture
fi
if [[ ${REX_TEST_SOCKET:-} != "$HOME/rex.sock" || ! -S "$HOME/rex.sock" ||
      $(command -v rex) != "$HOME/bin/rex" ]]; then
  echo "Refusing to run without the disposable Rex fixture" >&2
  exit 2
fi

export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ALLOW_PROTOCOL=file
base=$(cd "$HOME" && pwd -P)
export WORKTREE_FIXTURE="$base" WORKTREE_PLUGIN_ROOT="$ROOT"
repo="$base/repo"
default_repo="$base/default-repo"
unmanaged="$base/unmanaged"
entry="$base/managed/fixture"
registry="$base/registry/registry.json"
databases="$base/databases"

# Deterministic empty inventory. No fixture listens on a TCP port.
printf '#!/bin/sh\n[ "$*" = "-H -ltn" ]\n' > "$HOME/bin/ss"
chmod 700 "$HOME/bin/ss"
mkdir "$databases"
for fixture_repo in "$repo" "$default_repo"; do
  git init -q -b main "$fixture_repo"
  printf 'fixture\n' > "$fixture_repo/fixture.txt"
  printf '*.ignored\n' > "$fixture_repo/.gitignore"
  git -C "$fixture_repo" add fixture.txt .gitignore
  git -C "$fixture_repo" -c user.name=fixture -c user.email=fixture@example.invalid commit -qm fixture
done
git -C "$repo" worktree add -q -b unmanaged "$unmanaged" main
printf 'pre-existing database\n' > "$databases/wt_preexisting"
printf 'manually owned database\n' > "$databases/wt_default"

origin=
neighbor=
cleanup() {
  if [[ -n "$origin" ]]; then rex session kill "$origin" >/dev/null; fi
  if [[ -n "$neighbor" ]]; then rex session kill "$neighbor" >/dev/null; fi
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

new_session() {
  rex session new "$1" -c "$base" --shell=none --json -- sleep 180
}
first=$(new_session worktree-fixture)
origin=$(jq -er '.session_id' <<< "$first")
origin_block=$(jq -er '.initial_windows[0].block_ids[0]' <<< "$first")
second=$(new_session scope-sentinel)
neighbor=$(jq -er '.session_id' <<< "$second")
neighbor_block=$(jq -er '.initial_windows[0].block_ids[0]' <<< "$second")

run_action() {
  local answer=$1 action=$2
  shift 2
  WORKTREE_FIXTURE_ANSWER=$answer rex "do" -s "$origin" -b "$origin_block" \
    "$ROOT/test/isolated_db_init.lua" --action "$action" "$@"
}
has_block() {
  rex block ls -s "$1" --json | jq -e --arg id "$2" '.blocks | any(.block_id == $id)' >/dev/null
}
refuses_teardown() {
  local answer=$1 expected=$2 message
  shift 2
  if message=$(run_action "$answer" worktree_teardown slug=fixture "$@" 2>&1); then
    printf 'Expected teardown refusal, received: %s\n' "$message" >&2
    return 1
  fi
  if ! grep -Fq "$expected" <<< "$message"; then
    printf 'Unexpected teardown error: %s\n' "$message" >&2
    return 1
  fi
}
still_registered() {
  cmp "$base/initial-registry.json" "$registry"
  test -f "$entry/.git"
  test "$(cat "$databases/wt_fixture")" = "$receipt"
  test "$(cat "$databases/wt_fixture.calls")" = "setup $receipt"
  local block
  for block in "${managed_blocks[@]}"; do has_block "$origin" "$block"; done
}
pane_database() {
  local slug=$1 expected=$2 attempt role
  for ((attempt=0; attempt<50; attempt++)); do
    if [[ -s "$base/pane.$slug.agent" && -s "$base/pane.$slug.dev" && -s "$base/pane.$slug.tests" ]]; then
      for role in agent dev tests; do
        test "$(cat "$base/pane.$slug.$role")" = "$expected"
      done
      return 0
    fi
    sleep 0.1
  done
  printf 'Pane %s did not record its database environment\n' "$slug" >&2
  return 1
}

rex config check "$ROOT/test/isolated_db_init.lua" | grep -Fx 'actions: 5' >/dev/null
manual=$(run_action unused worktree_new repo="$default_repo" branch=default focus=false)
jq -e '.database_disposition == "retained"' <<< "$manual" >/dev/null
pane_database default manual_override
test ! -e "$databases/wt_default.calls"
adjacent=$(run_action unused worktree_new branch=adjacent focus=false)
adjacent_block=$(jq -er '.blocks.agent' <<< "$adjacent")
pane_database adjacent wt_adjacent
adjacent_entry=$(jq -ce '.entries.adjacent' "$registry")
adjacent_receipt=$(cat "$databases/wt_adjacent")
preexisting=$(run_action unused worktree_new branch=preexisting focus=false)
jq -e '.database_disposition == "retained"' <<< "$preexisting" >/dev/null
pane_database preexisting wt_preexisting
retained=$(run_action unused worktree_teardown slug=preexisting yes=true)
jq -e '.database_disposition == "retained" and .closed == true' <<< "$retained" >/dev/null
test "$(cat "$databases/wt_preexisting")" = "pre-existing database"
grep -q '^setup ' "$databases/wt_preexisting.calls"
test "$(wc -l < "$databases/wt_preexisting.calls")" -eq 1
echo 'PASS repository-scoped hooks preserved default and pre-existing databases'

created=$(run_action unused worktree_new branch=fixture focus=false)
jq -e --arg entry "$entry" '.slug == "fixture" and .path == $entry and .database_disposition == "owned" and (.blocks | length == 3)' \
  <<< "$created" >/dev/null
pane_database fixture "$(jq -er '.db_name' <<< "$created")"
receipt=$(jq -er '.entries.fixture.database_receipt' "$registry")
rex window close -s "$origin" "$(jq -er '.window_id' <<< "$created")" >/dev/null
rm -- "$base"/pane.fixture.*
created=$(run_action unused worktree_open slug=fixture)
jq -e '.status == "opened"' <<< "$created" >/dev/null
pane_database fixture wt_fixture
test "$(jq -er '.entries.fixture.database_receipt' "$registry")" = "$receipt"
test "$(cat "$databases/wt_fixture.calls")" = "setup $receipt"
echo 'PASS reopen reused the owned database without running setup again'
managed_blocks=()
while IFS= read -r block; do
  managed_blocks+=("$block")
done < <(jq -er '.blocks | .agent, .dev, .tests' <<< "$created")
test "${#managed_blocks[@]}" -eq 3
cp "$registry" "$base/initial-registry.json"
still_registered
echo 'PASS setup preserved argv and allocated DB_NAME and completed before pane startup'

cancelled=$(run_action cancel worktree_teardown slug=fixture)
jq -e '.cancelled == true' <<< "$cancelled" >/dev/null
test "$(cat "$base/prompt")" = cancel
still_registered
echo 'PASS picker cancellation preserved worktree, allocation and pane'

printf 'dirty\n' > "$entry/dirty.txt"
refuses_teardown unused 'refusing: fixture has 1 changed or untracked path(s)' yes=true
still_registered
test -f "$entry/dirty.txt"
rm "$entry/dirty.txt"
echo 'PASS explicit teardown refused a dirty worktree'

refuses_teardown dirty-on-confirm 'refusing: fixture has 1 changed or untracked path(s)'
test "$(cat "$base/prompt")" = dirty-on-confirm
still_registered
test -f "$entry/dirty.txt"
rm "$entry/dirty.txt"
echo 'PASS teardown refused a worktree dirtied while confirmation was open'

initial_head=$(git -C "$entry" rev-parse HEAD)
git -C "$entry" -c user.name=fixture -c user.email=fixture@example.invalid commit --allow-empty -qm unpushed
refuses_teardown unused 'has unpushed work' yes=true
still_registered
git -C "$entry" reset --hard "$initial_head" >/dev/null
printf 'consent required\n' > "$entry/keep.ignored"
refuses_teardown unused 'has 1 gitignored path(s)' yes=true
still_registered
test -f "$entry/keep.ignored"
echo 'PASS unpushed and ignored-file refusals preserved the owned database'

touch "$base/fail.wt_fixture"
refuses_teardown unused 'database teardown hook failed' yes=true discard_ignored=true
test ! -e "$entry"
test "$(cat "$databases/wt_fixture")" = "$receipt"
jq -e --arg receipt "$receipt" '
  .entries.fixture | .phase == "git_removed" and .database_receipt == $receipt
  and .operation_token == null and .discarded_ignored == 1
' "$registry" >/dev/null
for block in "${managed_blocks[@]}"; do has_block "$origin" "$block"; done

removed=$(run_action unused worktree_teardown slug=fixture yes=true discard_ignored=true)
jq -e '.slug == "fixture" and .closed == true and .freed.db_name == "wt_fixture"
  and .database_disposition == "dropped" and .discarded_ignored == 1' \
  <<< "$removed" >/dev/null
test ! -e "$databases/wt_fixture"
printf 'setup %s\nteardown %s\nteardown %s\n' "$receipt" "$receipt" "$receipt" |
  diff -u - "$databases/wt_fixture.calls"
jq -e '.entries.fixture == null' "$registry" >/dev/null
test "$(jq -ce '.entries.adjacent' "$registry")" = "$adjacent_entry"
test -f "$base/managed/adjacent/.git"
test "$(cat "$databases/wt_adjacent")" = "$adjacent_receipt"
test "$(cat "$databases/wt_adjacent.calls")" = "setup $adjacent_receipt"
has_block "$origin" "$adjacent_block"
git -C "$repo" show-ref --quiet --verify refs/heads/fixture
remaining=$(rex block ls -s "$origin" --json)
for block in "${managed_blocks[@]}"; do
  jq -e --arg id "$block" '.blocks | all(.block_id != $id)' <<< "$remaining" >/dev/null
done
has_block "$origin" "$origin_block"
has_block "$neighbor" "$neighbor_block"
git -C "$repo" worktree list --porcelain | grep -Fxq "worktree $unmanaged"
test "$(cat "$unmanaged/fixture.txt")" = fixture
echo 'PASS explicit ignored-file consent and retry removed only the selected ownership receipt and window'

# A helper that cannot be found has done nothing, so neither action may start.
if message=$(WORKTREE_FIXTURE_HELPER="$base/no-such-helper" run_action unused worktree_new branch=typo focus=false 2>&1); then
  printf 'Expected a missing setup helper to stop worktree_new, received: %s\n' "$message" >&2
  exit 1
fi
grep -Fq 'database setup hook executable was not found; nothing was created' <<< "$message"
test ! -e "$base/managed/typo"
jq -e '.entries.typo == null' "$registry" >/dev/null
if git -C "$repo" show-ref --quiet --verify refs/heads/typo; then exit 1; fi
# The same helper path, so the saved command still matches, but the file is gone.
printf '#!/bin/sh\nexec bash "$@"\n' > "$base/helper"
chmod 700 "$base/helper"
WORKTREE_FIXTURE_HELPER="$base/helper" run_action unused worktree_new branch=helper focus=false >/dev/null
helper_entry=$(jq -ce '.entries.helper' "$registry")
helper_receipt=$(cat "$databases/wt_helper")
mv "$base/helper" "$base/helper.away"
if message=$(WORKTREE_FIXTURE_HELPER="$base/helper" run_action unused worktree_teardown slug=helper yes=true 2>&1); then
  printf 'Expected a missing teardown helper to stop teardown, received: %s\n' "$message" >&2
  exit 1
fi
grep -Fq 'database teardown hook executable was not found' <<< "$message"
test "$(jq -ce '.entries.helper' "$registry")" = "$helper_entry"
test -f "$base/managed/helper/.git"
test "$(cat "$databases/wt_helper")" = "$helper_receipt"
mv "$base/helper.away" "$base/helper"
restored=$(WORKTREE_FIXTURE_HELPER="$base/helper" run_action unused worktree_teardown slug=helper yes=true)
jq -e '.database_disposition == "dropped"' <<< "$restored" >/dev/null
test ! -e "$databases/wt_helper"
echo 'PASS a missing hook helper stopped create and teardown before anything changed'

run_action unused worktree_teardown slug=adjacent yes=true >/dev/null
run_action unused worktree_teardown slug=default yes=true >/dev/null
test "$(cat "$databases/wt_default")" = "manually owned database"
test "$(cat "$databases/wt_preexisting")" = "pre-existing database"
test ! -e "$databases/wt_default.calls"
jq -e '.entries | length == 0' "$registry" >/dev/null
