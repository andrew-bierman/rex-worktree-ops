#!/usr/bin/env bash
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
if [[ ${1:-} != --fixture ]]; then
  exec python3 -I "$ROOT/test/isolated-rex.py" bash "$ROOT/test/isolated.sh" --fixture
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
unmanaged="$base/unmanaged"
entry="$base/managed/fixture"
registry="$base/registry/registry.json"

# Deterministic empty inventory. No fixture listens on a TCP port.
printf '#!/bin/sh\n[ "$*" = "-H -ltn" ]\n' > "$HOME/bin/ss"
chmod 700 "$HOME/bin/ss"
git init -q -b main "$repo"
printf 'fixture\n' > "$repo/fixture.txt"
git -C "$repo" add fixture.txt
git -C "$repo" -c user.name=fixture -c user.email=fixture@example.invalid commit -qm fixture
git -C "$repo" worktree add -q -b unmanaged "$unmanaged" main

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
    "$ROOT/test/isolated_init.lua" --action "$action" "$@"
}
has_block() {
  rex block ls -s "$1" --json | jq -e --arg id "$2" '.blocks | any(.block_id == $id)' >/dev/null
}
refuses_dirty() {
  local answer=$1 message
  shift
  if message=$(run_action "$answer" worktree_teardown slug=fixture "$@" 2>&1); then
    printf 'Expected dirty refusal, received: %s\n' "$message" >&2
    return 1
  fi
  if ! grep -Fq 'refusing: fixture has 1 changed or untracked path(s)' <<< "$message"; then
    printf 'Unexpected teardown error: %s\n' "$message" >&2
    return 1
  fi
}
still_registered() {
  cmp "$base/initial-registry.json" "$registry"
  test -f "$entry/.git"
  local block
  for block in "${managed_blocks[@]}"; do has_block "$origin" "$block"; done
}

rex config check "$ROOT/test/isolated_init.lua" | grep -Fx 'actions: 4' >/dev/null
created=$(run_action unused worktree_new branch=fixture focus=false)
jq -e --arg entry "$entry" '.slug == "fixture" and .path == $entry and (.blocks | length == 3)' \
  <<< "$created" >/dev/null
managed_blocks=()
while IFS= read -r block; do
  managed_blocks+=("$block")
done < <(jq -er '.blocks | .agent, .dev, .tests' <<< "$created")
test "${#managed_blocks[@]}" -eq 3
cp "$registry" "$base/initial-registry.json"
still_registered
echo 'PASS configured repository creation registered all three fixture panes'

cancelled=$(run_action cancel worktree_teardown slug=fixture)
jq -e '.cancelled == true' <<< "$cancelled" >/dev/null
test "$(cat "$base/prompt")" = cancel
still_registered
echo 'PASS picker cancellation preserved worktree, allocation and pane'

printf 'dirty\n' > "$entry/dirty.txt"
refuses_dirty unused yes=true
still_registered
test -f "$entry/dirty.txt"
rm "$entry/dirty.txt"
echo 'PASS explicit teardown refused a dirty worktree'

refuses_dirty dirty-on-confirm
test "$(cat "$base/prompt")" = dirty-on-confirm
still_registered
test -f "$entry/dirty.txt"
rm "$entry/dirty.txt"
echo 'PASS teardown refused a worktree dirtied while confirmation was open'

removed=$(run_action unused worktree_teardown slug=fixture yes=true)
jq -e '.slug == "fixture" and .closed == true and .freed.db_name == "wt_fixture"' \
  <<< "$removed" >/dev/null
test ! -e "$entry"
jq -e '.entries | length == 0' "$registry" >/dev/null
git -C "$repo" show-ref --quiet --verify refs/heads/fixture
remaining=$(rex block ls -s "$origin" --json)
for block in "${managed_blocks[@]}"; do
  jq -e --arg id "$block" '.blocks | all(.block_id != $id)' <<< "$remaining" >/dev/null
done
has_block "$origin" "$origin_block"
has_block "$neighbor" "$neighbor_block"
git -C "$repo" worktree list --porcelain | grep -Fxq "worktree $unmanaged"
test "$(cat "$unmanaged/fixture.txt")" = fixture
echo 'PASS clean teardown removed only the registered worktree, allocation and fixture window'

printf 'Fixture scratch mode and path: '
stat --format '%a %n' -- "$TMPDIR"
printf 'Fixture scratch device and filesystem: '
findmnt --noheadings --target "$TMPDIR" --output SOURCE,FSTYPE
lsblk --noheadings --output NAME,ROTA,TYPE
echo 'INTENTIONAL FIXTURE FAILURE: verify CI check propagates the fixture exit' >&2
exit 1
