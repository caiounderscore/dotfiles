#!/usr/bin/env bash
# Focused Git integration tests for the task-workspace zsh helper. All Git
# repositories and worktrees live under one disposable temporary root.
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
readonly SCRIPT_DIR
SOURCE_REPO="$(cd -- "$SCRIPT_DIR/.." && pwd -P)"
readonly SOURCE_REPO
readonly ALIASES_FILE="$SOURCE_REPO/zsh/.task-workspace.zsh"

for command_name in awk find git jq zsh; do
  command -v "$command_name" >/dev/null 2>&1 || {
    printf 'test-task-workspace: required command not found: %s\n' "$command_name" >&2
    exit 1
  }
done

TEST_ROOT=$(mktemp -d /tmp/dotfiles-task-workspace.XXXXXX)
readonly TEST_ROOT
readonly TEST_HOME="$TEST_ROOT/home"
mkdir -p -- "$TEST_HOME"

# Mock optional orca executable: does nothing, so no UI or service is started.
readonly MOCK_BIN="$TEST_ROOT/bin"
mkdir -p -- "$MOCK_BIN"
printf '#!/usr/bin/env bash\nexit 0\n' >"$MOCK_BIN/orca"
chmod +x "$MOCK_BIN/orca"

cleanup() {
  if [[ "$TEST_ROOT" != /tmp/dotfiles-task-workspace.* ]]; then
    printf 'test-task-workspace: refusing unsafe cleanup path: %s\n' "$TEST_ROOT" >&2
    return
  fi
  rm -r -- "$TEST_ROOT"
}
trap cleanup EXIT

TEST_NUMBER=0
CURRENT_TEST=""

fail() {
  printf 'not ok %s - %s: %s\n' "$TEST_NUMBER" "$CURRENT_TEST" "$*" >&2
  exit 1
}

dump_log() {
  local log_file="$1"

  [[ -f "$log_file" ]] || return 0
  awk '{ print "  | " $0 }' "$log_file" >&2
}

assert_eq() {
  local expected="$1"
  local actual="$2"
  local description="$3"

  [[ "$actual" == "$expected" ]] ||
    fail "$description (expected '$expected', got '$actual')"
}

assert_contains() {
  local path="$1"
  local needle="$2"
  local description="$3"

  awk -v needle="$needle" '
    index($0, needle) { found = 1 }
    END { exit(found ? 0 : 1) }
  ' "$path" || fail "$description"
}

assert_absent() {
  local path="$1"
  local description="$2"

  [[ ! -e "$path" && ! -L "$path" ]] || fail "$description"
}

create_repository() {
  local path="$1"
  local name="${path##*/}"

  mkdir -p -- "$path"
  git -C "$path" init -q -b main
  git -C "$path" config user.name "Task Workspace Test"
  git -C "$path" config user.email "task-workspace@example.invalid"
  git -C "$path" commit -q --allow-empty -m initial
  git -C "$path" remote add origin "https://example.invalid/$name.git"
}

run_task_workspace() {
  HOME="$TEST_HOME" PATH="${TW_EXTRA_PATH:+$TW_EXTRA_PATH:}$MOCK_BIN:$PATH" zsh -f -c '
    source "$1"
    shift
    task-workspace "$@"
  ' task-workspace-test "$ALIASES_FILE" "$@"
}

run_successfully() {
  local log_file="$1"
  shift

  if ! run_task_workspace "$@" >"$log_file" 2>&1; then
    dump_log "$log_file"
    fail "task-workspace failed"
  fi
}

count_worktrees() {
  local repository="$1"

  git -C "$repository" worktree list --porcelain |
    awk '$1 == "worktree" { count++ } END { print count + 0 }'
}

test_unrelated_target_path_fails_without_replacement() {
  local case_root="$TEST_ROOT/unrelated-target"
  local repository="$case_root/projects/repo-unrelated"
  local workspace="$case_root/workspaces/feat-unrelated"
  local target="$workspace/repo-unrelated"
  local log_file="$case_root/task-workspace.log"

  create_repository "$repository"
  mkdir -p -- "$target"

  if run_task_workspace \
    --from main --workspace "$workspace" feat/unrelated "$repository" \
    >"$log_file" 2>&1; then
    fail "unrelated target path was accepted"
  fi
  assert_contains "$log_file" "target path is not a Git worktree:" \
    "unrelated target failure was not clear"
  assert_absent "$workspace/.task-workspace.json" \
    "manifest was generated for an invalid canonical path"
  assert_absent "$workspace/repo-unrelated-edit" "replacement -edit repository was created"
  assert_absent "$workspace/repo-unrelated-tmp" "replacement -tmp repository was created"
  assert_absent "$workspace/repo-unrelated-copy" "replacement -copy repository was created"
  assert_absent "$workspace/repo-unrelated-new" "replacement -new repository was created"
}

test_external_branch_checkout_fails_without_symlink_or_clone() {
  local case_root="$TEST_ROOT/external-branch"
  local repository="$case_root/projects/repo-branch"
  local existing_worktree="$case_root/existing/repo-branch"
  local workspace="$case_root/workspaces/feat-branch"
  local requested_path="$workspace/repo-branch"
  local log_file="$case_root/task-workspace.log"
  local existing_physical requested_physical

  create_repository "$repository"
  mkdir -p -- "${existing_worktree%/*}" "${workspace%/*}"
  git -C "$repository" worktree add -q -b feat/conflicting "$existing_worktree" main
  existing_physical=$(cd -- "$existing_worktree" && pwd -P)
  requested_physical="$(cd -- "${workspace%/*}" && pwd -P)/${workspace##*/}/repo-branch"

  if run_task_workspace \
    --from main --target-branch feat/conflicting --workspace "$workspace" \
    feat/branch "$repository" >"$log_file" 2>&1; then
    fail "branch checked out in an external worktree was accepted"
  fi

  assert_contains "$log_file" "repository: repo-branch" \
    "branch conflict omitted the repository"
  assert_contains "$log_file" "requested branch: feat/conflicting" \
    "branch conflict omitted the requested branch"
  assert_contains "$log_file" "existing worktree: $existing_physical" \
    "branch conflict omitted the existing worktree"
  assert_contains "$log_file" "requested workspace path: $requested_physical" \
    "branch conflict omitted the requested workspace path"
  assert_absent "$requested_path" \
    "conflicting canonical child was created or represented by a symlink"
  assert_absent "$workspace/.task-workspace.json" \
    "manifest was generated despite the branch conflict"
  assert_absent "$workspace/repo-branch-edit" "replacement -edit repository was created"
  assert_absent "$workspace/repo-branch-tmp" "replacement -tmp repository was created"
  assert_absent "$workspace/repo-branch-copy" "replacement -copy repository was created"
  assert_absent "$workspace/repo-branch-new" "replacement -new repository was created"
}

run_archive() {
  HOME="$TEST_HOME" WORKSPACE_ARCHIVE_DIR="$1" PATH="${ARCHIVE_EXTRA_PATH:+$ARCHIVE_EXTRA_PATH:}$MOCK_BIN:$PATH" zsh -f -c '
    [[ -z "${ARCHIVE_CWD:-}" ]] || cd -- "$ARCHIVE_CWD" || exit 1
    source "$1"
    task-workspace-archive "$2"
  ' task-workspace-test "$ALIASES_FILE" "$2"
}

test_archive_keeps_ignored_files_and_refuses_unsafe_state() {
  local case_root="$TEST_ROOT/archive"
  local repository="$case_root/projects/repo-archive"
  local workspace="$case_root/workspaces/feat-archive"
  local canonical="$workspace/repo-archive"
  local archive_root="$case_root/archive"
  local log_file="$case_root/archive.log"
  local archived

  create_repository "$repository"
  run_successfully "$case_root/task-workspace.log" \
    --from main --workspace "$workspace" feat-archive "$repository"

  git -C "$canonical" commit -q --allow-empty -m "local only"
  run_archive "$archive_root" "$workspace" >"$log_file" 2>&1 &&
    fail "archive accepted commits that no remote branch contains"
  assert_contains "$log_file" "no remote branch contains" "unpushed refusal was not reported"

  git -C "$canonical" update-ref refs/remotes/origin/feat-archive HEAD
  printf 'draft\n' >"$canonical/untracked.txt"
  run_archive "$archive_root" "$workspace" >"$log_file" 2>&1 &&
    fail "archive accepted a dirty worktree"
  [[ -f "$canonical/untracked.txt" ]] || fail "refused archive changed the worktree"
  rm -- "$canonical/untracked.txt"

  mkdir -p -- "$canonical/.scratch/feature"
  printf '*\n' >"$canonical/.scratch/.gitignore"
  printf 'spec\n' >"$canonical/.scratch/feature/spec.md"
  printf 'plan\n' >"$workspace/PLAN.md"
  if ! run_archive "$archive_root" "$workspace" >"$log_file" 2>&1; then
    dump_log "$log_file"
    fail "archive of a clean, pushed workspace failed"
  fi

  assert_absent "$workspace" "workspace root was not archived"
  archived=$(find "$archive_root" -mindepth 1 -maxdepth 1 -type d -name 'feat-archive-*')
  [[ -f "$archived/repo-archive/.scratch/feature/spec.md" ]] || fail "ignored .scratch tracker was lost"
  [[ -f "$archived/PLAN.md" ]] || fail "workspace root file was lost"
  [[ -f "$archived/.task-workspace.json" ]] || fail "workspace manifest was lost"
  assert_eq "1" "$(count_worktrees "$repository")" "archived worktree was not removed"
  git -C "$repository" rev-parse -q --verify refs/heads/feat-archive >/dev/null ||
    fail "archive deleted the task branch"
}

physical() {
  (cd -- "$1" && pwd -P)
}

# Make a workspace repository look pushed so archiving accepts it.
mark_pushed() {
  git -C "$1" update-ref "refs/remotes/origin/$2" HEAD
}

expect_failure() {
  local log_file="$1"
  local needle="$2"
  shift 2

  if run_task_workspace "$@" >"$log_file" 2>&1; then
    dump_log "$log_file"
    fail "unexpectedly accepted: $*"
  fi
  assert_contains "$log_file" "$needle" "failure did not mention '$needle'"
}

test_org_override_and_workspace_override() {
  local case_root="$TEST_ROOT/override"
  local repository="$case_root/projects/repo-ov"
  local mapped="$TEST_HOME/projects/org-ov/repo-ov2"
  local log_file="$case_root/task-workspace.log"
  local bad

  create_repository "$repository"
  create_repository "$mapped"
  run_successfully "$log_file" --from main --org org-ov/client-ov ov-task "$repository"
  [[ -f "$TEST_HOME/workspaces/org-ov/client-ov/ov-task/repo-ov/.git" ]] || fail "--org was ignored"
  run_successfully "$log_file" --from main --org org-other ov-task2 "$mapped"
  [[ -f "$TEST_HOME/workspaces/org-other/ov-task2/repo-ov2/.git" ]] || fail "--org did not override inference"
  run_successfully "$log_file" --from main --org org-wins --workspace "$case_root/custom" ov-task3 "$mapped"
  [[ -f "$case_root/custom/repo-ov2/.git" ]] || fail "--workspace did not win"
  assert_absent "$TEST_HOME/workspaces/org-wins" "--org changed a --workspace location"

  for bad in '../elsewhere' '/abs' 'a/b/c' '' '.archive' 'a//b' 'a/' 'org/.archive' '_unassigned' 'a b'; do
    expect_failure "$log_file" "invalid --org" \
      --from main --org "$bad" bad-org "$repository"
    expect_failure "$log_file" "invalid --org" \
      --from main --org "$bad" --workspace "$case_root/bad-ws" bad-org "$repository"
  done
  expect_failure "$log_file" "--org may be given only once" \
    --from main --org a --org b bad-org "$repository"
  assert_absent "$TEST_HOME/workspaces/elsewhere" "unsafe --org escaped"
  assert_absent "$TEST_HOME/workspaces/.archive" "unsafe --org reached the archive"
  assert_absent "$case_root/bad-ws" "rejected --org still created a workspace"
  assert_eq "2" "$(count_worktrees "$repository")" "rejected --org changed worktrees"
}

test_legacy_flat_workspace_is_reused_only_for_matching_repositories() {
  local projects="$TEST_HOME/projects" workspaces="$TEST_HOME/workspaces"
  local log_file="$TEST_ROOT/legacy.log"

  create_repository "$projects/org-lg/legacy-repo"
  run_successfully "$log_file" --from main --workspace "$workspaces/legacy-task" legacy-task "$projects/org-lg/legacy-repo"
  run_successfully "$log_file" --from main --goal "again" legacy-task "$projects/org-lg/legacy-repo"
  assert_contains "$log_file" "REUSE_WORKTREE" "legacy rerun did not reuse the flat workspace"
  assert_absent "$workspaces/org-lg" "legacy rerun created a grouped duplicate"
  jq -e '.goal == "again"' "$workspaces/legacy-task/.task-workspace.json" >/dev/null ||
    fail "legacy rerun did not update the flat workspace"

  create_repository "$projects/org-o1/old-repo"
  create_repository "$projects/org-o1/extra-repo"
  create_repository "$projects/org-o2/new-repo"
  run_successfully "$log_file" --from main --workspace "$workspaces/old-same" old-same "$projects/org-o1/old-repo"
  run_successfully "$log_file" --from main old-same "$projects/org-o2/new-repo"
  [[ -f "$workspaces/org-o2/old-same/new-repo/.git" ]] || fail "unrelated flat task commandeered the new org"
  assert_absent "$workspaces/old-same/new-repo" "unrelated flat task was modified"
  expect_failure "$log_file" "worktree conflict" \
    --from main old-same "$projects/org-o1/old-repo" "$projects/org-o1/extra-repo"
  assert_absent "$workspaces/org-o1/old-same" "mismatched repository set was grouped"

  # A matching-looking flat task whose manifest points elsewhere is left alone.
  create_repository "$projects/org-o3/fake-repo"
  run_successfully "$log_file" --from main --workspace "$workspaces/fake-flat" fake-flat "$projects/org-o3/fake-repo"
  jq '.root = "/elsewhere"' "$workspaces/fake-flat/.task-workspace.json" >"$TEST_ROOT/fake.json"
  cp -- "$TEST_ROOT/fake.json" "$workspaces/fake-flat/.task-workspace.json"
  expect_failure "$log_file" "worktree conflict" --from main fake-flat "$projects/org-o3/fake-repo"
  jq -e '.root == "/elsewhere"' "$workspaces/fake-flat/.task-workspace.json" >/dev/null ||
    fail "forged flat manifest was overwritten"
  assert_absent "$workspaces/org-o3/fake-flat" "forged flat task created a grouped workspace"
}

test_archive_groups_by_qualified_path_and_refuses_collisions() {
  local case_root="$TEST_ROOT/archive-groups"
  local projects="$TEST_HOME/projects" workspaces="$TEST_HOME/workspaces"
  local archive_root="$case_root/archive"
  local log_file="$case_root/task.log"
  local leaf

  mkdir -p -- "$case_root"
  create_repository "$projects/org-k1/repo-ar"
  create_repository "$projects/org-k2/repo-ar"
  create_repository "$projects/org-k3/repo-flat"
  create_repository "$projects/org-k4/repo-coll"
  run_successfully "$log_file" --from main dup-task "$projects/org-k1/repo-ar"
  run_successfully "$log_file" --from main dup-task "$projects/org-k2/repo-ar"
  run_successfully "$log_file" --from main --workspace "$workspaces/flat-ar" flat-ar "$projects/org-k3/repo-flat"
  run_successfully "$log_file" --from main coll-task "$projects/org-k4/repo-coll"
  mark_pushed "$workspaces/org-k1/dup-task/repo-ar" dup-task
  mark_pushed "$workspaces/org-k2/dup-task/repo-ar" dup-task
  mark_pushed "$workspaces/flat-ar/repo-flat" flat-ar
  mark_pushed "$workspaces/org-k4/coll-task/repo-coll" coll-task

  run_archive "$archive_root" org-k1/dup-task >"$log_file" 2>&1 || { dump_log "$log_file"; fail "qualified archive failed"; }
  run_archive "$archive_root" "$workspaces/org-k2/dup-task" >"$log_file" 2>&1 ||
    { dump_log "$log_file"; fail "absolute archive failed"; }
  run_archive "$archive_root" flat-ar >"$log_file" 2>&1 || { dump_log "$log_file"; fail "legacy archive failed"; }
  for leaf in org-k1/dup-task org-k2/dup-task; do
    [[ $(find "$archive_root/${leaf%/*}" -mindepth 2 -maxdepth 2 -name .task-workspace.json -path "*/${leaf##*/}-*/*" | wc -l) -eq 1 ]] ||
      fail "$leaf was not archived under its qualified path"
  done
  [[ $(find "$archive_root" -mindepth 1 -maxdepth 1 -name 'flat-ar-*' | wc -l) -eq 1 ]] ||
    fail "legacy flat task did not keep the flat archive name"
  assert_absent "$workspaces/org-k1/dup-task" "grouped workspace was not moved"

  # Same-second collision: an existing leaf fails before any file moves.
  mkdir -p -- "$case_root/fakebin" "$archive_root/org-k4/coll-task-20200101-000000"
  printf '#!/usr/bin/env bash\necho 20200101-000000\n' >"$case_root/fakebin/date"
  chmod +x "$case_root/fakebin/date"
  printf 'keep\n' >"$workspaces/org-k4/coll-task/PLAN.md"
  if ARCHIVE_EXTRA_PATH="$case_root/fakebin" run_archive "$archive_root" org-k4/coll-task >"$log_file" 2>&1; then
    fail "archive overwrote an existing leaf"
  fi
  assert_contains "$log_file" "already exists" "collision was not reported"
  [[ -f "$workspaces/org-k4/coll-task/PLAN.md" && -f "$workspaces/org-k4/coll-task/repo-coll/.git" ]] ||
    fail "collision moved files"
  assert_eq "2" "$(count_worktrees "$projects/org-k4/repo-coll")" "collision removed a worktree"

  # A symlinked grouping directory below the archive base is refused; nothing moves.
  create_repository "$projects/org-k5/repo-sym"
  run_successfully "$log_file" --from main sym-task "$projects/org-k5/repo-sym"
  mark_pushed "$workspaces/org-k5/sym-task/repo-sym" sym-task
  mkdir -p -- "$case_root/outside" "$workspaces/org-k5/sym-task/repo-sym/.scratch"
  printf '*\n' >"$workspaces/org-k5/sym-task/repo-sym/.scratch/.gitignore"
  printf 'keep\n' >"$workspaces/org-k5/sym-task/repo-sym/.scratch/notes.md"
  ln -s "$case_root/outside" "$archive_root/org-k5"
  if run_archive "$archive_root" org-k5/sym-task >"$log_file" 2>&1; then
    fail "archive followed a symlinked grouping directory"
  fi
  assert_contains "$log_file" "symlink" "symlinked archive group was not reported"
  assert_eq "0" "$(find "$case_root/outside" -mindepth 1 | wc -l | tr -d ' ')" "archive wrote through a symlink"
  [[ -f "$workspaces/org-k5/sym-task/repo-sym/.scratch/notes.md" &&
     -f "$workspaces/org-k5/sym-task/.task-workspace.json" ]] || fail "refused archive moved files"
  assert_eq "2" "$(count_worktrees "$projects/org-k5/repo-sym")" "refused archive removed a worktree"
}

test_unsafe_default_locations_are_rejected_without_mutation() {
  local case_root="$TEST_ROOT/unsafe"
  local projects="$TEST_HOME/projects" workspaces="$TEST_HOME/workspaces"
  local log_file="$case_root/task.log"

  mkdir -p -- "$case_root/outside" "$workspaces"
  create_repository "$projects/org-u/repo-u1"
  create_repository "$projects/org-u/repo-u2"
  ln -s "$case_root/outside" "$workspaces/org-sym"
  expect_failure "$log_file" "symlink" --from main --org org-sym sym-task "$projects/org-u/repo-u1"
  assert_eq "0" "$(find "$case_root/outside" -mindepth 1 | wc -l | tr -d ' ')" "task traversed a symlinked scope"

  run_successfully "$log_file" --from main outer-task "$projects/org-u/repo-u1"
  expect_failure "$log_file" "nest inside managed workspace" \
    --from main outer-task/inner "$projects/org-u/repo-u2"
  assert_absent "$workspaces/org-u/outer-task/inner" "task was nested inside a managed workspace"

  run_successfully "$log_file" --from main sub/leaf "$projects/org-u/repo-u2"
  create_repository "$projects/org-u/repo-u3"
  expect_failure "$log_file" "contain existing managed workspaces" --from main sub "$projects/org-u/repo-u3"
  expect_failure "$log_file" "hidden workspace path component" --from main --target-branch hidden-guard .archive/x "$projects/org-u/repo-u3"
  assert_eq "1" "$(count_worktrees "$projects/org-u/repo-u3")" "rejected path changed worktrees"

  # Different org/client/name inputs that select the same directory must not share it.
  create_repository "$projects/acme/first"
  create_repository "$projects/acme/api/second"
  run_successfully "$log_file" --from main api/deploy "$projects/acme/first"
  expect_failure "$log_file" "--workspace" --from main deploy "$projects/acme/api/second"
  assert_contains "$log_file" "choose another task name" "collision hint was not actionable"
  jq -e '.workspace == "api/deploy"' "$workspaces/acme/api/deploy/.task-workspace.json" >/dev/null ||
    fail "colliding task replaced the manifest"
  assert_absent "$workspaces/acme/api/deploy/second" "colliding task added a worktree"
  assert_eq "2" "$(count_worktrees "$projects/acme/first")" "first task worktree changed"
  assert_eq "1" "$(count_worktrees "$projects/acme/api/second")" "colliding task changed the second repo"
  ! git -C "$projects/acme/api/second" rev-parse -q --verify refs/heads/deploy >/dev/null ||
    fail "colliding task created a branch"
}

test_default_leaf_race_and_archive_resolution() {
  local case_root="$TEST_ROOT/race-resolve"
  local projects="$TEST_HOME/projects" workspaces="$TEST_HOME/workspaces"
  local archive_root="$case_root/archive"
  local log_file="$case_root/task.log"
  local real_git race_leaf decoy

  mkdir -p -- "$case_root/racebin" "$case_root/cwd" "$case_root/realgrp/sl-task"

  # A mock git creates the default leaf after preflight, as a competing task would.
  # The first for-each-ref runs after the leaf is chosen and before any mutation.
  real_git=$(command -v git)
  cat >"$case_root/racebin/git" <<'EOF'
#!/usr/bin/env bash
if [[ -n "${RACE_DIR:-}" && " $* " == *" for-each-ref "* && ! -e "$RACE_DIR" ]]; then
  mkdir -p -- "$RACE_DIR" && printf 'other\n' >"$RACE_DIR/owner"
fi
exec "$RACE_REAL_GIT" "$@"
EOF
  chmod +x "$case_root/racebin/git"
  create_repository "$projects/org-rc/repo-rc"
  race_leaf="$workspaces/org-rc/race-task"
  RACE_DIR="$race_leaf" RACE_REAL_GIT="$real_git" TW_EXTRA_PATH="$case_root/racebin" \
    expect_failure "$log_file" "created concurrently" --from main race-task "$projects/org-rc/repo-rc"
  [[ -f "$race_leaf/owner" ]] || fail "competing task path was not left intact"
  assert_absent "$race_leaf/repo-rc" "losing task added a worktree"
  assert_absent "$race_leaf/.task-workspace.json" "losing task wrote a manifest"
  assert_eq "1" "$(count_worktrees "$projects/org-rc/repo-rc")" "losing task changed worktrees"
  ! git -C "$projects/org-rc/repo-rc" rev-parse -q --verify refs/heads/race-task >/dev/null ||
    fail "losing task created a branch"

  # A qualified name resolves under ~/workspaces, not under the caller's directory.
  create_repository "$projects/org-k6/repo-wc"
  run_successfully "$log_file" --from main wc-task "$projects/org-k6/repo-wc"
  mark_pushed "$workspaces/org-k6/wc-task/repo-wc" wc-task
  decoy="$case_root/cwd/org-k6/wc-task"
  mkdir -p -- "$decoy"
  jq -n --arg r "$(physical "$decoy")" '{root: $r, repositories: []}' >"$decoy/.task-workspace.json"
  ARCHIVE_CWD="$case_root/cwd" run_archive "$archive_root" org-k6/wc-task >"$log_file" 2>&1 ||
    { dump_log "$log_file"; fail "qualified archive from another directory failed"; }
  [[ -f "$decoy/.task-workspace.json" ]] || fail "archive moved a same-named path under the caller's directory"
  assert_absent "$workspaces/org-k6/wc-task" "home workspace was not archived"

  # A symlink in the group slot of a managed identifier is refused before anything moves.
  jq -n --arg r "$(physical "$case_root/realgrp/sl-task")" '{root: $r, repositories: []}' \
    >"$case_root/realgrp/sl-task/.task-workspace.json"
  ln -s "$case_root/realgrp" "$workspaces/org-k7"
  if run_archive "$archive_root" org-k7/sl-task >"$log_file" 2>&1; then
    fail "archive followed a symlinked group"
  fi
  assert_contains "$log_file" "symlink" "symlinked group was not reported"
  [[ -f "$case_root/realgrp/sl-task/.task-workspace.json" ]] || fail "refused archive moved the target"
}

run_test() {
  local description="$1"
  local test_function="$2"

  TEST_NUMBER=$((TEST_NUMBER + 1))
  CURRENT_TEST="$description"
  "$test_function"
  printf 'ok %s - %s\n' "$TEST_NUMBER" "$description"
}

run_test \
  "unrelated target path fails without a replacement repository" \
  test_unrelated_target_path_fails_without_replacement
run_test \
  "external branch checkout fails without a symlink or replacement clone" \
  test_external_branch_checkout_fails_without_symlink_or_clone
run_test \
  "archive keeps ignored files and refuses dirty or unpushed worktrees" \
  test_archive_keeps_ignored_files_and_refuses_unsafe_state
run_test \
  "--org and --workspace overrides, and unsafe --org values" \
  test_org_override_and_workspace_override
run_test \
  "legacy flat workspaces are reused only for matching repositories" \
  test_legacy_flat_workspace_is_reused_only_for_matching_repositories
run_test \
  "archive groups by qualified path and refuses leaf collisions" \
  test_archive_groups_by_qualified_path_and_refuses_collisions
run_test \
  "unsafe default locations are rejected without mutation" \
  test_unsafe_default_locations_are_rejected_without_mutation
run_test \
  "default leaf races fail safely and qualified archive names resolve under ~/workspaces" \
  test_default_leaf_race_and_archive_resolution

printf '1..%s\n' "$TEST_NUMBER"
