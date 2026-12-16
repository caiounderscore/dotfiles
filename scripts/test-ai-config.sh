#!/usr/bin/env bash
# Purpose: regression-test setup-ai.sh and the shared language hook without
# touching the real HOME. Every scenario runs in a disposable fixture tree.
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
readonly SCRIPT_DIR
SOURCE_REPO="$(cd -- "$SCRIPT_DIR/.." && pwd -P)"
readonly SOURCE_REPO
readonly SETUP_SCRIPT="$SOURCE_REPO/scripts/setup-ai.sh"
readonly HOOK_SCRIPT="$SOURCE_REPO/ai/.agents/skills/language-warmup/scripts/session-start-context.sh"

for command_name in awk cmp cp find jq shasum sort stow; do
  command -v "$command_name" >/dev/null 2>&1 || {
    printf 'test-ai-config: required command not found: %s\n' "$command_name" >&2
    exit 1
  }
done

TEST_ROOT=$(mktemp -d /tmp/dotfiles-ai-config.XXXXXX)
readonly TEST_ROOT
readonly FIXTURE_REPO="$TEST_ROOT/repo"

cleanup() {
  rm -r -- "$TEST_ROOT"
}
trap cleanup EXIT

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

  [[ "$actual" == "$expected" ]] || \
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

run_setup_apply() {
  local home_dir="$1"
  local log_file="$2"

  if ! HOME="$home_dir" \
    bash "$FIXTURE_REPO/scripts/setup-ai.sh" --apply >"$log_file" 2>&1; then
    dump_log "$log_file"
    fail "setup-ai --apply failed"
  fi
}

count_paths() {
  awk 'END { print NR + 0 }'
}

tree_hash() {
  local root="$1"

  (
    cd -- "$root"
    {
      find . -type f -exec shasum -a 256 {} + | awk '{ print "F\t" $0 }'
      find . -type l -exec sh -c '
        for entry do
          printf "L\t%s\t%s\n" "$entry" "$(readlink "$entry")"
        done
      ' sh {} +
      find . -type f -exec sh -c '
        for entry do
          if [ -x "$entry" ]; then
            printf "X\t1\t%s\n" "$entry"
          else
            printf "X\t0\t%s\n" "$entry"
          fi
        done
      ' sh {} +
      find . -type d -print | awk '{ print "D\t" $0 }'
    } | LC_ALL=C sort
  ) | shasum -a 256 | awk '{ print $1 }'
}

prepare_fixture_repo() {
  mkdir -p -- "$FIXTURE_REPO/scripts"
  cp -pR -- \
    "$SOURCE_REPO/ai" \
    "$SOURCE_REPO/claude" \
    "$SOURCE_REPO/codex" \
    "$SOURCE_REPO/openclaude" \
    "$SOURCE_REPO/opencode" \
    "$FIXTURE_REPO/"
  cp -p -- "$SETUP_SCRIPT" "$FIXTURE_REPO/scripts/setup-ai.sh"
}

test_empty_home_idempotency() {
  local home_dir="$TEST_ROOT/homes/empty"
  local physical_home
  local backup_count=0
  local agent skill

  mkdir -p -- "$home_dir"
  run_setup_apply "$home_dir" "$TEST_ROOT/empty-first.log"
  run_setup_apply "$home_dir" "$TEST_ROOT/empty-second.log"
  physical_home=$(cd -- "$home_dir" && pwd -P)

  [[ -L "$physical_home/.claude/skills" ]] || \
    fail "Claude skills was not linked"
  assert_eq \
    "$physical_home/.agents/skills" \
    "$(readlink "$physical_home/.claude/skills")" \
    "Claude skills link did not use the physical HOME path"
  # A folded agents link would let /agents write runtime definitions into Git.
  [[ -d "$physical_home/.claude/agents" && ! -L "$physical_home/.claude/agents" ]] || \
    fail "Claude agents directory was folded or not created"
  for agent in implementer fullstack-typescript validator verifier; do
    [[ "$physical_home/.claude/agents/$agent.md" \
      -ef "$FIXTURE_REPO_PHYSICAL/claude/.claude/agents/$agent.md" ]] || \
      fail "Claude $agent agent was not linked"
  done
  [[ -d "$physical_home/.codex/agents" && ! -L "$physical_home/.codex/agents" ]] || \
    fail "Codex agents directory was folded or not created"
  for agent in platform-lens security-lens reliability-lens; do
    [[ "$physical_home/.codex/agents/$agent.toml" \
      -ef "$FIXTURE_REPO_PHYSICAL/codex/.codex/agents/$agent.toml" ]] || \
      fail "Codex $agent agent was not linked"
  done
  [[ -f "$physical_home/.claude/settings.json" && ! -L "$physical_home/.claude/settings.json" ]] || \
    fail "Claude settings.json was not seeded as a machine-local file"
  cmp -s "$FIXTURE_REPO_PHYSICAL/claude/.claude/settings.json" \
    "$physical_home/.claude/settings.json" || \
    fail "seeded Claude settings.json differs from the tracked baseline"
  [[ -f "$physical_home/.codex/hooks.json" && ! -L "$physical_home/.codex/hooks.json" ]] || \
    fail "Codex hooks.json was not seeded as a machine-local file"
  cmp -s "$FIXTURE_REPO_PHYSICAL/codex/.codex/hooks.json" \
    "$physical_home/.codex/hooks.json" || \
    fail "seeded Codex hooks.json differs from the tracked baseline"
  [[ -L "$physical_home/.agent/skills" ]] || \
    fail "legacy singular skill root was not linked"
  assert_eq \
    "$physical_home/.agents/skills" \
    "$(readlink "$physical_home/.agent/skills")" \
    "legacy singular skill root did not use the canonical physical path"
  [[ "$physical_home/.agents/skills/reload/SKILL.md" \
    -ef "$FIXTURE_REPO_PHYSICAL/ai/.agents/skills/reload/SKILL.md" ]] || \
    fail "known shared reload skill did not resolve to its canonical source"
  [[ "$physical_home/.agents/skills/tuicr-review/SKILL.md" \
    -ef "$FIXTURE_REPO_PHYSICAL/ai/.agents/skills/tuicr-review/SKILL.md" ]] || \
    fail "shared tuicr-review skill did not resolve to its canonical source"
  # Codex skips a skill whose SKILL.md is a symlink, so repository skills link as directories.
  for skill in dev-flow cloudflare-workers; do
    [[ -L "$physical_home/.agents/skills/$skill" && ! -L "$physical_home/.agents/skills/$skill/SKILL.md" ]] || \
      fail "repository skill $skill was not linked as a directory"
    [[ "$physical_home/.agents/skills/$skill" -ef "$FIXTURE_REPO_PHYSICAL/ai/.agents/skills/$skill" ]] || \
      fail "$skill directory link did not resolve to its canonical source"
    [[ "$physical_home/.claude/skills/$skill/SKILL.md" -ef "$FIXTURE_REPO_PHYSICAL/ai/.agents/skills/$skill/SKILL.md" ]] || \
      fail "Claude and Codex did not resolve the same $skill skill"
  done
  [[ -d "$physical_home/.agents/skills" && ! -L "$physical_home/.agents/skills" ]] || \
    fail "shared skills root was folded"
  [[ -L "$physical_home/.codex/skills/tuicr-review" ]] || \
    fail "Codex tuicr-review adapter was not linked"
  [[ "$physical_home/.codex/skills/tuicr-review/SKILL.md" \
    -ef "$FIXTURE_REPO_PHYSICAL/ai/.agents/skills/tuicr-review/SKILL.md" ]] || \
    fail "Codex tuicr-review adapter did not resolve to its canonical source"
  [[ -L "$physical_home/.openclaude/CLAUDE.md" ]] || \
    fail "OpenClaude instructions adapter was not linked"
  [[ "$physical_home/.openclaude/CLAUDE.md" \
    -ef "$FIXTURE_REPO_PHYSICAL/openclaude/.openclaude/CLAUDE.md" ]] || \
    fail "OpenClaude instructions adapter is not the tracked CLAUDE.md adapter"
  [[ -L "$physical_home/.config/opencode/AGENTS.md" ]] || \
    fail "opencode instructions adapter was not linked"
  [[ "$physical_home/.config/opencode/AGENTS.md" \
    -ef "$FIXTURE_REPO_PHYSICAL/ai/.agents/AGENTS.md" ]] || \
    fail "opencode instructions adapter is not the canonical AGENTS.md"
  assert_contains \
    "$TEST_ROOT/empty-second.log" \
    "Claude skill root already resolves to $physical_home/.agents/skills" \
    "second apply did not recognize the existing Claude skills link"
  assert_contains \
    "$TEST_ROOT/empty-second.log" \
    "Legacy skill root already resolves to $physical_home/.agents/skills" \
    "second apply did not recognize the unified legacy skills link"

  if [[ -d "$physical_home/.agents/state/backups" ]]; then
    backup_count=$(find "$physical_home/.agents/state/backups" \
      -mindepth 1 -maxdepth 1 -type d -print | count_paths)
  fi
  assert_eq 0 "$backup_count" "idempotent empty-home apply created a backup"
}

test_existing_claude_settings_preserved() {
  local home_dir="$TEST_ROOT/homes/existing-claude-settings"
  local config="$home_dir/.claude/settings.json"
  local original="$TEST_ROOT/claude-settings.original"
  local hooks="$home_dir/.codex/hooks.json"
  local hooks_original="$TEST_ROOT/codex-hooks.original"
  local physical_home

  mkdir -p -- "$(dirname -- "$config")" "$(dirname -- "$hooks")"
  printf '%s\n' '{' '  "model": "haiku"' '}' >"$config"
  printf '%s\n' '{' '  "hooks": {}' '}' >"$hooks"
  cp -p -- "$config" "$original"
  cp -p -- "$hooks" "$hooks_original"

  run_setup_apply "$home_dir" "$TEST_ROOT/existing-claude-first.log"
  run_setup_apply "$home_dir" "$TEST_ROOT/existing-claude-second.log"
  physical_home=$(cd -- "$home_dir" && pwd -P)

  [[ ! -L "$physical_home/.claude/settings.json" ]] || \
    fail "existing Claude settings.json was replaced by a link"
  cmp -s "$original" "$physical_home/.claude/settings.json" || \
    fail "existing Claude settings.json was changed"
  [[ ! -L "$physical_home/.codex/hooks.json" ]] || \
    fail "existing Codex hooks.json was replaced by a link"
  cmp -s "$hooks_original" "$physical_home/.codex/hooks.json" || \
    fail "existing Codex hooks.json was changed"
  [[ "$physical_home/.claude/agents/verifier.md" \
    -ef "$FIXTURE_REPO_PHYSICAL/claude/.claude/agents/verifier.md" ]] || \
    fail "Claude agents did not coexist with the existing settings"
}

test_managed_links_become_machine_local() {
  local home_dir="$TEST_ROOT/homes/managed-links"
  local source_hash
  local physical_home
  local relative

  source_hash=$(tree_hash "$FIXTURE_REPO/codex")
  mkdir -p -- "$home_dir/.claude" "$home_dir/.codex"
  ln -s -- "$FIXTURE_REPO_PHYSICAL/claude/.claude/settings.json" "$home_dir/.claude/settings.json"
  ln -s -- "$FIXTURE_REPO_PHYSICAL/codex/.codex/hooks.json" "$home_dir/.codex/hooks.json"

  run_setup_apply "$home_dir" "$TEST_ROOT/managed-links-first.log"
  run_setup_apply "$home_dir" "$TEST_ROOT/managed-links-second.log"
  physical_home=$(cd -- "$home_dir" && pwd -P)

  for relative in .claude/settings.json .codex/hooks.json; do
    [[ -f "$physical_home/$relative" && ! -L "$physical_home/$relative" ]] || \
      fail "Stow link $relative was not replaced with a machine-local copy"
  done
  cmp -s "$FIXTURE_REPO_PHYSICAL/claude/.claude/settings.json" "$physical_home/.claude/settings.json" || \
    fail "converted Claude settings.json differs from the tracked file"
  cmp -s "$FIXTURE_REPO_PHYSICAL/codex/.codex/hooks.json" "$physical_home/.codex/hooks.json" || \
    fail "converted Codex hooks.json differs from the tracked file"
  assert_eq "$source_hash" "$(tree_hash "$FIXTURE_REPO/codex")" \
    "link conversion changed the tracked Codex package"
}

test_skill_directories_replace_per_file_links() {
  local home_dir="$TEST_ROOT/homes/skill-directories"
  local skills="$home_dir/.agents/skills"
  local source="$FIXTURE_REPO_PHYSICAL/ai/.agents/skills"
  local physical_home
  local backups

  # Relative links shaped like the ones `stow --no-folding` creates.
  mkdir -p -- "$skills/dev-flow" "$skills/orca-tickets"
  ln -s -- ../../../../../repo/ai/.agents/skills/dev-flow/SKILL.md "$skills/dev-flow/SKILL.md"
  ln -s -- ../../../../../repo/ai/.agents/skills/orca-tickets/SKILL.md "$skills/orca-tickets/SKILL.md"
  [[ "$skills/dev-flow/SKILL.md" -ef "$source/dev-flow/SKILL.md" ]] || fail "fixture link does not reach the repository skill"
  printf 'runtime\n' >"$skills/orca-tickets/notes.txt"

  run_setup_apply "$home_dir" "$TEST_ROOT/skill-directories-first.log"
  run_setup_apply "$home_dir" "$TEST_ROOT/skill-directories-second.log"
  physical_home=$(cd -- "$home_dir" && pwd -P)

  [[ -L "$physical_home/.agents/skills/dev-flow" && "$physical_home/.agents/skills/dev-flow" -ef "$source/dev-flow" ]] || \
    fail "per-file dev-flow links did not become a directory link"
  backups=$(find "$physical_home/.agents/state/backups" -path '*/skills/dev-flow/SKILL.md' -print | count_paths)
  assert_eq 1 "$backups" "per-file dev-flow links were not backed up exactly once"
  [[ -d "$physical_home/.agents/skills/orca-tickets" && ! -L "$physical_home/.agents/skills/orca-tickets" ]] || \
    fail "a skill directory with runtime content was replaced"
  [[ -f "$physical_home/.agents/skills/orca-tickets/notes.txt" ]] || \
    fail "runtime content beside the Stow links was lost"
  assert_contains "$TEST_ROOT/skill-directories-first.log" \
    "holds content that is not a Stow link" \
    "the kept orca-tickets directory was not reported"
}

test_existing_openclaude_config_preserved() {
  local home_dir="$TEST_ROOT/homes/existing-openclaude-config"
  local config="$home_dir/.openclaude/settings.json"
  local original="$TEST_ROOT/openclaude-settings.original"
  local physical_home

  mkdir -p -- "$(dirname -- "$config")"
  printf '%s\n' \
    '{' \
    '  "env": {},' \
    '  "model": "gpt-5.4"' \
    '}' >"$config"
  cp -p -- "$config" "$original"

  run_setup_apply "$home_dir" "$TEST_ROOT/existing-openclaude-first.log"
  run_setup_apply "$home_dir" "$TEST_ROOT/existing-openclaude-second.log"
  physical_home=$(cd -- "$home_dir" && pwd -P)

  [[ -d "$physical_home/.openclaude" && ! -L "$physical_home/.openclaude" ]] || \
    fail "existing .openclaude directory was folded or replaced"
  cmp -s "$original" "$physical_home/.openclaude/settings.json" || \
    fail "existing OpenClaude settings.json was changed"
  [[ "$physical_home/.openclaude/CLAUDE.md" \
    -ef "$FIXTURE_REPO_PHYSICAL/openclaude/.openclaude/CLAUDE.md" ]] || \
    fail "OpenClaude adapter did not coexist with the existing config"
}

test_existing_opencode_config_preserved() {
  local home_dir="$TEST_ROOT/homes/existing-opencode-config"
  local config="$home_dir/.config/opencode/opencode.jsonc"
  local original="$TEST_ROOT/opencode.jsonc.original"
  local physical_home

  mkdir -p -- "$(dirname -- "$config")"
  # The JSON key is intentionally literal, not a shell variable.
  # shellcheck disable=SC2016
  printf '%s\n' \
    '{' \
    '  "$schema": "https://opencode.ai/config.json",' \
    '  // Client-specific settings must remain machine-local.' \
    '  "share": "disabled"' \
    '}' >"$config"
  cp -p -- "$config" "$original"

  run_setup_apply "$home_dir" "$TEST_ROOT/existing-opencode-first.log"
  run_setup_apply "$home_dir" "$TEST_ROOT/existing-opencode-second.log"
  physical_home=$(cd -- "$home_dir" && pwd -P)

  [[ -d "$physical_home/.config" && ! -L "$physical_home/.config" ]] || \
    fail "existing .config directory was folded or replaced"
  [[ -d "$physical_home/.config/opencode" && ! -L "$physical_home/.config/opencode" ]] || \
    fail "existing opencode config directory was folded or replaced"
  cmp -s "$original" "$physical_home/.config/opencode/opencode.jsonc" || \
    fail "existing opencode.jsonc was changed"
  [[ "$physical_home/.config/opencode/AGENTS.md" \
    -ef "$FIXTURE_REPO_PHYSICAL/ai/.agents/AGENTS.md" ]] || \
    fail "opencode adapter did not coexist with the existing config"
}

test_real_claude_skills_refusal() {
  local home_dir="$TEST_ROOT/homes/real-claude-skills"
  local physical_home
  local log_file="$TEST_ROOT/real-claude-skills.log"

  mkdir -p -- "$home_dir/.claude/skills"
  printf '%s\n' sentinel >"$home_dir/.claude/skills/sentinel"
  if HOME="$home_dir" bash "$FIXTURE_REPO/scripts/setup-ai.sh" --apply \
    >"$log_file" 2>&1; then
    fail "setup succeeded despite a real Claude skills directory"
  fi
  physical_home=$(cd -- "$home_dir" && pwd -P)

  [[ -d "$physical_home/.claude/skills" && ! -L "$physical_home/.claude/skills" ]] || \
    fail "real Claude skills directory was replaced"
  assert_contains "$physical_home/.claude/skills/sentinel" sentinel \
    "real Claude skills directory content was changed"
  assert_contains "$log_file" "refusing to replace it automatically" \
    "real Claude skills refusal was not reported"
  assert_absent "$physical_home/.agents/AGENTS.md" \
    "Stow was applied after the Claude skills refusal"
}

test_hook_gating() {
  local home_dir="$TEST_ROOT/homes/hooks"
  local marker="$home_dir/.agents/state/language/warmup-enabled"
  local absent_marker="$home_dir/.agents/state/language/disabled"
  local output

  mkdir -p -- "$(dirname -- "$marker")"
  : >"$marker"

  if ! output=$(printf '%s' '{"source":"startup"}' | \
    HOME="$home_dir" LANGUAGE_WARMUP_MARKER="$marker" bash "$HOOK_SCRIPT"); then
    fail "startup hook failed"
  fi
  printf '%s\n' "$output" | jq -e '
    .hookSpecificOutput.hookEventName == "SessionStart" and
    (.hookSpecificOutput.additionalContext | contains("language-warmup")) and
    (.hookSpecificOutput.additionalContext |
      contains("~/.agents/skills/language-warmup/SKILL.md")) and
    (.hookSpecificOutput.additionalContext |
      contains("catalog omission alone does not mean that the skill is unavailable"))
  ' >/dev/null || fail "startup hook output was not valid injection JSON"

  if ! output=$(printf '%s' '{"source":"clear"}' | \
    HOME="$home_dir" LANGUAGE_WARMUP_MARKER="$marker" \
    bash "$SOURCE_REPO/claude/.claude/hooks/lang-warmup.sh"); then
    fail "clear hook failed through the Claude adapter"
  fi
  printf '%s\n' "$output" | jq -e \
    '.hookSpecificOutput.hookEventName == "SessionStart"' >/dev/null || \
    fail "clear hook output was not valid injection JSON"

  if ! output=$(printf '%s' '{"source":"resume"}' | \
    HOME="$home_dir" LANGUAGE_WARMUP_MARKER="$marker" bash "$HOOK_SCRIPT"); then
    fail "resume hook failed"
  fi
  assert_eq "" "$output" "resume hook was not silent"

  if ! output=$(printf '%s' '{"source":"compact"}' | \
    HOME="$home_dir" LANGUAGE_WARMUP_MARKER="$marker" \
    bash "$SOURCE_REPO/codex/.codex/hooks/lang-warmup.sh"); then
    fail "compact hook failed through the Codex adapter"
  fi
  assert_eq "" "$output" "compact hook was not silent"

  if ! output=$(printf '%s' 'not-json' | \
    HOME="$home_dir" LANGUAGE_WARMUP_MARKER="$marker" bash "$HOOK_SCRIPT"); then
    fail "invalid JSON hook input returned failure"
  fi
  assert_eq "" "$output" "invalid JSON hook input was not silent"

  if ! output=$(printf '%s' '{"source":"startup"}' | \
    HOME="$home_dir" LANGUAGE_WARMUP_MARKER="$absent_marker" bash "$HOOK_SCRIPT"); then
    fail "absent-marker hook returned failure"
  fi
  assert_eq "" "$output" "hook ran without the warm-up marker"
}

test_folded_claude_root_preflight() {
  local home_dir="$TEST_ROOT/homes/folded-claude-root"
  local physical_home
  local package="$FIXTURE_REPO_PHYSICAL/claude/.claude"
  local sentinel="$package/history.jsonl"
  local sentinel_copy="$TEST_ROOT/folded-root-sentinel.original"
  local log_file="$TEST_ROOT/folded-claude-root.log"
  local link_target
  local package_hash

  mkdir -p -- "$home_dir"
  printf '%s\n' '{"runtime":"must remain outside Git"}' >"$sentinel"
  cp -p -- "$sentinel" "$sentinel_copy"
  ln -s -- "$package" "$home_dir/.claude"
  physical_home=$(cd -- "$home_dir" && pwd -P)
  link_target=$(readlink "$physical_home/.claude")
  package_hash=$(tree_hash "$package")

  if HOME="$home_dir" bash "$FIXTURE_REPO/scripts/setup-ai.sh" --apply \
    >"$log_file" 2>&1; then
    fail "setup succeeded with a folded Claude package root"
  fi

  [[ -L "$physical_home/.claude" ]] || \
    fail "folded Claude root symlink was replaced"
  assert_eq "$link_target" "$(readlink "$physical_home/.claude")" \
    "folded Claude root link target changed"
  cmp -s "$sentinel_copy" "$sentinel" || \
    fail "runtime sentinel in the Claude package changed"
  assert_eq "$package_hash" "$(tree_hash "$package")" \
    "fixture Claude package changed after preflight refusal"
  assert_absent "$physical_home/.agents" \
    "neutral HOME state was created before folded-root refusal"
  assert_contains "$log_file" "is a folded Stow link into the Claude package" \
    "folded Claude root warning was not reported"
  assert_contains "$log_file" \
    "Refusing to write through it because that would place runtime state in Git" \
    "folded Claude root safety reason was not reported"
}

test_unexpected_package_source_preflight() {
  local home_dir="$TEST_ROOT/homes/unexpected-package-source"
  local physical_home
  local package="$FIXTURE_REPO_PHYSICAL/claude/.claude"
  local sentinel="$package/history.jsonl"
  local sentinel_copy="$TEST_ROOT/unexpected-sentinel.original"
  local log_file="$TEST_ROOT/unexpected-package-source.log"
  local package_hash

  mkdir -p -- "$home_dir"
  printf '%s\n' '{"runtime":"must remain outside Git"}' >"$sentinel"
  cp -p -- "$sentinel" "$sentinel_copy"
  package_hash=$(tree_hash "$package")
  physical_home=$(cd -- "$home_dir" && pwd -P)

  if HOME="$home_dir" bash "$FIXTURE_REPO/scripts/setup-ai.sh" --apply \
    >"$log_file" 2>&1; then
    fail "setup succeeded with unexpected Claude package content"
  fi

  cmp -s "$sentinel_copy" "$sentinel" || \
    fail "unexpected package-source preflight changed the runtime sentinel"
  assert_eq "$package_hash" "$(tree_hash "$package")" \
    "unexpected package-source preflight changed the fixture package"
  assert_absent "$physical_home/.agents" \
    "neutral HOME state was created before source allowlist refusal"
  assert_contains "$log_file" \
    "Unexpected entry in the claude Stow package: $sentinel" \
    "unexpected Claude package entry warning was not reported"
  assert_contains "$log_file" \
    "Refusing to Stow package content outside the managed adapter allowlist" \
    "source allowlist refusal was not reported"
}

TEST_NUMBER=0
CURRENT_TEST=setup
prepare_fixture_repo
FIXTURE_REPO_PHYSICAL="$(cd -- "$FIXTURE_REPO" && pwd -P)"
readonly FIXTURE_REPO_PHYSICAL

run_test() {
  local description="$1"
  local test_function="$2"

  TEST_NUMBER=$((TEST_NUMBER + 1))
  CURRENT_TEST="$description"
  "$test_function"
  printf 'ok %s - %s\n' "$TEST_NUMBER" "$description"
}

run_test "empty HOME apply is physically idempotent" test_empty_home_idempotency
run_test "existing Claude settings and Codex hooks are preserved" test_existing_claude_settings_preserved
run_test "Stow links to machine-local files become copies" test_managed_links_become_machine_local
run_test "per-file skill links become directory links, mixed directories are kept" test_skill_directories_replace_per_file_links
run_test "existing OpenClaude config is preserved" test_existing_openclaude_config_preserved
run_test "existing opencode config is preserved" test_existing_opencode_config_preserved
run_test "real Claude skills directory is refused" test_real_claude_skills_refusal
run_test "warm-up hook is marker and event gated" test_hook_gating
run_test "folded Claude root is refused before migration" test_folded_claude_root_preflight
run_test "unexpected Stow package content is refused" test_unexpected_package_source_preflight

printf '1..%s\n' "$TEST_NUMBER"
