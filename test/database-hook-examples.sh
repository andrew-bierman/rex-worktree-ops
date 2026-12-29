#!/usr/bin/env bash
# Runs examples/database-hooks against real backends, calling each helper the way
# lua/rex_worktree_ops/database.lua does. Needs jq and GNU coreutils, no Rex server.
#
#   bash test/database-hook-examples.sh [postgres] [mysql] [sqlite]
#
# With no arguments it tries all three. A backend without a client or a reachable
# server is skipped, unless REQUIRE_BACKENDS (space separated) names it.
#   postgres  PGHOST, PGPORT, PGUSER, PGPASSWORD, as psql reads them
#   mysql     MYSQL_HOST (127.0.0.1), MYSQL_TCP_PORT (3306), MYSQL_USER (root), MYSQL_PWD
#   sqlite    the sqlite3 command
# The account must be able to create databases. Every database it creates is named
# wt_rxwtest_<random>_*, and only those are dropped on exit.
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
HELPERS=$ROOT/examples/database-hooks

fail() { printf 'database-hook-examples: %s\n' "$*" >&2; exit 1; }

scratch_root=$(realpath -m -- "${TMPDIR:-$HOME/.cache/rex-worktree-ops-test/tmp}")
case $scratch_root/ in
  /tmp/*) fail "scratch must be outside /tmp ($scratch_root)" ;;
esac
mkdir -p -- "$scratch_root"
W=$(mktemp -d "$scratch_root/db-hooks.XXXXXX")
W=$(cd "$W" && pwd -P)
mkdir "$W/repo" "$W/shim"

random_hex() { od -An -N"$1" -tx1 /dev/urandom | tr -d ' \n'; }
prefix=wt_rxwtest_$(random_hex 4)
owner=$(random_hex 16)
stranger=$(random_hex 16)

original_path=$PATH
holder=
created_postgres=()
created_mysql=()
cleanup() {
  local name
  PATH=$original_path
  exec 7>&-
  if [[ -n $holder ]]; then kill "$holder" 2>/dev/null || true; fi
  for name in ${created_postgres[@]+"${created_postgres[@]}"}; do
    pg "DROP DATABASE IF EXISTS \"$name\"" >/dev/null 2>&1 || true
  done
  for name in ${created_mysql[@]+"${created_mysql[@]}"}; do
    my "SET SESSION lock_wait_timeout = 3; DROP DATABASE IF EXISTS \`$name\`" >/dev/null 2>&1 || true
  done
  rm -rf -- "$W"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# --- calling a helper like database.lua ---------------------------------------
# Current helper and its flags; the same flags go to setup and teardown.
helper=
flags=()
status=0
out=$W/stdout
err=$W/stderr

# hook PHASE DB_NAME OWNER [RECEIPT]: argv, cwd, env and the default 8 s timeout
# match run_hook(). The worktree exists during setup and is gone for teardown.
hook() {
  local phase=$1 name=$2 id=$3
  local -a environment=(-u WORKTREE_DB_RECEIPT)
  if (( $# > 3 )); then environment=("WORKTREE_DB_RECEIPT=$4"); fi
  rm -rf -- "$W/worktree"
  if [[ $phase == setup ]]; then mkdir "$W/worktree"; fi
  status=0
  (
    cd "$W/repo"
    exec env "${environment[@]}" DB_NAME="$name" WORKTREE_PATH="$W/worktree" \
      WORKTREE_REPO="$W/repo" WORKTREE_DB_OWNER="$id" \
      timeout 8 "$helper" "$phase" ${flags[@]+"${flags[@]}"}
  ) </dev/null >"$out" 2>"$err" || status=$?
}

explain() {
  printf 'exit status %s\nstdout:\n' "$status" >&2
  cat "$out" >&2
  printf 'stderr:\n' >&2
  cat "$err" >&2
  fail "$*"
}
succeeded() { [[ $status == 0 ]] || explain "$1: expected success"; }
# database.lua lets teardown be retried after exit 1 to 128. `timeout` reports 124.
refused() {
  [[ $status -gt 0 && $status -le 128 && $status != 124 ]] || explain "$1: expected a definite failure"
  [[ ! -s $out ]] || explain "$1: a failed hook printed to stdout"
}
# Exactly one line holding exactly one JSON object.
one_json_line() {
  [[ $(wc -l < "$out") -eq 1 ]] || explain "$1: stdout is not a single line"
  jq -es 'length == 1 and (.[0] | type == "object")' "$out" >/dev/null || explain "$1: stdout is not one JSON object"
}
said_created() {
  succeeded "$1"
  one_json_line "$1"
  jq -e '.status == "created" and (.receipt | type == "string" and length > 0) and (keys == ["receipt", "status"])' \
    "$out" >/dev/null || explain "$1: expected a created result with a receipt"
}
said_unowned() {
  succeeded "$1"
  one_json_line "$1"
  jq -e '. == {status: "unowned"}' "$out" >/dev/null || explain "$1: expected an unowned result without a receipt"
}
said_nothing() {
  succeeded "$1"
  [[ ! -s $out ]] || explain "$1: teardown printed to stdout"
}
eventually() {
  local attempt
  for ((attempt = 0; attempt < 50; attempt++)); do
    if "$@"; then return 0; fi
    sleep 0.1
  done
  return 1
}

# --- backend access that does not go through the helper ------------------------
pg() { psql -X -w -qAt -v ON_ERROR_STOP=1 -d "${2:-postgres}" -c "$1"; }
my() {
  mysql --connect-timeout=3 --batch --skip-column-names "${mysql_flags[@]}" -e "$1"
}
mysql_flags=("--host=${MYSQL_HOST:-127.0.0.1}" "--port=${MYSQL_TCP_PORT:-3306}" "--user=${MYSQL_USER:-root}")
sqlite_dir="$W/sqlite files"

reachable() {
  command -v "$(client_of "$1")" >/dev/null || return 1
  case $1 in
    postgres) PGCONNECT_TIMEOUT=3 pg 'SELECT 1' >/dev/null 2>&1 ;;
    mysql) my 'SELECT 1' >/dev/null 2>&1 ;;
    sqlite) ;;
  esac
}
client_of() {
  case $1 in
    postgres) echo psql ;;
    mysql) echo mysql ;;
    sqlite) echo sqlite3 ;;
  esac
}
# Each backend provides: make NAME, put NAME VALUE, get NAME, exists NAME.
postgres_make() { created_postgres+=("$1"); pg "CREATE DATABASE \"$1\"" >/dev/null; }
postgres_put() { pg "CREATE TABLE data (value text); INSERT INTO data VALUES ('$2')" "$1" >/dev/null; }
postgres_get() { pg 'SELECT value FROM data' "$1"; }
postgres_exists() { [[ $(pg "SELECT count(*) FROM pg_database WHERE datname = '$1'") == 1 ]]; }
mysql_make() { created_mysql+=("$1"); my "CREATE DATABASE \`$1\`"; }
mysql_put() { my "CREATE TABLE \`$1\`.data (value VARCHAR(64)); INSERT INTO \`$1\`.data VALUES ('$2')"; }
mysql_get() { my "SELECT value FROM \`$1\`.data"; }
mysql_exists() { [[ $(my "SELECT COUNT(*) FROM information_schema.schemata WHERE schema_name = '$1'") == 1 ]]; }
sqlite_make() { mkdir -p -- "$sqlite_dir"; sqlite3 "$sqlite_dir/$1.sqlite3" 'VACUUM'; }
sqlite_put() { sqlite3 "$sqlite_dir/$1.sqlite3" "CREATE TABLE data (value TEXT); INSERT INTO data VALUES ('$2')"; }
sqlite_get() { sqlite3 "$sqlite_dir/$1.sqlite3" 'SELECT value FROM data'; }
sqlite_exists() { [[ -e $sqlite_dir/$1.sqlite3 ]]; }

track() {
  case $backend in
    postgres) created_postgres+=("$1") ;;
    mysql) created_mysql+=("$1") ;;
  esac
}
exists() { "${backend}_exists" "$1"; }
gone() {
  # A failing lookup must not pass for an absent database.
  case $backend in
    postgres) [[ $(pg "SELECT count(*) FROM pg_database WHERE datname = '$1'") == 0 ]] ;;
    mysql) [[ $(my "SELECT COUNT(*) FROM information_schema.schemata WHERE schema_name = '$1'") == 0 ]] ;;
    sqlite)
      local left
      left=$(find "$sqlite_dir" -name "$1.*") && [[ -z $left ]] ;;
  esac
}
holds() { [[ $("${backend}_get" "$1") == "$2" ]]; }

# Puts a program named NAME first in PATH for the next hooks; reads its body.
shim() {
  cat > "$W/shim/$1"
  chmod 700 "$W/shim/$1"
  PATH=$W/shim:$original_path
}
unshim() {
  rm -f -- "$W/shim"/*
  PATH=$original_path
}

# --- shared contract -----------------------------------------------------------
contract() {
  local name=${prefix}_main receipt other forged hook_log
  track "$name"
  hook setup "$name" "$owner"
  said_created "$backend setup"
  receipt=$(jq -er .receipt "$out")
  exists "$name" || fail "$backend setup reported a database that does not exist"
  "${backend}_put" "$name" precious
  echo "PASS $backend setup created a database and printed one JSON object"

  hook setup "$name" "$owner"
  said_unowned "$backend repeated setup"
  hook setup "$name" "$stranger"
  said_unowned "$backend setup by another registration"
  holds "$name" precious || fail "$backend setup changed an existing database"
  echo "PASS $backend setup left an existing database alone"

  hook teardown "$name" "$stranger" "$receipt"
  refused "$backend teardown with another owner"
  hook teardown "$name" "$owner" "$receipt-other"
  refused "$backend teardown with another receipt"
  hook teardown "$name" "$owner"
  refused "$backend teardown without a receipt"
  # A self-consistent owner and receipt still have to match the mark in the backend.
  forged=${receipt//$owner/$stranger}
  [[ $forged != "$receipt" ]] || fail "$backend receipt does not name the owner"
  hook teardown "$name" "$stranger" "$forged"
  refused "$backend teardown with a forged receipt"
  holds "$name" precious || fail "$backend teardown touched a database it does not own"
  echo "PASS $backend teardown refused the wrong owner and the wrong receipt"

  hook teardown "$name" "$owner" "$receipt"
  said_nothing "$backend teardown"
  gone "$name" || fail "$backend teardown left the database behind"
  hook teardown "$name" "$owner" "$receipt"
  said_nothing "$backend repeated teardown"
  echo "PASS $backend teardown dropped the owned database and can be repeated"

  # The user made this one. No setup claimed it, so nothing may drop it.
  other=${prefix}_manual
  "${backend}_make" "$other"
  "${backend}_put" "$other" manual
  hook setup "$other" "$owner"
  said_unowned "$backend setup of a pre-existing database"
  forged=${receipt//$name/$other}
  hook teardown "$other" "$owner" "$forged"
  refused "$backend teardown of a pre-existing database"
  holds "$other" manual || fail "$backend dropped or changed a pre-existing database"
  echo "PASS $backend preserved a pre-existing unmarked database"

  # Diagnostics are lost otherwise: the plugin redacts hook output.
  hook_log=$W/$backend.log
  WORKTREE_DB_LOG=$hook_log hook teardown "$other" "$owner" "$forged"
  refused "$backend teardown with a log"
  grep -Fq 'keeping' "$hook_log" || fail "$backend did not log why it refused"
  echo "PASS $backend wrote its diagnostics to WORKTREE_DB_LOG"
}

# Hostile values must be refused before any client starts or any file appears.
hostile() {
  local bad client
  client=$(client_of "$backend")
  shim "$client" <<SHIM
#!/bin/sh
: > '$W/client-called'
exit 1
SHIM
  for bad in '' wt_ production postgres WT_UPPER wt_Upper wt_a-b 'wt_a b' 'wt_a;x' "wt_a'b" 'wt_a"b' 'wt_a`b' \
    'wt_../../x' 'wt_$(id)' $'wt_a\n' $'wt_a\nwt_b' "wt_$(printf 'a%.0s' {1..61})"; do
    hook setup "$bad" "$owner"
    refused "$backend setup with DB_NAME $(printf %q "$bad")"
    hook teardown "$bad" "$owner" "$backend:$bad:$owner"
    refused "$backend teardown with DB_NAME $(printf %q "$bad")"
  done
  for bad in '' "a'b" 'a"b' 'a b' 'a;b' '$(id)' $'a\nb' '../a'; do
    hook setup "${prefix}_hostile" "$bad"
    refused "$backend setup with owner $(printf %q "$bad")"
  done
  unshim
  [[ ! -e $W/client-called ]] || fail "$backend called its client with an invalid name or owner"
  gone "${prefix}_hostile" || fail "$backend created a database for an invalid owner"
  echo "PASS $backend rejected hostile names and owners before calling a client"
}

bad_usage() {
  local saved=(${flags[@]+"${flags[@]}"})
  flags+=(--no-such-option)
  hook setup "${prefix}_usage" "$owner"
  refused "$backend setup with an unknown option"
  flags=(${saved[@]+"${saved[@]}"})
  hook create "${prefix}_usage" "$owner"
  refused "$backend with an unknown phase"
  gone "${prefix}_usage" || fail "$backend acted on a bad command line"
  echo "PASS $backend refused a bad command line"
}

# A dead server has to be a definite failure inside the hook timeout.
unreachable() {
  local saved=(${flags[@]+"${flags[@]}"})
  flags=(--host 127.0.0.1 --port 1)
  hook setup "${prefix}_down" "$owner"
  refused "$backend setup without a server"
  hook teardown "${prefix}_down" "$owner" "$backend:${prefix}_down:$owner"
  refused "$backend teardown without a server"
  flags=(${saved[@]+"${saved[@]}"})
  echo "PASS $backend failed quickly without a server"
}

# --- Postgres ------------------------------------------------------------------
postgres_connected() {
  [[ $(pg "SELECT count(*) > 0 FROM pg_stat_activity WHERE datname = '$1'") == t ]]
}
# Holds a connection open like the dev pane's server does, until fd 7 closes.
postgres_hold() {
  rm -f -- "$W/hold"
  mkfifo "$W/hold"
  psql -X -w -qAt -d "$1" < "$W/hold" >/dev/null 2>&1 &
  holder=$!
  exec 7> "$W/hold"
  eventually postgres_connected "$1" || fail "the test connection to $1 did not open"
}
release() {
  exec 7>&-
  wait "$holder" || true
  holder=
}

test_postgres() {
  local name receipt real version
  flags=()
  contract
  hostile
  bad_usage
  unreachable

  version=$(pg 'SHOW server_version_num')
  name=${prefix}_busy
  track "$name"
  hook setup "$name" "$owner"
  said_created 'postgres setup for a busy database'
  receipt=$(jq -er .receipt "$out")
  postgres_hold "$name"
  flags=(--no-force)
  hook teardown "$name" "$owner" "$receipt"
  refused 'postgres teardown --no-force with an open connection'
  exists "$name" || fail 'postgres --no-force dropped a database in use'
  flags=()
  if (( version >= 130000 )); then
    hook teardown "$name" "$owner" "$receipt"
    said_nothing 'postgres teardown with an open connection'
    gone "$name" || fail 'postgres kept a database because a pane was connected'
    release
    echo 'PASS postgres dropped a database while another connection was open'
  else
    release
    echo 'SKIP postgres DROP DATABASE WITH (FORCE) needs server 13 or newer'
  fi

  name=${prefix}_plain
  track "$name"
  flags=(--no-force)
  hook setup "$name" "$owner"
  said_created 'postgres setup --no-force'
  hook teardown "$name" "$owner" "$(jq -er .receipt "$out")"
  said_nothing 'postgres teardown --no-force'
  gone "$name" || fail 'postgres teardown --no-force left the database behind'
  flags=()
  echo 'PASS postgres --no-force dropped an idle database'

  # The clone carries the template's data and its own mark, not the template's.
  postgres_make "${prefix}_template"
  postgres_put "${prefix}_template" seeded
  pg "COMMENT ON DATABASE \"${prefix}_template\" IS 'rex-worktree-ops:$stranger'"
  name=${prefix}_clone
  track "$name"
  flags=(--template "${prefix}_template")
  hook setup "$name" "$owner"
  said_created 'postgres setup from a template'
  holds "$name" seeded || fail 'postgres did not clone the template'
  hook teardown "$name" "$owner" "$(jq -er .receipt "$out")"
  said_nothing 'postgres teardown of a clone'
  gone "$name" || fail 'postgres kept the clone'
  holds "${prefix}_template" seeded || fail 'postgres changed the template'
  flags=(--template 'no "such" template')
  hook setup "$name" "$owner"
  refused 'postgres setup from a missing template'
  gone "$name" || fail 'postgres left a database after a failed clone'
  flags=()
  echo 'PASS postgres cloned a template'

  # Break only the COMMENT, on a real server, to see the rollback.
  real=$(command -v psql)
  shim psql <<SHIM
#!/usr/bin/env bash
set -o pipefail
sed 's/COMMENT ON DATABASE/COMMENT ON NOTHING/' | '$real' "\$@"
SHIM
  name=${prefix}_unmarked
  track "$name"
  hook setup "$name" "$owner"
  unshim
  refused 'postgres setup that cannot mark its database'
  grep -Fq 'dropped again' "$err" || explain 'postgres did not report the rollback'
  gone "$name" || fail 'postgres left an unmarked database behind'
  echo 'PASS postgres dropped a database it could not mark'
}

# --- MySQL ---------------------------------------------------------------------
mysql_held() { [[ $(my "SELECT IS_USED_LOCK('$1') IS NOT NULL") == 1 ]]; }
# Holds a transaction open on the data table. GET_LOCK only signals readiness.
mysql_hold() {
  rm -f -- "$W/hold"
  mkfifo "$W/hold"
  mysql --connect-timeout=3 --batch "${mysql_flags[@]}" < "$W/hold" >/dev/null 2>&1 &
  holder=$!
  exec 7> "$W/hold"
  printf 'START TRANSACTION;\nSELECT COUNT(*) FROM `%s`.data;\nDO GET_LOCK("%s", 0);\n' "$1" "$1" >&7
  eventually mysql_held "$1" || fail "the test transaction in $1 did not start"
}

test_mysql() {
  local name receipt real
  flags=(--host "${MYSQL_HOST:-127.0.0.1}" --port "${MYSQL_TCP_PORT:-3306}" --user "${MYSQL_USER:-root}")
  contract
  hostile
  bad_usage
  unreachable

  # The server default lock_wait_timeout is a year, far past the hook timeout.
  name=${prefix}_busy
  track "$name"
  hook setup "$name" "$owner"
  said_created 'mysql setup for a busy database'
  receipt=$(jq -er .receipt "$out")
  mysql_put "$name" busy
  mysql_hold "$name"
  hook teardown "$name" "$owner" "$receipt"
  refused 'mysql teardown with an open transaction'
  holds "$name" busy || fail 'mysql lost data in a teardown it refused'
  release
  hook teardown "$name" "$owner" "$receipt"
  said_nothing 'mysql teardown after the transaction ended'
  gone "$name" || fail 'mysql teardown could not be retried'
  echo 'PASS mysql gave up on an open transaction in time and could be retried'

  # Break only the marker table, on a real server, to see the rollback.
  real=$(command -v mysql)
  shim mysql <<SHIM
#!/usr/bin/env bash
sql=\$(cat)
case \$sql in *'CREATE TABLE'*) echo 'marker refused by the test' >&2; exit 1 ;; esac
'$real' "\$@" <<< "\$sql"
SHIM
  name=${prefix}_unmarked
  track "$name"
  hook setup "$name" "$owner"
  unshim
  refused 'mysql setup that cannot mark its database'
  grep -Fq 'dropped again' "$err" || explain 'mysql did not report the rollback'
  gone "$name" || fail 'mysql left an unmarked database behind'
  echo 'PASS mysql dropped a database it could not mark'
}

# --- SQLite --------------------------------------------------------------------
test_sqlite() {
  local name file receipt bad template=$W/template.sqlite3
  flags=(--dir "$sqlite_dir")
  contract
  hostile
  bad_usage

  name=${prefix}_wal
  file=$sqlite_dir/$name.sqlite3
  hook setup "$name" "$owner"
  said_created 'sqlite setup for journal files'
  receipt=$(jq -er .receipt "$out")
  : > "$file-wal"; : > "$file-shm"; : > "$file-journal"
  hook teardown "$name" "$owner" "$receipt"
  said_nothing 'sqlite teardown with journal files'
  gone "$name" || fail 'sqlite left journal files behind'
  echo 'PASS sqlite removed the journal files with the database'

  # An interrupted teardown leaves the marker, which is removed last.
  hook setup "$name" "$owner"
  said_created 'sqlite setup before an interrupted teardown'
  rm -- "$file"
  hook teardown "$name" "$owner" "$receipt"
  said_nothing 'sqlite teardown resumed after an interruption'
  gone "$name" || fail 'sqlite left its marker behind'
  # A marker or journal without its database still belongs to someone.
  printf '%s\n' "$stranger" > "$file.owner"
  hook setup "$name" "$owner"
  said_unowned 'sqlite setup next to a foreign marker'
  [[ ! -e $file && $(cat "$file.owner") == "$stranger" ]] || fail 'sqlite took over a foreign marker'
  rm -- "$file.owner"
  printf 'journal\n' > "$file-wal"
  hook setup "$name" "$owner"
  said_unowned 'sqlite setup next to a leftover journal'
  [[ ! -e $file && ! -e $file.owner && -s $file-wal ]] || fail 'sqlite reused a leftover journal'
  rm -- "$file-wal"
  echo 'PASS sqlite resumed its own teardown and left foreign files alone'

  sqlite3 "$template" "CREATE TABLE data (value TEXT); INSERT INTO data VALUES ('seeded')"
  flags=(--dir "$sqlite_dir" --template "$template")
  hook setup "$name" "$owner"
  said_created 'sqlite setup from a template'
  holds "$name" seeded || fail 'sqlite did not copy the template'
  hook teardown "$name" "$owner" "$receipt"
  said_nothing 'sqlite teardown of a copy'
  gone "$name" || fail 'sqlite kept the copy'
  [[ $(sqlite3 "$template" 'SELECT value FROM data') == seeded ]] || fail 'sqlite changed the template'
  printf 'pending\n' > "$template-wal"
  hook setup "$name" "$owner"
  refused 'sqlite setup from a template with a pending WAL'
  rm -- "$template-wal" "$template"
  hook setup "$name" "$owner"
  refused 'sqlite setup from a missing template'
  gone "$name" || fail 'sqlite left files after a refused template'
  echo 'PASS sqlite copied a template and refused an unsafe one'

  # Looking in another directory must not count as "already dropped".
  flags=(--dir "$sqlite_dir")
  hook setup "$name" "$owner"
  said_created 'sqlite setup before moving its directory'
  flags=(--dir "$W/elsewhere")
  hook teardown "$name" "$owner" "$receipt"
  refused 'sqlite teardown with another directory'
  exists "$name" || fail 'sqlite removed a file from another directory'
  flags=(--dir "$sqlite_dir")
  hook teardown "$name" "$owner" "$receipt"
  said_nothing 'sqlite teardown with the original directory'

  for bad in relative "$W/worktree/db" "$W/quo\"te"; do
    flags=(--dir "$bad")
    hook setup "$name" "$owner"
    refused "sqlite setup with --dir $bad"
  done
  flags=()
  XDG_DATA_HOME=$W/data hook setup "$name" "$owner"
  said_created 'sqlite setup in the default directory'
  receipt=$(jq -er .receipt "$out")
  [[ -f $W/data/rex-worktree-ops/sqlite/$name.sqlite3 ]] || fail 'sqlite ignored XDG_DATA_HOME'
  XDG_DATA_HOME=$W/data hook teardown "$name" "$owner" "$receipt"
  said_nothing 'sqlite teardown in the default directory'
  [[ ! -e $W/data/rex-worktree-ops/sqlite/$name.sqlite3 ]] || fail 'sqlite kept the default file'
  echo 'PASS sqlite kept its files in one absolute directory outside the worktree'
}

# --- main ----------------------------------------------------------------------
command -v jq >/dev/null || fail 'jq is required'
if (( $# == 0 )); then set -- postgres mysql sqlite; fi
for backend in "$@" ${REQUIRE_BACKENDS:-}; do
  case $backend in
    postgres|mysql|sqlite) ;;
    *) fail "unknown backend $backend" ;;
  esac
done
for required in ${REQUIRE_BACKENDS:-}; do
  [[ " $* " == *" $required "* ]] || fail "REQUIRE_BACKENDS names $required, which was not selected"
done
unset WORKTREE_DB_LOG WORKTREE_DB_RECEIPT
tested=0
for backend in "$@"; do
  helper=$HELPERS/worktree-db-$backend
  if ! reachable "$backend"; then
    [[ " ${REQUIRE_BACKENDS:-} " != *" $backend "* ]] || fail "$backend is required but not available"
    echo "SKIP $backend: no $(client_of "$backend") client or no reachable server"
    continue
  fi
  "test_$backend"
  tested=$((tested + 1))
done
echo "Checked $tested of $# database hook helpers"
