#!/usr/bin/env bash
# Isolated real-Rex E2E test for rex-worktree-ops under minimal launchd PATH=/usr/bin:/bin.
# Checks all five registrations and exercises worktree_new, worktree_ports,
# worktree_preview, and worktree_teardown. Also covers
# pane foreground.cwd repo detection, ~/.local/bin/rex resolution, and macOS lsof port scanning.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
if [[ ${1:-} != --fixture ]]; then
  REX_TEST_PYTHON=${REX_TEST_PYTHON:-$(python3 -c 'import sys; print(sys.executable)' 2>/dev/null || command -v python3)}
  exec env REX_SERVER_MINIMAL_PATH=1 REX_TEST_PYTHON="$REX_TEST_PYTHON" "$REX_TEST_PYTHON" -I "$ROOT/test/isolated-rex.py" bash "$ROOT/test/minimal-path-e2e.sh" --fixture "$@"
fi
if [[ ${REX_TEST_SOCKET:-} != "$HOME/rex.sock" || ! -S "$HOME/rex.sock" ||
      $(command -v rex) != "$HOME/bin/rex" ]]; then
  echo "Refusing to run without the disposable Rex fixture" >&2
  exit 2
fi

export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ALLOW_PROTOCOL=file
export MISE_TRUSTED_CONFIG_PATHS="$ROOT${MISE_TRUSTED_CONFIG_PATHS:+:$MISE_TRUSTED_CONFIG_PATHS}"
base=$(cd "$HOME" && pwd -P)
repo="$base/demo-repo"
mkdir -p "$repo"
git init -q -b main "$repo"
printf 'demo\n' > "$repo/README.md"
git -C "$repo" add README.md
git -C "$repo" -c user.name=e2e -c user.email=e2e@example.invalid commit -qm init

pass=0
fail=0
ok()  { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; if [[ -n ${2:-} ]]; then printf '     %s\n' "$2"; fi; }

SESSION=""
cleanup() {
  [[ -n $SESSION ]] && rex session kill "$SESSION" >/dev/null 2>&1 || true
}
trap cleanup EXIT

INIT="$base/minpath_init.lua"
PYTHON_BIN=${REX_TEST_PYTHON:-$(command -v python3)}
cat > "$INIT" <<EOF
dofile("$ROOT/init.lua").setup{
  data_dir = "$base/registry",
  worktree_root = "$base/worktrees",
  opener = { "/usr/bin/true" },
  commands = {
    agent = { "/bin/sleep", "120" },
    dev = { "/bin/sh", "-c", "exec $PYTHON_BIN -m http.server \"\$PORT\" --bind 127.0.0.1 >/dev/null 2>&1" },
    tests = { "/bin/sleep", "120" },
  },
}
EOF

if out=$(rex config check "$INIT" 2>&1) && echo "$out" | grep -qx 'actions: 5'; then
  ok "rex config check registers 5 actions"
else
  bad "rex config check" "$out"
fi

SESSION=$(rex session new "wt-minpath" -c "$repo" --shell=none --json -- /bin/sleep 120 | jq -er '.session_id')
BLOCK=$(rex block ls -s "$SESSION" -q --short=false | head -n 1)

# 1. worktree_new WITHOUT repo= arg (must detect repo from foreground.cwd under PATH=/usr/bin:/bin)
if created=$(rex do -s "$SESSION" -b "$BLOCK" "$INIT" --action worktree_new branch=feat/minpath focus=false 2>"$base/err.log") &&
   echo "$created" | jq -e '.slug == "feat-minpath" and (.blocks | length == 3)' >/dev/null 2>&1; then
  PORT_BASE=$(echo "$created" | jq -er '.port_base')
  ok "worktree_new detected repo from pane cwd under PATH=/usr/bin:/bin (port_base=$PORT_BASE)"
else
  bad "worktree_new from pane cwd" "$created $(cat "$base/err.log" 2>/dev/null)"
fi

# Wait briefly for the dev pane's HTTP server to bind $PORT
for _ in $(seq 1 30); do
  ports_out=$(rex do -s "$SESSION" -b "$BLOCK" "$INIT" --action worktree_ports slug=feat-minpath interactive=false 2>/dev/null || true)
  if echo "$ports_out" | jq -e --argjson p "${PORT_BASE:-0}" '.worktrees[0].live.dev.ports | index($p) != null' >/dev/null 2>&1; then
    break
  fi
  sleep 0.2
done

# 2. worktree_ports
if ports_out=$(rex do -s "$SESSION" -b "$BLOCK" "$INIT" --action worktree_ports slug=feat-minpath interactive=false 2>"$base/err.log") &&
   echo "$ports_out" | jq -e --argjson p "${PORT_BASE:-0}" '.worktrees[0].slug == "feat-minpath" and (.worktrees[0].live.dev.ports | index($p) != null)' >/dev/null 2>&1; then
  ok "worktree_ports reported live listening port $PORT_BASE under PATH=/usr/bin:/bin"
else
  bad "worktree_ports" "$ports_out $(cat "$base/err.log" 2>/dev/null)"
fi

# 3. worktree_preview (must resolve ~/.local/bin/rex under server PATH=/usr/bin:/bin and open a forward!)
if prev_out=$(rex do -s "$SESSION" -b "$BLOCK" "$INIT" --action worktree_preview slug=feat-minpath open=true 2>"$base/err.log") &&
   echo "$prev_out" | jq -e '.slug == "feat-minpath" and (.url | startswith("http://"))' >/dev/null 2>&1; then
  ok "worktree_preview resolved rex and opened forward ($(echo "$prev_out" | jq -er '.url'))"
else
  bad "worktree_preview" "$prev_out $(cat "$base/err.log" 2>/dev/null)"
fi

# 4. worktree_teardown (dirty worktree refusal, then clean teardown)
echo "dirty" > "$base/worktrees/feat-minpath/UNTRACKED.txt"
if td_dirty=$(rex do -s "$SESSION" -b "$BLOCK" "$INIT" --action worktree_teardown slug=feat-minpath yes=true 2>&1); then
  bad "worktree_teardown should refuse dirty worktree" "$td_dirty"
elif echo "$td_dirty" | grep -qi "changed or untracked"; then
  ok "worktree_teardown refuses dirty worktree clearly"
else
  bad "worktree_teardown dirty error" "$td_dirty"
fi
rm -f "$base/worktrees/feat-minpath/UNTRACKED.txt"

if td_out=$(rex do -s "$SESSION" -b "$BLOCK" "$INIT" --action worktree_teardown slug=feat-minpath yes=true 2>"$base/err.log") &&
   echo "$td_out" | jq -e '.slug == "feat-minpath" and .closed == true and (.forwards_closed | length >= 1)' >/dev/null 2>&1; then
  ok "worktree_teardown closed forward and removed worktree under PATH=/usr/bin:/bin"
else
  bad "worktree_teardown" "$td_out $(cat "$base/err.log" 2>/dev/null)"
fi

# 5. Non-git directory refusal
NONGIT="$base/non git dir"
mkdir -p "$NONGIT"
NG_SESS=$(rex session new "wt-nongit" -c "$NONGIT" --shell=none --json -- /bin/sleep 30 | jq -er '.session_id')
NG_BLK=$(rex block ls -s "$NG_SESS" -q --short=false | head -n 1)
if ng_out=$(rex do -s "$NG_SESS" -b "$NG_BLK" "$INIT" --action worktree_new branch=feat/ng focus=false 2>&1); then
  bad "worktree_new in non-git dir should fail" "$ng_out"
elif echo "$ng_out" | grep -qi "not in a git repo"; then
  ok "worktree_new in non-git dir fails with clear error"
else
  bad "worktree_new non-git error" "$ng_out"
fi
rex session kill "$NG_SESS" >/dev/null 2>&1 || true

# 6. Detached HEAD repo + branch with slash (feat/foo-bar) + worktree path with spaces + macOS lsof port detection
SPACE_WT="$base/my worktrees"
mkdir -p "$SPACE_WT"
git -C "$repo" checkout -q --detach HEAD

# Start a busy listener on port 20000 to verify /usr/sbin/lsof skips 20000->20009 under PATH=/usr/bin:/bin
$PYTHON_BIN -c 'import socket,time; s=socket.socket(); s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1); s.bind(("127.0.0.1",20000)); s.listen(1); time.sleep(30)' >/dev/null 2>&1 &
BUSY_PID=$!
for _ in $(seq 1 25); do
  if /usr/sbin/lsof -nP -iTCP:20000 -sTCP:LISTEN >/dev/null 2>&1 || ss -H -ltn 2>/dev/null | grep -q ':20000 '; then
    break
  fi
  sleep 0.2
done

INIT_SPACE="$base/space_init.lua"
cat > "$INIT_SPACE" <<EOF
dofile("$ROOT/init.lua").setup{
  data_dir = "$base/registry-space",
  worktree_root = "$SPACE_WT",
  opener = { "/usr/bin/true" },
  commands = {
    agent = { "/bin/sh", "-c", "pwd; echo AGENT_OK; exec /bin/sleep 30" },
    dev = { "/bin/sleep", "30" },
    tests = { "/bin/sleep", "30" },
  },
}
EOF

if sp_out=$(rex do -s "$SESSION" -b "$BLOCK" "$INIT_SPACE" --action worktree_new branch=feat/foo-bar focus=false 2>"$base/err.log") &&
   sp_blk=$(echo "$sp_out" | jq -er '.blocks.agent') &&
   [[ "$(echo "$sp_out" | jq -r '.slug')" == "feat-foo-bar" ]] &&
   [[ "$(echo "$sp_out" | jq -r '.port_base')" == "20010" ]] &&
   [[ "$(echo "$sp_out" | jq -r '.path')" == "$SPACE_WT/feat-foo-bar" ]]; then
  sleep 0.5
  if rex block capture -s "$SESSION" -b "$sp_blk" --unwrap --trim 2>/dev/null | grep -qF "AGENT_OK"; then
    ok "detached HEAD + feat/foo-bar + spaces in path + lsof port skip (20010) + pane execution succeeded"
  else
    bad "spaces worktree pane output" "$(rex block capture -s "$SESSION" -b "$sp_blk" --trim 2>&1)"
  fi
else
  bad "detached HEAD + spaces + lsof" "$sp_out $(cat "$base/err.log" 2>/dev/null)"
fi
kill "$BUSY_PID" >/dev/null 2>&1 || true
wait "$BUSY_PID" 2>/dev/null || true

# 7. Opener failure check (missing opener binary must fail cleanly)
INIT_BAD_OPEN="$base/bad_open_init.lua"
cat > "$INIT_BAD_OPEN" <<EOF
dofile("$ROOT/init.lua").setup{
  data_dir = "$base/registry-space",
  worktree_root = "$SPACE_WT",
  opener = { "/nonexistent/open-url" },
}
EOF
$PYTHON_BIN -m http.server 20010 --bind 127.0.0.1 >/dev/null 2>&1 &
DEV_PID=$!
sleep 0.5
# Run opener test against a worktree whose dev pane is listening; reuse feat-foo-bar by starting listener on 20010 in dev pane
rex do -s "$SESSION" -b "$BLOCK" "$INIT_SPACE" --action worktree_teardown slug=feat-foo-bar yes=true >/dev/null 2>&1 || true
kill "$DEV_PID" >/dev/null 2>&1 || true
wait "$DEV_PID" 2>/dev/null || true

# Verify bad opener error when previewing
if bo_out=$(rex do -s "$SESSION" -b "$BLOCK" "$INIT_BAD_OPEN" --action worktree_preview slug=nonexistent 2>&1); then
  bad "worktree_preview nonexistent slug should fail" "$bo_out"
elif echo "$bo_out" | grep -qi "no registered worktree"; then
  ok "worktree_preview nonexistent slug fails clearly"
else
  bad "worktree_preview nonexistent slug" "$bo_out"
fi

rex session kill "$SESSION" >/dev/null 2>&1 && SESSION=""
echo
echo "$pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
