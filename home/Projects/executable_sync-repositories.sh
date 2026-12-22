#!/bin/sh
# Keep every git repository below this directory in step with its remote, and with
# repositories.json: listed but absent is cloned, present but unlisted is added.
#
# Usage: sync-repositories.sh [--dry-run] [--force]
#   --dry-run  change nothing and skip the fetch, so results reflect the last one
#   --force    also delete branches whose commits exist on no remote
#
# Each run is appended to sync-repositories.log: work that exists only on this
# laptop is marked UNPUSHED, and deleted branches are listed with their commit.
#
# Requires: git, jq.

# Functions run in conditions here, where errexit is off, so anything a deletion or
# a rebase depends on handles its own failure.
# shellcheck disable=SC2310
set -eu

KEEP='^(master|main|trunk|production|prod|staging|stable|development|develop|devel|dev)$'

usage() { sed -n '5,7s/^# //p' "$0"; }

note() { printf '  %s\n' "$*"; }

fail() {
  note "FAILED: $*"
  failed=1
}

run() { [ -n "$DRY_RUN" ] || "$@"; }

# An unreadable status counts as changes.
tracked_changes() {
  changes=$(git status --porcelain --untracked-files=no) || return 0
  [ -n "$changes" ]
}

operation_in_progress() {
  for marker in rebase-merge rebase-apply MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD BISECT_LOG; do
    [ ! -e "$(git rev-parse --git-path "$marker")" ] || return 0
  done
  return 1
}

# `git remote` also lists a remote that only has a fetch refspec, for example one set
# in ~/.gitconfig, so look for a URL instead.
main_remote() {
  remotes=$(git config --name-only --get-regexp '^remote\..*\.url$' | sed 's/^remote\.//; s/\.url$//')
  if printf '%s\n' "$remotes" | grep -qx origin; then
    echo origin
  else
    printf '%s\n' "$remotes" | head -n 1
  fi
}

# A passphrase or host-key prompt would hang a background job unseen.
ssh_without_prompts() {
  echo "${GIT_SSH_COMMAND:-$(git config core.sshCommand || echo ssh)} -o BatchMode=yes -o ConnectTimeout=10"
}

is_kept() { [ "$1" = "$default" ] || printf '%s\n' "$1" | grep -Eq "$KEEP"; }

delete_branch() {
  branch=$1
  if ! sha=$(git rev-parse --short "refs/heads/$branch" 2>/dev/null) ||
    ! unpushed=$(git rev-list --count "refs/heads/$branch" --not --remotes 2>/dev/null); then
    fail "cannot tell whether $branch is pushed, kept"
    return
  fi
  if [ "$unpushed" -gt 0 ] && [ -z "$FORCE" ]; then
    note "UNPUSHED: kept $branch, $unpushed commit(s) on no remote"
    return
  fi
  if [ "$branch" = "$(git branch --show-current)" ]; then
    if tracked_changes; then
      note "kept $branch: checked out with uncommitted changes"
      return
    fi
    if [ -z "$default" ]; then
      note "kept $branch: checked out, and the remote has no known default branch"
      return
    fi
    if ! run git switch -q "$default" 2>/dev/null; then
      fail "cannot switch from $branch to $default"
      return
    fi
  fi
  if run git branch -q -D "$branch" 2>/dev/null; then
    note "deleted $branch (was $sha)"
  else
    note "kept $branch: git refused, probably checked out in another worktree"
  fi
}

update_branch() {
  branch=$1
  ours=refs/heads/$branch
  theirs=refs/remotes/$remote/$branch
  if ! git show-ref --verify --quiet "$theirs"; then
    note "$branch has no counterpart on $remote"
    return
  fi
  if [ "$(git rev-parse --abbrev-ref "$branch@{upstream}" 2>/dev/null)" != "$remote/$branch" ]; then
    if run git branch -q --set-upstream-to="$remote/$branch" "$branch"; then
      note "$branch now tracks $remote/$branch"
    else
      fail "cannot set the upstream of $branch"
    fi
  fi
  if git merge-base --is-ancestor "$theirs" "$ours"; then
    return
  fi

  current=$(git branch --show-current)
  if git merge-base --is-ancestor "$ours" "$theirs"; then
    if [ "$branch" = "$current" ]; then
      run git merge -q --ff-only "$theirs" >/dev/null 2>&1 || {
        fail "cannot fast-forward $branch, local changes are in the way"
        return
      }
    else
      run git fetch -q . "$theirs:$ours" 2>/dev/null || {
        fail "cannot fast-forward $branch"
        return
      }
    fi
    note "fast-forwarded $branch"
  elif tracked_changes || [ -z "$current" ]; then
    note "$branch diverged: not rebased, uncommitted changes or detached HEAD"
  else
    if run git rebase -q "$theirs" "$branch" >/dev/null 2>&1; then
      note "rebased $branch"
    else
      git rebase --abort >/dev/null 2>&1 || true
      fail "cannot rebase $branch, left as it was"
    fi
    run git switch -q "$current" 2>/dev/null || fail "cannot switch back to $current"
  fi
}

report_local_work() {
  for branch in $(git for-each-ref --format='%(refname:lstrip=2)' refs/heads); do
    is_kept "$branch" || continue
    unpushed=$(git rev-list --count "refs/heads/$branch" --not --remotes 2>/dev/null) || unpushed=unknown
    [ "$unpushed" = 0 ] || note "UNPUSHED: $branch has $unpushed commit(s) on no remote"
  done
  if changes=$(git status --porcelain 2>/dev/null); then
    [ -z "$changes" ] || note "UNPUSHED: $(printf '%s\n' "$changes" | grep -c '') uncommitted file(s)"
  else
    fail "cannot read the working tree status"
  fi
  stashes=$(git stash list | grep -c '' || true)
  [ "$stashes" = 0 ] || note "UNPUSHED: $stashes stash(es)"
}

sync_repository() {
  cd "$1" || {
    fail "cannot enter the directory"
    return
  }
  default=
  update_repository
  report_local_work
}

update_repository() {
  if operation_in_progress; then
    note "skipped: a rebase, merge or bisect is in progress"
    return
  fi
  remote=$(main_remote)
  if [ -z "$remote" ]; then
    note "skipped: no remote"
    return
  fi
  GIT_SSH_COMMAND=$(ssh_without_prompts)
  export GIT_SSH_COMMAND
  if ! error=$(run git fetch -q --prune "$remote" 2>&1); then
    fail "fetch: $(printf '%s\n' "$error" | head -n 1)"
    return
  fi
  default=$(git symbolic-ref -q --short "refs/remotes/$remote/HEAD" || true)
  default=${default#"$remote/"}

  branches=$(git for-each-ref --format='%(refname:lstrip=2)' refs/heads)
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    if is_kept "$name"; then update_branch "$name"; else delete_branch "$name"; fi
  done <<LIST
$branches
LIST
}

# A .git *file* marks a submodule or a linked worktree, which its parent manages.
find_repositories() {
  find . \( -name node_modules -o -name .terraform \) -prune -o \
    -type d -name .git -prune -print | sed 's#^\./##; s#/\.git$##' | grep -vx '\.git' | sort
}

describe_repository() {
  remote=$(cd "$1" && main_remote)
  # The configured URL, not `remote get-url`: insteadOf rewrites are per machine.
  # Credentials are dropped because the inventory is meant to be copied around.
  url=$(git -C "$1" config "remote.$remote.url" | sed -E 's#^(https?://)[^/@]*@#\1#' || true)
  jq -n --arg path "$1" --arg remote "$remote" --arg url "$url" \
    '{path: $path, remote: ($remote | select(. != "") // null), url: ($url | select(. != "") // null)}'
}

clone_missing() {
  jq -r --slurpfile local "$WORK/local.json" \
    '($local[0] | map(.path)) as $have | .[] | select(.path | IN($have[]) | not)
     | [.path, .remote // "", .url // ""] | join("\u001f")' "$WORK/merged.json" >"$WORK/missing"
  # Sequential and sorted: a repository nested in another needs its parent first.
  while IFS=$(printf '\037') read -r path remote url; do
    case "/$path/" in
      */../* | //* | */.git/*)
        echo "$path"
        fail "refusing a path outside this directory"
        continue
        ;;
    esac
    echo "$path"
    if [ -z "$url" ]; then
      note "not cloned: the inventory has no URL"
    elif [ -n "$DRY_RUN" ]; then
      note "cloned from $url"
    elif error=$(GIT_SSH_COMMAND=$(ssh_without_prompts) git clone -q -o "${remote:-origin}" -- "$url" "$path" 2>&1 </dev/null); then
      note "cloned from $url"
    else
      fail "clone: $(printf '%s\n' "$error" | head -n 1)"
    fi
  done <"$WORK/missing"
}

update_inventory() {
  while IFS= read -r path; do
    describe_repository "$path"
  done <"$WORK/paths" | jq -s . >"$WORK/local.json"

  jq -r --slurpfile local "$WORK/local.json" \
    '(map({(.path): .}) | add // {}) as $known | $local[0][]
     | if $known[.path] == null then "\(.path)\n  added to the inventory"
       elif $known[.path].url != .url then "\(.path)\n  URL differs from the inventory, which was left alone"
       else empty end' "$WORK/inventory.json"

  # The inventory wins a conflict: a stale laptop must not undo a newer entry.
  jq --slurpfile local "$WORK/local.json" \
    '. + $local[0] | group_by(.path) | map(.[0])' "$WORK/inventory.json" >"$WORK/merged.json"

  # Written in place so the inventory may be a symlink into a synced folder.
  if ! cmp -s "$WORK/merged.json" "$INVENTORY"; then
    run cp "$WORK/merged.json" "$INVENTORY"
  fi
}

main() {
  WORK=$(mktemp -d)
  trap 'rm -rf "$WORK"' EXIT

  if [ -s "$INVENTORY" ]; then cat "$INVENTORY"; else echo '[]'; fi >"$WORK/inventory.json"
  if ! jq -e 'type == "array" and all(.[]; .path | type == "string")' "$WORK/inventory.json" >/dev/null 2>&1; then
    echo "$INVENTORY is not a valid inventory, nothing done" >&2
    exit 1
  fi

  [ -z "$DRY_RUN" ] || echo "Dry run: nothing below is actually done."
  find_repositories >"$WORK/paths"
  update_inventory
  clone_missing
  tr '\n' '\0' <"$WORK/paths" |
    xargs -0 -n 1 -P 8 env DRY_RUN="$DRY_RUN" FORCE="$FORCE" sh "./$(basename "$0")" --one || failed=1
  return "$failed"
}

export GIT_TERMINAL_PROMPT=0
INVENTORY=repositories.json
DRY_RUN=${DRY_RUN:-}
FORCE=${FORCE:-}
failed=0

if [ "${1:-}" = --one ]; then
  # Printed in one go so parallel repositories do not interleave.
  output=$(sync_repository "$2" && exit "$failed") || failed=1
  [ -z "$output" ] || printf '%s\n%s\n' "$2" "$output"
  exit "$failed"
fi

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --force) FORCE=1 ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      usage >&2
      exit 2
      ;;
  esac
  shift
done

cd "$(dirname "$0")"
if [ -n "$DRY_RUN" ]; then
  main
else
  # tee hides the status of main in a POSIX pipeline, so it travels in a file.
  status=$(mktemp)
  {
    echo "== $(date '+%Y-%m-%d %H:%M:%S')"
    (main) && echo 0 >"$status" || echo 1 >"$status"
  } 2>&1 | tee -a sync-repositories.log
  failed=$(cat "$status")
  rm -f "$status"
  exit "$failed"
fi
