#!/usr/bin/env bash
set -euo pipefail

[[ $# == 4 && "$2" == "literal space" && "$3" == "" && "$4" == '$HOME; $(false) *' ]]
[[ "$PWD" == "$WORKTREE_REPO" && "$WORKTREE_REPO" == */repo ]]
base=${WORKTREE_REPO%/repo}
[[ -S "$base/rex.sock" && "$WORKTREE_PATH" == "$base/managed/${DB_NAME#wt_}" ]]
[[ "$DB_NAME" =~ ^wt_[a-z]+$ && "$WORKTREE_DB_OWNER" =~ ^[a-f0-9]+$ ]]
target="$base/databases/$DB_NAME"
receipt="$DB_NAME:$WORKTREE_DB_OWNER"

case $1 in
  setup)
    [[ -f "$WORKTREE_PATH/.git" && ! -v WORKTREE_DB_RECEIPT ]]
    printf 'setup %s\n' "$receipt" >> "$target.calls"
    if [[ -e "$target" ]]; then
      printf '{"status":"unowned"}\n'
    else
      printf '%s\n' "$receipt" > "$target"
      printf '{"status":"created","receipt":"%s"}\n' "$receipt"
    fi
    ;;
  teardown)
    [[ ! -e "$WORKTREE_PATH" && "$WORKTREE_DB_RECEIPT" == "$receipt" ]]
    printf 'teardown %s\n' "$receipt" >> "$target.calls"
    if [[ -f "$base/fail.$DB_NAME" ]]; then
      rm -- "$base/fail.$DB_NAME"
      exit 1
    fi
    if [[ -e "$target" ]]; then
      [[ $(cat "$target") == "$receipt" ]]
      rm -- "$target"
    fi
    ;;
  *) exit 2 ;;
esac
