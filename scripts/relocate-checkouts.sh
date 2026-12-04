#!/usr/bin/env bash
# Relocate a directory of Git checkouts and repair their worktree links.
# Default is a read-only preview; --apply moves with a single `mv` after every
# precondition holds, keeps a rollback record, repairs links and verifies state.
# Written for bash 3.2 (macOS): no mapfile, no associative arrays.
set -Eeuo pipefail

usage() {
  printf 'Usage: %s [--apply] [--allow-external-worktrees] [--workspaces <dir>] <source-dir> <destination-dir>\n' "${0##*/}" >&2
  printf '  Both directories must be absolute. --workspaces defaults to HOME/workspaces.\n' >&2
}

die() {
  printf 'relocate-checkouts: %s\n' "$*" >&2
  exit 1
}

apply=0
allow_external=0
workspaces="${HOME:-}/workspaces"
args=()
while (($#)); do
  case "$1" in
    --apply) apply=1 ;;
    --allow-external-worktrees) allow_external=1 ;;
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
[[ -n "${HOME:-}" ]] || die "HOME is not set"

for cmd in git find grep stat sort diff mktemp date; do
  command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
done

# Every git call goes through one wrapper: no repository-controlled fsmonitor or hooks, no index writes.
export GIT_OPTIONAL_LOCKS=0
G() { git -c core.fsmonitor=false -c core.hooksPath=/dev/null "$@"; }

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
  [[ "$p" != "${HOME%/}" ]] || die "$label must not be \$HOME"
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

# Prefix-aware rewrite of one path from the source tree to the destination tree.
rw() {
  case "$1" in
    "$src") printf '%s' "$dst" ;;
    "$src"/*) printf '%s' "$dst${1#"$src"}" ;;
    *) printf '%s' "$1" ;;
  esac
}
in_src() { [[ "$1" == "$src" || "$1" == "$src"/* ]]; }
in_workspaces() { [[ "$1" == "$workspaces" || "$1" == "$workspaces"/* ]]; }

# BSD stat uses -f, GNU stat uses -c (GNU -f means filesystem status).
device() {
  if stat --version >/dev/null 2>&1; then stat -c %d -- "$1"; else stat -f %d -- "$1"; fi
}

tmp=$(mktemp -d "${TMPDIR:-/tmp}/relocate-checkouts.XXXXXX")
rollback_base="$HOME/.local/state/relocate-checkouts"
rb=""
moved=0
verified=0
# shellcheck disable=SC2329 # invoked through trap
on_exit() {
  local rc=$?
  trap - EXIT
  if ((moved && !verified)) && [[ -n "$rb" ]]; then
    printf 'relocate-checkouts: the tree may have moved; to undo run: bash %q\n' "$rb/rollback.sh" >&2
  elif ((!moved)) && [[ "$rb" == "$rollback_base"/rollback-* && -d "$rb" ]]; then
    rm -r -- "$rb"
  fi
  [[ "$tmp" == */relocate-checkouts.* ]] && rm -r -- "$tmp"
  exit "$rc"
}
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

blockers=()
block() { blockers+=("$1"); }
# The rollback record and the temp files must stay put while the source moves.
# Compared by physical path too: a symlinked ~/.local/state or TMPDIR may point into the source.
phys() {
  local p="$1" tail=""
  while [[ ! -d "$p" && "$p" != / ]]; do tail="/${p##*/}$tail"; p="${p%/*}"; [[ -n "$p" ]] || p=/; done
  printf '%s%s' "$(cd -P -- "$p" && pwd -P)" "$tail"
}
for keep in "$rollback_base" "${HOME%/}" "$tmp" "$(phys "$rollback_base")" "$(phys "$tmp")"; do
  ! in_src "$keep" || block "source contains $keep, which must not move with it"
done

# ---------------------------------------------------------------- discovery
: >"$tmp/mains"
add_main() { grep -qxF -- "$1" "$tmp/mains" || printf '%s\n' "$1" >>"$tmp/mains"; }

# Each scan runs as its own statement: inside a process substitution a find error (an unreadable directory that
# hides another checkout) would be ignored.
find "$src" -name .git -prune -print0 >"$tmp/found-git" || die "cannot scan $src completely for Git checkouts, nothing moved"
while IFS= read -r -d '' g; do
  dir="${g%/.git}"
  if [[ -d "$g" && ! -L "$g" ]]; then
    add_main "$dir"
  else
    gd=$(G -C "$dir" rev-parse --path-format=absolute --git-dir 2>/dev/null) || gd=""
    cd_=$(G -C "$dir" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || cd_=""
    if [[ -z "$gd" || -z "$cd_" ]]; then
      block "cannot read Git metadata, cannot repair or verify: $dir"
    elif [[ "$gd" == "$cd_" ]]; then
      block "submodule or other unsupported .git file, cannot repair or verify: $dir"
    elif [[ "$cd_" == */.git && -d "$cd_" ]]; then
      add_main "${cd_%/.git}"
    else
      block "linked worktree of a bare or unusual repository, cannot repair or verify: $dir"
    fi
  fi
done < <(sort -z "$tmp/found-git")

# Bare repositories hold no .git entry: an objects directory next to HEAD and refs.
find "$src" -name .git -prune -o -name objects -type d -prune -print0 >"$tmp/found-objects" ||
  die "cannot scan $src completely for bare repositories, nothing moved"
while IFS= read -r -d '' o; do
  dir="${o%/objects}"
  if [[ -f "$dir/HEAD" && -d "$dir/refs" ]]; then
    block "bare repository, cannot repair or verify: $dir"
  fi
done < <(sort -z "$tmp/found-objects")

[[ -s "$tmp/mains" ]] || [[ ${#blockers[@]} -gt 0 ]] || die "no Git checkouts found under $src"

# ---------------------------------------------------------------- inventory
: >"$tmp/units"
add_unit() { grep -qxF -- "$1" "$tmp/units" || printf '%s\n' "$1" >>"$tmp/units"; }
: >"$tmp/external"
: >"$tmp/prunable"
sep=$'\037'

# wt_list <main> <out>: one line per linked registration, path SEP prunable SEP locked.
wt_list() {
  local rec path="" pr=0 lk=0 first=1 have=0
  G -C "$1" worktree list --porcelain -z >"$tmp/wl" || return 1
  : >"$2"
  while IFS= read -r -d '' rec; do
    case "$rec" in
      "worktree "*)
        if ((have && !first)); then printf '%s%s%s%s%s\n' "$path" "$sep" "$pr" "$sep" "$lk" >>"$2"; fi
        if ((have)); then first=0; fi
        path="${rec#worktree }"; pr=0; lk=0; have=1
        ;;
      prunable*) pr=1 ;;
      locked*) lk=1 ;;
    esac
  done <"$tmp/wl"
  if ((have && !first)); then printf '%s%s%s%s%s\n' "$path" "$sep" "$pr" "$sep" "$lk" >>"$2"; fi
  return 0
}

# snapshot <dir> <out>: branch, branches, status and worktree list, paths rewritten
# to the destination so before and after compare. Prunable registrations are left out.
snapshot() {
  local dir="$1" out="$2" rec b blk="" skip=0
  G -C "$dir" rev-parse --git-dir >/dev/null || return 1
  b=$(G -C "$dir" symbolic-ref --short -q HEAD) || b=DETACHED
  printf 'branch: %s\n== branches\n' "$b" >"$out" || return 1
  G -C "$dir" for-each-ref --format='%(refname) %(objectname)' refs/heads >>"$out" || return 1
  printf '== status\n' >>"$out" || return 1
  G -C "$dir" status --porcelain >>"$out" || return 1
  printf '== worktrees\n' >>"$out" || return 1
  G -C "$dir" worktree list --porcelain -z >"$tmp/snap.wl" || return 1
  while IFS= read -r -d '' rec; do
    case "$rec" in
      "") if ((!skip)) && [[ -n "$blk" ]]; then printf '%s' "$blk" >>"$out"; fi; blk=""; skip=0 ;;
      prunable*) skip=1 ;;
      "worktree "*) blk="${blk}worktree $(rw "${rec#worktree }")"$'\n' ;;
      *) blk="${blk}${rec}"$'\n' ;;
    esac
  done <"$tmp/snap.wl"
  if ((!skip)) && [[ -n "$blk" ]]; then printf '%s' "$blk" >>"$out"; fi
  return 0
}

k=0
while IFS= read -r m; do
  k=$((k + 1))
  add_unit "$m"
  : >"$tmp/repair.$k"
  if ! wt_list "$m" "$tmp/wt.$k"; then
    block "cannot list worktrees, cannot repair or verify: $m"
    : >"$tmp/wt.$k"
  fi
  while IFS="$sep" read -r p pr lk; do
    [[ -n "$p" ]] || continue
    if [[ "$pr" == 1 ]]; then
      printf '%s\n' "$p (registered by $m)" >>"$tmp/prunable"
      continue
    fi
    add_unit "$p"
    if in_src "$m" || in_src "$p"; then
      printf '%s\n' "$p" >>"$tmp/repair.$k"
      if ! in_src "$p" && ! in_workspaces "$p"; then
        printf '%s\n' "$p" >>"$tmp/external"
      fi
    fi
  done <"$tmp/wt.$k"
done <"$tmp/mains"

n=0
while IFS= read -r u; do
  n=$((n + 1))
  snapshot "$u" "$tmp/before.$n" || block "cannot inventory, cannot verify: $u"
done <"$tmp/units"

# ---------------------------------------------------------------- preview
printf 'Source:      %s\nDestination: %s\n' "$src" "$dst"
printf 'Rollback record (apply only): %s/rollback-<timestamp>-<pid>/rollback.sh\n\n' "$rollback_base"

k=0
while IFS= read -r m; do
  k=$((k + 1))
  if in_src "$m"; then
    printf 'Checkout %s\n  from: %s\n  to:   %s\n' "$k" "$m" "$(rw "$m")"
  else
    printf 'Checkout %s (outside the moved tree, stays; owns worktrees inside it)\n  at:   %s\n' "$k" "$m"
  fi
  b=$(G -C "$m" symbolic-ref --short -q HEAD) || b=DETACHED
  printf '  branch: %s\n' "$b"
  printf '  dirty tracked files: %s, untracked files: %s\n' \
    "$(G -C "$m" status --porcelain | { grep -vc '^??' || true; })" \
    "$(G -C "$m" status --porcelain | { grep -c '^??' || true; })"
  while IFS="$sep" read -r p pr lk; do
    [[ -n "$p" ]] || continue
    where=outside
    in_src "$p" && where=inside
    note=""
    [[ "$lk" == 1 ]] && note=" [locked]"
    if [[ "$pr" == 1 ]]; then
      printf '  WARNING prunable worktree (directory missing, not repaired)%s: %s\n' "$note" "$p"
    else
      printf '  linked worktree (%s the moved tree)%s: %s\n' "$where" "$note" "$p"
      if in_src "$p"; then printf '    moves to: %s\n' "$(rw "$p")"; fi
    fi
  done <"$tmp/wt.$k"
done <"$tmp/mains"

if [[ -s "$tmp/external" ]]; then
  printf '\nWorktrees outside the source tree and outside %s (their .git file would be rewritten):\n' "$workspaces"
  while IFS= read -r p; do printf '  external: %s\n' "$p"; done <"$tmp/external"
  ((allow_external)) || block "external worktrees need --allow-external-worktrees (listed above)"
fi

printf '\nReferences to the old path that need updating:\n'
refs=0
ws_checked=1
while IFS= read -r m; do
  in_src "$m" || continue
  for f in "$m/.git/config" "$m"/.git/worktrees/*/gitdir; do
    [[ -f "$f" ]] || continue
    if grep -qF -- "$src" "$f"; then
      printf '  [absolute path inside .git] %s\n' "$f"
      refs=$((refs + 1))
    fi
  done
done <"$tmp/mains"
k=0
while IFS= read -r m; do
  k=$((k + 1))
  while IFS= read -r p; do
    [[ -n "$p" ]] || continue
    printf '  [worktree .git pointer, repaired by git worktree repair] %s/.git\n' "$p"
    refs=$((refs + 1))
  done <"$tmp/repair.$k"
done <"$tmp/mains"
if [[ -d "$workspaces" ]]; then
  while IFS= read -r f; do
    printf '  [task workspace file, left as is, needs a manual update] %s\n' "$f"
    refs=$((refs + 1))
  done < <(grep -rlF --include=.task-workspace.json --include=AGENTS.md -- "$src" "$workspaces" 2>/dev/null || true)
else
  ws_checked=0
  printf '  (workspaces directory not found: %s; task workspace references were NOT checked)\n' "$workspaces"
fi
if ((!refs && ws_checked)); then printf '  none found\n'; fi

# ---------------------------------------------------------------- preconditions
if [[ -e "$dst" || -L "$dst" ]]; then
  if [[ ! -d "$dst" || -L "$dst" ]]; then
    block "destination exists and is not a directory: $dst"
  elif find "$dst" -mindepth 1 -maxdepth 1 -print -quit >"$tmp/occupied" || die "cannot read $dst, nothing moved"; [[ -s "$tmp/occupied" ]]; then
    block "destination is occupied: $dst"
  fi
fi
anc="${dst%/*}"
while [[ -n "$anc" && ! -d "$anc" ]]; do anc="${anc%/*}"; done
[[ -n "$anc" ]] || anc=/
[[ "$(device "$src")" == "$(device "$anc")" ]] ||
  block "source and destination are on different filesystems; no copy fallback"
find "$src" -type d >"$tmp/dirs" || die "cannot scan $src completely, nothing moved"
find "$src" -xdev -type d >"$tmp/dirs-xdev" || die "cannot scan $src completely, nothing moved"
if [[ "$(wc -l <"$tmp/dirs")" != "$(wc -l <"$tmp/dirs-xdev")" ]]; then
  block "a mount point lies inside the source tree: mv would not be a rename"
fi

if ((${#blockers[@]})); then
  printf '\nBLOCKED, --apply would refuse:\n'
  for b in "${blockers[@]}"; do printf '  - %s\n' "$b"; done
fi

if ((!apply)); then
  printf '\nPreview only; nothing was changed. Re-run with --apply to move.\n'
  exit 0
fi
if ((${#blockers[@]})); then
  for b in "${blockers[@]}"; do printf 'relocate-checkouts: %s\n' "$b" >&2; done
  die "preconditions failed, nothing moved"
fi

# ---------------------------------------------------------------- rollback record
rb="$rollback_base/rollback-$(date +%Y%m%d-%H%M%S)-$$"
mkdir -p -- "$rb"
cp -- "$tmp"/before.* "$rb/"
cp -- "$tmp/units" "$rb/units.txt"
{
  printf '#!/usr/bin/env bash\n# Undo relocate-checkouts: move the tree back, then repair worktree links.\n'
  printf 'set -Eeuo pipefail\n'
  printf '[[ -d %q && ! -e %q ]] || { printf "refusing: expected %%s to exist and %%s to be absent\\n" %q %q >&2; exit 1; }\n' \
    "$dst" "$src" "$dst" "$src"
  printf 'mv -- %q %q\n' "$dst" "$src"
  k=0
  while IFS= read -r m; do
    k=$((k + 1))
    [[ -s "$tmp/repair.$k" ]] || continue
    printf 'git -c core.fsmonitor=false -c core.hooksPath=/dev/null -C %q worktree repair --' "$m"
    while IFS= read -r p; do printf ' %q' "$p"; done <"$tmp/repair.$k"
    printf '\n'
  done <"$tmp/mains"
} >"$rb/rollback.sh"
chmod +x "$rb/rollback.sh"
printf '\nRollback record: %s\nTo undo: bash %q\n' "$rb" "$rb/rollback.sh"

# ---------------------------------------------------------------- move
if [[ -d "$dst" ]]; then rmdir -- "$dst"; else mkdir -p -- "${dst%/*}"; fi
# Re-check right before the move: mv would nest the source inside a directory that appeared.
[[ ! -e "$dst" && ! -L "$dst" ]] || die "destination appeared before the move, nothing moved: $dst"
moved=1
mv -- "$src" "$dst"
printf 'Moved %s -> %s\n' "$src" "$dst"

# ---------------------------------------------------------------- repair and verify
rc=0
k=0
while IFS= read -r m; do
  k=$((k + 1))
  [[ -s "$tmp/repair.$k" ]] || continue
  rp=()
  while IFS= read -r p; do rp+=("$(rw "$p")"); done <"$tmp/repair.$k"
  if ! G -C "$(rw "$m")" worktree repair -- "${rp[@]}"; then
    printf 'FAIL: git worktree repair failed for %s\n' "$(rw "$m")" >&2
    rc=1
  fi
done <"$tmp/mains"

n=0
while IFS= read -r u; do
  n=$((n + 1))
  new=$(rw "$u")
  if ! snapshot "$new" "$tmp/after.$n"; then
    printf 'FAIL: cannot take the after-snapshot of %s\n' "$new" >&2
    rc=1
  elif diff -u "$tmp/before.$n" "$tmp/after.$n" >"$tmp/diff.$n"; then
    printf 'OK   %s\n' "$new"
  else
    printf 'FAIL: state differs after the move: %s\n' "$new" >&2
    cat "$tmp/diff.$n" >&2
    rc=1
  fi
done <"$tmp/units"

if ((rc != 0)); then
  printf 'relocate-checkouts: verification failed; the rollback record was kept.\n' >&2
  exit 1
fi
verified=1
rm -r -- "$rb"
exit 0
