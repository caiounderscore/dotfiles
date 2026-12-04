#!/usr/bin/env bash
# Git integration tests for scripts/relocate-checkouts.sh. Every test builds its own
# world under one disposable temporary root with HOME overridden; the real ~/projects
# and ~/workspaces are never touched. Shims in a per-world PATH directory inject failures.
# shellcheck disable=SC2016,SC2129 # shims are generated from single-quoted templates
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
readonly SCRIPT_DIR
readonly TOOL="$SCRIPT_DIR/relocate-checkouts.sh"
REAL_GIT=$(command -v git)
readonly REAL_GIT

TEST_ROOT=$(mktemp -d /tmp/dotfiles-relocate-checkouts.XXXXXX)
TEST_ROOT=$(cd -- "$TEST_ROOT" && pwd -P)
readonly TEST_ROOT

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

git_in() { "$REAL_GIT" -C "$1" -c user.name=t -c user.email=t@example.invalid "${@:2}"; }

# Fresh world: HOME, SRC (moved), DST (target), WT (worktree under workspaces).
new_world() {
  CURRENT_TEST="$1"
  WORLD="$TEST_ROOT/$2"
  HOME="$WORLD/home"
  export HOME
  SRC="$HOME/projects/old_team"
  DST="$HOME/projects/org/client"
  WT="$HOME/workspaces/task/app"
  ROLLBACK_BASE="$HOME/.local/state/relocate-checkouts"
  mkdir -p -- "$HOME" "$WORLD/shim" "$HOME/workspaces/task"
}

tool() { PATH="$WORLD/shim:$PATH" "${TOOL_BASH:-bash}" "$TOOL" "$@"; }

make_repo() {
  mkdir -p -- "$1"
  "$REAL_GIT" -C "$1" init -q -b main
  printf 'one\n' >"$1/tracked.txt"
  git_in "$1" add tracked.txt
  git_in "$1" commit -q -m initial
}

# Checkout with a modified file, an untracked file, a second branch and one worktree outside.
standard_fixture() {
  make_repo "$SRC/app"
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

assert_contains() { [[ "$1" == *"$2"* ]] || fail "$3 (missing: $2)"; }
assert_not_contains() { [[ "$1" != *"$2"* ]] || fail "$3 (unexpected: $2)"; }

# ---------------------------------------------------------------- original behaviour

test_preview_changes_nothing() {
  new_world "preview lists origin and destination and changes nothing" preview
  standard_fixture
  local before after out
  before=$(fingerprint "$HOME")
  out=$(tool "$SRC" "$DST")
  after=$(fingerprint "$HOME")
  [[ "$before" == "$after" ]] || fail "preview changed the filesystem"
  assert_contains "$out" "from: $SRC/app" "source"
  assert_contains "$out" "to:   $DST/app" "destination"
  assert_contains "$out" "linked worktree (outside the moved tree): $WT" "worktree"
  assert_contains "$out" ".task-workspace.json" "manifest reference"
  assert_contains "$out" "$ROLLBACK_BASE" "rollback location"
  [[ ! -e "$DST" ]] || fail "destination was created"
}

test_occupied_destination_aborts() {
  new_world "occupied destination aborts and leaves both trees intact" occupied
  standard_fixture
  mkdir -p -- "$DST"
  printf 'keep\n' >"$DST/existing.txt"
  local before_src before_dst
  before_src=$(fingerprint "$SRC")
  before_dst=$(fingerprint "$DST")
  if tool --apply "$SRC" "$DST" >/dev/null 2>&1; then fail "apply succeeded"; fi
  [[ "$before_src" == "$(fingerprint "$SRC")" ]] || fail "source changed"
  [[ "$before_dst" == "$(fingerprint "$DST")" ]] || fail "destination changed"
}

test_unsafe_arguments_refused() {
  new_world "dangerous or relative arguments are refused" unsafe
  standard_fixture
  local bad
  for bad in / "$HOME" relative/path "" "$SRC/../old_team" -x; do
    if tool "$bad" "$DST" >/dev/null 2>&1; then fail "accepted source '$bad'"; fi
    if tool "$SRC" "$bad" >/dev/null 2>&1; then fail "accepted destination '$bad'"; fi
  done
}

test_apply_moves_and_preserves_state() {
  new_world "apply keeps content, changes, branches and worktree usable" apply
  standard_fixture
  local before_status after_status
  before_status=$(git -C "$SRC/app" status --porcelain)
  tool --apply "$SRC" "$DST" >/dev/null 2>&1 || fail "apply failed"
  [[ ! -e "$SRC" ]] || fail "source still exists"
  [[ "$(cat "$DST/app/tracked.txt")" == modified ]] || fail "modification lost"
  [[ "$(cat "$DST/app/untracked.txt")" == scratch ]] || fail "untracked file lost"
  git -C "$DST/app" rev-parse --verify -q feature >/dev/null || fail "branch feature lost"
  git -C "$DST/app" rev-parse --verify -q wtbranch >/dev/null || fail "branch wtbranch lost"
  [[ "$(git -C "$WT" branch --show-current)" == wtbranch ]] || fail "worktree status broken"
  git -C "$DST/app" worktree list --porcelain | grep -qxF "worktree $WT" || fail "worktree list"
  after_status=$(git -C "$DST/app" status --porcelain)
  [[ "$before_status" == "$after_status" ]] || fail "status --porcelain differs"
  [[ ! -d "$ROLLBACK_BASE" || -z "$(ls -A "$ROLLBACK_BASE")" ]] ||
    fail "rollback record kept after verified success"
}

test_empty_destination_is_accepted() {
  new_world "an existing empty destination is accepted" emptydst
  standard_fixture
  mkdir -p -- "$DST"
  tool --apply "$SRC" "$DST" >/dev/null 2>&1 || fail "apply failed"
  [[ -f "$DST/app/untracked.txt" && ! -e "$DST/old_team" ]] || fail "wrong layout"
}

# ---------------------------------------------------------------- numbered fixes

# 1: main outside the tree, linked worktree inside it.
test_fix1_worktree_inside_main_outside() {
  new_world "fix 1: worktree inside the tree, main elsewhere" fix1a
  make_repo "$HOME/elsewhere/main"
  mkdir -p -- "$SRC"
  git_in "$HOME/elsewhere/main" worktree add -q -b inside "$SRC/wt"
  printf 'dirty\n' >"$SRC/wt/tracked.txt"
  tool --apply "$SRC" "$DST" >/dev/null 2>&1 || fail "apply failed"
  git -C "$DST/wt" status --porcelain | grep -q 'tracked.txt' || fail "worktree status broken"
  git -C "$HOME/elsewhere/main" worktree list --porcelain | grep -qxF "worktree $DST/wt" ||
    fail "main does not list the moved worktree"
}

# 1: checkout deeper than the old limit of 4 levels, with a worktree outside.
test_fix1_deep_checkout() {
  new_world "fix 1: checkout at depth 5 with an outside worktree" fix1b
  make_repo "$SRC/a/b/c/d/repo"
  git_in "$SRC/a/b/c/d/repo" worktree add -q -b deepwt "$WT"
  tool --apply "$SRC" "$DST" >/dev/null 2>&1 || fail "apply failed"
  [[ "$(git -C "$WT" branch --show-current)" == deepwt ]] || fail "outside worktree not repaired"
}

# 1: something that cannot be repaired and verified aborts before any move.
test_fix1_bare_repository_aborts() {
  new_world "fix 1: bare repository aborts before moving" fix1c
  standard_fixture
  "$REAL_GIT" init -q --bare "$SRC/bare.git"
  local before out
  before=$(fingerprint "$SRC")
  if out=$(tool --apply "$SRC" "$DST" 2>&1); then fail "apply succeeded"; fi
  assert_contains "$out" "$SRC/bare.git" "path not named"
  [[ "$before" == "$(fingerprint "$SRC")" && ! -e "$DST" ]] || fail "something moved"
}

# Main and worktree both inside the tree; status inside the worktree is unchanged.
test_main_and_worktree_inside() {
  new_world "main and worktree both inside the tree" bothinside
  make_repo "$SRC/main"
  git_in "$SRC/main" worktree add -q -b inner "$SRC/wt"
  printf 'dirty\n' >"$SRC/wt/tracked.txt"
  printf 'u\n' >"$SRC/wt/untracked.txt"
  local before
  before=$(git -C "$SRC/wt" status --porcelain)
  tool --apply "$SRC" "$DST" >/dev/null 2>&1 || fail "apply failed"
  [[ "$before" == "$(git -C "$DST/wt" status --porcelain)" ]] || fail "worktree status differs"
  git -C "$DST/main" worktree list --porcelain | grep -qxF "worktree $DST/wt" || fail "list"
}

# 2 and 3: a failure after the move keeps the record, prints the way back, exits non-zero.
test_fix2_3_failed_verification_keeps_rollback() {
  local mode out before
  for mode in fail extra; do
    [[ ! -d "$TEST_ROOT/fix23" ]] || rm -r -- "$TEST_ROOT/fix23"
    new_world "fix 2/3: failure mode $mode" fix23
    standard_fixture
    printf '#!/usr/bin/env bash\nm=$(cat "%s/gitmode" 2>/dev/null || true)\n' "$WORLD" >"$WORLD/shim/git"
    printf 'if [[ -n "$m" && " $* " == *" status "* && "$*" == *"%s"* ]]; then\n' "$DST" >>"$WORLD/shim/git"
    printf '  [[ "$m" == fail ]] && exit 1\n  "%s" "$@"; echo "?? bogus"; exit 0\nfi\n' "$REAL_GIT" >>"$WORLD/shim/git"
    printf 'exec "%s" "$@"\n' "$REAL_GIT" >>"$WORLD/shim/git"
    chmod +x "$WORLD/shim/git"
    printf '%s\n' "$mode" >"$WORLD/gitmode"
    before=$(fingerprint "$SRC")
    if out=$(tool --apply "$SRC" "$DST" 2>&1); then fail "$mode: exit 0 on failed verification"; fi
    assert_contains "$out" "FAIL" "$mode: no FAIL message"
    assert_contains "$out" "rollback.sh" "$mode: no rollback command"
    local script
    script=$(printf '%s\n' "$out" | sed -n 's/.*bash \(.*rollback\.sh\).*/\1/p' | head -n 1)
    [[ -f "$script" && "$script" == "$ROLLBACK_BASE"/* ]] || fail "$mode: record missing: $script"
    rm -f -- "$WORLD/gitmode"
    "${TOOL_BASH:-bash}" "$script" >/dev/null 2>&1 || fail "$mode: rollback failed"
    [[ "$before" == "$(fingerprint "$SRC")" && ! -e "$DST" ]] || fail "$mode: tree not restored"
    [[ "$(git -C "$WT" branch --show-current)" == wtbranch ]] || fail "$mode: worktree not repaired"
  done
}

# 4: prunable and locked worktrees.
test_fix4_prunable_and_locked() {
  new_world "fix 4: prunable and locked worktrees" fix4
  standard_fixture
  git_in "$SRC/app" worktree add -q -b gone "$HOME/workspaces/task/gone"
  git_in "$SRC/app" worktree add -q -b held "$HOME/workspaces/task/held"
  git_in "$SRC/app" worktree lock "$HOME/workspaces/task/held"
  rm -r -- "$HOME/workspaces/task/gone"
  local out
  out=$(tool "$SRC" "$DST" 2>&1)
  assert_contains "$out" "prunable" "prunable not warned"
  assert_contains "$out" "locked" "locked not shown"
  tool --apply "$SRC" "$DST" >/dev/null 2>&1 || fail "apply failed"
  [[ "$(git -C "$HOME/workspaces/task/held" branch --show-current)" == held ]] || fail "locked wt"
  git -C "$DST/app" worktree list --porcelain | grep -q '^prunable' || fail "prunable was touched"
}

# 5: registrations outside the source and the workspaces directory.
test_fix5_external_worktrees() {
  new_world "fix 5: external worktree registrations need a flag" fix5
  standard_fixture
  git_in "$SRC/app" worktree add -q -b ext "$HOME/stranger/ext"
  local out before
  out=$(tool "$SRC" "$DST" 2>&1)
  assert_contains "$out" "$HOME/stranger/ext" "external not listed"
  before=$(fingerprint "$SRC")
  if tool --apply "$SRC" "$DST" >/dev/null 2>&1; then fail "apply without the flag succeeded"; fi
  [[ "$before" == "$(fingerprint "$SRC")" && ! -e "$DST" ]] || fail "something moved"
  tool --apply --allow-external-worktrees "$SRC" "$DST" >/dev/null 2>&1 || fail "flag apply failed"
  [[ "$(git -C "$HOME/stranger/ext" branch --show-current)" == ext ]] || fail "ext not repaired"
}

# 6: a destination that appears between the checks and the move must not receive a nested source.
test_fix6_destination_appears_before_move() {
  new_world "fix 6: destination appearing before mv aborts without nesting" fix6
  standard_fixture
  local real_mkdir before
  real_mkdir=$(command -v mkdir)
  printf '#!/usr/bin/env bash\n"%s" "$@"\nrc=$?\n' "$real_mkdir" >"$WORLD/shim/mkdir"
  printf 'if [[ "${*: -1}" == "%s" ]]; then "%s" -p "%s"; echo x > "%s/racer"; fi\nexit $rc\n' \
    "${DST%/*}" "$real_mkdir" "$DST" "$DST" >>"$WORLD/shim/mkdir"
  chmod +x "$WORLD/shim/mkdir"
  before=$(fingerprint "$SRC")
  if tool --apply "$SRC" "$DST" >/dev/null 2>&1; then fail "apply succeeded"; fi
  [[ "$before" == "$(fingerprint "$SRC")" ]] || fail "source changed"
  [[ ! -e "$DST/old_team" && -f "$DST/racer" ]] || fail "source was nested into the destination"
}

# 7: no repository-controlled command runs during a plain preview.
test_fix7_fsmonitor_not_run() {
  new_world "fix 7: core.fsmonitor does not run" fix7
  standard_fixture
  git_in "$SRC/app" config core.fsmonitor 'touch FSMON_RAN'
  tool "$SRC" "$DST" >/dev/null 2>&1 || fail "preview failed"
  [[ ! -e "$SRC/app/FSMON_RAN" ]] || fail "fsmonitor command executed"
}

# 8: destination with a space and &, a sibling that merely contains the source string.
test_fix8_paths_with_specials_and_sibling() {
  new_world "fix 8: special destination and sibling path" fix8
  standard_fixture
  git_in "$SRC/app" worktree add -q -b sib "${SRC}_old/wt"
  local special="$HOME/projects/org & co/cl ient"
  tool --apply --allow-external-worktrees "$SRC" "$special" >/dev/null 2>&1 || fail "apply failed"
  [[ -f "$special/app/untracked.txt" ]] || fail "not moved"
  git -C "$special/app" worktree list --porcelain | grep -qxF "worktree ${SRC}_old/wt" ||
    fail "sibling worktree path was rewritten"
  [[ "$(git -C "${SRC}_old/wt" branch --show-current)" == sib ]] || fail "sibling worktree broken"
}

# 9: GNU-style stat reporting different devices must abort (BSD-style -f would be wrong there).
test_fix9_device_detection() {
  new_world "fix 9: device compare uses the right stat flavour" fix9
  standard_fixture
  printf '#!/usr/bin/env bash\ncase "$1" in\n  --version) echo "stat (GNU coreutils)"; exit 0;;\n' >"$WORLD/shim/stat"
  printf '  -c) case "${@: -1}" in "%s"*) echo 1;; *) echo 2;; esac; exit 0;;\n' "$SRC" >>"$WORLD/shim/stat"
  printf '  -f) echo "?"; exit 0;;\nesac\nexit 1\n' >>"$WORLD/shim/stat"
  chmod +x "$WORLD/shim/stat"
  local before
  before=$(fingerprint "$SRC")
  if tool --apply "$SRC" "$DST" >/dev/null 2>&1; then fail "apply crossed devices"; fi
  [[ "$before" == "$(fingerprint "$SRC")" && ! -e "$DST" ]] || fail "something moved"
}

# 10: a missing workspaces directory is reported, not called "none found".
test_fix10_missing_workspaces_reported() {
  new_world "fix 10: missing workspaces directory is reported" fix10
  make_repo "$SRC/app"
  local out
  out=$(tool --workspaces "$HOME/nope" "$SRC" "$DST" 2>&1)
  assert_contains "$out" "workspaces directory not found" "not reported"
  assert_not_contains "$out" "none found" "claims none found"
}

# 11: a source name with a double quote and a dollar sign must not break or inject into rollback.sh.
test_fix11_rollback_script_quotes_paths_in_its_message() {
  new_world "fix 11: rollback.sh survives special characters in the paths" fix11
  local special="$HOME/projects"'/we"ird$X`id`' script out
  SRC="$special"
  make_repo "$SRC/app"
  # A failing post-move status check keeps the record (a verified success deletes it).
  printf '#!/usr/bin/env bash\nif [[ " $* " == *" status "* && "$*" == *"%s"* ]]; then exit 1; fi\n' "$DST" >"$WORLD/shim/git"
  printf 'exec "%s" "$@"\n' "$REAL_GIT" >>"$WORLD/shim/git"
  chmod +x "$WORLD/shim/git"
  if tool --apply "$SRC" "$DST" >/dev/null 2>&1; then fail "verification should have failed"; fi
  script=$(ls "$ROLLBACK_BASE"/rollback-*/rollback.sh 2>/dev/null | head -n 1) || true
  [[ -f "$script" ]] || fail "rollback record missing"
  "${TOOL_BASH:-bash}" -n "$script" || fail "rollback.sh does not parse"
  mkdir -p -- "$SRC"
  out=$("${TOOL_BASH:-bash}" "$script" 2>&1) && fail "rollback ran with the source present"
  assert_contains "$out" "expected $DST to exist and $SRC to be absent" "message names the wrong paths"
}

tests=(
  test_preview_changes_nothing test_occupied_destination_aborts test_unsafe_arguments_refused
  test_apply_moves_and_preserves_state test_empty_destination_is_accepted
  test_fix1_worktree_inside_main_outside test_fix1_deep_checkout test_fix1_bare_repository_aborts
  test_main_and_worktree_inside test_fix2_3_failed_verification_keeps_rollback
  test_fix4_prunable_and_locked test_fix5_external_worktrees
  test_fix6_destination_appears_before_move test_fix7_fsmonitor_not_run
  test_fix8_paths_with_specials_and_sibling test_fix9_device_detection
  test_fix10_missing_workspaces_reported test_fix11_rollback_script_quotes_paths_in_its_message
)
failures=0
for t in "${tests[@]}"; do
  if (set +e; "$t"); then printf 'ok - %s\n' "$t"; else failures=$((failures + 1)); printf 'FAILED %s\n' "$t"; fi
done
((failures == 0)) || { printf '%s test(s) failed\n' "$failures" >&2; exit 1; }
printf 'ok - all relocate-checkouts tests passed\n'
