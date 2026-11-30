#!/usr/bin/env bash
# task-lifecycle.sh: `task resume`, `done` and `sweep`. Sourced by
# bin/task; sets no shell options. Needs bin/task's switch_to, die, usage,
# require_arg_count, manifest_query, claude_launch, CLAUDE_WINDOW_NAME and
# TASK_TMUX_OPTION.
#
# `done` and `sweep` remove worktrees only through worktree_release, which
# discards uncommitted work but never loses a commit.

# shellcheck source=task-ls.sh
source "${BASH_SOURCE[0]%/*}/task-ls.sh"
# shellcheck source=task-worktree.sh
source "${BASH_SOURCE[0]%/*}/task-worktree.sh"

SWEEP_TAG='scratch'
# The task ls states a scratch task may be swept in (besides dormant).
SWEEP_STATES='["idle", "your-turn"]'
# Process names tmux reports for a pane running Claude Code.
CLAUDE_PANE_COMMANDS=(claude node)
# Joins manifest fields into one line. Unlike a tab it is not IFS
# whitespace, so read keeps empty fields in place.
FIELD_SEPARATOR=$'\x1f'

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

# is_claude_command <command>: true for a process name Claude Code runs as.
is_claude_command() {
  local command
  for command in "${CLAUDE_PANE_COMMANDS[@]}"; do
    [ "$1" = "$command" ] && return 0
  done
  return 1
}

PANE_IS_TASKS_CLAUDE=0
PANE_IS_STALE=1
PANE_IS_AMBIGUOUS=2

# pane_verdict <pane> <tmux-session>: state files survive tmux restarts,
# which renumber panes, so a recorded pane id may now be someone else's.
# Returns PANE_IS_TASKS_CLAUDE (claude in <tmux-session>: kill it),
# PANE_IS_STALE (not claude: nothing of ours to kill) or PANE_IS_AMBIGUOUS
# (claude elsewhere, or tmux cannot say), printing why for the last two.
pane_verdict() {
  local pane="$1" expected_session="$2" pane_session pane_command
  if ! pane_session="$("$TASK_TMUX" display-message -p -t "$pane" '#{session_name}' 2>/dev/null)" ||
    ! pane_command="$("$TASK_TMUX" display-message -p -t "$pane" '#{pane_current_command}' 2>/dev/null)"; then
    printf 'tmux lists pane %s but cannot describe it\n' "$pane"
    return "$PANE_IS_AMBIGUOUS"
  fi
  if ! is_claude_command "$pane_command"; then
    printf 'not killing pane %s: it runs %s, not %s\n' "$pane" "$pane_command" "${CLAUDE_PANE_COMMANDS[*]}"
    return "$PANE_IS_STALE"
  fi
  if [ "$pane_session" != "$expected_session" ]; then
    printf 'pane %s runs claude but is in session %s, not %s\n' "$pane" "$pane_session" "$expected_session"
    return "$PANE_IS_AMBIGUOUS"
  fi
  return "$PANE_IS_TASKS_CLAUDE"
}

# kill_target <id>: what killing the task means right now, as
# "session<US><exact-name>" when it owns a live tmux session, else
# "window<US><pane>" for its verified claude pane, else nothing. Returns 1
# when a live claude pane cannot be attributed: the caller must then touch
# nothing, or a claude would keep running on removed worktrees.
kill_target() {
  local id="$1" session pane reason verdict=0
  session="$(manifest_get "$id" '.tmux_session // empty')" || return 1
  if [ "$(manifest_get "$id" '.owns_tmux_session')" = 'true' ]; then
    [ -n "$session" ] || return 0
    "$TASK_TMUX" has-session -t "$(exact_session "$session")" 2>/dev/null || return 0
    printf 'session%s%s\n' "$FIELD_SEPARATOR" "$(exact_session "$session")"
    return 0
  fi
  pane="$(task_live_pane "$id")" || return 1
  [ -n "$pane" ] || return 0
  reason="$(pane_verdict "$pane" "$session")" || verdict=$?
  case "$verdict" in
    "$PANE_IS_TASKS_CLAUDE") printf 'window%s%s\n' "$FIELD_SEPARATOR" "$pane" ;;
    "$PANE_IS_STALE") printf 'task: %s\n' "$reason" >&2 ;;
    *) printf 'task: %s; refusing to touch task %s\n' "$reason" "$id" >&2; return 1 ;;
  esac
}

# kill_resolved <kill-target>: kills what kill_target resolved (nothing for "").
kill_resolved() {
  local kind target
  [ -n "$1" ] || return 0
  IFS="$FIELD_SEPARATOR" read -r kind target <<<"$1"
  case "$kind" in
    session) "$TASK_TMUX" kill-session -t "$target" ;;
    window) "$TASK_TMUX" kill-window -t "$target" ;;
    *) printf 'task: unknown kill target: %s\n' "$1" >&2; return 1 ;;
  esac
}

# --- resume ----------------------------------------------------------------------

RESUME_REPO_FILTER="$JQ_REPO_KEYS"'
  . as $task | repo_keys[] as $key | $task.repos[$key]
  | [(if $key == $task.primary then "primary" else "other" end), .main, (.worktree // "")] | join($sep)'

# resume_add_dirs <id> <launch-dir>: one dir per line, per the spec: every
# non-primary repo's worktree (when it exists) else its main checkout, plus
# the primary's worktree when it exists. The launch dir is never repeated.
resume_add_dirs() {
  local id="$1" launch_dir="$2" role main worktree dir
  while IFS="$FIELD_SEPARATOR" read -r role main worktree; do
    dir=''
    if [ -n "$worktree" ] && [ -d "$worktree" ]; then
      dir="$worktree"
    elif [ "$role" = other ]; then
      dir="$main"
    fi
    [ -z "$dir" ] || [ "$dir" = "$launch_dir" ] || printf '%s\n' "$dir"
  done < <(manifest_query "$id" "$RESUME_REPO_FILTER" --arg sep "$FIELD_SEPARATOR")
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

# Prints the task's launch dir; fails when it is unset or gone.
resume_launch_dir() {
  local launch_dir
  launch_dir="$(manifest_get "$1" '.launch_dir // empty')" || return 1
  if [ ! -d "$launch_dir" ]; then
    printf 'task: launch dir of %s is missing: %s\n' "$1" "${launch_dir:-unset}" >&2
    return 1
  fi
  printf '%s\n' "$launch_dir"
}

# task_resume_command <id> <launch-dir>: resume_command with the task's
# session id and add-dirs.
task_resume_command() {
  local id="$1" launch_dir="$2" session_id dirs=()
  session_id="$(manifest_get "$id" '.session_id // empty')" || return 1
  mapfile -t dirs < <(resume_add_dirs "$id" "$launch_dir")
  resume_command "$id" "$session_id" ${dirs[@]+"${dirs[@]}"}
}

# The session outlived its claude (/exit drops the window to a shell): resume
# the conversation in a new claude window there and select it by id.
resume_in_session() {
  local id="$1" session="$2" launch_dir command window_id
  launch_dir="$(resume_launch_dir "$id")" || return 1
  command="$(task_resume_command "$id" "$launch_dir")" || return 1
  if ! window_id="$("$TASK_TMUX" new-window -d -P -F '#{window_id}' -t "$(exact_session "$session"):" \
    -n "$CLAUDE_WINDOW_NAME" -c "$launch_dir" "$command")"; then
    printf 'task: could not start claude in tmux session %s\n' "$session" >&2
    return 1
  fi
  "$TASK_TMUX" select-window -t "$window_id"
}

# A session whose claude still runs is only switched to.
resume_existing_session() {
  local id="$1" session="$2" pane
  pane="$(task_live_pane "$id")" || exit 1
  if [ -n "$pane" ]; then
    printf 'task: the claude of %s still runs in tmux session %s; switching to it\n' "$id" "$session" >&2
  else
    resume_in_session "$id" "$session" || exit 1
  fi
  switch_to "$session"
}

cmd_resume() {
  require_arg_count 1 1 "$#"
  local id="$1" session launch_dir command
  manifest_valid_id "$id" || exit 1
  session="$(resume_session_name "$id")" || exit 1
  if "$TASK_TMUX" has-session -t "$(exact_session "$session")" 2>/dev/null; then
    resume_existing_session "$id" "$session"
    return
  fi
  launch_dir="$(resume_launch_dir "$id")" || exit 1
  command="$(task_resume_command "$id" "$launch_dir")" || exit 1
  "$TASK_TMUX" new-session -ds "$session" -c "$launch_dir" -n "$CLAUDE_WINDOW_NAME" "$command" ||
    die "could not start tmux session $session"
  "$TASK_TMUX" set-option -t "$session" "$TASK_TMUX_OPTION" "$id"
  manifest_update "$id" '.tmux_session = $session | .owns_tmux_session = true' \
    --arg session "$session" || exit 1
  switch_to "$session"
}

# --- done ------------------------------------------------------------------------

DONE_REPO_FILTER="$JQ_REPO_KEYS"'
  . as $task | repo_keys[] as $key | $task.repos[$key] | select(.worktree != null)
  | [$key, .main, .worktree] | join($sep)'

# Joins a command's output lines into one.
one_line() {
  tr '\n' ' ' <<<"$1" | sed 's/ *$//'
}

# prefix_lines <prefix> <text>: prints each line of <text> after <prefix>.
prefix_lines() {
  local line
  while IFS= read -r line; do
    printf '%s%s\n' "$1" "$line"
  done <<<"$2"
}

# Records that the repo's worktree is gone.
forget_worktree() {
  manifest_update "$1" '.repos[$key].worktree = null | del(.repos[$key].start_commit)' --arg key "$2"
}

# release_worktree <id> <key> <main> <worktree>: releases the worktree and
# records it, printing each line the release reported as "<key>: <line>";
# else prints "kept ..." and returns 1.
release_worktree() {
  local id="$1" key="$2" main="$3" worktree="$4" output
  if ! output="$(worktree_release "$main" "$worktree" "$id" 2>&1)"; then
    printf 'kept %s %s: %s\n' "$key" "$worktree" "$(one_line "$output")"
    return 1
  fi
  [ -z "$output" ] || prefix_lines "$key: " "$output"
  forget_worktree "$id" "$key" || {
    printf 'kept %s %s: removed, but could not record it\n' "$key" "$worktree"
    return 1
  }
}

# Releases every worktree of the task; returns 1 when any was kept.
release_worktrees() {
  local id="$1" key main worktree kept=0 lines
  lines="$(manifest_query "$id" "$DONE_REPO_FILTER" --arg sep "$FIELD_SEPARATOR")" || return 1
  # The list is read on fd 3 and each release gets no stdin, so a child
  # (git, glab) cannot swallow the remaining repos.
  while IFS="$FIELD_SEPARATOR" read -r -u 3 key main worktree; do
    [ -n "$key" ] || continue
    release_worktree "$id" "$key" "$main" "$worktree" </dev/null || kept=1
  done 3<<<"$lines"
  return "$kept"
}

# The kill target is resolved and validated before anything is touched, and
# the manifest archived before the kill: run from inside the task's own
# session (or a picker popup on it), the kill ends this very process, and
# killing an ephemeral task's claude fires SessionEnd, which would archive it
# first.
cmd_done() {
  require_arg_count 1 1 "$#"
  local id="$1" target
  manifest_valid_id "$id" || exit 1
  [ -f "$(manifest_path "$id")" ] || die "task $id not found"
  target="$(kill_target "$id")" || exit 1
  release_worktrees "$id" || exit 1
  manifest_archive "$id" || exit 1
  kill_resolved "$target" || die "archived $id, but could not kill its tmux session or window"
  printf 'done %s\n' "$id"
}

# --- sweep -----------------------------------------------------------------------

# The ids of scratch tasks with no live claude pane, or one that is idle or
# your-turn. A task whose claude still works is never swept.
sweep_candidates() {
  local rows
  rows="$(ls_json)" || return 1
  [ -n "$rows" ] || return 0
  "$JQ" -r --arg tag "$SWEEP_TAG" --argjson states "$SWEEP_STATES" \
    'select(.id != "" and (.tags | index($tag)) and (.pane == "" or (.state as $s | $states | index($s))))
     | .id' <<<"$rows"
}

# The tmux session this command runs in; nothing outside tmux.
current_tmux_session() {
  [ -n "${TMUX:-}" ] || return 0
  "$TASK_TMUX" display-message -p '#{session_name}' 2>/dev/null || true
}

# sweep_order <ids>: the ids, one per line, with those whose tmux session
# hosts this sweep moved last: finishing them kills this very process.
sweep_order() {
  local host id session hosted=()
  host="$(current_tmux_session)"
  for id in $1; do
    session="$(manifest_get "$id" '.tmux_session // empty' 2>/dev/null || true)"
    if [ -n "$host" ] && [ "$session" = "$host" ]; then
      hosted+=("$id")
    else
      printf '%s\n' "$id"
    fi
  done
  [ "${#hosted[@]}" -eq 0 ] || printf '%s\n' "${hosted[@]}"
}

# release_orphan <id> <path>: releases a worktree dir no open task points at.
release_orphan() {
  local id="$1" path="$2" main output=''
  if main="$(worktree_main_dir "$path" 2>&1)" && output="$(worktree_release "$main" "$path" "$id" 2>&1)"; then
    printf 'removed orphaned worktree %s\n' "$path"
    [ -z "$output" ] || prefix_lines '  ' "$output"
  else
    printf 'skipped orphaned worktree %s: %s\n' "$path" "$(one_line "${output:-$main}")"
    return 1
  fi
}

# release_orphans [<id>]: releases every orphaned worktree dir (of <id> only,
# when given); returns 1 when any was skipped.
release_orphans() {
  local id path skipped=0 orphans
  orphans="$(worktree_orphans "$@")"
  while IFS=$'\t' read -r -u 3 id path; do
    [ -n "$id" ] || continue
    release_orphan "$id" "$path" </dev/null || skipped=1
  done 3<<<"$orphans"
  return "$skipped"
}

# Orphans are released after `task ls` (in sweep_candidates) archived any
# dead ad hoc task, and before the tasks: sweeping the one that hosts this run
# kills it.
cmd_sweep() {
  require_arg_count 0 0 "$#"
  local candidates id output swept=0 skipped=0
  candidates="$(sweep_candidates)" || exit 1
  candidates="$(sweep_order "$candidates")"
  release_orphans || true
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
