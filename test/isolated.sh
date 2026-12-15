#!/usr/bin/env bash
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
if [[ ${1:-} != --fixture ]]; then
  python3 -I "$ROOT/test/isolated-rex.py" --restart bash "$ROOT/test/isolated.sh" --fixture
  exec bash "$ROOT/test/isolated-db.sh"
fi
if [[ ${REX_TEST_SOCKET:-} != "$HOME/rex.sock" || ! -S "$HOME/rex.sock" ||
      $(command -v rex) != "$HOME/bin/rex" ]]; then
  echo "Refusing to run without the disposable Rex fixture" >&2
  exit 2
fi

export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ALLOW_PROTOCOL=file
base=$(cd "$HOME" && pwd -P)
repo="$base/repo"
entry="$base/managed/fixture"
adjacent="$base/managed/adjacent"
registry="$base/registry/registry.json"
rxw_endpoint="unix://$REX_TEST_SOCKET"
config_root="$XDG_CONFIG_HOME/rex"
rxw_init="$config_root/init.lua"
plugin="$config_root/plugins/rex-worktree-ops"

if [[ $REX_TEST_PHASE == prepare ]]; then
  # Mirror the approved-pin procedure with a local synthetic origin. Main
  # in this private origin points at the exact candidate selected for proof.
  pin=$(git -C "$ROOT" rev-parse HEAD)
  upstream="$base/plugin-origin"
  git init --bare -q -b main "$upstream"
  git -C "$upstream" fetch -q --update-shallow "$ROOT" "$pin:refs/heads/main"
  git clone -q "$upstream" "$plugin"
  test "$(git -C "$plugin" rev-parse --show-toplevel)" = "$plugin"
  test "$(git -C "$plugin" remote get-url origin)" = "$upstream"
  test -z "$(git -C "$plugin" status --porcelain --untracked-files=normal)"
  git -C "$plugin" fetch -q origin main
  git -C "$plugin" merge-base --is-ancestor "$pin" FETCH_HEAD
  git -C "$plugin" checkout -q --detach "$pin"
  test "$(git -C "$plugin" rev-parse HEAD)" = "$pin"
  cp "$ROOT/test/isolated_init.lua" "$rxw_init"
  echo "Verified pinned fixture plugin checkout $pin"

  # No fixture opens a TCP listener.
  printf '#!/bin/sh\n[ "$*" = "-H -ltn" ]\n' > "$HOME/bin/ss"
  chmod 700 "$HOME/bin/ss"
  cat > "$base/record-pane" <<'SH'
#!/bin/sh
set -eu
{
  pwd -P
  printf '%s\n' "$PORT" "$PORT_BASE" "$PORT_RANGE_END" "$DB_NAME" \
    "$REDIS_DB" "$REDIS_PREFIX" "$WORKTREE_SLUG" "$WORKTREE_PATH" "$WORKTREE_BRANCH" "$FIXTURE_ENV"
} > "$HOME/$WORKTREE_SLUG-$1.env"
exec sleep 180
SH
  git init -q -b main "$repo"
  printf 'fixture\n' > "$repo/fixture.txt"
  printf 'ignored.txt\n' > "$repo/.gitignore"
  git -C "$repo" add fixture.txt .gitignore
  git -C "$repo" -c user.name=fixture -c user.email=fixture@example.invalid commit -qm fixture
else
  old_session=$(cat "$base/old-session")
  rex session ls --json | jq -e --arg old "$old_session" '.sessions | all(.session_id != $old)' >/dev/null
fi

origin=
neighbor=
background_open=
cleanup() {
  if [[ -n "$background_open" ]]; then wait "$background_open" || :; fi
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
  WORKTREE_FIXTURE_ANSWER=$answer rex --autostart=false -S "$rxw_endpoint" \
    do "$rxw_init" -s "$origin" --action "$action" "$@"
}
run_configured() {
  local session=$1 action=$2
  shift 2
  rex --autostart=false -S "$rxw_endpoint" do "$action" -s "$session" --json "$@"
}
has_block() {
  rex block ls -s "$1" --json | jq -e --arg id "$2" '.blocks | any(.block_id == $id)' >/dev/null
}
assert_fails() {
  local expected=$1 message
  shift
  if message=$("$@" 2>&1) || ! grep -Fq -- "$expected" <<< "$message"; then
    printf 'Expected %s, received: %s\n' "$expected" "$message" >&2
    return 1
  fi
}
assert_open_rejected() {
  local expected=$1 answer=$2
  shift 2
  cp "$registry" "$base/registry-invalid"
  assert_fails "$expected" run_action "$answer" worktree_open "$@"
  cmp "$base/registry-invalid" "$registry"
}
stable_fields() {
  jq -S '.entries | map_values(del(.session_id, .window_id, .blocks))' "$registry"
}
git_snapshot() {
  git -C "$repo" worktree list --porcelain
  git -C "$entry" rev-parse HEAD
  git -C "$entry" symbolic-ref HEAD
  git --no-optional-locks -C "$entry" status --porcelain --ignored
  sha256sum "$entry/fixture.txt" "$entry/dirty.txt" "$entry/ignored.txt"
}

rex config check "$rxw_init" | grep -Fx 'actions: 5' >/dev/null

if [[ $REX_TEST_PHASE == prepare ]]; then
  mkdir -p "$registry.lock"
  assert_fails 'registry is busy' run_action single-block worktree_new branch=fixture focus=false
  test ! -e "$registry"
  test ! -e "$entry"
  rmdir "$registry.lock"
  created=$(run_action single-block worktree_new branch=fixture focus=false)
  jq -e --arg entry "$entry" '.slug == "fixture" and .path == $entry and .port_base == 20000 and (.blocks | length == 3)' \
    <<< "$created" >/dev/null
  echo 'PASS busy creation left its only port block available for a successful retry'
  run_action unused worktree_new branch=adjacent focus=false >/dev/null
  for role in agent dev tests; do has_block "$origin" "$(jq -er --arg role "$role" '.blocks[$role]' <<< "$created")"; done
  git -C "$entry" -c user.name=fixture -c user.email=fixture@example.invalid commit -qm local --allow-empty
  printf 'tracked edit before restart\n' >> "$entry/fixture.txt"
  printf 'untracked before restart\n' > "$entry/dirty.txt"
  printf 'ignored before restart\n' > "$entry/ignored.txt"
  git_snapshot > "$base/git-before"
  stable_fields > "$base/stable-before"
  cp "$registry" "$base/registry-before"
  printf '%s\n' "$origin" > "$base/old-session"
  echo 'PASS initial creation registered both worktrees before the restart'
  exit 0
fi

cmp "$base/registry-before" "$registry"
rex actions --json | jq -e '
  [.actions[] | .name | select(startswith("worktree_"))] | sort ==
  ["worktree_new", "worktree_open", "worktree_ports", "worktree_preview", "worktree_teardown"]
' >/dev/null
adjacent_open=$(run_configured "$neighbor" worktree_open slug=adjacent)
jq -e --arg sid "$neighbor" '.status == "opened" and .session_id == $sid' <<< "$adjacent_open" >/dev/null
jq -S '.entries.adjacent' "$registry" > "$base/adjacent-before"

# Wait for a new process to record cwd and the allocation, rather than reading
# files left by the old server.
for role in agent dev tests; do rm -f "$base/fixture-$role.env"; done
opened=$(run_action unused worktree_open slug=fixture)
window=$(jq -er '.window_id' <<< "$opened")
jq -e --arg sid "$origin" --arg old "$(jq -er '.entries.fixture.window_id' "$base/registry-before")" '
  .status == "opened" and .session_id == $sid and .window_id != $old and (.blocks | length == 3)
' <<< "$opened" >/dev/null
diff -u "$base/git-before" <(git_snapshot)
diff -u "$base/stable-before" <(stable_fields)
{
  printf '%s\n' "$entry"
  jq -r '.entries.fixture | .port_base, .port_base, (.port_base + .port_count - 1),
    .db_name, .redis_db, (.slug + ":"), .slug, .path, .branch, (.slug + "-" + (.port_base | tostring))' "$registry"
} > "$base/expected.env"
for role in agent dev tests; do
  for (( attempt=0; attempt<40; attempt++ )); do
    if cmp -s "$base/expected.env" "$base/fixture-$role.env"; then break; fi
    sleep 0.05
  done
  cmp "$base/expected.env" "$base/fixture-$role.env"
  id=$(jq -er --arg role "$role" '.blocks[$role]' <<< "$opened")
  rex block ls -s "$origin" --json | jq -e --arg id "$id" --arg label "wt.fixture.$role" \
    '.blocks | any(.block_id == $id and .label == $label)' >/dev/null
done
echo 'PASS installed headless reopen preserved the checkout, local commit, tracked edit, other files and allocation across restart'

assert_live_result() {
  jq -e --arg sid "$origin" --arg win "$window" \
    '.status == "already_open" and .session_id == $sid and .window_id == $win' <<< "$1" >/dev/null
}
assert_live_result "$(run_action unused worktree_open slug=fixture)"
assert_live_result "$(run_configured "$neighbor" worktree_open slug=fixture)"
rex window ls -s "$origin" --json | jq -e '[.windows[] | select(.label == "wt.fixture")] | length == 1' >/dev/null
rex window ls -s "$neighbor" --json | jq -e '[.windows[] | select(.label == "wt.fixture")] | length == 0' >/dev/null
jq -e '.worktrees[0].live | [.agent, .dev, .tests] | all(.status != "unavailable" and .status != null)' \
  <<< "$(run_action unused worktree_ports slug=fixture interactive=false)" >/dev/null
echo 'PASS same-session and configured cross-session replay and pane-aware ports used the replacement IDs'

assert_open_rejected 'no registered worktree' unused slug=Fixture
cp "$registry" "$base/registry-check"
for field in window_id path repo branch; do
  if [[ $field == window_id ]]; then
    jq 'del(.entries.fixture.window_id)' "$base/registry-check" > "$registry"
    assert_open_rejected 'incomplete registration' unused slug=fixture
  else
    jq --arg field "$field" '.entries.fixture[$field] = "/missing/fixture"' "$base/registry-check" > "$registry"
    assert_open_rejected 'inspect the registered checkout' unused slug=fixture
  fi
done
ln -s "$base/managed" "$base/managed-alias"
jq --arg path "$base/managed-alias/fixture" '.entries.fixture.path = $path' "$base/registry-check" > "$registry"
assert_live_result "$(run_action unused worktree_open slug=fixture)"
mv "$base/registry-check" "$registry"
assert_open_rejected 'retryable: cannot confirm' inventory-error slug=fixture

rex window close -s "$origin" "$window" >/dev/null
moved="$base/managed/moved-fixture"
git -C "$repo" worktree move "$entry" "$moved"
ln -s "$moved" "$entry"
# An inventory error would mask any rejection after the first Rex lookup.
assert_open_rejected 'the registered checkout is a symlink' inventory-error slug=fixture
test ! -e "$registry.reopen.fixture.json"
rm -- "$entry"
git -C "$repo" worktree move "$moved" "$entry"
echo 'PASS invalid opens preserved the full registry, and only parent-directory symlinks were accepted'

cp "$registry" "$base/before-retries"
assert_fails 'replacement closed' run_action malformed-window worktree_open slug=fixture
cmp "$base/before-retries" "$registry"
test ! -e "$registry.reopen.fixture.json"
assert_fails 'needs inspection' run_action ambiguous-window worktree_open slug=fixture
assert_fails 'unresolved outcome' run_action unused worktree_open slug=fixture
assert_fails 'teardown is blocked' run_action unused worktree_teardown slug=fixture yes=true
# The injected response was lost before this fixture issued a Rex call.
# Confirm absence in the private destination before clearing the fixture marker.
rex window ls -s "$origin" --json | jq -e 'all(.windows[]; .label != "wt.fixture")' >/dev/null
jq -e --arg sid "$origin" '.slug == "fixture" and .session_id == $sid and (.window_id | not)' \
  "$registry.reopen.fixture.json" >/dev/null
rm -- "$registry.reopen.fixture.json"

run_action pause-window worktree_open slug=fixture > "$base/raced-open" &
background_open=$!
for (( attempt=0; attempt<40; attempt++ )); do
  if [[ -f "$base/reopen-in-flight" ]]; then break; fi
  sleep 0.05
done
test -f "$base/reopen-in-flight"
assert_fails 'registry is busy' run_configured "$neighbor" worktree_open slug=fixture
assert_fails 'registry is busy' run_action unused worktree_teardown slug=fixture yes=true
wait "$background_open"
background_open=
reopened=$(cat "$base/raced-open")
window=$(jq -er '.window_id' <<< "$reopened")
jq -e --arg sid "$origin" '.status == "opened" and .session_id == $sid' <<< "$reopened" >/dev/null
test "$(jq -er '.entries.fixture.window_id' "$registry")" = "$window"
echo 'PASS manual close, uncertainty, compensation and concurrent reopen/teardown protected the registry'

git -C "$entry" restore -- fixture.txt
cp "$registry" "$base/before-teardown"
assert_fails 'changed or untracked' run_action unused worktree_teardown slug=fixture yes=true
rm "$entry/dirty.txt"
assert_fails 'unpushed work' run_action unused worktree_teardown slug=fixture yes=true
git -C "$repo" merge -q --ff-only fixture
assert_fails 'gitignored path' run_action unused worktree_teardown slug=fixture yes=true

cancelled=$(run_action cancel worktree_teardown slug=fixture discard_ignored=true)
jq -e '.cancelled == true' <<< "$cancelled" >/dev/null
test "$(cat "$base/prompt")" = cancel
assert_fails 'changed or untracked' run_action dirty-on-confirm worktree_teardown slug=fixture discard_ignored=true
test "$(cat "$base/prompt")" = dirty-on-confirm
cmp "$base/before-teardown" "$registry"
test -f "$entry/ignored.txt"
rm "$entry/dirty.txt"
removed=$(run_action unused worktree_teardown slug=fixture yes=true discard_ignored=true)
jq -e '.slug == "fixture" and .closed == true and .freed.db_name == "wt_fixture" and .discarded_ignored == 1' \
  <<< "$removed" >/dev/null
test ! -e "$entry"
jq -e '.entries | keys == ["adjacent"]' "$registry" >/dev/null
diff -u "$base/adjacent-before" <(jq -S '.entries.adjacent' "$registry")
git -C "$repo" show-ref --quiet --verify refs/heads/fixture
for role in agent dev tests; do
  if has_block "$origin" "$(jq -er --arg role "$role" '.blocks[$role]' <<< "$reopened")"; then exit 1; fi
  has_block "$neighbor" "$(jq -er --arg role "$role" '.blocks[$role]' <<< "$adjacent_open")"
done
has_block "$origin" "$origin_block"
has_block "$neighbor" "$neighbor_block"
test "$(cat "$adjacent/fixture.txt")" = fixture
echo 'PASS protected teardown refused dirty, unpushed and ignored work and preserved the adjacent fixture'
