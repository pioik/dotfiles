#!/usr/bin/env bash
# task-worktree.sh: sourced library that leases one git worktree per repo per
# task and decides whether removing it could lose work. Never sets shell
# options or exits the caller; functions return non-zero instead.
#
# Layout: ${CLAUDE_WORKTREES_ROOT:-$HOME/.claude-worktrees}/<repo-key>-<id>
#
# Safety is deliberately conservative: anything the rule cannot prove safe,
# including a failing git command, counts as unsafe.

# shellcheck source=task-manifest.sh
source "${BASH_SOURCE[0]%/*}/task-manifest.sh"

TASK_GLAB="${TASK_GLAB:-glab}"
# Same order as review-locally's open-review-windows.sh.
WORKTREE_DEFAULT_BRANCH_CANDIDATES=(origin/main origin/master main master)
WORKTREE_REMOTE='origin'
UPSTREAM_GONE='[gone]'

UNSAFE_MISSING='missing'
UNSAFE_DIRTY='dirty'
UNSAFE_UNPUSHED='unpushed'
UNSAFE_UNKNOWN='unknown'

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

# Prints every local change, untracked files and submodule changes included.
# The explicit flags override user config such as status.showUntrackedFiles=no
# or submodule.<name>.ignore=all, which would otherwise hide work.
worktree_local_changes() {
  git -C "$1" status --porcelain --untracked-files=all --ignore-submodules=none
}

# Refuses (non-zero, message) unless the worktree is provably clean right now.
worktree_require_clean() {
  local worktree="$1" changes
  if ! worktree_is_top_level "$worktree" || ! changes="$(worktree_local_changes "$worktree")"; then
    printf 'refusing to remove %s: cannot check it for local changes\n' "$worktree" >&2
    return 1
  fi
  if [ -n "$changes" ]; then
    printf 'refusing to remove %s: %s\n' "$worktree" "$UNSAFE_DIRTY" >&2
    return 1
  fi
}

# Rule 4: the branch's upstream was deleted and glab reports a merged MR from
# that branch whose head is exactly HEAD. glab's text output prints a "no
# merged merge requests" sentence on stdout, so only parsed JSON counts.
worktree_merged_after_upstream_gone() {
  local worktree="$1" head="$2" branch track merge_requests
  branch="$(git -C "$worktree" symbolic-ref -q --short HEAD)" || return 1
  track="$(git -C "$worktree" for-each-ref --format='%(upstream:track)' "refs/heads/$branch")" || return 1
  [ "$track" = "$UPSTREAM_GONE" ] || return 1
  merge_requests="$(cd "$worktree" &&
    "$TASK_GLAB" mr list --merged --source-branch "$branch" --output json 2>/dev/null)" || return 1
  "$JQ" -e --arg branch "$branch" --arg head "$head" \
    'type == "array" and any(.[]; .state == "merged" and .source_branch == $branch and .sha == $head)' \
    <<<"$merge_requests" >/dev/null 2>&1
}

# Prints the first reason that applies, or nothing when safe. Returns
# non-zero when a check cannot be answered.
worktree_first_unsafe_reason() {
  local worktree="$1" start="$2" status head remote_branches
  if [ ! -d "$worktree" ]; then
    printf '%s\n' "$UNSAFE_MISSING"
    return 0
  fi
  worktree_is_top_level "$worktree" || return 1
  status="$(worktree_local_changes "$worktree")" || return 1
  if [ -n "$status" ]; then
    printf '%s\n' "$UNSAFE_DIRTY"
    return 0
  fi
  head="$(git -C "$worktree" rev-parse --verify HEAD)" || return 1
  [ "$head" = "$start" ] && return 0
  remote_branches="$(git -C "$worktree" branch -r --contains "$head")" || return 1
  [ -n "$remote_branches" ] && return 0
  worktree_merged_after_upstream_gone "$worktree" "$head" && return 0
  printf '%s\n' "$UNSAFE_UNPUSHED"
}

# worktree_unsafe_reason <worktree> <start-commit>: a query (no fetch). Safe:
# prints nothing, returns 0. Unsafe: prints missing|dirty|unpushed|unknown
# and returns 1. Callers must treat any non-zero status as unsafe.
# Run worktree_refresh_remote first: the "pushed" rule trusts the local
# remote-tracking refs, and a deleted upstream only shows as gone after a prune.
worktree_unsafe_reason() {
  local reason
  if ! manifest_require_args 'worktree_unsafe_reason <worktree> <start-commit>' 2 "$#"; then
    printf '%s\n' "$UNSAFE_UNKNOWN"
    return 1
  fi
  reason="$(worktree_first_unsafe_reason "$1" "$2")" || reason="$UNSAFE_UNKNOWN"
  [ -z "$reason" ] && return 0
  printf '%s\n' "$reason"
  return 1
}

# The command half of the safety check: updates remote-tracking refs so a
# deleted upstream shows as gone.
worktree_refresh_remote() {
  manifest_require_args 'worktree_refresh_remote <worktree>' 1 "$#" || return 1
  git -C "$1" fetch --quiet --prune
}

# Never forces. Re-checks for local changes itself right before removing,
# because git's own guard honors config that can hide untracked files.
worktree_remove() {
  manifest_require_args 'worktree_remove <main-dir> <worktree>' 2 "$#" || return 1
  local main_dir="$1" worktree="$2"
  if [ ! -e "$worktree" ]; then
    git -C "$main_dir" worktree prune
    return
  fi
  worktree_require_clean "$worktree" || return 1
  git -C "$main_dir" worktree remove "$worktree"
}
