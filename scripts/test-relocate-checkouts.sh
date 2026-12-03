#!/usr/bin/env bash
# Git integration tests for scripts/relocate-checkouts.sh. Everything lives under
# one disposable temporary root with HOME overridden.
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
readonly SCRIPT_DIR
readonly TOOL="$SCRIPT_DIR/relocate-checkouts.sh"

TEST_ROOT=$(mktemp -d /tmp/dotfiles-relocate-checkouts.XXXXXX)
TEST_ROOT=$(cd -- "$TEST_ROOT" && pwd -P)
readonly TEST_ROOT
export HOME="$TEST_ROOT/home"
readonly SRC="$HOME/projects/old_team"
readonly DST="$HOME/projects/org/client"
readonly WT="$HOME/workspaces/task/app"
mkdir -p -- "$HOME"

cleanup() {
  [[ "$TEST_ROOT" == /tmp/dotfiles-relocate-checkouts.* ]] || return 0
  rm -r -- "$TEST_ROOT"
}
trap cleanup EXIT

CURRENT_TEST=""
fail() {
  printf 'not ok - %s: %s\n' "$CURRENT_TEST" "$*" >&2
  exit 1
}

git_in() { git -C "$1" -c user.name=t -c user.email=t@example.invalid "${@:2}"; }

setup_fixture() {
  mkdir -p -- "$SRC/app" "$HOME/workspaces/task"
  git -C "$SRC/app" init -q -b main
  printf 'one\n' >"$SRC/app/tracked.txt"
  git_in "$SRC/app" add tracked.txt
  git_in "$SRC/app" commit -q -m initial
  git_in "$SRC/app" branch feature
  git_in "$SRC/app" worktree add -q -b wtbranch "$WT"
  printf 'modified\n' >"$SRC/app/tracked.txt"
  printf 'scratch\n' >"$SRC/app/untracked.txt"
  printf '{"root":"%s/workspaces/task","repositories":[{"path":"%s"}]}\n' \
    "$HOME" "$SRC/app" >"$HOME/workspaces/task/.task-workspace.json"
}

# Listing plus checksums of every file: equal output means byte-identical trees.
fingerprint() {
  (cd -- "$1" && find . | sort && find . -type f -exec cksum {} + | sort)
}

test_preview_changes_nothing() {
  CURRENT_TEST="preview lists origin and destination and changes nothing"
  local before after out
  before=$(fingerprint "$HOME")
  out=$(bash "$TOOL" "$SRC" "$DST")
  after=$(fingerprint "$HOME")
  [[ "$before" == "$after" ]] || fail "preview changed the filesystem"
  [[ "$out" == *"from: $SRC/app"* ]] || fail "missing source"
  [[ "$out" == *"to:   $DST/app"* ]] || fail "missing destination"
  [[ "$out" == *"linked worktree (outside the moved tree): $WT"* ]] || fail "missing worktree"
  [[ "$out" == *".task-workspace.json"* ]] || fail "manifest reference not listed"
  [[ ! -e "$DST" ]] || fail "destination was created"
}

test_occupied_destination_aborts() {
  CURRENT_TEST="occupied destination aborts and leaves both trees intact"
  local before_src before_dst
  mkdir -p -- "$DST"
  printf 'keep\n' >"$DST/existing.txt"
  before_src=$(fingerprint "$SRC")
  before_dst=$(fingerprint "$DST")
  if bash "$TOOL" --apply "$SRC" "$DST" >/dev/null 2>&1; then
    fail "apply succeeded on an occupied destination"
  fi
  [[ "$before_src" == "$(fingerprint "$SRC")" ]] || fail "source changed"
  [[ "$before_dst" == "$(fingerprint "$DST")" ]] || fail "destination changed"
  rm -r -- "$DST"
}

test_unsafe_arguments_refused() {
  CURRENT_TEST="dangerous or relative arguments are refused"
  local bad
  for bad in / "$HOME" relative/path "" "$SRC/../old_team"; do
    if bash "$TOOL" "$bad" "$DST" >/dev/null 2>&1; then fail "accepted source '$bad'"; fi
    if bash "$TOOL" "$SRC" "$bad" >/dev/null 2>&1; then fail "accepted destination '$bad'"; fi
  done
}

test_apply_moves_and_preserves_state() {
  CURRENT_TEST="apply keeps content, changes, branches and worktree usable"
  bash "$TOOL" --apply "$SRC" "$DST" >/dev/null || fail "apply failed"
  [[ ! -e "$SRC" ]] || fail "source still exists"
  [[ "$(cat "$DST/app/tracked.txt")" == modified ]] || fail "modification lost"
  [[ "$(cat "$DST/app/untracked.txt")" == scratch ]] || fail "untracked file lost"
  git -C "$DST/app" rev-parse --verify -q feature >/dev/null || fail "branch feature lost"
  git -C "$DST/app" rev-parse --verify -q wtbranch >/dev/null || fail "branch wtbranch lost"
  [[ "$(git -C "$WT" branch --show-current)" == wtbranch ]] || fail "worktree status broken"
  git -C "$WT" status --porcelain >/dev/null || fail "git status failed in worktree"
  git -C "$DST/app" worktree list --porcelain | grep -qxF "worktree $WT" ||
    fail "worktree list lost the linked worktree"
  [[ "$WT" == "$HOME/workspaces/task/app" && -d "$WT" ]] || fail "worktree moved"
}

setup_fixture
test_preview_changes_nothing
test_occupied_destination_aborts
test_unsafe_arguments_refused
test_apply_moves_and_preserves_state
printf 'ok - all relocate-checkouts tests passed\n'
