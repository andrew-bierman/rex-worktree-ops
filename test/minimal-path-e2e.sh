#!/usr/bin/env bash
# Isolated real-Rex E2E test for rex-worktree-ops under minimal launchd PATH=/usr/bin:/bin.
# Verifies all 4 actions (worktree_new, worktree_ports, worktree_preview, worktree_teardown),
# pane foreground.cwd repo detection, ~/.local/bin/rex resolution, and macOS lsof port scanning.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
if [[ ${1:-} != --fixture ]]; then
  exec env REX_SERVER_MINIMAL_PATH=1 python3 -I "$ROOT/test/isolated-rex.py" bash "$ROOT/test/minimal-path-e2e.sh" --fixture "$@"
fi
if [[ ${REX_TEST_SOCKET:-} != "$HOME/rex.sock" || ! -S "$HOME/rex.sock" ||
      $(command -v rex) != "$HOME/bin/rex" ]]; then
  echo "Refusing to run without the disposable Rex fixture" >&2
  exit 2
fi

export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ALLOW_PROTOCOL=file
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
bad() { fail=$((fail + 1)); echo "FAIL $1"; [[ -n ${2:-} ]] && printf '     %s\n' "$2"; }

SESSION=""
cleanup() {
  [[ -n $SESSION ]] && rex session kill "$SESSION" >/dev/null 2>&1 || true
}
trap cleanup EXIT

INIT="$base/minpath_init.lua"
PYTHON_BIN=$(command -v python3)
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

if out=$(rex config check "$INIT" 2>&1) && echo "$out" | grep -qx 'actions: 4'; then
  ok "rex config check registers 4 actions"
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

# 4. worktree_teardown (must close the forward using resolved rex and remove worktree + window)
if td_out=$(rex do -s "$SESSION" -b "$BLOCK" "$INIT" --action worktree_teardown slug=feat-minpath yes=true 2>"$base/err.log") &&
   echo "$td_out" | jq -e '.slug == "feat-minpath" and .closed == true and (.forwards_closed | length >= 1)' >/dev/null 2>&1; then
  ok "worktree_teardown closed forward and removed worktree under PATH=/usr/bin:/bin"
else
  bad "worktree_teardown" "$td_out $(cat "$base/err.log" 2>/dev/null)"
fi

rex session kill "$SESSION" >/dev/null 2>&1 && SESSION=""
echo
echo "$pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
