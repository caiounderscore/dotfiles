#!/usr/bin/env bash
# Purpose: safely link shared AI instructions, portable skills,
# and the Claude, Codex, OpenClaude, and opencode adapters into their canonical GNU Stow layout.
# The default mode is read-only; filesystem changes require an explicit --apply.
set -Eeuo pipefail

readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
readonly REPO_DIR="$(cd -- "$SCRIPT_DIR/.." && pwd -P)"
readonly HOME_DIR="$(cd -- "${HOME:?HOME must be set}" && pwd -P)"
readonly LEGACY_SKILLS="$HOME_DIR/.agent/skills"
readonly CANONICAL_SKILLS="$HOME_DIR/.agents/skills"
readonly MANAGED_SKILLS="$REPO_DIR/ai/.agents/skills"
# Clients and tools such as Orca rewrite these at runtime, so they stay machine-local and are only seeded.
readonly CLAUDE_SETTINGS_IGNORE='\.claude/settings\.json'
readonly CODEX_HOOKS_IGNORE='\.codex/hooks\.json'

apply=false
backup_dir=""
timestamp="$(date -u +%Y%m%dT%H%M%SZ)"

usage() {
  cat <<'EOF'
Usage: scripts/setup-ai.sh [--apply]

Safely link shared AI configuration into the canonical ~/.agents layout
while preserving existing files and rollback data.

Without --apply, preview the links and simulate Stow.
With --apply, perform only the previewed non-destructive links.
EOF
}

while (($# > 0)); do
  case "$1" in
    --apply) apply=true ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      printf 'setup-ai: unknown argument: %s\n' "$1" >&2
      usage >&2
      exit 2
      ;;
  esac
  shift
done

log() {
  printf '[ai-setup] %s\n' "$*"
}

warn() {
  printf '[ai-setup] WARNING: %s\n' "$*" >&2
}

require_command() {
  command -v "$1" >/dev/null 2>&1 || {
    printf 'setup-ai: required command not found: %s\n' "$1" >&2
    exit 1
  }
}

for command_name in cp find stow; do
  require_command "$command_name"
done

preview_stow() {
  log "GNU Stow simulation for ai, claude, codex, openclaude, and opencode:"
  stow --simulate --verbose=2 --no-folding \
    --ignore="$CLAUDE_SETTINGS_IGNORE" --ignore="$CODEX_HOOKS_IGNORE" \
    --dir="$REPO_DIR" --target="$HOME_DIR" ai claude codex openclaude opencode
}

ensure_backup_dir() {
  local candidate

  if [[ -z "$backup_dir" ]]; then
    candidate="$HOME_DIR/.agents/state/backups/ai-migration-$timestamp"
    if [[ -e "$candidate" || -L "$candidate" ]]; then
      backup_dir=$(mktemp -d "$candidate.XXXXXX")
    else
      backup_dir="$candidate"
      mkdir -p -- "$backup_dir"
    fi
  fi
}

normalize_absolute_path() {
  local path="$1"
  local part
  local result="/"
  local -a input_parts=()
  local -a output_parts=()

  [[ "$path" == /* ]] || return 1
  IFS='/' read -r -a input_parts <<<"$path"
  for part in "${input_parts[@]}"; do
    case "$part" in
      ''|.) ;;
      ..)
        if ((${#output_parts[@]} > 0)); then
          unset "output_parts[$((${#output_parts[@]} - 1))]"
        fi
        ;;
      *) output_parts+=("$part") ;;
    esac
  done

  for part in "${output_parts[@]}"; do
    if [[ "$result" == / ]]; then
      result+="$part"
    else
      result+="/$part"
    fi
  done
  printf '%s\n' "$result"
}

canonical_path() {
  local path
  local parent

  path=$(normalize_absolute_path "$1")
  if [[ -d "$path" ]]; then
    (cd -- "$path" && pwd -P)
  elif [[ -e "$path" ]]; then
    parent=$(cd -- "$(dirname -- "$path")" && pwd -P)
    printf '%s/%s\n' "$parent" "$(basename -- "$path")"
  else
    printf '%s\n' "$path"
  fi
}

symlink_target_path() {
  local path="$1"
  local link_target

  [[ -L "$path" ]] || return 1
  link_target=$(readlink "$path")
  if [[ "$link_target" == /* ]]; then
    canonical_path "$link_target"
  else
    canonical_path "$(dirname -- "$path")/$link_target"
  fi
}

replace_symlink_with_backup() {
  local path="$1"
  local new_target="$2"
  local label="$3"
  local saved

  ensure_backup_dir
  saved="$backup_dir/$label"
  mkdir -p -- "$(dirname -- "$saved")"
  mv -- "$path" "$saved"
  if ! ln -s -- "$new_target" "$path"; then
    mv -- "$saved" "$path"
    return 1
  fi
  log "Backed up $path -> $saved"
  log "Linked $path -> $new_target"
}

point_claude_to_canonical_skills() {
  local path="$HOME_DIR/.claude/skills"
  local resolved=""

  if [[ -L "$path" ]]; then
    resolved=$(symlink_target_path "$path")
  fi

  if [[ "$resolved" == "$CANONICAL_SKILLS" ]]; then
    log "Claude skill root already resolves to $CANONICAL_SKILLS"
    return 0
  fi

  if [[ -e "$path" && ! -L "$path" ]]; then
    warn "$path is a real file or directory; refusing to replace it automatically"
    return 1
  fi

  if [[ "$apply" == true ]]; then
    mkdir -p -- "$HOME_DIR/.claude" "$CANONICAL_SKILLS"
    if [[ -L "$path" ]]; then
      replace_symlink_with_backup "$path" "$CANONICAL_SKILLS" "claude/skills"
    else
      ln -s -- "$CANONICAL_SKILLS" "$path"
      log "Linked $path -> $CANONICAL_SKILLS"
    fi
  elif [[ -L "$path" ]]; then
    log "Would back up $path and relink it to $CANONICAL_SKILLS"
  else
    log "Would link $path -> $CANONICAL_SKILLS"
  fi
}

point_legacy_to_canonical_skills() {
  local path="$LEGACY_SKILLS"
  local resolved=""
  local saved

  if [[ -L "$path" ]]; then
    resolved=$(symlink_target_path "$path")
  fi

  if [[ "$resolved" == "$CANONICAL_SKILLS" ]]; then
    log "Legacy skill root already resolves to $CANONICAL_SKILLS"
    return 0
  fi

  if [[ -e "$path" && ! -d "$path" && ! -L "$path" ]]; then
    warn "$path is not a directory or symlink; refusing to replace it"
    return 1
  fi

  if [[ "$apply" == true ]]; then
    mkdir -p -- "$HOME_DIR/.agent" "$CANONICAL_SKILLS"
    if [[ -e "$path" || -L "$path" ]]; then
      ensure_backup_dir
      saved="$backup_dir/legacy-agent/skills"
      mkdir -p -- "$(dirname -- "$saved")"
      mv -- "$path" "$saved"
      if ! ln -s -- "$CANONICAL_SKILLS" "$path"; then
        mv -- "$saved" "$path"
        return 1
      fi
      log "Backed up legacy skill root $path -> $saved"
    else
      ln -s -- "$CANONICAL_SKILLS" "$path"
    fi
    log "Linked $path -> $CANONICAL_SKILLS"
  elif [[ -e "$path" || -L "$path" ]]; then
    log "Would back up the legacy skill root and link $path -> $CANONICAL_SKILLS"
  else
    log "Would link $path -> $CANONICAL_SKILLS"
  fi
}

refuse_folded_root() {
  local path="$1"
  local managed="$2"
  local label="$3"
  local resolved

  [[ -L "$path" && -d "$path" ]] || return 0
  resolved=$(cd -- "$path" && pwd -P)
  [[ "$resolved" == "$managed" ]] || return 0

  warn "$path is a folded Stow link into the $label package: $managed"
  warn "Refusing to write through it because that would place runtime state in Git"
  warn "Back up runtime-only entries, unfold the package with Stow, then rerun this script"
  return 1
}

refuse_folded_roots() {
  refuse_folded_root "$HOME_DIR/.agents" "$REPO_DIR/ai/.agents" "shared AI"
  refuse_folded_root "$HOME_DIR/.claude" "$REPO_DIR/claude/.claude" "Claude"
  refuse_folded_root "$HOME_DIR/.codex" "$REPO_DIR/codex/.codex" "Codex"
  refuse_folded_root "$HOME_DIR/.openclaude" "$REPO_DIR/openclaude/.openclaude" "OpenClaude"
  refuse_folded_root "$HOME_DIR/.config" "$REPO_DIR/opencode/.config" "opencode"
  refuse_folded_root "$HOME_DIR/.config/opencode" "$REPO_DIR/opencode/.config/opencode" "opencode"
}

validate_stow_package_sources() {
  local package
  local root
  local entry
  local relative
  local invalid=false

  for package in ai claude codex openclaude opencode; do
    root="$REPO_DIR/$package"
    while IFS= read -r entry; do
      relative="${entry#"$root/"}"
      case "$package:$relative" in
        ai:.agents|ai:.agents/AGENTS.md|ai:.agents/skills|ai:.agents/skills/*)
          if [[ "$relative" != ".agents/skills/.antigravity-install-manifest.json" ]]; then
            continue
          fi
          ;;
        claude:.claude|claude:.claude/CLAUDE.md|claude:.claude/settings.json|claude:.claude/hooks|claude:.claude/hooks/lang-warmup.sh|claude:.claude/hooks/session-health.sh|claude:.claude/agents|claude:.claude/agents/*.md)
          continue
          ;;
        codex:.codex|codex:.codex/AGENTS.md|codex:.codex/agents|codex:.codex/agents/*.toml|codex:.codex/hooks.json|codex:.codex/hooks|codex:.codex/hooks/lang-warmup.sh|codex:.codex/hooks/turn-complete-sound.sh|codex:.codex/mcp-profiles|codex:.codex/mcp-profiles/kubernetes-safe.toml|codex:.codex/skills|codex:.codex/skills/tuicr-review)
          continue
          ;;
        openclaude:.openclaude|openclaude:.openclaude/CLAUDE.md)
          continue
          ;;
        opencode:.config|opencode:.config/opencode|opencode:.config/opencode/AGENTS.md)
          continue
          ;;
      esac
      warn "Unexpected entry in the $package Stow package: $entry"
      invalid=true
    done < <(find "$root" -mindepth 1 -print)
  done

  if [[ "$invalid" == true ]]; then
    warn "Refusing to Stow package content outside the managed adapter allowlist"
    return 1
  fi
}

relative_path() {
  local from="$1"
  local to="$2"
  local up=""

  while [[ "$from" != / && "$to" != "$from" && "$to" != "$from"/* ]]; do
    from=$(dirname -- "$from")
    up+="../"
  done
  if [[ "$from" == / ]]; then
    printf '%s%s\n' "$up" "${to#/}"
  else
    printf '%s%s\n' "$up" "${to#"$from"/}"
  fi
}

holds_only_links_into() {
  local target="$1"
  local source="$2"
  local entry

  while IFS= read -r -d '' entry; do
    [[ -d "$entry" && ! -L "$entry" ]] && continue
    [[ -L "$entry" ]] || return 1
    [[ "$(symlink_target_path "$entry")" == "$source/${entry#"$target/"}" ]] || return 1
  done < <(find "$target" -mindepth 1 -print0)
}

# Codex skips a skill whose SKILL.md is a symlink, so each repository skill is linked as a whole
# directory. Stow treats such a link into its package as already stowed, and --no-folding keeps the
# shared roots real directories.
link_managed_skill_directories() {
  local source
  local name
  local target
  local link
  local saved

  for source in "$MANAGED_SKILLS"/*; do
    [[ -f "$source/SKILL.md" && ! -L "$source" ]] || continue
    saved=""
    name=$(basename -- "$source")
    target="$CANONICAL_SKILLS/$name"
    link=$(relative_path "$CANONICAL_SKILLS" "$source")

    if [[ -L "$target" ]]; then
      [[ "$(symlink_target_path "$target")" == "$source" ]] && continue
      warn "$target links elsewhere ($(readlink "$target")); leaving it"
      continue
    fi
    if [[ -e "$target" ]] && ! { [[ -d "$target" ]] && holds_only_links_into "$target" "$source"; }; then
      warn "$target holds content that is not a Stow link into $source; leaving it, so Codex will not load $name"
      continue
    fi

    if [[ "$apply" != true ]]; then
      log "Would link the skill directory $target -> $link"
      continue
    fi
    mkdir -p -- "$CANONICAL_SKILLS"
    if [[ -e "$target" ]]; then
      ensure_backup_dir
      saved="$backup_dir/skills/$name"
      mkdir -p -- "$(dirname -- "$saved")"
      mv -- "$target" "$saved"
      log "Backed up the per-file Stow links $target -> $saved"
    fi
    if ! ln -s -- "$link" "$target"; then
      [[ -z "$saved" ]] || mv -- "$saved" "$target"
      return 1
    fi
    log "Linked the skill directory $target -> $link"
  done
}

apply_stow() {
  log "Applying ai, claude, codex, openclaude, and opencode Stow packages"
  stow --verbose=1 --no-folding \
    --ignore="$CLAUDE_SETTINGS_IGNORE" --ignore="$CODEX_HOOKS_IGNORE" \
    --dir="$REPO_DIR" --target="$HOME_DIR" ai claude codex openclaude opencode
}

seed_machine_local_file() {
  local package="$1"
  local relative="$2"
  local source="$REPO_DIR/$package/$relative"
  local target="$HOME_DIR/$relative"

  # An older setup linked this file into Git, so runtime writes landed in the repository.
  if [[ -L "$target" && "$target" -ef "$source" ]]; then
    if [[ "$apply" == true ]]; then
      cp -p -- "$source" "$target.seed.$$"
      mv -f -- "$target.seed.$$" "$target"
      log "Replaced the Stow link $target with a machine-local copy"
    else
      log "Would replace the Stow link $target with a machine-local copy"
    fi
    return 0
  fi

  [[ -e "$target" || -L "$target" ]] && return 0
  if [[ "$apply" == true ]]; then
    mkdir -p -- "$(dirname -- "$target")"
    cp -p -- "$source" "$target"
    log "Seeded machine-local $target from the tracked baseline"
  else
    log "Would seed machine-local $target from the tracked baseline"
  fi
}

refuse_folded_roots
validate_stow_package_sources
preview_stow
point_legacy_to_canonical_skills
point_claude_to_canonical_skills
seed_machine_local_file claude .claude/settings.json
seed_machine_local_file codex .codex/hooks.json

link_managed_skill_directories

if [[ "$apply" == true ]]; then
  apply_stow
  if [[ -n "$backup_dir" ]]; then
    log "Backups created under $backup_dir"
  fi
else
  log "Dry run complete; no HOME paths were changed. Re-run with --apply after review."
fi
