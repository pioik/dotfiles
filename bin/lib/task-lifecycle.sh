#!/usr/bin/env bash
# task-lifecycle.sh: `task park`, `resume`, `done` and `sweep`. Sourced by
# bin/task; sets no shell options. Needs bin/task's switch_to, die, usage,
# require_arg_count, manifest_query, claude_launch, CLAUDE_WINDOW_NAME and
# TASK_TMUX_OPTION.
#
# `done` removes worktrees, so it only ever calls worktree_remove (which never
# forces) after worktree_refresh_remote and worktree_unsafe_reason agreed the
# worktree is safe. Anything else keeps the worktree and reports why.

# shellcheck source=task-ls.sh
source "${BASH_SOURCE[0]%/*}/task-ls.sh"
# shellcheck source=task-worktree.sh
source "${BASH_SOURCE[0]%/*}/task-worktree.sh"

FETCH_FAILED_REASON='fetch failed'
SWEEP_TAG='scratch'
# The task ls states a scratch task may be swept in (besides dormant).
SWEEP_STATES='["idle", "your-turn"]'

# "=<name>" makes tmux match the session name exactly, never by prefix.
exact_session() {
  printf '=%s\n' "$1"
}

# The pane of the task's Claude session, when tmux still lists it.
task_live_pane() {
  local session_id pane
  session_id="$(manifest_get "$1" '.session_id // empty')" || return 1
  [ -n "$session_id" ] || return 0
  pane="$(cat_state_files | "$JQ" -rs --arg sid "$session_id" \
    'map(select(.session_id == $sid)) | max_by(.updated_at // 0) | .pane // empty')" || return 1
  [ -n "$pane" ] || return 0
  if grep -qxF -- "$pane" <<<"$(live_panes)"; then
    printf '%s\n' "$pane"
  fi
}

# Kills the task's tmux session when it owns it, else only its claude window.
# Nothing left to kill is not an error.
kill_task() {
  local id="$1" session pane
  if [ "$(manifest_get "$id" '.owns_tmux_session')" = 'true' ]; then
    session="$(manifest_get "$id" '.tmux_session // empty')" || return 1
    [ -n "$session" ] || return 0
    "$TASK_TMUX" has-session -t "$(exact_session "$session")" 2>/dev/null || return 0
    "$TASK_TMUX" kill-session -t "$(exact_session "$session")"
    return
  fi
  pane="$(task_live_pane "$id")" || return 1
  [ -z "$pane" ] || "$TASK_TMUX" kill-window -t "$pane"
}

# The manifest is written before the kill: run from inside the task's own
# session, the kill ends this very process. Parking means "keep this", so an
# ad hoc task stops being ephemeral and survives its SessionEnd.
cmd_park() {
  require_arg_count 1 1 "$#"
  local id="$1"
  manifest_valid_id "$id" || exit 1
  manifest_update "$id" '.parked = true | .ephemeral = false' || exit 1
  kill_task "$id" || die "could not kill the tmux session or window of $id"
}

# --- resume ----------------------------------------------------------------------

RESUME_REPO_FILTER="$JQ_REPO_KEYS"'
  . as $task | repo_keys[] as $key | $task.repos[$key]
  | [(if $key == $task.primary then "primary" else "other" end), .main, (.worktree // "")] | @tsv'

# resume_add_dirs <id> <launch-dir>: one dir per line, per the spec: every
# non-primary repo's worktree (when it exists) else its main checkout, plus
# the primary's worktree when it exists. The launch dir is never repeated.
resume_add_dirs() {
  local id="$1" launch_dir="$2" role main worktree dir
  while IFS=$'\t' read -r role main worktree; do
    dir=''
    if [ -n "$worktree" ] && [ -d "$worktree" ]; then
      dir="$worktree"
    elif [ "$role" = other ]; then
      dir="$main"
    fi
    [ -z "$dir" ] || [ "$dir" = "$launch_dir" ] || printf '%s\n' "$dir"
  done < <(manifest_query "$id" "$RESUME_REPO_FILTER")
}

# resume_command <id> <session-id> [<dir>...]: resumes the conversation, falls
# back to a fresh claude (a never-prompted session cannot be resumed), then
# drops into a shell. Without a session id only the fresh claude runs.
resume_command() {
  local id="$1" session_id="$2" claude add_dirs='' dir
  shift 2
  claude="$(claude_launch "$id")"
  for dir in "$@"; do
    add_dirs+=" --add-dir $(printf '%q' "$dir")"
  done
  if [ -n "$session_id" ]; then
    printf '%s --resume %s%s || ' "$claude" "$(printf '%q' "$session_id")" "$add_dirs"
  fi
  printf '%s%s; exec $SHELL\n' "$claude" "$add_dirs"
}

# The session a resume creates: the recorded one when the task owns it, else
# (an ad hoc task started in the user's own session) a new one named <id>.
resume_session_name() {
  local id="$1"
  if [ "$(manifest_get "$id" '.owns_tmux_session')" = 'true' ]; then
    manifest_get "$id" '.tmux_session // .id'
  else
    printf '%s\n' "$id"
  fi
}

cmd_resume() {
  require_arg_count 1 1 "$#"
  local id="$1" session launch_dir session_id dirs=()
  manifest_valid_id "$id" || exit 1
  session="$(resume_session_name "$id")" || exit 1
  if "$TASK_TMUX" has-session -t "$(exact_session "$session")" 2>/dev/null; then
    printf 'task: tmux session %s already exists; switching to it\n' "$session" >&2
    manifest_update "$id" '.parked = false' || exit 1
    switch_to "$session"
    return
  fi
  launch_dir="$(manifest_get "$id" '.launch_dir // empty')" || exit 1
  [ -d "$launch_dir" ] || die "launch dir of $id is missing: ${launch_dir:-unset}"
  session_id="$(manifest_get "$id" '.session_id // empty')" || exit 1
  mapfile -t dirs < <(resume_add_dirs "$id" "$launch_dir")
  "$TASK_TMUX" new-session -ds "$session" -c "$launch_dir" -n "$CLAUDE_WINDOW_NAME" \
    "$(resume_command "$id" "$session_id" ${dirs[@]+"${dirs[@]}"})" || die "could not start tmux session $session"
  "$TASK_TMUX" set-option -t "$session" "$TASK_TMUX_OPTION" "$id"
  manifest_update "$id" '.parked = false | .tmux_session = $session | .owns_tmux_session = true' \
    --arg session "$session" || exit 1
  switch_to "$session"
}

# --- done ------------------------------------------------------------------------

DONE_REPO_FILTER="$JQ_REPO_KEYS"'
  . as $task | repo_keys[] as $key | $task.repos[$key] | select(.worktree != null)
  | [$key, .main, .worktree, (.start_commit // "")] | @tsv'

# Records that the repo's worktree is gone.
forget_worktree() {
  manifest_update "$1" '.repos[$key].worktree = null | del(.repos[$key].start_commit)' --arg key "$2"
}

# safe_to_remove <worktree> <start-commit>: silent when safe; else prints the
# reason and returns 1. A missing dir needs no check (removal only prunes).
safe_to_remove() {
  local worktree="$1" start="$2" reason
  [ -e "$worktree" ] || return 0
  if ! worktree_refresh_remote "$worktree" >/dev/null 2>&1; then
    printf '%s\n' "$FETCH_FAILED_REASON"
    return 1
  fi
  reason="$(worktree_unsafe_reason "$worktree" "$start" 2>/dev/null)" && return 0
  printf '%s\n' "${reason:-$UNSAFE_UNKNOWN}"
  return 1
}

# release_worktree <id> <key> <main> <worktree> <start>: removes the worktree
# when safe and records it; else prints "kept ..." and returns 1.
release_worktree() {
  local id="$1" key="$2" main="$3" worktree="$4" start="$5" reason
  if ! reason="$(safe_to_remove "$worktree" "$start")" ||
    ! reason="$(worktree_remove "$main" "$worktree" 2>&1)"; then
    printf 'kept %s %s: %s\n' "$key" "$worktree" "$(tr '\n' ' ' <<<"$reason" | sed 's/ *$//')"
    return 1
  fi
  forget_worktree "$id" "$key" || {
    printf 'kept %s %s: removed, but could not record it\n' "$key" "$worktree"
    return 1
  }
}

# Releases every worktree of the task; returns 1 when any was kept.
release_worktrees() {
  local id="$1" key main worktree start kept=0 lines
  lines="$(manifest_query "$id" "$DONE_REPO_FILTER")" || return 1
  while IFS=$'\t' read -r key main worktree start; do
    [ -n "$key" ] || continue
    release_worktree "$id" "$key" "$main" "$worktree" "$start" || kept=1
  done <<<"$lines"
  return "$kept"
}

# The manifest is archived before the kill: run from inside the task's own
# session (or a picker popup on it), the kill ends this very process.
cmd_done() {
  require_arg_count 1 1 "$#"
  local id="$1"
  manifest_valid_id "$id" || exit 1
  [ -f "$(manifest_path "$id")" ] || die "task $id not found"
  release_worktrees "$id" || exit 1
  kill_task "$id" || die "could not kill the tmux session or window of $id"
  manifest_archive "$id" || exit 1
  printf 'done %s\n' "$id"
}

# --- sweep -----------------------------------------------------------------------

# The ids of scratch tasks that are idle, your-turn or dormant.
sweep_candidates() {
  local rows
  rows="$(ls_json)" || return 1
  [ -n "$rows" ] || return 0
  "$JQ" -r --arg tag "$SWEEP_TAG" --argjson states "$SWEEP_STATES" \
    'select(.id != "" and (.tags | index($tag)) and (.dormant or (.state as $s | $states | index($s))))
     | .id' <<<"$rows"
}

cmd_sweep() {
  require_arg_count 0 0 "$#"
  local candidates id output swept=0 skipped=0
  candidates="$(sweep_candidates)" || exit 1
  for id in $candidates; do
    if output="$(cmd_done "$id" 2>&1)"; then
      printf 'swept %s\n' "$id"
      swept=$((swept + 1))
    else
      printf 'skipped %s: %s\n' "$id" "$(paste -sd ';' - <<<"$output" | sed 's/;/; /g')"
      skipped=$((skipped + 1))
    fi
  done
  printf 'swept %d, skipped %d\n' "$swept" "$skipped"
}
