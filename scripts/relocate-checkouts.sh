#!/usr/bin/env bash
# Relocate a directory of Git checkouts and repair their worktree links.
# Default is a read-only preview; --apply moves with a single `mv`.
set -Eeuo pipefail

usage() {
  printf 'Usage: %s [--apply] [--workspaces <dir>] <source-dir> <destination-dir>\n' "${0##*/}" >&2
  printf '  Both directories must be absolute. --workspaces defaults to HOME/workspaces.\n' >&2
}

die() {
  printf 'relocate-checkouts: %s\n' "$*" >&2
  exit 1
}

apply=0
workspaces="${HOME:-}/workspaces"
args=()
while (($#)); do
  case "$1" in
    --apply) apply=1 ;;
    --workspaces)
      (($# >= 2)) || { usage; exit 2; }
      workspaces="$2"
      shift
      ;;
    -h | --help) usage; exit 0 ;;
    --) shift; args+=("$@"); break ;;
    -*) usage; die "unknown option: $1" ;;
    *) args+=("$1") ;;
  esac
  shift
done
((${#args[@]} == 2)) || { usage; exit 2; }

for cmd in git find grep stat awk sort; do
  command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
done

# Absolute, no trailing slash, no dot components, not a dangerous root.
normalize() {
  local p="$1" label="$2"
  [[ -n "$p" ]] || die "$label is empty"
  [[ "$p" == /* ]] || die "$label must be an absolute path: $p"
  while [[ "$p" != / && "$p" == */ ]]; do p="${p%/}"; done
  [[ "$p" != */./* && "$p" != */../* && "$p" != */. && "$p" != */.. ]] ||
    die "$label must not contain . or .. components: $p"
  [[ "$p" != *//* ]] || die "$label must not contain empty components: $p"
  [[ "$p" != / ]] || die "$label must not be /"
  [[ -z "${HOME:-}" || "$p" != "${HOME%/}" ]] || die "$label must not be \$HOME"
  printf '%s' "$p"
}

src=$(normalize "${args[0]}" source)
dst=$(normalize "${args[1]}" destination)
workspaces=$(normalize "$workspaces" workspaces)

[[ "$src" != "$dst" ]] || die "source and destination are the same"
[[ "$dst" != "$src"/* ]] || die "destination is inside the source"
[[ "$src" != "$dst"/* ]] || die "source is inside the destination"
[[ -d "$src" ]] || die "source is not a directory: $src"

# No symlink among the existing components of a path.
check_no_symlinks() {
  local p="$1" label="$2" cur="" part
  local -a parts
  IFS=/ read -r -a parts <<<"$p"
  for part in "${parts[@]}"; do
    [[ -n "$part" ]] || continue
    cur+="/$part"
    [[ -e "$cur" || -L "$cur" ]] || return 0
    [[ ! -L "$cur" ]] || die "$label path crosses a symlink: $cur"
  done
}
check_no_symlinks "$src" source
check_no_symlinks "$dst" destination

device() { stat -f %d -- "$1" 2>/dev/null || stat -c %d -- "$1"; }

# shortcut: checkouts are found up to 4 levels deep; raise -maxdepth for deeper trees.
checkouts=()
while IFS= read -r -d '' g; do
  checkouts+=("${g%/.git}")
done < <(find "$src" -maxdepth 4 -name .git -type d -prune -print0 | sort -z)
((${#checkouts[@]})) || die "no Git checkouts found under $src"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/relocate-checkouts.XXXXXX")
# shellcheck disable=SC2329 # invoked through trap
cleanup() { [[ "$tmp" == */relocate-checkouts.* ]] && rm -r -- "$tmp"; }
trap cleanup EXIT

# Snapshot of one checkout with every path rewritten from $src to $dst, so a
# before-snapshot taken at the old path compares with an after-snapshot at the new one.
snapshot() {
  local dir="$1" line
  {
    printf 'branch: %s\n' "$(git -C "$dir" symbolic-ref --short -q HEAD || echo DETACHED)"
    printf '== branches\n'
    git -C "$dir" for-each-ref --format='%(refname) %(objectname)' refs/heads
    printf '== status\n'
    git -C "$dir" status --porcelain
    printf '== worktrees\n'
    git -C "$dir" worktree list --porcelain
  } | while IFS= read -r line; do printf '%s\n' "${line//"$src"/$dst}"; done
}

# Linked worktree paths of a checkout, excluding the checkout itself.
linked_worktrees() {
  git -C "$1" worktree list --porcelain | awk -v self="$1" '
    $1 == "worktree" { p = substr($0, 10); if (p != self) print p }'
}

printf 'Source:      %s\nDestination: %s\n\n' "$src" "$dst"
i=0
for co in "${checkouts[@]}"; do
  i=$((i + 1))
  snapshot "$co" >"$tmp/before.$i"
  linked_worktrees "$co" >"$tmp/wts.$i"
  printf 'Checkout %s\n  from: %s\n  to:   %s\n' "$i" "$co" "${dst}${co#"$src"}"
  printf '  branch: %s\n' "$(git -C "$co" symbolic-ref --short -q HEAD || echo DETACHED)"
  printf '  dirty tracked files: %s, untracked files: %s\n' \
    "$(git -C "$co" status --porcelain | { grep -vc '^??' || true; })" \
    "$(git -C "$co" status --porcelain | { grep -c '^??' || true; })"
  while IFS= read -r wt; do
    [[ -n "$wt" ]] || continue
    where=outside
    [[ "$wt" == "$src"/* ]] && where=inside
    printf '  linked worktree (%s the moved tree): %s\n' "$where" "$wt"
  done <"$tmp/wts.$i"
done

printf '\nReferences to the old path that need updating:\n'
refs=0
i=0
for co in "${checkouts[@]}"; do
  i=$((i + 1))
  for f in "$co/.git/config" "$co"/.git/worktrees/*/gitdir; do
    [[ -f "$f" ]] || continue
    if grep -qF -- "$src" "$f"; then
      printf '  [absolute path inside .git, repaired by git worktree repair or manual] %s\n' "$f"
      refs=$((refs + 1))
    fi
  done
  while IFS= read -r wt; do
    [[ -n "$wt" ]] || continue
    printf '  [worktree .git pointer, repaired by git worktree repair] %s/.git\n' "$wt"
    refs=$((refs + 1))
  done <"$tmp/wts.$i"
done
if [[ -d "$workspaces" ]]; then
  while IFS= read -r f; do
    printf '  [task workspace file, left as is, needs a manual update] %s\n' "$f"
    refs=$((refs + 1))
  done < <(grep -rlF --include=.task-workspace.json --include=AGENTS.md -- "$src" "$workspaces" 2>/dev/null || true)
else
  printf '  (workspaces directory not found: %s)\n' "$workspaces"
fi
((refs)) || printf '  none found\n'

if ((!apply)); then
  printf '\nPreview only; nothing was changed. Re-run with --apply to move.\n'
  exit 0
fi

# Preconditions, all checked before any file moves.
if [[ -e "$dst" || -L "$dst" ]]; then
  [[ -d "$dst" ]] || die "destination exists and is not a directory: $dst"
  [[ -z "$(find "$dst" -mindepth 1 -maxdepth 1 -print -quit)" ]] ||
    die "destination is occupied, nothing moved: $dst"
fi
anc="${dst%/*}"
while [[ -n "$anc" && ! -d "$anc" ]]; do anc="${anc%/*}"; done
[[ -n "$anc" ]] || anc=/
[[ "$(device "$src")" == "$(device "$anc")" ]] ||
  die "source and destination are on different filesystems; refusing a copy fallback"

if [[ -d "$dst" ]]; then rmdir -- "$dst"; else mkdir -p -- "${dst%/*}"; fi
mv -- "$src" "$dst"
printf '\nMoved %s -> %s\n' "$src" "$dst"

rc=0
i=0
for co in "${checkouts[@]}"; do
  i=$((i + 1))
  new="${dst}${co#"$src"}"
  wts=()
  while IFS= read -r wt; do
    [[ -n "$wt" ]] || continue
    if [[ "$wt" == "$src"/* ]]; then wts+=("${dst}${wt#"$src"}"); else wts+=("$wt"); fi
  done <"$tmp/wts.$i"
  if ((${#wts[@]})); then
    git -C "$new" worktree repair "${wts[@]}" || { printf 'FAIL: worktree repair: %s\n' "$new" >&2; rc=1; }
    for wt in "${wts[@]}"; do
      git -C "$wt" status --porcelain >/dev/null 2>&1 ||
        { printf 'FAIL: worktree not usable: %s\n' "$wt" >&2; rc=1; }
    done
  fi
  snapshot "$new" >"$tmp/after.$i"
  if diff -u "$tmp/before.$i" "$tmp/after.$i" >"$tmp/diff.$i"; then
    printf 'OK   %s\n' "$new"
  else
    printf 'DIFF %s\n' "$new" >&2
    cat "$tmp/diff.$i" >&2
    rc=1
  fi
done
((rc == 0)) || printf 'relocate-checkouts: verification found differences\n' >&2
exit "$rc"
