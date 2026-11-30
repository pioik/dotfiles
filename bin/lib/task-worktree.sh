#!/usr/bin/env bash
# task-worktree.sh: sourced library that leases one git worktree per repo per
# task and releases it again. Never sets shell options or exits the caller;
# functions return non-zero instead.
#
# Layout: ${CLAUDE_WORKTREES_ROOT:-$HOME/.claude-worktrees}/<repo-key>-<id>
#
# Releasing discards uncommitted work by design; commits are never lost.

# shellcheck source=task-manifest.sh
source "${BASH_SOURCE[0]%/*}/task-manifest.sh"
# shellcheck source=task-docker.sh
source "${BASH_SOURCE[0]%/*}/task-docker.sh"

# Same order as review-locally's open-review-windows.sh.
WORKTREE_DEFAULT_BRANCH_CANDIDATES=(origin/main origin/master main master)
WORKTREE_REMOTE='origin'
WORKTREE_SAVE_BRANCH_PREFIX='task/'
# A leased dir's name, <repo-key>-<id>, with the id captured.
WORKTREE_DIR_ID_PATTERN='-(t-[0-9a-f]{6})$'

worktree_root() {
  printf '%s\n' "${CLAUDE_WORKTREES_ROOT:-$HOME/.claude-worktrees}"
}

# origin/HEAD's target, else the first existing candidate.
default_branch() {
  manifest_require_args 'default_branch <repo-dir>' 1 "$#" || return 1
  local repo_dir="$1" candidate
  if git -C "$repo_dir" symbolic-ref -q --short "refs/remotes/$WORKTREE_REMOTE/HEAD"; then
    return 0
  fi
  for candidate in "${WORKTREE_DEFAULT_BRANCH_CANDIDATES[@]}"; do
    if git -C "$repo_dir" rev-parse -q --verify "$candidate^{commit}" >/dev/null 2>&1; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  printf 'no default branch found in %s\n' "$repo_dir" >&2
  return 1
}

# Checks everything that can fail before anything is created.
worktree_lease_preflight() {
  local main_dir="$1"
  if ! git -C "$main_dir" remote get-url "$WORKTREE_REMOTE" >/dev/null 2>&1; then
    printf 'cannot lease a worktree: %s has no %s remote\n' "$main_dir" "$WORKTREE_REMOTE" >&2
    return 1
  fi
  if ! git -C "$main_dir" fetch --quiet "$WORKTREE_REMOTE"; then
    printf 'cannot lease a worktree: git fetch failed in %s\n' "$main_dir" >&2
    return 1
  fi
}

# Claims the path atomically: plain mkdir fails if anything is already there,
# so the lease never adopts (or later deletes) a directory it did not create.
worktree_claim_path() {
  local path="$1"
  mkdir -p "${path%/*}" || return 1
  if ! mkdir "$path" 2>/dev/null; then
    printf 'cannot lease a worktree: %s already exists or cannot be created\n' "$path" >&2
    return 1
  fi
}

# Undoes a failed `worktree add`: drops the registration and the claimed dir,
# but only while it is still empty (rmdir), so foreign content survives.
worktree_release_claim() {
  local main_dir="$1" path="$2"
  git -C "$main_dir" worktree prune
  if [ -d "$path" ] && ! rmdir "$path" 2>/dev/null; then
    printf 'left %s in place: it is not empty\n' "$path" >&2
  fi
}

# worktree_lease <main-dir> <id>: prints "<path>\t<start-commit>".
worktree_lease() {
  manifest_require_args 'worktree_lease <main-dir> <id>' 2 "$#" || return 1
  local main_dir="${1%/}" id="$2" path default start
  manifest_valid_id "$id" || return 1
  path="$(worktree_root)/$(repo_key "$main_dir")-$id"
  worktree_lease_preflight "$main_dir" || return 1
  default="$(default_branch "$main_dir")" || return 1
  worktree_claim_path "$path" || return 1
  if ! git -C "$main_dir" worktree add --quiet --detach "$path" "$default"; then
    printf 'cannot lease a worktree: git worktree add %s failed\n' "$path" >&2
    worktree_release_claim "$main_dir" "$path"
    return 1
  fi
  if ! start="$(git -C "$path" rev-parse --verify HEAD)"; then
    printf 'cannot lease a worktree: no HEAD in new worktree %s\n' "$path" >&2
    git -C "$main_dir" worktree remove "$path"
    return 1
  fi
  printf '%s\t%s\n' "$path" "$start"
}

# True only for the top level of a git work tree (not a subdir, not .git).
worktree_is_top_level() {
  local inside prefix
  inside="$(git -C "$1" rev-parse --is-inside-work-tree 2>/dev/null)" || return 1
  prefix="$(git -C "$1" rev-parse --show-prefix 2>/dev/null)" || return 1
  [ "$inside" = 'true' ] && [ -z "$prefix" ]
}

# worktree_save_detached <worktree> <id>: commits that only a detached HEAD
# reaches would be lost with the worktree, so such a HEAD gets the branch
# task/<id>, which is printed. Nothing is done for a HEAD on a branch, or one
# that a branch, tag or remote-tracking ref contains.
worktree_save_detached() {
  local worktree="$1" branch="$WORKTREE_SAVE_BRANCH_PREFIX$2" containing
  git -C "$worktree" symbolic-ref -q HEAD >/dev/null && return 0
  containing="$(git -C "$worktree" for-each-ref --count=1 --contains HEAD --format='%(refname)' \
    refs/heads refs/tags refs/remotes)" || return 1
  [ -z "$containing" ] || return 0
  git -C "$worktree" branch "$branch" HEAD || return 1
  printf '%s\n' "$branch"
}

# worktree_release <main-dir> <worktree> <id>: removes the worktree for good.
# Uncommitted changes and untracked and ignored files go with it; commits
# stay on their branch, or on task/<id> for a detached HEAD ("saved <branch>"
# is printed). Docker compose stacks started from it are stopped first, one
# line each. A missing dir only prunes its registration.
worktree_release() {
  manifest_require_args 'worktree_release <main-dir> <worktree> <id>' 3 "$#" || return 1
  local main_dir="$1" worktree="$2" id="$3" branch
  if [ ! -e "$worktree" ]; then
    git -C "$main_dir" worktree prune
    return
  fi
  if ! worktree_is_top_level "$worktree"; then
    printf 'refusing to remove %s: it is not the top of a git worktree\n' "$worktree" >&2
    return 1
  fi
  if ! branch="$(worktree_save_detached "$worktree" "$id")"; then
    printf 'refusing to remove %s: could not save its commits on %s%s\n' \
      "$worktree" "$WORKTREE_SAVE_BRANCH_PREFIX" "$id" >&2
    return 1
  fi
  [ -z "$branch" ] || printf 'saved %s\n' "$branch"
  docker_stop_stacks "$worktree"
  git -C "$main_dir" worktree remove --force "$worktree"
}

# worktree_main_dir <worktree>: the main checkout the linked worktree belongs to.
worktree_main_dir() {
  local common
  if ! common="$(git -C "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)"; then
    printf 'cannot find the main checkout of %s: it is not a git worktree\n' "$1" >&2
    return 1
  fi
  if [ "${common##*/}" != .git ]; then
    printf 'cannot find the main checkout of %s: its git dir is %s\n' "$1" "$common" >&2
    return 1
  fi
  printf '%s\n' "${common%/.git}"
}

# worktree_orphans [<id>]: "<id>\t<path>" for each leased worktree dir (of
# <id> only, when given) whose task has no active manifest any more.
worktree_orphans() {
  local path id
  for path in "$(worktree_root)"/*; do
    [ -d "$path" ] && [[ "${path##*/}" =~ $WORKTREE_DIR_ID_PATTERN ]] || continue
    id="${BASH_REMATCH[1]}"
    [ -z "${1:-}" ] || [ "$id" = "$1" ] || continue
    [ -f "$(manifest_path "$id")" ] || printf '%s\t%s\n' "$id" "$path"
  done
}
