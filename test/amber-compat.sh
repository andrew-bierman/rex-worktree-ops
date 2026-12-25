#!/usr/bin/env bash
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
TMPBASE="${TMPDIR:-$HOME/.cache/rex-e2e}"
mkdir -p "$TMPBASE"
WORK=$(mktemp -d "$TMPBASE/amber-compat.XXXXXX")
trap 'rm -rf -- "$WORK"' EXIT

TMP_INIT="$WORK/init.lua"
cat > "$TMP_INIT" <<EOF
local plugin = { path = "$ROOT", main = "rex_worktree_ops", opts = { port_base = 20000 } }
package.path = plugin.path .. "/lua/?.lua;" .. plugin.path .. "/lua/?/init.lua;" .. package.path

local mod = require(plugin.main)
assert(type(mod) == "table" and type(mod.setup) == "function", "missing setup(opts, ctx)")
assert(tostring(mod.version):match("^%d+%.%d+%.%d+$"), "unexpected version: " .. tostring(mod.version))

local ctx = { name = "andrew-bierman/rex-worktree-ops", dir = plugin.path, module_dir = plugin.path }
local cfg = mod.setup(plugin.opts, ctx)
assert(type(cfg) == "table" and cfg.port_base == 20000, "unexpected resolved config")
EOF

for run in 1 2; do
  REPORT="$WORK/check-$run.json"
  rex config check "$TMP_INIT" --json > "$REPORT"

  python3 -I - "$REPORT" <<'PY'
import json
import sys

with open(sys.argv[1], "r", encoding="utf-8") as fh:
    data = json.load(fh)

assert data.get("exists") is True, f"expected exists=true, got {data.get('exists')}"
diags = data.get("diagnostics") or []
assert diags == [], f"unexpected diagnostics: {diags}"

expected = {
    "worktree_new",
    "worktree_open",
    "worktree_ports",
    "worktree_preview",
    "worktree_teardown",
}
actions = data.get("actions") or []
by_name = {a.get("name"): a for a in actions}
assert expected.issubset(by_name.keys()), f"missing actions: {expected - set(by_name.keys())}"

for name in sorted(expected):
    action = by_name[name]
    assert isinstance(action.get("title"), str) and action["title"].strip(), f"{name}: missing title"
    assert isinstance(action.get("description"), str) and action["description"].strip(), f"{name}: missing description"
    args = action.get("args") or {}
    props = args.get("properties") or {}
    assert isinstance(props, dict) and len(props) > 0, f"{name}: missing typed args"
    for arg_name, schema in props.items():
        assert isinstance(schema, dict) and isinstance(schema.get("type"), str) and schema["type"], (
            f"{name}.{arg_name}: missing type in {schema}"
        )
PY
done

echo "PASS rex-worktree-ops Amber compatibility check (rex config check idempotent, 5 actions verified)"
