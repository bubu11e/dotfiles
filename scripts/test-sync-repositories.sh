#!/usr/bin/env bash
# Offline test of ~/Projects/sync-repositories.sh against local bare remotes. It
# deletes branches, so what matters most is what it must refuse to delete.
#
# Requires: git, jq.
# Run:  bash scripts/test-sync-repositories.sh
set -euo pipefail

SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/home/Projects/executable_sync-repositories.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
failures=0

export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="${WORK}/gitconfig"
git config --global user.name Test
git config --global user.email test@example.com
git config --global init.defaultBranch main
git config --global advice.detachedHead false

check() {
  local what="$1"
  shift
  if "$@" >/dev/null; then
    echo "ok: ${what}"
  else
    echo "FAIL: ${what}"
    sed 's/^/  | /' "${WORK}/out"
    failures=$((failures + 1))
  fi
}

not() { ! "$@"; }

commit() {
  # $1 = repository, $2 = file, $3 = content
  echo "$3" >"$1/$2"
  git -C "$1" add "$2"
  git -C "$1" commit -qm "$2: $3"
}

# A bare remote, the laptop's clone, and a second clone that pushes behind its back.
new_repo() {
  git init -q --bare "${WORK}/remotes/$1.git"
  git clone -q "${WORK}/remotes/$1.git" "${WORK}/other/$1" 2>/dev/null
  commit "${WORK}/other/$1" file base
  git -C "${WORK}/other/$1" push -q origin main
  git clone -q "${WORK}/remotes/$1.git" "${P}/$1"
}

push_other() {
  commit "${WORK}/other/$1" "$2" "$3"
  git -C "${WORK}/other/$1" push -q origin main
}

has_branch() { git -C "${P}/$1" show-ref --verify --quiet "refs/heads/$2"; }
same_as_remote() { [[ "$(git -C "${P}/$1" rev-parse main)" == "$(git -C "${P}/$1" rev-parse origin/main)" ]]; }
on_branch() { [[ "$(git -C "${P}/$1" branch --show-current)" == "$2" ]]; }
listed() { jq -e --arg p "$1" 'any(.[]; .path == $p)' "${P}/repositories.json" >/dev/null; }
sync() { sh "${P}/sync-repositories.sh" "$@" >"${WORK}/out" 2>&1; }

P="${WORK}/Projects dir"
mkdir -p "$P" "${WORK}/remotes" "${WORK}/other"
cp "$SCRIPT" "${P}/sync-repositories.sh"

for r in branches unpushed dirty diverged conflict midrebase worktree nested gone corrupt; do new_repo "$r"; done

git -C "${P}/branches" branch dev
git -C "${P}/branches" push -q origin dev
git -C "${P}/branches" switch -qc feat/pushed
commit "${P}/branches" feature x
git -C "${P}/branches" push -q origin feat/pushed
git -C "${P}/branches" branch --unset-upstream main
push_other branches new x

git -C "${P}/unpushed" switch -qc feat/local
commit "${P}/unpushed" precious x
git -C "${P}/unpushed" switch -q main

git -C "${P}/dirty" switch -qc feat/wip
echo edited >"${P}/dirty/file"

commit "${P}/diverged" mine x
push_other diverged theirs x

commit "${P}/conflict" file mine
push_other conflict file theirs
conflict_before="$(git -C "${P}/conflict" rev-parse main)"

commit "${P}/midrebase" file mine
push_other midrebase file theirs
git -C "${P}/midrebase" fetch -q
git -C "${P}/midrebase" rebase origin/main >/dev/null 2>&1 || true

git -C "${P}/worktree" worktree add -q "${WORK}/linked" -b feat/linked

mkdir -p "${P}/nested/sub"
git clone -q "${WORK}/remotes/gone.git" "${P}/nested/sub/inner"
rm -rf "${WORK}/remotes/gone.git"
git -C "${P}/gone" branch feat/offline
git -C "${P}/gone" remote set-url origin "https://user:hunter2@127.0.0.1:1/gone.git"

# A branch whose parent commit is missing: nothing can tell whether it is pushed.
git -C "${P}/corrupt" switch -qc feat/corrupt
commit "${P}/corrupt" lost 1
lost="$(git -C "${P}/corrupt" rev-parse HEAD)"
commit "${P}/corrupt" lost 2
git -C "${P}/corrupt" switch -q main
rm -f "${P}/corrupt/.git/objects/${lost:0:2}/${lost:2}"

git init -q "${P}/remoteless"
git -C "${P}/remoteless" config remote.origin.fetch '+refs/heads/*:refs/remotes/origin/*'

git init -q --bare "${WORK}/remotes/absent.git"
git -C "${WORK}/other/branches" push -q "${WORK}/remotes/absent.git" main
jq -n --arg url "${WORK}/remotes/absent.git" \
  '[{path: "deep/absent", remote: "upstream", url: $url}, {path: "../escape", remote: "origin", url: $url}]' \
  >"${WORK}/synced.json"
ln -s "${WORK}/synced.json" "${P}/repositories.json"

snapshot() {
  for d in "$P"/*/; do git -C "$d" for-each-ref; done
  cat "${WORK}/synced.json"
}
before="$(snapshot)"
# shellcheck disable=SC2310
sync --dry-run || true
check "dry run changes nothing" test "$before" = "$(snapshot)"
check "dry run clones nothing" test ! -e "${P}/deep"

check "dry run writes no log" test ! -e "${P}/sync-repositories.log"

echo stashed >"${P}/unpushed/file"
git -C "${P}/unpushed" stash -q
check "failures give a non-zero exit" not sync
LOG="${P}/sync-repositories.log"
check "log: unpushed branch" grep -q "UNPUSHED: kept feat/local, 1 commit" "$LOG"
check "log: unpushed commits on main" grep -q "UNPUSHED: main has 1 commit" "$LOG"
check "log: uncommitted files" grep -q "UNPUSHED: 1 uncommitted" "$LOG"
check "log: stash" grep -q "UNPUSHED: 1 stash" "$LOG"
check "log: deleted branch with its commit" grep -Eq "deleted feat/pushed \(was [0-9a-f]+\)" "$LOG"
check "pushed feature branch deleted" not has_branch branches feat/pushed
check "deleted branch was left for the default one" on_branch branches main
check "dev kept" has_branch branches dev
check "upstream restored" test "$(git -C "${P}/branches" rev-parse --abbrev-ref 'main@{upstream}')" = origin/main
check "main fast-forwarded" same_as_remote branches
check "unpushed branch kept" has_branch unpushed feat/local
check "dirty branch kept" on_branch dirty feat/wip
check "dirty file untouched" grep -qx edited "${P}/dirty/file"
check "diverged main rebased" git -C "${P}/diverged" merge-base --is-ancestor origin/main main
check "own commit survives the rebase" test -f "${P}/diverged/mine"
check "conflicting rebase rolled back" test "$conflict_before" = "$(git -C "${P}/conflict" rev-parse main)"
check "conflicting rebase leaves no rebase open" test ! -d "${P}/conflict/.git/rebase-merge"
check "rebase in progress left alone" test -d "${P}/midrebase/.git/rebase-merge"
check "branch of a linked worktree kept" has_branch worktree feat/linked
check "failed fetch deletes nothing" has_branch gone feat/offline
check "branch that cannot be checked is kept" has_branch corrupt feat/corrupt
check "nested repository listed" listed nested/sub/inner
check "unlisted repository added" listed branches
check "repository without a URL listed as such" \
  jq -e 'any(.[]; .path == "remoteless" and .remote == null and .url == null)' "${WORK}/synced.json"
check "repository without a URL is not a failure" grep -q "skipped: no remote" "${WORK}/out"
check "no credentials in the inventory" not grep -q hunter2 "${WORK}/synced.json"
check "inventory symlink preserved" test -L "${P}/repositories.json"
check "listed repository cloned" test -f "${P}/deep/absent/file"
check "cloned with its remote name" git -C "${P}/deep/absent" config --get remote.upstream.url
check "path outside the directory refused" test ! -e "${WORK}/escape"

# shellcheck disable=SC2310
sync --force || true
check "--force still keeps a branch that cannot be checked" has_branch corrupt feat/corrupt
check "--force deletes the unpushed branch" not has_branch unpushed feat/local

echo '{broken' >"${WORK}/synced.json"
check "broken inventory aborts" not sync
check "broken inventory is not overwritten" grep -qx '{broken' "${WORK}/synced.json"

if ((failures > 0)); then
  echo "${failures} check(s) failed" >&2
  exit 1
fi
echo "all checks passed"
